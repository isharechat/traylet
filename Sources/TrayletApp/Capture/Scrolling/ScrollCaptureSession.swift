import Combine
import CoreGraphics
import Foundation

struct ScrollCaptureRequest: Sendable {
    let target: ScrollTargetStamp
    var mode: ScrollCaptureMode = .auto
    var stitching = ScrollStitchConfiguration()
    /// Optional caps; `nil` leaves frame count and duration unbounded.
    var maximumFrames: Int? = nil
    var maximumDurationNanoseconds: UInt64? = nil
    var intervalNanoseconds: UInt64 = 140_000_000
    var duplicateLimit = 3
    /// Pause duration applied after a duplicate frame in auto mode so lazy-loaded content has time to render.
    var autoDuplicatePauseNanoseconds: UInt64 = 380_000_000
    /// When set in auto mode, auto-stop requires both `duplicateLimit` and at least this idle duration since last progress.
    var autoIdleTimeoutNanoseconds: UInt64? = nil
}

enum ScrollCaptureStopReason: Equatable, Sendable {
    case cancelled, userFinished, timedOut, frameLimit, noProgress, targetChanged, driverFailed
    case stitchFailed(ScrollStitchFailure)
}

struct ScrollCaptureProgress: Equatable, Sendable {
    var capturedFrames = 0
    var consecutiveDuplicates = 0
    var stitching = ScrollStitchProgress()
}

struct ScrollCaptureOutcome: Equatable, Sendable {
    let runID: UUID
    let reason: ScrollCaptureStopReason
    let progress: ScrollCaptureProgress
    let image: ScrollPixelBuffer?
}

enum ScrollCapturePhase: Sendable {
    case idle, capturing, matching, scrolling, stopping, finished
}

struct ScrollCaptureState: Sendable {
    var runID: UUID?
    var phase: ScrollCapturePhase = .idle
    var progress = ScrollCaptureProgress()
    var outcome: ScrollCaptureOutcome?
    var isBusy: Bool { phase != .idle && phase != .finished }
}

/// Orchestrates automated or manual scrolling frame capture, off-main-thread stitching,
/// live thumbnail progress updates, and deterministic cancellation/finalization.
@MainActor final class ScrollCaptureSession: ObservableObject {
    @Published private(set) var state = ScrollCaptureState()
    @Published private(set) var previewThumbnail: CGImage?
    @Published private(set) var manualMismatchWarning = false
    @Published private(set) var deliveryMode: ScrollDeliveryMode? = nil
    private let driver: any ScrollCaptureDriving
    private let waitForDeadline: @Sendable (UInt64) async throws -> Void
    private let waitBetweenSteps: @Sendable (UInt64) async throws -> Void
    private let nowNanoseconds: @Sendable () -> UInt64
    private var current: UUID?
    private var worker: ScrollCaptureWorker?
    private var work: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var finishing: Task<Void, Never>?
    private var completion: ((ScrollCaptureOutcome) -> Void)?

    init(
        driver: any ScrollCaptureDriving,
        waitForDeadline: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        waitBetweenSteps: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        nowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.driver = driver
        self.waitForDeadline = waitForDeadline
        self.waitBetweenSteps = waitBetweenSteps
        self.nowNanoseconds = nowNanoseconds
    }

    deinit {
        work?.cancel()
        deadline?.cancel()
        finishing?.cancel()
        if let worker { Task { await worker.discard() } }
        Task { [driver] in await driver.stop() }
    }

