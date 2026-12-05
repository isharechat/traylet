import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import Testing
import TrayletCore
@testable import TrayletApp

@MainActor struct ScrollCaptureCoordinatorTests {
    @Test func hudLayoutPrefersRightThenLeftThenBottomThenTopThenCorner() {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let hudSize = CGSize(width: 184, height: 324)

        let centerSel = CGRect(x: 200, y: 150, width: 500, height: 400)
        let rightHUD = ScrollHUDLayout.hudFrame(forSelectionAppKit: centerSel, in: screen, hudSize: hudSize)
        #expect(rightHUD.minX > centerSel.maxX && screen.contains(rightHUD))

        let rightEdgeSel = CGRect(x: 680, y: 150, width: 500, height: 400)
        let leftHUD = ScrollHUDLayout.hudFrame(forSelectionAppKit: rightEdgeSel, in: screen, hudSize: hudSize)
        #expect(leftHUD.maxX < rightEdgeSel.minX && screen.contains(leftHUD))

        let wideTopSel = CGRect(x: 50, y: 380, width: 1100, height: 390)
        let bottomHUD = ScrollHUDLayout.hudFrame(forSelectionAppKit: wideTopSel, in: screen, hudSize: hudSize)
        #expect(bottomHUD.maxY < wideTopSel.minY && screen.contains(bottomHUD))

        let wideBottomSel = CGRect(x: 50, y: 20, width: 1100, height: 390)
        let topHUD = ScrollHUDLayout.hudFrame(forSelectionAppKit: wideBottomSel, in: screen, hudSize: hudSize)
        #expect(topHUD.minY > wideBottomSel.maxY && screen.contains(topHUD))

        let fullScreenSel = CGRect(x: 10, y: 10, width: 1180, height: 780)
        let fallbackHUD = ScrollHUDLayout.hudFrame(forSelectionAppKit: fullScreenSel, in: screen, hudSize: hudSize)
        #expect(screen.contains(fallbackHUD))
    }

    @Test func coordinatorRejectsLaunchWhenScreenRecordingDeniedWithoutPresentingOverlay() {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first else { return }
        let coordinator = ScrollCaptureCoordinator(
            checkScreenPermission: { false },
            checkAccessibilityPermission: { false }
        )
        var received: Result<ScrollCaptureResult, any Error>?
        let started = coordinator.begin(on: screen, previousApp: nil) { received = $0 }
        #expect(!started)
        #expect(!coordinator.isBusy)
        if case .failure(let error) = received, case FeatureIssue.permission = error {
            // Expected permission error
        } else {
            Issue.record("Expected permission failure when screen recording is denied")
        }
    }

    @Test func normalizeToRGBA8PreservesExactDimensionsAndRejectsMismatches() throws {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(CGContext(
            data: nil,
            width: 8,
            height: 6,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        let image = try #require(context.makeImage())

        let buffer = try NativeScrollCaptureDriver.normalizeToRGBA8(image, width: 8, height: 6)
        #expect(buffer.width == 8 && buffer.height == 6 && buffer.rgba.count == 192)
        #expect(throws: ScrollStitchFailure.dimensionsChanged) {
            _ = try NativeScrollCaptureDriver.normalizeToRGBA8(image, width: 10, height: 6)
        }
    }

    @Test func convertBGRAReordersChannelsExactlyAndRejectsMismatchedDimensions() throws {
        var optionalBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            6,
            4,
            kCVPixelFormatType_32BGRA,
            nil,
            &optionalBuffer
        )
        #expect(status == kCVReturnSuccess)
        let pixelBuffer = try #require(optionalBuffer)

        #expect(CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess)
        let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in 0..<4 {
            for x in 0..<6 {
                let offset = y * rowBytes + x * 4
                base[offset] = UInt8(20 + x * 15)     // B
                base[offset + 1] = UInt8(40 + y * 30) // G
                base[offset + 2] = UInt8(180 - x * 10) // R
                base[offset + 3] = 255                // A
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let converted = try NativeScrollCaptureDriver.convertBGRA(pixelBuffer, width: 6, height: 4)
        #expect(converted.width == 6 && converted.height == 4 && converted.rgba.count == 6 * 4 * 4)
        for y in 0..<4 {
            for x in 0..<6 {
                let idx = (y * 6 + x) * 4
                #expect(converted.rgba[idx] == UInt8(180 - x * 10))     // R
                #expect(converted.rgba[idx + 1] == UInt8(40 + y * 30)) // G
                #expect(converted.rgba[idx + 2] == UInt8(20 + x * 15)) // B
                #expect(converted.rgba[idx + 3] == 255)                // A
            }
        }
        #expect(throws: ScrollStitchFailure.dimensionsChanged) {
            _ = try NativeScrollCaptureDriver.convertBGRA(pixelBuffer, width: 8, height: 4)
        }
    }

    @Test func windowDetectorConvertsCoordinatesAndFiltersOwnInvalidAndTinyWindows() throws {
        let primaryScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let upperScreen = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        let ownPID: pid_t = 100

        func entry(pid: pid_t = 200, layer: Int = 0, alpha: Double = 1.0, bounds: CGRect) -> [String: Any] {
            [
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowLayer as String: NSNumber(value: layer),
                kCGWindowAlpha as String: NSNumber(value: alpha),
                kCGWindowBounds as String: bounds.dictionaryRepresentation
            ]
        }

        let primaryHit = try #require(ScrollWindowDetector.convertWindowEntry(
            entry(bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            screenFrame: primaryScreen,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ))
        #expect(primaryHit == CGRect(x: 100, y: 120, width: 600, height: 400))

        // Upper monitor in Quartz global coordinates has negative Y above primary top.
        let upperHit = try #require(ScrollWindowDetector.convertWindowEntry(
            entry(bounds: CGRect(x: 50, y: -980, width: 500, height: 300)),
            screenFrame: upperScreen,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ))
        #expect(upperHit == CGRect(x: 50, y: 100, width: 500, height: 300))

        #expect(ScrollWindowDetector.convertWindowEntry(
            entry(pid: ownPID, bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            screenFrame: primaryScreen,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ) == nil)
        #expect(ScrollWindowDetector.convertWindowEntry(
            entry(layer: 3, bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            screenFrame: primaryScreen,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ) == nil)
        #expect(ScrollWindowDetector.convertWindowEntry(
            entry(alpha: 0.01, bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            screenFrame: primaryScreen,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ) == nil)
        #expect(ScrollWindowDetector.convertWindowEntry(
            entry(bounds: CGRect(x: 100, y: 120, width: 79, height: 200)),
            screenFrame: primaryScreen,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ) == nil)
    }

    @Test func preferredInitialChoiceRemembersLastModeAndFallsBackToManualWithoutAccessibility() throws {
        let suite = "traylet.scroll.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let grantedCoordinator = ScrollCaptureCoordinator(
            checkScreenPermission: { true },
            checkAccessibilityPermission: { true },
            userDefaults: defaults
        )
        #expect(grantedCoordinator.preferredInitialChoice() == .autoDown)

        defaults.set(ScrollModeChoice.autoUp.rawValue, forKey: "traylet.scrollCapture.lastChoice")
        #expect(grantedCoordinator.preferredInitialChoice() == .autoUp)

        let deniedCoordinator = ScrollCaptureCoordinator(
            checkScreenPermission: { true },
            checkAccessibilityPermission: { false },
            userDefaults: defaults
        )
        #expect(deniedCoordinator.preferredInitialChoice() == .manual)
    }
}
