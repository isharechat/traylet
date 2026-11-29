import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import TrayletCore

/// Live native driver backed by ScreenCaptureKit (excluding Traylet's own windows)
/// and synthetic pixel-level CGEvent scroll wheel injection.
final class NativeScrollCaptureDriver: ScrollCaptureDriving, @unchecked Sendable {
    private let stateLock = NSLock()
    private var initialWarpDone = false

    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else {
            throw FeatureIssue.permission("请先在系统设置允许 Traylet 录制屏幕，再重试。")
        }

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

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == expected.displayID }) else {
            throw FeatureIssue.unavailable("目标屏幕已断开，请重试。")
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == pid }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        // Map AppKit global logical rect into display-local top-left logical coordinates.
        let localX = expected.logicalFrame.minX - screenInfo.screenFrame.minX
        let localY = screenInfo.screenFrame.maxY - expected.logicalFrame.maxY
        let sourceRect = CGRect(x: localX, y: localY, width: expected.logicalFrame.width, height: expected.logicalFrame.height)

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = sourceRect
        configuration.width = expected.pixelWidth
        configuration.height = expected.pixelHeight
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()

        let buffer = try Self.normalizeToRGBA8(cgImage, width: expected.pixelWidth, height: expected.pixelHeight)
        return ScrollCapturedFrame(target: expected, pixels: buffer)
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
        }

        // Aim for ~30% of viewport height per cycle, divided into 4 smooth pixel steps to avoid inertia jumps.
        let totalPixels = max(90, min(420, Int((expected.logicalFrame.height * 0.30).rounded())))
        let steps = 4
        let perStep = max(16, totalPixels / steps)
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
                try await Task.sleep(nanoseconds: 12_000_000)
            }
        }
    }

    static func quartzPoint(forAppKitPoint point: CGPoint) -> CGPoint {
        let mainHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 0
        return CGPoint(x: point.x, y: mainHeight - point.y)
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
