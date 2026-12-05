import Accelerate
import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import TrayletCore

/// Live native driver backed by a persistent ScreenCaptureKit SCStream (excluding Traylet's own windows)
/// with SIMD BGRA->RGBA channel permutation and smooth synthetic CGEvent scroll wheel injection.
final class NativeScrollCaptureDriver: ScrollCaptureDriving, @unchecked Sendable {
    private let stateLock = NSLock()
    private let outputQueue = DispatchQueue(label: "traylet.scroll.stream", qos: .userInteractive)
    private var initialWarpDone = false
    private var activeTarget: ScrollTargetStamp?
    private var activeStream: SCStream?
    private var activeFilter: SCContentFilter?
    private var activeConfiguration: SCStreamConfiguration?
    private var sink: StreamSink?
    private var lastConvertedGeneration: UInt64 = 0
    private var lastConvertedBuffer: ScrollPixelBuffer?
    private var cachedScreenFrame: CGRect = .zero
    private var screenChanged = true
    private var screenObserver: NSObjectProtocol?

    deinit {
        let (stream, sink, observer) = stateLock.withLock {
            let result = (activeStream, self.sink, screenObserver)
            activeStream = nil
            activeTarget = nil
            activeFilter = nil
            activeConfiguration = nil
            self.sink = nil
            lastConvertedBuffer = nil
            screenObserver = nil
            return result
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        sink?.invalidate()
        if let stream {
            Task { try? await stream.stopCapture() }
        }
    }

    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else {
            throw FeatureIssue.permission("请先在系统设置允许 Traylet 录制屏幕，再重试。")
        }

        let currentTargetMatch = stateLock.withLock {
            activeStream != nil && activeTarget == expected
        }
        if !currentTargetMatch {
            await stop()
        }

        let needsScreenCheck = stateLock.withLock {
            activeStream == nil || screenChanged
        }
        if needsScreenCheck {
            let screenInfo = await MainActor.run { () -> (screenFrame: CGRect, scale: CGFloat)? in
                guard let screen = NSScreen.screens.first(where: {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == expected.displayID
                }) else { return nil }
                return (screen.frame, screen.backingScaleFactor)
            }
            guard let screenInfo,
                  abs(screenInfo.scale - expected.backingScaleFactor) < 0.01 else {
                throw ScrollStitchFailure.dimensionsChanged
            }
            let frameMismatch = stateLock.withLock { () -> Bool in
                if activeStream != nil && screenInfo.screenFrame != cachedScreenFrame {
                    return true
                }
                cachedScreenFrame = screenInfo.screenFrame
                screenChanged = false
                return false
            }
            if frameMismatch {
                throw ScrollStitchFailure.dimensionsChanged
            }
        }

        try await ensureStreamStarted(for: expected)
        try Task.checkCancellation()

        let (sink, filter, configuration, lastGen, lastBuf) = stateLock.withLock {
            (self.sink, activeFilter, activeConfiguration, lastConvertedGeneration, lastConvertedBuffer)
        }
        guard let sink else { throw ScrollStitchFailure.invalidFrame }

        if lastBuf == nil {
            await sink.waitForFirstFrame(timeoutNanoseconds: 90_000_000)
            try Task.checkCancellation()
        }

        let snapshot = sink.snapshot()
        if let buffer = snapshot.pixelBuffer, snapshot.generation != lastGen {
            let converted = try Self.convertBGRA(buffer, width: expected.pixelWidth, height: expected.pixelHeight)
            stateLock.withLock {
                if activeTarget == expected {
                    lastConvertedGeneration = snapshot.generation
                    lastConvertedBuffer = converted
                }
            }
            return ScrollCapturedFrame(target: expected, pixels: converted)
        }

        if let lastBuf {
            if let error = snapshot.error {
                throw error
            }
            return ScrollCapturedFrame(target: expected, pixels: lastBuf)
        }

        if let error = snapshot.error {
            throw error
        }

        // Fallback when the captured region is completely static on launch and SCStream hasn't pushed a complete frame yet.
        guard let filter, let configuration else { throw ScrollStitchFailure.invalidFrame }
        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        let fallback = try Self.normalizeToRGBA8(cgImage, width: expected.pixelWidth, height: expected.pixelHeight)
        stateLock.withLock {
            if activeTarget == expected {
                lastConvertedBuffer = fallback
            }
        }
        return ScrollCapturedFrame(target: expected, pixels: fallback)
    }

    func stop() async {
        let (stream, sink, observer) = stateLock.withLock {
            let result = (activeStream, self.sink, screenObserver)
            initialWarpDone = false
            activeTarget = nil
            activeStream = nil
            activeFilter = nil
            activeConfiguration = nil
            self.sink = nil
            lastConvertedGeneration = 0
            lastConvertedBuffer = nil
            screenChanged = true
            screenObserver = nil
            return result
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        sink?.invalidate()
        if let stream {
            try? await stream.stopCapture()
        }
    }

    private func ensureStreamStarted(for expected: ScrollTargetStamp) async throws {
        let existing = stateLock.withLock { activeStream != nil && activeTarget == expected }
        if existing { return }

        let screenFrame = stateLock.withLock { cachedScreenFrame }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == expected.displayID }) else {
            throw FeatureIssue.unavailable("目标屏幕已断开，请重试。")
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == pid }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        // Map AppKit global logical rect into display-local top-left logical coordinates.
        let localX = expected.logicalFrame.minX - screenFrame.minX
        let localY = screenFrame.maxY - expected.logicalFrame.maxY
        let sourceRect = CGRect(x: localX, y: localY, width: expected.logicalFrame.width, height: expected.logicalFrame.height)

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = sourceRect
        configuration.width = expected.pixelWidth
        configuration.height = expected.pixelHeight
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 3