    @discardableResult func start(_ request: ScrollCaptureRequest, completion: @escaping (ScrollCaptureOutcome) -> Void) throws -> Bool {
        guard !state.isBusy else { return false }
        guard Self.valid(request) else { throw ScrollStitchFailure.invalidConfiguration }
        let worker = try ScrollCaptureWorker(configuration: request.stitching)
        let id = UUID()
        current = id
        self.worker = worker
        self.completion = completion
        previewThumbnail = nil
        manualMismatchWarning = false
        deliveryMode = nil
        state = ScrollCaptureState(runID: id, phase: .capturing)

        if let maxDuration = request.maximumDurationNanoseconds {
            deadline = Task { [weak self, waitForDeadline] in
                do { try await waitForDeadline(maxDuration) } catch { return }
                self?.stop(id, reason: .timedOut)
            }
        }

        work = Task { [weak self, driver, waitBetweenSteps, nowNanoseconds] in
            var lastProgressTimestamp = nowNanoseconds()
            var awaitingScrollFeedback = false
            do {
                while self?.mayContinue(id) == true, !Task.isCancelled {
                    self?.setPhase(.capturing, id: id)
                    let sample = try await driver.capture(expected: request.target)
                    guard self?.mayContinue(id) == true, !Task.isCancelled else { return }
                    guard sample.target == request.target,
                          sample.pixels.width == request.target.pixelWidth,
                          sample.pixels.height == request.target.pixelHeight else {
                        self?.stop(id, reason: .targetChanged)
                        return
                    }
                    self?.receivedFrame(id)
                    let outcome = try await worker.append(sample.pixels, isManual: request.mode == .manual)
                    guard self?.mayContinue(id) == true, !Task.isCancelled else { return }
                    var duplicates = self?.matched(
                        outcome.result,
                        progress: outcome.progress,
                        thumbnail: outcome.thumbnail,
                        mismatchWarning: outcome.mismatchWarning,
                        id: id
                    ) ?? 0

                    if case .accepted = outcome.result {
                        lastProgressTimestamp = nowNanoseconds()
                    }

                    if request.mode == .auto && awaitingScrollFeedback {
                        awaitingScrollFeedback = false
                        let degraded = await driver.reportScrollResult(outcome.result, expected: request.target)
                        guard self?.mayContinue(id) == true, !Task.isCancelled else { return }
                        let mode = await driver.currentDeliveryMode()
                        self?.setDeliveryMode(mode, id: id)
                        if degraded {
                            self?.resetDuplicatesForStrategySwitch(id)
                            lastProgressTimestamp = nowNanoseconds()
                            duplicates = 0
                        }
                    }

                    // Manual mode is strictly controlled by the user from start to finish: never auto-stop on idle or duplicates.
                    if request.mode == .auto, duplicates >= request.duplicateLimit {
                        let idleElapsed = nowNanoseconds() >= lastProgressTimestamp ? nowNanoseconds() - lastProgressTimestamp : 0
                        let idleSatisfied = request.autoIdleTimeoutNanoseconds.map { idleElapsed >= $0 } ?? true
                        if idleSatisfied {
                            self?.stop(id, reason: .noProgress)
                            return
                        }
                    }

                    if let maxFrames = request.maximumFrames, (self?.state.progress.capturedFrames ?? 0) >= maxFrames {
                        self?.stop(id, reason: .frameLimit)
                        return
                    }

                    guard self?.mayContinue(id) == true, !Task.isCancelled else { return }
                    if request.mode == .auto {
                        // During initial duplicates, still nudge scroll intermittently to trigger lazy-loading IntersectionObservers.
                        if duplicates == 0 || duplicates % 2 == 0 {
                            self?.setPhase(.scrolling, id: id)
                            try await driver.scroll(request.stitching.direction, expected: request.target)
                            guard self?.mayContinue(id) == true, !Task.isCancelled else { return }
                            awaitingScrollFeedback = true
                            let mode = await driver.currentDeliveryMode()
                            self?.setDeliveryMode(mode, id: id)
                        }
                        let sleepNs = duplicates > 0 ? max(request.intervalNanoseconds, request.autoDuplicatePauseNanoseconds) : request.intervalNanoseconds
                        if sleepNs > 0 { try await waitBetweenSteps(sleepNs) }
                    } else {
                        let sleepNs = min(request.intervalNanoseconds, 65_000_000)
                        if sleepNs > 0 { try await waitBetweenSteps(sleepNs) }
                    }
                }
            } catch {
                guard self?.mayContinue(id) == true else { return }
                let reason: ScrollCaptureStopReason = (error as? ScrollStitchFailure).map { .stitchFailed($0) } ?? .driverFailed
                self?.stop(id, reason: reason)
            }
        }
        return true
    }

