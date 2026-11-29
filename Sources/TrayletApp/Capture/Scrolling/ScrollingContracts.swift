import CoreGraphics
import Foundation
import TrayletCore

/// Normalized, immutable RGBA8 pixels. Future native adapters must normalize color space and layout before returning these.
struct ScrollPixelBuffer: Equatable, Sendable {
    let width: Int
    let height: Int
    let rgba: Data

    var rowBytes: Int { width * 4 }

    init(width: Int, height: Int, rgba: Data) throws {
        guard width > 0, height > 0, width <= 64_000_000 / height,
              rgba.count == width * height * 4 else { throw ScrollStitchFailure.invalidFrame }
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    func makeCGImage() -> CGImage? {
        guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    func makeThumbnailCGImage(maxWidth: Int = 240, maxHeight: Int = 1200) -> CGImage? {
        guard let source = makeCGImage(), maxWidth > 0, maxHeight > 0 else { return nil }
        let scale = min(1.0, min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height)))
        let targetW = max(1, Int((Double(width) * scale).rounded()))
        let targetH = max(1, Int((Double(height) * scale).rounded()))
        if targetW == width && targetH == height { return source }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return source }
        context.interpolationQuality = .medium
        context.draw(source, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return context.makeImage()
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
    var maximumOutputHeight = 24_000
    var maximumOutputPixels = 48_000_000
    /// Application-owned pixel buffers, matching scratch and assembly headroom; not total process RSS.
    var maximumWorkingBytes = 256 * 1_024 * 1_024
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

/// Adapter-issued identity/geometry snapshot.
struct ScrollTargetStamp: Equatable, Sendable {
    let targetID: UUID
    let geometryRevision: UInt64
    let pixelWidth: Int
    let pixelHeight: Int
    let logicalFrame: CGRect
    let displayID: CGDirectDisplayID
    let backingScaleFactor: CGFloat

    init(
        targetID: UUID,
        geometryRevision: UInt64,
        pixelWidth: Int,
        pixelHeight: Int,
        logicalFrame: CGRect = .zero,
        displayID: CGDirectDisplayID = 0,
        backingScaleFactor: CGFloat = 2
    ) {
        self.targetID = targetID
        self.geometryRevision = geometryRevision
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.logicalFrame = logicalFrame
        self.displayID = displayID
        self.backingScaleFactor = backingScaleFactor
    }
}

struct ScrollCapturedFrame: Sendable {
    let target: ScrollTargetStamp
    let pixels: ScrollPixelBuffer
}

protocol ScrollCaptureDriving: Sendable {
    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame
    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws
}
