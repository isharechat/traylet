import AppKit
import Foundation
import Testing
@testable import TrayletApp

struct ScrollStitcherTests {
    private func configuration(_ direction: ScrollDirection = .down) -> ScrollStitchConfiguration {
        var value = ScrollStitchConfiguration()
        value.direction = direction
        value.minimumOverlapRows = 2
        value.detectStickyBands = false
        value.ignoreHorizontalMargins = false
        return value
    }

    private func original(width: Int = 3, rows: Int = 30) throws -> ScrollPixelBuffer {
        var bytes = Data()
        for y in 0..<rows {
            for x in 0..<width {
                bytes.append(contentsOf: [UInt8(y % 251), UInt8(x % 251), UInt8((y * 13 + x * 7) % 251), 255])
            }
        }
        return try ScrollPixelBuffer(width: width, height: rows, rgba: bytes)
    }

    private func texturedPage(width: Int = 120, rows: Int = 320, stickyTop: Int = 0, stickyBottom: Int = 0) throws -> ScrollPixelBuffer {
        var bytes = Data(count: width * rows * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<rows {
                for x in 0..<width {
                    let idx = (y * width + x) * 4
                    let r: UInt8
                    let g: UInt8
                    let b: UInt8
                    if y < stickyTop {
                        r = 25; g = 60; b = UInt8(120 + (x % 80))
                    } else if y >= rows - stickyBottom {
                        r = 40; g = 40; b = UInt8(140 + (x % 60))
                    } else {
                        // Textured content bands alternating with whitespace lines.
                        let line = y / 12
                        if y % 12 < 7 && x >= 10 && x < width - 20 {
                            r = UInt8((line * 37 + x * 5) % 220)
                            g = UInt8((line * 53 + x * 3) % 220)
                            b = UInt8((line * 71 + y * 9) % 220)
                        } else {
                            r = 248; g = 248; b = 250
                        }
                    }
                    ptr[idx] = r; ptr[idx + 1] = g; ptr[idx + 2] = b; ptr[idx + 3] = 255
                }
            }
        }
        return try ScrollPixelBuffer(width: width, height: rows, rgba: bytes)
    }

    private func crop(_ image: ScrollPixelBuffer, _ rows: Range<Int>) throws -> ScrollPixelBuffer {
        try ScrollPixelBuffer(
            width: image.width,
            height: rows.count,
            rgba: image.rgba.subdata(in: rows.lowerBound * image.width * 4..<rows.upperBound * image.width * 4)
        )
    }

    private func composeStickyFrame(header: ScrollPixelBuffer?, body: ScrollPixelBuffer, footer: ScrollPixelBuffer?) throws -> ScrollPixelBuffer {
        var data = Data()
        var totalRows = body.height
        if let header {
            data.append(header.rgba)
            totalRows += header.height
        }
        data.append(body.rgba)
        if let footer {
            data.append(footer.rgba)
            totalRows += footer.height
        }
        return try ScrollPixelBuffer(width: body.width, height: totalRows, rgba: data)
    }

    @Test func firstFrameIsRetainedExactlyAndEmptyBuilderHasNoImage() throws {
        var sut = try ScrollStitcher(configuration: configuration())
        #expect(try sut.image() == nil)
        let input = try original(rows: 8)
        #expect(try sut.append(input) == .accepted(newRows: 8, overlapRows: 0))
        #expect(try sut.image() == input)
        #expect(sut.progress.acceptedFrames == 1)
        #expect(sut.progress.width == 3)
        #expect(sut.progress.height == 8)
    }

    @Test func downwardStitchingHandlesMultipleFramesAndDuplicatesExactly() throws {
        var sut = try ScrollStitcher(configuration: configuration(.down))
        let full = try original(width: 8, rows: 30)
        #expect(try sut.append(crop(full, 0..<12)) == .accepted(newRows: 12, overlapRows: 0))
        #expect(try sut.append(crop(full, 0..<12)) == .duplicate)
        #expect(try sut.append(crop(full, 7..<19)) == .accepted(newRows: 7, overlapRows: 5))
        #expect(try sut.append(crop(full, 15..<27)) == .accepted(newRows: 8, overlapRows: 4))
        #expect(try sut.append(crop(full, 18..<30)) == .accepted(newRows: 3, overlapRows: 9))
        let stitched = try #require(try sut.image())
        #expect(stitched == full)
        #expect(sut.progress.acceptedFrames == 4)
        #expect(sut.progress.height == 30)
    }