    func cancel() {
        if let current { stop(current, reason: .cancelled) }
    }

    func finish() {
        if let current { stop(current, reason: .userFinished) }
    }

    private func mayContinue(_ id: UUID) -> Bool {
        current == id && state.phase != .stopping && state.phase != .finished
    }

    private func setPhase(_ phase: ScrollCapturePhase, id: UUID) {
        if mayContinue(id) { state.phase = phase }
    }

    private func setDeliveryMode(_ mode: ScrollDeliveryMode, id: UUID) {
        guard mayContinue(id), deliveryMode != mode else { return }
        deliveryMode = mode
    }

    private func resetDuplicatesForStrategySwitch(_ id: UUID) {
        guard mayContinue(id) else { return }
        state.progress.consecutiveDuplicates = 0
    }

    private func receivedFrame(_ id: UUID) {
        guard mayContinue(id) else { return }
        state.progress.capturedFrames += 1
        state.phase = .matching
    }

    private func matched(
        _ result: ScrollAppendResult,
        progress: ScrollStitchProgress,
        thumbnail: CGImage?,
        mismatchWarning: Bool,
        id: UUID
    ) -> Int {
        guard mayContinue(id) else { return 0 }
        state.progress.stitching = progress
        manualMismatchWarning = mismatchWarning
        if let thumbnail { previewThumbnail = thumbnail }
        switch result {
        case .accepted:
            state.progress.consecutiveDuplicates = 0
        case .duplicate:
            state.progress.consecutiveDuplicates += 1
        }
        return state.progress.consecutiveDuplicates
    }

    private func stop(_ id: UUID, reason: ScrollCaptureStopReason) {
        guard mayContinue(id), let worker else { return }
        state.phase = .stopping
        work?.cancel()
        deadline?.cancel()
        work = nil
        deadline = nil
        let discardResult = reason == .cancelled || reason == .targetChanged
        let driver = self.driver
        finishing = Task { [weak self] in
            await driver.stop()
            do {
                if discardResult {
                    await worker.discard()
                    self?.complete(id, reason: reason, image: nil, progress: nil)
                } else {
                    let (image, progress) = try await worker.finalize()
                    self?.complete(id, reason: reason, image: image, progress: progress)
                }
            } catch {
                self?.complete(
                    id,
                    reason: .stitchFailed((error as? ScrollStitchFailure) ?? .invalidFrame),
                    image: nil,
                    progress: nil
                )
            }
        }
    }

    private func complete(_ id: UUID, reason: ScrollCaptureStopReason, image: ScrollPixelBuffer?, progress: ScrollStitchProgress?) {
        guard current == id, state.phase == .stopping else { return }
        var finalProgress = state.progress
        if let progress { finalProgress.stitching = progress }
        let outcome = ScrollCaptureOutcome(runID: id, reason: reason, progress: finalProgress, image: image)
        let callback = completion
        current = nil
        worker = nil
        completion = nil
        finishing = nil
        state = ScrollCaptureState(runID: id, phase: .finished, progress: finalProgress, outcome: outcome)
        callback?(outcome)
    }

