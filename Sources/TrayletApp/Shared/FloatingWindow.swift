import AppKit
import SwiftUI

/// Traylet windows are transient: once another window or app takes focus they hide.
/// Sheets and modal panels (alerts, open/save panels) started from the window keep it visible.
@MainActor enum FloatingWindow {
    static func presentPanel(_ panel: NSPanel) {
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    static func makePanel<Content: View>(
        title: String,
        size: NSSize,
        minSize: NSSize? = nil,
        delegate: any NSWindowDelegate,
        rootView: Content,
        canHide: @escaping @MainActor () -> Bool = { true },
        onHide: @escaping @MainActor () -> Void
    ) -> (panel: NSPanel, backing: GlassWindowBacking, dismissal: NSObjectProtocol) {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = title
        if let minSize { panel.minSize = minSize }
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let backing = GlassWindowBacking(window: panel, content: GlassWindowBacking.hostingView(rootView, fullBleed: true), fullBleedTitlebar: true)
        panel.delegate = delegate
        panel.center()
        let dismissal = hideOnResignKey(panel, canHide: canHide, hide: onHide)
        return (panel, backing, dismissal)
    }
    static func shouldHide(_ window: NSWindow) -> Bool {
        window.isVisible && !window.isKeyWindow && window.attachedSheet == nil && NSApp.modalWindow == nil && !ownsKeyPopup(of: window)
    }
    /// A popover opened from the window (such as the engine list) becomes key; that must not count as leaving the window.
    static func ownsKeyPopup(of window: NSWindow) -> Bool {
        guard let key = NSApp.keyWindow, key !== window else { return false }
        return key.parent === window || window.childWindows?.contains(key) == true
            || (NSApp.isActive && String(describing: type(of: key)).contains("Popover"))
    }
    static func hideOnResignKey(_ window: NSWindow, canHide: @escaping @MainActor () -> Bool = { true }, hide: @escaping @MainActor () -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak window] _ in
            // Let focus settle: a sheet or alert opened by the window attaches right after the resign.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if let window, canHide(), shouldHide(window) { hide() } }
            }
        }
    }
}