    @Test func upwardStitchingPrependsOlderContentInOrder() throws {
        var sut = try ScrollStitcher(configuration: configuration(.up))
        let full = try original(width: 8, rows: 30)
        #expect(try sut.append(crop(full, 18..<30)) == .accepted(newRows: 12, overlapRows: 0))
        #expect(try sut.append(crop(full, 18..<30)) == .duplicate)
        #expect(try sut.append(crop(full, 10..<22)) == .accepted(newRows: 8, overlapRows: 4))
        #expect(try sut.append(crop(full, 0..<12)) == .accepted(newRows: 10, overlapRows: 2))
        let stitched = try #require(try sut.image())
        #expect(stitched == full)
        #expect(sut.progress.acceptedFrames == 3)
        #expect(sut.progress.height == 30)
    }

    @Test func explicitFixedBandsMustRemainIdenticalAndAreIncludedOnlyAtExtremes() throws {
        var cfg = configuration(.down)
        cfg.fixedHeaderRows = 4
        cfg.fixedFooterRows = 3
        cfg.minimumOverlapRows = 4
        var sut = try ScrollStitcher(configuration: cfg)

        let full = try original(width: 10, rows: 36)
        let header = try crop(full, 0..<4)
        let footer = try crop(full, 33..<36)
        let body = try crop(full, 4..<33) // 29 rows

        let f1 = try composeStickyFrame(header: header, body: try crop(body, 0..<14), footer: footer)
        let f2 = try composeStickyFrame(header: header, body: try crop(body, 8..<22), footer: footer)
        let f3 = try composeStickyFrame(header: header, body: try crop(body, 15..<29), footer: footer)

        #expect(try sut.append(f1) == .accepted(newRows: f1.height, overlapRows: 0))
        #expect(try sut.append(f2) == .accepted(newRows: 8, overlapRows: 6))
        #expect(try sut.append(f3) == .accepted(newRows: 7, overlapRows: 7))
        #expect(try sut.image() == full)

        // Mutating a pixel in the explicit header triggers fixedBandsChanged.
        var badHeaderBytes = header.rgba
        badHeaderBytes[0] ^= 0xFF
        let mutatedHeader = try ScrollPixelBuffer(width: 10, height: 4, rgba: badHeaderBytes)
        let badFrame = try composeStickyFrame(header: mutatedHeader, body: try crop(body, 15..<29), footer: footer)
        #expect(throws: ScrollStitchFailure.fixedBandsChanged) {
            _ = try sut.append(badFrame)
        }
    }

    @Test func dynamicStickyHeaderAndFooterAreAutomaticallyStrippedWithoutDuplication() throws {
        var cfg = ScrollStitchConfiguration()
        cfg.direction = .down
        cfg.minimumOverlapRows = 24
        cfg.detectStickyBands = true
        cfg.ignoreHorizontalMargins = true

        var sut = try ScrollStitcher(configuration: cfg)
        let full = try texturedPage(width: 120, rows: 320, stickyTop: 0, stickyBottom: 0)
        let stickyHeader = try texturedPage(width: 120, rows: 24, stickyTop: 24, stickyBottom: 0)
        let stickyFooter = try texturedPage(width: 120, rows: 20, stickyTop: 0, stickyBottom: 20)

        let f1 = try composeStickyFrame(header: stickyHeader, body: try crop(full, 0..<140), footer: stickyFooter)
        let f2 = try composeStickyFrame(header: stickyHeader, body: try crop(full, 80..<220), footer: stickyFooter)
        let f3 = try composeStickyFrame(header: stickyHeader, body: try crop(full, 160..<300), footer: stickyFooter)

        #expect(try sut.append(f1) == .accepted(newRows: f1.height, overlapRows: 0))
        #expect(try sut.append(f2) == .accepted(newRows: 80, overlapRows: 60))
        #expect(try sut.append(f3) == .accepted(newRows: 80, overlapRows: 60))
        let result = try #require(try sut.image())
        let expected = try composeStickyFrame(header: stickyHeader, body: try crop(full, 0..<300), footer: stickyFooter)
        #expect(result.height == expected.height)
        #expect(result == expected)
        #expect(sut.makePreviewThumbnail(maxWidth: 60, maxHeight: 200) != nil)
    }

    @Test func periodicPatternsThrowAmbiguousOverlapAndDisjointFramesThrowNoOverlap() throws {
        var cfg = configuration(.down)
        cfg.minimumOverlapRows = 4
        var sut = try ScrollStitcher(configuration: cfg)

        // Pure repeating 4-row stripe pattern has identical multiple overlaps.
        var stripe = Data()
        for y in 0..<24 {
            let v: UInt8 = UInt8((y % 4) * 60)
            for _ in 0..<12 { stripe.append(contentsOf: [v, v, v, 255]) }
        }
        let f1 = try ScrollPixelBuffer(width: 12, height: 24, rgba: stripe)
        // Shift by 4 rows (still identical periodic texture, but non-duplicate if first 4 differ? Shift with same pattern equals duplicate!).
        // Make unique tail so not full-frame duplicate, while middle/top still periodically collides.
        var f2Bytes = stripe
        for x in 0..<12 {
            let idx = 23 * 12 * 4 + x * 4
            f2Bytes[idx] = 250; f2Bytes[idx + 1] = 10; f2Bytes[idx + 2] = 10
        }
        let f2 = try ScrollPixelBuffer(width: 12, height: 24, rgba: f2Bytes)
        _ = try sut.append(f1)
        #expect(throws: ScrollStitchFailure.ambiguousOverlap) {
            _ = try sut.append(f2)
        }

        // Completely disjoint frames throw noOverlap.
        var sut2 = try ScrollStitcher(configuration: cfg)
        let a = try original(width: 12, rows: 20)
        let b = try ScrollPixelBuffer(width: 12, height: 20, rgba: Data(repeating: 200, count: 12 * 20 * 4))
        _ = try sut2.append(a)
        #expect(throws: ScrollStitchFailure.noOverlap) {
            _ = try sut2.append(b)
        }
    }

    @Test func largeWhitespaceMarginBetweenTextBlocksMatchesUnambiguously() throws {
        var cfg = ScrollStitchConfiguration()
        cfg.direction = .down
        cfg.minimumOverlapRows = 20
        var sut = try ScrollStitcher(configuration: cfg)

        let width = 100
        let totalRows = 260
        var bytes = Data(repeating: 255, count: width * totalRows * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<totalRows {
                for x in 0..<width {
                    let idx = (y * width + x) * 4
                    ptr[idx + 3] = 255
                    if (y >= 20 && y < 70) || (y >= 170 && y < 230) {
                        ptr[idx] = UInt8((y * 11 + x * 7) % 210)
                        ptr[idx + 1] = UInt8((y * 17 + x * 3) % 210)
                        ptr[idx + 2] = UInt8((y * 5 + x * 13) % 210)
                    }
                }
            }
        }
        let full = try ScrollPixelBuffer(width: width, height: totalRows, rgba: bytes)
        #expect(try sut.append(crop(full, 0..<150)) == .accepted(newRows: 150, overlapRows: 0))
        // Frame 2 overlaps rows 50..<150 (which includes 70..<150 pure white whitespace) plus textured 50..<70.
        #expect(try sut.append(crop(full, 50..<200)) == .accepted(newRows: 50, overlapRows: 100))
        #expect(try sut.append(crop(full, 110..<260)) == .accepted(newRows: 60, overlapRows: 90))
        #expect(try sut.image() == full)
    }

    @Test func rubberBandBounceIsToleratedAsDuplicateAndLimitsAreEnforced() throws {
        var cfg = configuration(.down)
        cfg.minimumOverlapRows = 24
        cfg.maximumOutputHeight = 140
        var sut = try ScrollStitcher(configuration: cfg)

        let full = try texturedPage(width: 80, rows: 200)
        #expect(try sut.append(crop(full, 30..<130)) == .accepted(newRows: 100, overlapRows: 0))
        // Bounce slightly upward (row 20..<120): tolerated as duplicate rather than failing.
        #expect(try sut.append(crop(full, 20..<120)) == .duplicate)
        // Normal downward step succeeds afterward.
        #expect(try sut.append(crop(full, 60..<160)) == .accepted(newRows: 30, overlapRows: 70))
        // Exceeding maximumOutputHeight throws outputLimit when an explicit limit is configured.
        #expect(throws: ScrollStitchFailure.outputLimit) {
            _ = try sut.append(crop(full, 100..<200))
        }
    }

    @Test func defaultUnboundedConfigurationAllowsOversizedRasterEncodingAndTallThumbnails() throws {
        let defaults = ScrollStitchConfiguration()
        #expect(defaults.maximumOutputHeight == nil)
        #expect(defaults.maximumOutputPixels == nil)
        #expect(defaults.maximumWorkingBytes == nil)

        // Verify > 64MP dimensions (1000 x 65,000 = 65MP) pass both ScrollPixelBuffer and unbounded RasterImage encoding.
        let wide = 1000
        let tall = 65_000
        let buffer = try ScrollPixelBuffer(width: wide, height: tall, rgba: Data(repeating: 255, count: wide * tall * 4))
        let cgImage = try #require(buffer.makeCGImage())
        let encoded = try EditingRenderer.encode(cgImage)
        #expect(encoded.width == wide && encoded.height == tall)

        var stitcher = try ScrollStitcher(configuration: defaults)
        let frame = try texturedPage(width: 100, rows: 1200)
        _ = try stitcher.append(frame)
        let thumb = try #require(stitcher.makePreviewThumbnail(maxWidth: 100, maxHeight: 200))
        #expect(thumb.width == 100 && thumb.height == 200)
    }

    @Test func staticSideSidebarColumnsDoNotBreakOverlapMatching() throws {
        var cfg = ScrollStitchConfiguration()
        cfg.direction = .down
        cfg.minimumOverlapRows = 24
        cfg.detectStickyBands = false
        cfg.ignoreHorizontalMargins = true

        let width = 160
        let frameHeight = 220
        let sidebarWidth = 45 // ~28% fixed sidebar on the left
        var sut = try ScrollStitcher(configuration: cfg)

        func makeSplitFrame(scrollStartRow: Int) throws -> ScrollPixelBuffer {
            var bytes = Data(count: width * frameHeight * 4)
            bytes.withUnsafeMutableBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<frameHeight {
                    for x in 0..<width {
                        let idx = (y * width + x) * 4
                        if x < sidebarWidth {
                            // Static vertically varying sidebar (stays at fixed screen Y, does NOT scroll).
                            ptr[idx] = UInt8((y * 37 + x * 13) % 210)
                            ptr[idx + 1] = UInt8((y * 53 + x * 7) % 210)
                            ptr[idx + 2] = UInt8((y * 19 + x * 29) % 210)
                        } else {
                            let sy = scrollStartRow + y
                            let block = sy / 12
                            if sy % 12 < 8 {
                                ptr[idx] = UInt8((block * 41 + x * 5) % 220)
                                ptr[idx + 1] = UInt8((block * 67 + x * 3) % 220)
                                ptr[idx + 2] = UInt8((block * 83 + sy * 11) % 220)
                            } else {
                                ptr[idx] = 246; ptr[idx + 1] = 248; ptr[idx + 2] = 250
                            }
                        }
                        ptr[idx + 3] = 255
                    }
                }
            }
            return try ScrollPixelBuffer(width: width, height: frameHeight, rgba: bytes)
        }

        #expect(try sut.append(makeSplitFrame(scrollStartRow: 0)) == .accepted(newRows: 220, overlapRows: 0))
        #expect(try sut.append(makeSplitFrame(scrollStartRow: 80)) == .accepted(newRows: 80, overlapRows: 140))
        #expect(try sut.append(makeSplitFrame(scrollStartRow: 160)) == .accepted(newRows: 80, overlapRows: 140))
        let result = try #require(try sut.image())
        #expect(result.height == 380)
    }
}
