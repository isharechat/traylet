import AppKit
import Testing
import TrayletCore
@testable import TrayletApp

@MainActor struct FloatingImageZoomTests {
    @Test func clampedSizeBoundsAndRejectsNonFinite() {
        #expect(FloatingImageZoom.clampedSize(CGSize(width: 10, height: 10)) == FloatingImageZoom.minimumSize)
        #expect(FloatingImageZoom.clampedSize(CGSize(width: 99_999, height: 99_999)) == FloatingImageZoom.maximumSize)
        #expect(FloatingImageZoom.clampedSize(CGSize(width: 400, height: 300)) == CGSize(width: 400, height: 300))
        #expect(FloatingImageZoom.clampedSize(CGSize(width: CGFloat.nan, height: CGFloat.infinity)) == FloatingImageZoom.minimumSize)
    }

    @Test func floatingPanelDefaultsToPersistentAlwaysOnTopAndTogglesCleanly() {
        let image = PerformanceProbes.screenshot(width: 240, height: 160)
        let panel = FloatingImagePanel(cgImage: image, initialFrame: CGRect(x: 100, y: 120, width: 240, height: 160))
        defer { panel.close() }

        #expect(FloatingImagePanel.pinnedLevel.rawValue > NSWindow.Level.floating.rawValue)
        #expect(FloatingImagePanel.pinnedLevel.rawValue < NSWindow.Level.mainMenu.rawValue)
        #expect(panel.isAlwaysOnTop)
        #expect(panel.isFloatingPanel)
        #expect(panel.level == FloatingImagePanel.pinnedLevel)
        #expect(!panel.hidesOnDeactivate)
        #expect(!panel.canHide)
        #expect(panel.canBecomeKey)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.stationary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))

        panel.isAlwaysOnTop = false
        #expect(!panel.isFloatingPanel)
        #expect(panel.level == .normal)
        #expect(!panel.hidesOnDeactivate)
        #expect(!panel.canHide)

        panel.isAlwaysOnTop = true
        #expect(panel.isFloatingPanel)
        #expect(panel.level == FloatingImagePanel.pinnedLevel)
    }

    @Test func floatRectMapsPrimarySecondaryAndScaledImportedWindowsWithoutOriginDoubling() {
        let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let primaryRect = CaptureEditorController.floatRect(
            selection: CGRect(x: 100, y: 200, width: 300, height: 400),
            contentRect: primary,
            viewport: EditingViewport(),
            screenFrame: primary,
            visibleFrame: primary,
            windowFrame: primary,
            scrollableTallMode: false
        )
        #expect(primaryRect == CGRect(x: 100, y: 382, width: 300, height: 400))

        // Secondary display with negative X origin must NOT double contentRect.minX.
        let leftDisplay = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let secondaryRect = CaptureEditorController.floatRect(
            selection: CGRect(x: 100, y: 200, width: 300, height: 400),
            contentRect: leftDisplay,
            viewport: EditingViewport(),
            screenFrame: leftDisplay,
            visibleFrame: leftDisplay,
            windowFrame: leftDisplay,
            scrollableTallMode: false
        )
        #expect(secondaryRect == CGRect(x: -1820, y: 480, width: 300, height: 400))

        // Imported image editor window centered at non-zero origin with fitted viewport.
        var viewport = EditingViewport()
        viewport.fit(CGRect(x: 0, y: 0, width: 1600, height: 1200), in: CGRect(x: 0, y: 0, width: 800, height: 600), canvas: CGSize(width: 1600, height: 1200))
        let importedContent = CGRect(x: 300, y: 200, width: 800, height: 600)
        let importedWindow = CGRect(x: 300, y: 200, width: 800, height: 628)
        let importedRect = CaptureEditorController.floatRect(
            selection: CGRect(x: 200, y: 100, width: 400, height: 200),
            contentRect: importedContent,
            viewport: viewport,
            screenFrame: primary,
            visibleFrame: primary,
            windowFrame: importedWindow,
            scrollableTallMode: false
        )
        #expect(importedRect == CGRect(x: 400, y: 650, width: 200, height: 100))
    }

    @Test func regularWindowSessionNotifiesOnPolicyChange() {
        var policies: [NSApplication.ActivationPolicy] = []
        let session = RegularWindowSession(
            applyPolicy: { _ in },
            isAppHidden: { false },
            unhideApp: {},
            schedulePostTransition: { _ in }
        )
        session.onPolicyChange = { policies.append($0) }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        session.present(window, kind: .settings, show: { _ in })
        session.markClosed(.settings)
        #expect(policies == [.regular, .accessory])
    }
}
