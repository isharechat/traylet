import CoreGraphics
import Foundation

/// Normalized, immutable RGBA8 pixels. Future native adapters must normalize color space and layout before returning these.
struct ScrollPixelBuffer: Equatable, Sendable {
    let width: Int
    let height: Int
    let rgba: Data

    var rowBytes: Int { width * 4 }

    init(width: Int, height: Int, rgba: Data) throws {
        guard width > 0, height > 0, width <= (Int.max / 4) / height,
              rgba.count == width * height * 4 else { throw ScrollStitchFailure.invalidFrame }
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    func makeCGImage() -> CGImage? {
        Self.makeCGImage(rgba: rgba, width: width, height: height)
    }

    static func makeCGImage(rgba: Data, width: Int, height: Int, colorSpace: CGColorSpace? = nil) -> CGImage? {
        guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

enum ScrollDirection: String, Equatable, Sendable {
    case up, down
}

enum ScrollCaptureMode: String, Equatable, Sendable {
    case auto, manual
}

struct ScrollStitchConfiguration: Equatable, Sendable {
    var direction: ScrollDirection = .down
    var minimumOverlapRows = 32
    /// Explicit stable bands, not automatic sticky-header detection. Each band must remain identical.
    var fixedHeaderRows = 0
    var fixedFooterRows = 0
    /// Automatically detects and strips sticky headers/footers when explicit fixed bands are zero.
    var detectStickyBands = true
    /// Ignores left/right scrollbar margins during overlap search when frame width is wide enough.
    var ignoreHorizontalMargins = true
    /// Optional caps; `nil` means no size, pixel, or memory cap is enforced.
    var maximumOutputHeight: Int? = nil
    var maximumOutputPixels: Int? = nil
    var maximumWorkingBytes: Int? = nil
}

enum ScrollStitchFailure: Error, Equatable, Sendable {
    case invalidFrame, invalidConfiguration, dimensionsChanged, fixedBandsChanged
    case noOverlap, ambiguousOverlap, outputLimit, memoryLimit
}

enum ScrollAppendResult: Equatable, Sendable {
    case accepted(newRows: Int, overlapRows: Int)
    case duplicate
}

struct ScrollStitchProgress: Equatable, Sendable {
    var acceptedFrames = 0
    var width = 0
    var height = 0
    var estimatedWorkingBytes = 0
    var detectedHeaderRows = 0
    var detectedFooterRows = 0
}

/// Frontmost window matching the selected capture region, enabling window-scoped capture and targeted scroll events.
struct ScrollTargetWindow: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let frameAppKit: CGRect
    let frameQuartz: CGRect

    func coversSelection(_ selectionAppKit: CGRect, tolerance: CGFloat = 2) -> Bool {
        frameAppKit.insetBy(dx: -tolerance, dy: -tolerance).contains(selectionAppKit)
    }
}

/// Active scroll delivery strategy, ordered from least intrusive (zero pointer/focus impact) to foreground HID fallback.
enum ScrollDeliveryMode: String, Equatable, Sendable {
    case accessibility
    case targetedEvent
    case foregroundHID

    var requiresForegroundPointer: Bool {
        self == .foregroundHID
    }
}

/// Adapter-issued identity/geometry snapshot.
struct ScrollTargetStamp: Equatable, Sendable {
    let targetID: UUID
    let geometryRevision: UInt64
    let pixelWidth: Int
    let pixelHeight: Int
    let logicalFrame: CGRect
    let displayID: CGDirectDisplayID
    let backingScaleFactor: CGFloat
    let targetWindow: ScrollTargetWindow?

    init(
        targetID: UUID,
        geometryRevision: UInt64,
        pixelWidth: Int,
        pixelHeight: Int,
        logicalFrame: CGRect = .zero,
        displayID: CGDirectDisplayID = 0,
        backingScaleFactor: CGFloat = 2,
        targetWindow: ScrollTargetWindow? = nil
    ) {
        self.targetID = targetID
        self.geometryRevision = geometryRevision
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.logicalFrame = logicalFrame
        self.displayID = displayID
        self.backingScaleFactor = backingScaleFactor
        self.targetWindow = targetWindow
    }
}

struct ScrollCapturedFrame: Sendable {
    let target: ScrollTargetStamp
    let pixels: ScrollPixelBuffer
}

protocol ScrollCaptureDriving: Sendable {
    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame
    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws
    func reportScrollResult(_ result: ScrollAppendResult, expected: ScrollTargetStamp) async -> Bool
    func currentDeliveryMode() async -> ScrollDeliveryMode
    func stop() async
}

extension ScrollCaptureDriving {
    func reportScrollResult(_ result: ScrollAppendResult, expected: ScrollTargetStamp) async -> Bool { false }
    func currentDeliveryMode() async -> ScrollDeliveryMode { .accessibility }
    func stop() async {}
}
