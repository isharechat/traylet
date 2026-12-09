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

    @Test func customDragInsideHoveredWindowSelectsCustomRegion() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let hovered = CGRect(x: 40, y: 40, width: 700, height: 500)
        let canvas = ScrollSelectionCanvasView(
            frame: bounds,
            scale: 2,
            model: ScrollOverlayModel(),
            candidateWindows: [hovered],
            initialPointer: CGPoint(x: 120, y: 120)
        )
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()
        #expect(canvas.hoveredWindowRect == hovered)

        canvas.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 120, y: 120), in: canvas, window: window))
        canvas.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: CGPoint(x: 320, y: 260), in: canvas, window: window))
        canvas.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 320, y: 260), in: canvas, window: window))

        #expect(canvas.selectionRect == CGRect(x: 120, y: 120, width: 200, height: 140))
        #expect(canvas.hoveredWindowRect == nil)
    }

    @Test func coalescedFastDragWithoutIntermediateDraggedStillSelectsCustomRegion() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let hovered = CGRect(x: 40, y: 40, width: 700, height: 500)
        let canvas = ScrollSelectionCanvasView(
            frame: bounds,
            scale: 2,
            model: ScrollOverlayModel(),
            candidateWindows: [hovered],
            initialPointer: CGPoint(x: 150, y: 140)
        )
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()

        canvas.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 150, y: 140), in: canvas, window: window))
        canvas.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 360, y: 310), in: canvas, window: window))

        #expect(canvas.selectionRect == CGRect(x: 150, y: 140, width: 210, height: 170))
        #expect(canvas.hoveredWindowRect == nil)
    }

    @Test func clickSelectsHoveredWindowAndDeleteClearsSelection() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let hovered = CGRect(x: 40, y: 40, width: 700, height: 500)
        let canvas = ScrollSelectionCanvasView(
            frame: bounds,
            scale: 2,
            model: ScrollOverlayModel(),
            candidateWindows: [hovered],
            initialPointer: CGPoint(x: 120, y: 120)
        )
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()

        canvas.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 120, y: 120), in: canvas, window: window))
        canvas.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 120, y: 120), in: canvas, window: window))
        #expect(canvas.selectionRect == hovered)

        canvas.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 10, y: 10), in: canvas, window: window))
        canvas.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: CGPoint(x: 210, y: 110), in: canvas, window: window))
        canvas.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 210, y: 110), in: canvas, window: window))
        #expect(canvas.selectionRect == CGRect(x: 10, y: 10, width: 200, height: 100))

        canvas.keyDown(with: try makeKeyEvent(51, window: window))
        #expect(canvas.selectionRect == nil)
    }

    @Test func hitTestAndFirstMouseCoverSelectionAndHintButBypassWhenCapturing() {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let hovered = CGRect(x: 40, y: 40, width: 700, height: 500)
        let canvas = ScrollSelectionCanvasView(
            frame: bounds,
            scale: 2,
            model: ScrollOverlayModel(),
            candidateWindows: [hovered],
            initialPointer: CGPoint(x: 200, y: 200)
        )
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()

        #expect(canvas.acceptsFirstMouse(for: nil))
        let topHintPoint = canvas.convert(CGPoint(x: 400, y: 44), to: canvas.superview)
        let hoveredPoint = canvas.convert(CGPoint(x: 200, y: 200), to: canvas.superview)
        #expect(canvas.hitTest(topHintPoint) === canvas)
        #expect(canvas.hitTest(hoveredPoint) === canvas)

        canvas.setCapturing(true)
        #expect(!canvas.acceptsFirstMouse(for: nil))
        #expect(canvas.hitTest(hoveredPoint) == nil)
    }

    @Test func overlayPanelConfiguresOpaqueHitTestingAndCapturingPassThrough() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first else { return }

        let overlay = ScrollSelectionOverlay()
        defer { overlay.close() }
        overlay.present(on: screen, initialChoice: .manual)

        let panel = try #require(overlay.panelForTesting)
        #expect(!panel.ignoresMouseEvents)
        #expect(panel.canBecomeKey)
        #expect(panel.canBecomeMain)
        #expect((panel.backgroundColor?.alphaComponent ?? 0) > 0)
        #expect(panel.constrainFrameRect(screen.frame, to: screen) == screen.frame)

        overlay.enterCapturingMode(forGlobalSelection: CGRect(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100,
            width: 200,
            height: 200
        ))
        #expect(panel.ignoresMouseEvents)
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.backgroundColor == .clear)
    }

    @Test func escapePathsCancelInCanvasPanelAndCoordinator() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let canvas = ScrollSelectionCanvasView(frame: bounds, scale: 2, model: ScrollOverlayModel())
        window.contentView = canvas
        var canvasCancels = 0
        canvas.onCancel = { canvasCancels += 1 }
        canvas.keyDown(with: try makeKeyEvent(53, window: window))
        #expect(canvas.performKeyEquivalent(with: try makeKeyEvent(53, window: window)))
        canvas.cancelOperation(nil)
        #expect(canvasCancels == 3)

        let panel = ScrollOverlayPanel(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        var panelCancels = 0
        panel.onCancel = { panelCancels += 1 }
        panel.cancelOperation(nil)
        panel.keyDown(with: try makeKeyEvent(53, window: panel))
        #expect(panelCancels == 2)

        guard let screen = NSScreen.screens.first else { return }
        let escapeHotKey = MockEscapeHotKey()
        let coordinator = ScrollCaptureCoordinator(
            driverFactory: { HeldCoordinatorDriver() },
            checkScreenPermission: { true },
            checkAccessibilityPermission: { false },
            escapeHotKey: escapeHotKey
        )

        var selectionOutcome: Result<ScrollCaptureResult, any Error>?
        let started = coordinator.begin(on: screen, previousApp: nil) { selectionOutcome = $0 }
        try #require(started)
        defer { coordinator.cancel() }
        #expect(coordinator.isBusy)
        #expect(escapeHotKey.installCount == 1)

        escapeHotKey.trigger()
        #expect(!coordinator.isBusy)
        #expect(escapeHotKey.removeCount == 1)
        if case .failure(let error) = selectionOutcome, case FeatureIssue.cancelled = error {
            // Expected cancellation during selection
        } else {
            Issue.record("Expected FeatureIssue.cancelled when Escape triggers during selection")
        }

        var capturingOutcome: Result<ScrollCaptureResult, any Error>?
        let restarted = coordinator.begin(on: screen, previousApp: nil) { capturingOutcome = $0 }
        try #require(restarted)
        #expect(escapeHotKey.installCount == 2)
        coordinator.overlayForTesting.onStartCapture?(
            CGRect(x: screen.frame.minX + 100, y: screen.frame.minY + 100, width: 200, height: 200),
            .manual
        )
        #expect(coordinator.isBusy)

        escapeHotKey.trigger()
        #expect(!coordinator.isBusy)
        #expect(escapeHotKey.removeCount == 2)
        if case .failure(let error) = capturingOutcome, case FeatureIssue.cancelled = error {
            // Expected immediate cancellation during capture
        } else {
            Issue.record("Expected FeatureIssue.cancelled when Escape triggers during capture")
        }
    }

    @Test func windowDetectorMatchesTargetWindowAndChecksSelectionCoverage() throws {
        let ownPID: pid_t = 100
        func entry(
            pid: pid_t = 200,
            windowID: UInt32 = 42,
            layer: Int = 0,
            alpha: Double = 1.0,
            bounds: CGRect
        ) -> [String: Any] {
            [
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowNumber as String: NSNumber(value: windowID),
                kCGWindowLayer as String: NSNumber(value: layer),
                kCGWindowAlpha as String: NSNumber(value: alpha),
                kCGWindowBounds as String: bounds.dictionaryRepresentation
            ]
        }

        // Primary screen height = 900; Quartz rect (100, 120, 600, 400) -> AppKit (100, 380, 600, 400)
        let selectionInside = CGRect(x: 140, y: 400, width: 300, height: 250)
        let matched = try #require(ScrollWindowDetector.matchWindowEntry(
            entry(windowID: 77, bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            selectionAppKit: selectionInside,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ))
        #expect(matched.windowID == 77)
        #expect(matched.ownerPID == 200)
        #expect(matched.frameAppKit == CGRect(x: 100, y: 380, width: 600, height: 400))
        #expect(matched.coversSelection(selectionInside))
        #expect(!matched.coversSelection(CGRect(x: 50, y: 400, width: 300, height: 250)))

        #expect(ScrollWindowDetector.matchWindowEntry(
            entry(pid: ownPID, bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            selectionAppKit: selectionInside,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ) == nil)
        #expect(ScrollWindowDetector.matchWindowEntry(
            entry(layer: 3, bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            selectionAppKit: selectionInside,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ) == nil)
        #expect(ScrollWindowDetector.matchWindowEntry(
            entry(alpha: 0.02, bounds: CGRect(x: 100, y: 120, width: 600, height: 400)),
            selectionAppKit: selectionInside,
            primaryScreenHeight: 900,
            ownPID: ownPID
        ) == nil)
    }

    @Test func strategyControllerSelectsInitialTierCalibratesAXAndDegradesMonotonically() throws {
        #expect(ScrollStrategyController(canUseAccessibility: true, canUseTargetedEvent: true).mode == .accessibility)
        #expect(ScrollStrategyController(canUseAccessibility: false, canUseTargetedEvent: true).mode == .targetedEvent)
        #expect(ScrollStrategyController(canUseAccessibility: false, canUseTargetedEvent: false).mode == .foregroundHID)

        let byContent = try #require(ScrollStrategyController.initialAXStepDelta(
            viewportHeight: 500,
            contentHeight: 2500,
            thumbRatio: nil,
            desiredLogicalMove: 200
        ))
        #expect(abs(byContent - 0.1) < 0.0001)

        let byThumb = try #require(ScrollStrategyController.initialAXStepDelta(
            viewportHeight: 500,
            contentHeight: nil,
            thumbRatio: 0.2,
            desiredLogicalMove: 200
        ))
        #expect(abs(byThumb - 0.1) < 0.0001)
        #expect(ScrollStrategyController.initialAXStepDelta(
            viewportHeight: 500,
            contentHeight: 500,
            thumbRatio: 0.99,
            desiredLogicalMove: 200
        ) == nil)

        var controller = ScrollStrategyController(
            canUseAccessibility: true,
            canUseTargetedEvent: true,
            initialAXStepDelta: 0.05
        )
        controller.lastAppliedAXDelta = 0.05
        let degradedAfterAccept = controller.recordScrollResult(.accepted(newRows: 100, overlapRows: 200), expectedPixelHeight: 1000)
        #expect(!degradedAfterAccept)
        #expect(abs((controller.accessibilityStepDelta ?? 0) - 0.175) < 0.0001)
        // Once progress was observed in the current mode, reaching bottom duplicates must not degrade.
        let degradedAfterBottom = controller.recordScrollResult(.duplicate, expectedPixelHeight: 1000)
        #expect(!degradedAfterBottom)
        #expect(controller.mode == .accessibility)

        var degrading = ScrollStrategyController(canUseAccessibility: true, canUseTargetedEvent: true, initialAXStepDelta: 0.05)
        let axFailed = degrading.recordScrollResult(.duplicate, expectedPixelHeight: 1000)
        #expect(axFailed)
        #expect(degrading.mode == .targetedEvent)
        let targetedFirstFail = degrading.recordScrollResult(.duplicate, expectedPixelHeight: 1000)
        #expect(!targetedFirstFail)
        #expect(degrading.mode == .targetedEvent)
        let targetedSecondFail = degrading.recordScrollResult(.duplicate, expectedPixelHeight: 1000)
        #expect(targetedSecondFail)
        #expect(degrading.mode == .foregroundHID)
        let hidFurtherFail = degrading.recordScrollResult(.duplicate, expectedPixelHeight: 1000)
        #expect(!hidFurtherFail)
        #expect(degrading.mode == .foregroundHID)
    }

    @Test func coordinatorAvoidsMouseHijackInTargetedModeAndTransitionsOnForegroundFallback() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first else { return }

        let targetWindow = ScrollTargetWindow(
            windowID: 99,
            ownerPID: 999999,
            frameAppKit: screen.frame,
            frameQuartz: CGRect(x: 0, y: 0, width: screen.frame.width, height: screen.frame.height)
        )
        let driver = DegradingCoordinatorDriver()
        let coordinator = ScrollCaptureCoordinator(
            driverFactory: { driver },
            checkScreenPermission: { true },
            checkAccessibilityPermission: { true },
            escapeHotKey: MockEscapeHotKey(),
            resolveTargetWindow: { _, _ in targetWindow }
        )

        var result: Result<ScrollCaptureResult, any Error>?
        try #require(coordinator.begin(on: screen, previousApp: nil) { result = $0 })
        defer { coordinator.cancel() }

        let selection = CGRect(
            x: screen.frame.minX + 100,
            y: screen.frame.minY + 100,
            width: 200,
            height: 200
        )
        coordinator.overlayForTesting.onStartCapture?(selection, .autoDown)

        // Initially in targetedEvent mode: must NOT install click-to-stop or activate foreground fallback.
        #expect(!coordinator.stopsOnMouseClickForTesting)
        #expect(!coordinator.isForegroundFallbackActiveForTesting)

        await driver.releaseToForegroundFallback()
        for _ in 0..<200 {
            if coordinator.isForegroundFallbackActiveForTesting { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(coordinator.isForegroundFallbackActiveForTesting)
        #expect(coordinator.stopsOnMouseClickForTesting)
        #expect(coordinator.overlayForTesting.model.deliveryMode == .foregroundHID)

        coordinator.cancel()
        #expect(!coordinator.isBusy)
        if case .failure(let error) = result, case FeatureIssue.cancelled = error {
            // Expected cleanup
        } else {
            Issue.record("Expected cancelled result on coordinator.cancel()")
        }
    }

    private func makeMouseEvent(
        _ type: NSEvent.EventType,
        at viewPoint: CGPoint,
        in view: NSView,
        window: NSWindow,
        clickCount: Int = 1
    ) throws -> NSEvent {
        let windowPoint = view.convert(viewPoint, to: nil)
        return try #require(NSEvent.mouseEvent(
            with: type,
            location: windowPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: type == .leftMouseUp ? 0 : 1
        ))
    }

    private func makeKeyEvent(_ keyCode: UInt16, window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: keyCode == 53 ? "\u{1b}" : "",
            charactersIgnoringModifiers: keyCode == 53 ? "\u{1b}" : "",
            isARepeat: false,
            keyCode: keyCode
        ))
    }
}

