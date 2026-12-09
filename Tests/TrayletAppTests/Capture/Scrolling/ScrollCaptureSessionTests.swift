import Foundation
import Testing
@testable import TrayletApp

@MainActor struct ScrollCaptureSessionTests {
    @Test func cancellationDoesNotWaitForCaptureAndOldFrameCannotAffectANewerRun() async throws {
        let driver = HeldScrollDriver()
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 3, pixelHeight: 4)
        let sut = ScrollCaptureSession(driver: driver)
        var request = ScrollCaptureRequest(target: target)
        request.stitching.minimumOverlapRows = 2
        var outcomes: [ScrollCaptureOutcome] = []
        try #require(sut.start(request) { outcomes.append($0) })
        let duplicateStarted = try sut.start(request) { _ in Issue.record("duplicate start") }
        #expect(!duplicateStarted)
        await settle()
        let firstCalls = await driver.captureCount
        try #require(firstCalls == 1)
        sut.cancel(); await settle()
        #expect(!sut.state.isBusy && outcomes.count == 1)
        #expect(outcomes.first?.reason == .cancelled && outcomes.first?.image == nil)
        try #require(sut.start(request) { outcomes.append($0) })
        await settle()
        let secondCalls = await driver.captureCount
        try #require(secondCalls == 2)
        let frame = try ScrollPixelBuffer(width: 3, height: 4, rgba: Data(repeating: 255, count: 48))
        await driver.resolve(0, frame: ScrollCapturedFrame(target: target, pixels: frame)); await settle()
        #expect(sut.state.isBusy && sut.state.progress.capturedFrames == 0 && outcomes.count == 1)
        let scrolls = await driver.scrollCount
        #expect(scrolls == 0)
        sut.cancel(); await settle()
        await driver.resolve(1, frame: ScrollCapturedFrame(target: target, pixels: frame)); await settle()
        #expect(outcomes.count == 2 && !sut.state.isBusy)
    }
    @Test func deadlineCompletesWithoutWaitingForAnUncooperativeCapture() async throws {
        let driver = HeldScrollDriver(), clock = ScrollDeadlineClock()
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 3, pixelHeight: 4)
        let sut = ScrollCaptureSession(driver: driver, waitForDeadline: { _ in await clock.wait() })
        var request = ScrollCaptureRequest(target: target); request.stitching.minimumOverlapRows = 2
        #expect(request.maximumDurationNanoseconds == nil)
        request.maximumDurationNanoseconds = 60_000_000_000
        var outcomes: [ScrollCaptureOutcome] = []
        try #require(sut.start(request) { outcomes.append($0) }); await settle()
        let calls = await driver.captureCount, deadlines = await clock.count
        try #require(calls == 1 && deadlines == 1)
        await clock.fire(0); await settle()
        #expect(!sut.state.isBusy && outcomes.count == 1 && outcomes.first?.reason == .timedOut)
        await driver.failAll(); await settle()
        let scrolls = await driver.scrollCount
        #expect(outcomes.count == 1 && scrolls == 0)
    }
    @Test func aChangedTargetIsRejectedBeforeMatchingOrScrolling() async throws {
        let driver = HeldScrollDriver()
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 3, pixelHeight: 4)
        let sut = ScrollCaptureSession(driver: driver)
        var request = ScrollCaptureRequest(target: target); request.stitching.minimumOverlapRows = 2
        try #require(sut.start(request) { _ in }); await settle()
        let calls = await driver.captureCount; try #require(calls == 1)
        let changed = ScrollTargetStamp(targetID: target.targetID, geometryRevision: 2, pixelWidth: 3, pixelHeight: 4)
        let pixels = try ScrollPixelBuffer(width: 3, height: 4, rgba: Data(repeating: 255, count: 48))
        await driver.resolve(0, frame: ScrollCapturedFrame(target: changed, pixels: pixels)); await settle()
        #expect(sut.state.outcome?.reason == .targetChanged && sut.state.progress.stitching.acceptedFrames == 0)
        let scrolls = await driver.scrollCount; #expect(scrolls == 0)
    }

    @Test func manualModeDoesNotInvokeDriverScrollAndWaitsForExplicitFinishEvenAfterLongIdle() async throws {
        let driver = SequenceScrollDriver(frames: [
            try makePatternFrame(offset: 0),
            try makePatternFrame(offset: 10),
            try makePatternFrame(offset: 10),
            try makePatternFrame(offset: 90), // sudden fast jump (no overlap) is tolerated cleanly
            try makePatternFrame(offset: 18)  // user scrolls back slightly -> resumes stitching
        ], holdAfterExhausted: true)
        let clock = SyncTickBox()
        let sut = ScrollCaptureSession(
            driver: driver,
            waitBetweenSteps: { _ in clock.advance(by: 10_000_000_000) },
            nowNanoseconds: { clock.now() }
        )
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 16, pixelHeight: 30)
        var request = ScrollCaptureRequest(target: target, mode: .manual)
        request.stitching.minimumOverlapRows = 8
        request.stitching.detectStickyBands = false
        request.stitching.ignoreHorizontalMargins = false

        var outcomes: [ScrollCaptureOutcome] = []
        try #require(sut.start(request) { outcomes.append($0) })
        await waitUntil { sut.state.progress.capturedFrames >= 6 }
        // Even after 60+ seconds of idle duplicate frames, manual mode remains open for the user.
        #expect(sut.state.isBusy && outcomes.isEmpty)
        let scrolls = await driver.scrollCount
        #expect(scrolls == 0)

        sut.finish()
        await waitUntil { !sut.state.isBusy }
        let outcome = try #require(outcomes.first)
        #expect(outcome.reason == .userFinished)
        #expect(outcome.image?.height == 48)
    }

    @Test func autoModeExtendsPauseForLazyLoadingBeforeStopping() async throws {
        // Frames: initial (0), scroll (10), 4 lazy duplicates (10,10,10,10 -> 2.0s), lazy load arrives (20), then true bottom (20...).
        let driver = SequenceScrollDriver(frames: [
            try makePatternFrame(offset: 0),
            try makePatternFrame(offset: 10),
            try makePatternFrame(offset: 10),
            try makePatternFrame(offset: 10),
            try makePatternFrame(offset: 10),
            try makePatternFrame(offset: 10),
            try makePatternFrame(offset: 20),
            try makePatternFrame(offset: 20)
        ])
        let clock = SyncTickBox()
        let sut = ScrollCaptureSession(
            driver: driver,
            waitBetweenSteps: { ns in clock.advance(by: ns) },
            nowNanoseconds: { clock.now() }
        )
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 16, pixelHeight: 30)
        var request = ScrollCaptureRequest(target: target, mode: .auto)
        request.stitching.minimumOverlapRows = 8
        request.stitching.detectStickyBands = false
        request.stitching.ignoreHorizontalMargins = false
        request.duplicateLimit = 4
        request.autoDuplicatePauseNanoseconds = 500_000_000
        request.autoIdleTimeoutNanoseconds = 4_000_000_000

        var outcomes: [ScrollCaptureOutcome] = []
        try #require(sut.start(request) { outcomes.append($0) })
        await waitUntil { !sut.state.isBusy }

        let outcome = try #require(outcomes.first)
        #expect(outcome.reason == .noProgress)
        // Must have waited through the 2.0s pause and picked up offset=20 -> total height 50.
        #expect(outcome.image?.height == 50)
    }

    @Test func autoModeDegradesStrategyOnDuplicateFeedbackWithoutPrematureStop() async throws {
        let driver = AdaptiveMockDriver(
            axFrames: [try makePatternFrame(offset: 0), try makePatternFrame(offset: 0)],
            targetedFrames: [try makePatternFrame(offset: 10), try makePatternFrame(offset: 20), try makePatternFrame(offset: 20)]
        )
        let sut = ScrollCaptureSession(driver: driver, waitBetweenSteps: { _ in })
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 16, pixelHeight: 30)
        var request = ScrollCaptureRequest(target: target, mode: .auto)
        request.stitching.minimumOverlapRows = 8
        request.stitching.detectStickyBands = false
        request.stitching.ignoreHorizontalMargins = false
        request.duplicateLimit = 2

        var outcomes: [ScrollCaptureOutcome] = []
        try #require(sut.start(request) { outcomes.append($0) })
        await waitUntil { !sut.state.isBusy }

        let outcome = try #require(outcomes.first)
        #expect(sut.deliveryMode == .targetedEvent)
        #expect(outcome.reason == .noProgress)
        #expect(outcome.image?.height == 50)
    }

    @Test func finishRetainsStitchedImageWhileCancelDiscardsIt() async throws {
        let driver = SequenceScrollDriver(frames: [
            try makePatternFrame(offset: 0),
            try makePatternFrame(offset: 10)
        ], holdAfterExhausted: true)
        let sut = ScrollCaptureSession(driver: driver, waitBetweenSteps: { _ in })
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 16, pixelHeight: 30)
        var request = ScrollCaptureRequest(target: target)
        request.stitching.minimumOverlapRows = 8
        request.stitching.detectStickyBands = false
        request.stitching.ignoreHorizontalMargins = false

        var outcomes: [ScrollCaptureOutcome] = []
        try #require(sut.start(request) { outcomes.append($0) })
        await waitUntil { sut.state.progress.stitching.acceptedFrames >= 2 }
        sut.finish()
        await waitUntil { !sut.state.isBusy }
        let outcome = try #require(outcomes.first)
        #expect(outcome.reason == .userFinished)
        #expect(outcome.image?.height == 40)
    }

    @Test func impossibleBudgetsAreRejectedBeforeInvokingTheDriver() async throws {
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: 3, pixelHeight: 4)
        for field in 0..<4 {
            let driver = HeldScrollDriver()
            let checked = ScrollCaptureSession(driver: driver)
            var request = ScrollCaptureRequest(target: target); request.stitching.minimumOverlapRows = 2
            switch field {
            case 0: request.stitching.maximumOutputHeight = 3
            case 1: request.stitching.maximumOutputPixels = 11
            case 2: request.stitching.maximumWorkingBytes = 47
            default: request.maximumFrames = 0
            }
            #expect(throws: ScrollStitchFailure.invalidConfiguration) { try checked.start(request) { _ in } }
            await settle()
            let calls = await driver.captureCount; #expect(calls == 0)
            checked.cancel(); await driver.failAll(); await settle()
        }
    }
    private func settle() async { for _ in 0..<40 { await Task.yield() } }
    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makePatternFrame(offset: Int, width: Int = 16, height: Int = 30) throws -> ScrollCapturedFrame {
        var data = Data()
        for y in offset..<(offset + height) {
            for x in 0..<width {
                data.append(contentsOf: [UInt8((y * 17 + x * 3) % 251), UInt8((y * 29 + x * 11) % 251), UInt8((y * 43 + x * 7) % 251), 255])
            }
        }
        let target = ScrollTargetStamp(targetID: UUID(), geometryRevision: 1, pixelWidth: width, pixelHeight: height)
        return ScrollCapturedFrame(target: target, pixels: try ScrollPixelBuffer(width: width, height: height, rgba: data))
    }
}