        let newSink = StreamSink()
        let stream = SCStream(filter: filter, configuration: configuration, delegate: newSink)
        try stream.addStreamOutput(newSink, type: .screen, sampleHandlerQueue: outputQueue)

        let observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.stateLock.withLock {
                self?.screenChanged = true
            }
        }

        stateLock.withLock {
            activeTarget = expected
            activeStream = stream
            activeFilter = filter
            activeConfiguration = configuration
            sink = newSink
            lastConvertedGeneration = 0
            lastConvertedBuffer = nil
            screenChanged = false
            screenObserver = observer
        }

        do {
            try await stream.startCapture()
        } catch {
            await stop()
            throw error
        }
    }

    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else {
            throw FeatureIssue.permission("自动滚动需要开启「辅助功能」权限，请授权或改用手动滚动。")
        }

        let center = await MainActor.run { () -> CGPoint in
            Self.quartzPoint(forAppKitPoint: CGPoint(x: expected.logicalFrame.midX, y: expected.logicalFrame.midY))
        }

        let shouldWarp: Bool = stateLock.withLock {
            if !initialWarpDone {
                initialWarpDone = true
                return true
            }
            return false
        }
        if shouldWarp {
            CGWarpMouseCursorPosition(center)
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        // Aim for ~36% of viewport height per cycle, divided into 6 fine pixel steps for fluid scrolling.
        let totalPixels = max(100, min(460, Int((expected.logicalFrame.height * 0.36).rounded())))
        let steps = 6
        let perStep = max(14, totalPixels / steps)
        let sign: Int32 = direction == .down ? -1 : 1

        for index in 0..<steps {
            try Task.checkCancellation()
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: sign * Int32(perStep),
                wheel2: 0,
                wheel3: 0
            ) else { continue }
            event.location = center
            event.post(tap: .cgSessionEventTap)
            if index < steps - 1 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }

    static func quartzPoint(forAppKitPoint point: CGPoint) -> CGPoint {
        let mainHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 0
        return CGPoint(x: point.x, y: mainHeight - point.y)
    }

    static func convertBGRA(_ pixelBuffer: CVPixelBuffer, width: Int, height: Int) throws -> ScrollPixelBuffer {
        guard CVPixelBufferGetWidth(pixelBuffer) == width,
              CVPixelBufferGetHeight(pixelBuffer) == height else {
            throw ScrollStitchFailure.dimensionsChanged
        }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            throw ScrollStitchFailure.invalidFrame
        }
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else { throw ScrollStitchFailure.invalidFrame }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw ScrollStitchFailure.invalidFrame
        }
        let srcRowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstRowBytes = width * 4
        var rgba = Data(count: dstRowBytes * height)
        var permuteError = kvImageNoError

        rgba.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else {
                permuteError = kvImageMemoryAllocationError
                return
            }
            var src = vImage_Buffer(
                data: srcBase,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: srcRowBytes
            )
            var dst = vImage_Buffer(
                data: dstBase,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: dstRowBytes
            )
            // Little-endian BGRA in memory is [B, G, R, A]; permute to big-endian RGBA [R, G, B, A].
            var permuteMap: [UInt8] = [2, 1, 0, 3]
            permuteError = vImagePermuteChannels_ARGB8888(&src, &dst, &permuteMap, vImage_Flags(kvImageNoFlags))
        }
        guard permuteError == kvImageNoError else { throw ScrollStitchFailure.invalidFrame }
        return try ScrollPixelBuffer(width: width, height: height, rgba: rgba)
    }

    static func normalizeToRGBA8(_ image: CGImage, width: Int, height: Int) throws -> ScrollPixelBuffer {
        guard image.width == width, image.height == height else {
            throw ScrollStitchFailure.dimensionsChanged
        }
        let rowBytes = width * 4
        var rgba = Data(count: rowBytes * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: rowBytes,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw ScrollStitchFailure.invalidFrame }
        return try ScrollPixelBuffer(width: width, height: height, rgba: rgba)
    }
}

private final class StreamSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var latestBuffer: CVPixelBuffer?
    private var generation: UInt64 = 0
    private var streamError: (any Error)?
    private var invalidated = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func snapshot() -> (pixelBuffer: CVPixelBuffer?, generation: UInt64, error: (any Error)?) {
        lock.withLock { (latestBuffer, generation, streamError) }
    }

    func waitForFirstFrame(timeoutNanoseconds: UInt64) async {
        let waiterID = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            self?.cancelWaiter(id: waiterID)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeImmediately = lock.withLock { () -> Bool in
                    if invalidated || generation > 0 || streamError != nil {
                        return true
                    }
                    waiters[waiterID] = continuation
                    return false
                }
                if resumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(id: waiterID)
        }
        timeoutTask.cancel()
    }

    func invalidate() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            invalidated = true
            latestBuffer = nil
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !invalidated else { return [] }
            latestBuffer = pixelBuffer
            generation &+= 1
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            streamError = error
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        let continuation = lock.withLock {
            waiters.removeValue(forKey: id)
        }
        continuation?.resume()
    }
}
