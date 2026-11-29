import AppKit
import CoreGraphics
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
}