    private static func valid(_ request: ScrollCaptureRequest) -> Bool {
        let t = request.target, c = request.stitching
        guard t.pixelWidth > 0, t.pixelHeight > 0, t.pixelWidth <= (Int.max / 4) / t.pixelHeight,
              request.maximumFrames.map({ $0 >= 1 }) ?? true,
              request.maximumDurationNanoseconds.map({ $0 > 0 }) ?? true,
              request.intervalNanoseconds <= 10_000_000_000,
              (1...64).contains(request.duplicateLimit), c.fixedHeaderRows >= 0, c.fixedFooterRows >= 0,
              c.fixedHeaderRows < t.pixelHeight, c.fixedFooterRows < t.pixelHeight - c.fixedHeaderRows else { return false }
        let pixels = Int64(t.pixelWidth) * Int64(t.pixelHeight)
        guard c.minimumOverlapRows > 0 && c.minimumOverlapRows < t.pixelHeight - c.fixedHeaderRows - c.fixedFooterRows else { return false }
        if let maxH = c.maximumOutputHeight, maxH < t.pixelHeight { return false }
        if let maxP = c.maximumOutputPixels, Int64(maxP) < pixels { return false }
        if let maxB = c.maximumWorkingBytes, Int64(maxB) < pixels * 4 { return false }
        return true
    }
}

private struct ScrollWorkerAppendOutput: @unchecked Sendable {
    let result: ScrollAppendResult
    let progress: ScrollStitchProgress
    let thumbnail: CGImage?
    let mismatchWarning: Bool
}

/// Keeps pixel work off the UI executor. Finalization drops accepted segments even if an old driver never resumes.
private actor ScrollCaptureWorker {
    private var stitcher: ScrollStitcher?
    private var firstFrameForDirectionProbe: ScrollPixelBuffer?
    private var lastThumbnailUptime: UInt64 = 0

    init(configuration: ScrollStitchConfiguration) throws {
        stitcher = try ScrollStitcher(configuration: configuration)
    }

    func append(_ image: ScrollPixelBuffer, isManual: Bool = false) throws -> ScrollWorkerAppendOutput {
        try Task.checkCancellation()
        guard var currentStitcher = stitcher else { throw ScrollStitchFailure.invalidConfiguration }

        let result: ScrollAppendResult
        var mismatchWarning = false
        do {
            if isManual && currentStitcher.progress.acceptedFrames == 0 {
                firstFrameForDirectionProbe = image
                result = try currentStitcher.append(image)
            } else if isManual && currentStitcher.progress.acceptedFrames == 1, let first = firstFrameForDirectionProbe {
                do {
                    result = try currentStitcher.append(image)
                    if case .accepted = result { firstFrameForDirectionProbe = nil }
                } catch ScrollStitchFailure.noOverlap {
                    var reversedConfig = currentStitcher.configuration
                    reversedConfig.direction = currentStitcher.configuration.direction == .down ? .up : .down
                    var reversedStitcher = try ScrollStitcher(configuration: reversedConfig)
                    _ = try reversedStitcher.append(first)
                    result = try reversedStitcher.append(image)
                    currentStitcher = reversedStitcher
                    firstFrameForDirectionProbe = nil
                }
            } else {
                firstFrameForDirectionProbe = nil
                result = try currentStitcher.append(image)
            }
        } catch ScrollStitchFailure.noOverlap where isManual && currentStitcher.progress.acceptedFrames >= 1,
                ScrollStitchFailure.ambiguousOverlap where isManual && currentStitcher.progress.acceptedFrames >= 1 {
            result = .duplicate
            mismatchWarning = true
        }

        stitcher = currentStitcher
        let progress = currentStitcher.progress
        var thumb: CGImage?
        if case .accepted = result {
            let now = DispatchTime.now().uptimeNanoseconds
            if progress.acceptedFrames == 1 || lastThumbnailUptime == 0 || (now > lastThumbnailUptime && now - lastThumbnailUptime >= 100_000_000) {
                thumb = currentStitcher.makePreviewThumbnail(maxWidth: 160, maxHeight: 204)
                lastThumbnailUptime = now
            }
        }
        return ScrollWorkerAppendOutput(result: result, progress: progress, thumbnail: thumb, mismatchWarning: mismatchWarning)
    }

    func finalize() throws -> (ScrollPixelBuffer?, ScrollStitchProgress) {
        defer { stitcher = nil }
        return (try stitcher?.image(), stitcher?.progress ?? ScrollStitchProgress())
    }

    func discard() {
        stitcher = nil
    }
}