private final class SyncTickBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func advance(by delta: UInt64) {
        lock.withLock { value += delta }
    }
    func now() -> UInt64 {
        lock.withLock { value }
    }
}

private actor SequenceScrollDriver: ScrollCaptureDriving {
    private var frames: [ScrollCapturedFrame]
    private var index = 0
    private let holdAfterExhausted: Bool
    private(set) var scrollCount = 0

    init(frames: [ScrollCapturedFrame], holdAfterExhausted: Bool = false) {
        self.frames = frames
        self.holdAfterExhausted = holdAfterExhausted
    }

    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame {
        if index < frames.count {
            let f = frames[index]
            index += 1
            return ScrollCapturedFrame(target: expected, pixels: f.pixels)
        }
        if holdAfterExhausted {
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
        return ScrollCapturedFrame(target: expected, pixels: frames.last!.pixels)
    }

    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws {
        scrollCount += 1
    }
}

private actor HeldScrollDriver: ScrollCaptureDriving {
    private var pending: [CheckedContinuation<ScrollCapturedFrame, any Error>?] = []
    private(set) var scrollCount = 0
    var captureCount: Int { pending.count }
    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame {
        try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws { scrollCount += 1 }
    func resolve(_ index: Int, frame: ScrollCapturedFrame) {
        guard pending.indices.contains(index), let continuation = pending[index] else { return }
        pending[index] = nil; continuation.resume(returning: frame)
    }
    func failAll() {
        let waiting = pending; pending = pending.map { _ in nil }
        for continuation in waiting { continuation?.resume(throwing: ScrollStitchFailure.invalidFrame) }
    }
}

private actor ScrollDeadlineClock {
    private var waiting: [CheckedContinuation<Void, Never>?] = []
    var count: Int { waiting.count }
    func wait() async { await withCheckedContinuation { waiting.append($0) } }
    func fire(_ index: Int) {
        guard waiting.indices.contains(index), let continuation = waiting[index] else { return }
        waiting[index] = nil; continuation.resume()
    }
}

private actor AdaptiveMockDriver: ScrollCaptureDriving {
    private var axFrames: [ScrollCapturedFrame]
    private var targetedFrames: [ScrollCapturedFrame]
    private var mode: ScrollDeliveryMode = .accessibility

    init(axFrames: [ScrollCapturedFrame], targetedFrames: [ScrollCapturedFrame]) {
        self.axFrames = axFrames
        self.targetedFrames = targetedFrames
    }

    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame {
        switch mode {
        case .accessibility:
            let next = axFrames.isEmpty ? targetedFrames.last! : axFrames.removeFirst()
            return ScrollCapturedFrame(target: expected, pixels: next.pixels)
        case .targetedEvent, .foregroundHID:
            let next = targetedFrames.count > 1 ? targetedFrames.removeFirst() : targetedFrames[0]
            return ScrollCapturedFrame(target: expected, pixels: next.pixels)
        }
    }

    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws {}

    func reportScrollResult(_ result: ScrollAppendResult, expected: ScrollTargetStamp) async -> Bool {
        if mode == .accessibility, case .duplicate = result {
            mode = .targetedEvent
            return true
        }
        return false
    }

    func currentDeliveryMode() async -> ScrollDeliveryMode {
        mode
    }
}