@MainActor private final class MockEscapeHotKey: EscapeHotKeyRegistering {
    private(set) var installCount = 0
    private(set) var removeCount = 0
    private var onEscape: (@MainActor () -> Void)?

    func install(onEscape: @escaping @MainActor () -> Void) {
        installCount += 1
        self.onEscape = onEscape
    }

    func remove() {
        removeCount += 1
        onEscape = nil
    }

    func trigger() {
        onEscape?()
    }
}

private actor HeldCoordinatorDriver: ScrollCaptureDriving {
    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame {
        try await Task.sleep(nanoseconds: 10_000_000_000)
        throw ScrollStitchFailure.invalidFrame
    }

    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws {}
}

private actor DegradingCoordinatorDriver: ScrollCaptureDriving {
    private var mode: ScrollDeliveryMode = .targetedEvent
    private var probeFailures = 0
    private var allowFailureProceed = false

    func capture(expected: ScrollTargetStamp) async throws -> ScrollCapturedFrame {
        let count = expected.pixelWidth * expected.pixelHeight * 4
        let pixels = try ScrollPixelBuffer(width: expected.pixelWidth, height: expected.pixelHeight, rgba: Data(repeating: 120, count: count))
        return ScrollCapturedFrame(target: expected, pixels: pixels)
    }

    func scroll(_ direction: ScrollDirection, expected: ScrollTargetStamp) async throws {
        if !allowFailureProceed {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func releaseToForegroundFallback() {
        allowFailureProceed = true
    }

    func reportScrollResult(_ result: ScrollAppendResult, expected: ScrollTargetStamp) async -> Bool {
        guard allowFailureProceed, case .duplicate = result else { return false }
        probeFailures += 1
        if mode == .targetedEvent && probeFailures >= 2 {
            mode = .foregroundHID
            return true
        }
        return false
    }

    func currentDeliveryMode() async -> ScrollDeliveryMode {
        mode
    }
}
