import AppKit
import ApplicationServices

struct SelectionCaptureResult: Equatable, Sendable {
    let text: String
    let anchorRect: CGRect?
    let bundleIdentifier: String?
}

@MainActor enum AccessibilitySelectionBounds {
    static func axToAppKitRect(_ axRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect? {
        guard axRect.width >= 0, axRect.height >= 0, primaryScreenHeight > 0 else { return nil }
        guard axRect.width > 0 || axRect.height > 0 else { return nil }
        return CGRect(
            x: axRect.origin.x,
            y: primaryScreenHeight - axRect.origin.y - axRect.size.height,
            width: axRect.size.width,
            height: axRect.size.height
        )
    }

    static func frontmostSelectionBounds() -> CGRect? {
        guard AccessibilitySelectedText.isTrusted,
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.12)
        guard let focused = focusedElement(in: appElement, pid: application.processIdentifier) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(focused, 0.12)

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        guard primaryHeight > 0 else { return nil }

        if let rangeValue = copyAttribute(focused, kAXSelectedTextRangeAttribute as CFString),
           let rect = parameterizedRect(on: focused, attribute: kAXBoundsForRangeParameterizedAttribute as CFString, parameter: rangeValue) {
            return axToAppKitRect(rect, primaryScreenHeight: primaryHeight)
        }

        if let markerRange = copyAttribute(focused, kAXSelectedTextMarkerRangeAttribute as CFString),
           let rect = parameterizedRect(on: focused, attribute: kAXBoundsForTextMarkerRangeParameterizedAttribute as CFString, parameter: markerRange) {
            return axToAppKitRect(rect, primaryScreenHeight: primaryHeight)
        }
        return nil
    }

    private static func focusedElement(in appElement: AXUIElement, pid: pid_t) -> AXUIElement? {
        if let value = copyAttribute(appElement, kAXFocusedUIElementAttribute as CFString),
           CFGetTypeID(value) == AXUIElementGetTypeID() {
            return (value as! AXUIElement)
        }
        if let win = copyAttribute(appElement, kAXFocusedWindowAttribute as CFString),
           CFGetTypeID(win) == AXUIElementGetTypeID(),
           let el = copyAttribute(win as! AXUIElement, kAXFocusedUIElementAttribute as CFString),
           CFGetTypeID(el) == AXUIElementGetTypeID() {
            return (el as! AXUIElement)
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.12)
        if let value = copyAttribute(system, kAXFocusedUIElementAttribute as CFString),
           CFGetTypeID(value) == AXUIElementGetTypeID() {
            let el = (value as! AXUIElement)
            var owner: pid_t = 0
            if AXUIElementGetPid(el, &owner) == .success, owner == pid {
                return el
            }
        }
        return nil
    }

    private static func copyAttribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }

    private static func parameterizedRect(on element: AXUIElement, attribute: CFString, parameter: CFTypeRef) -> CGRect? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, attribute, parameter, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect) else { return nil }
        return rect
    }
}

/// Passive reader used only on automatic mouse-selection triggers: never copies to clipboard or posts ⌘C.
@MainActor final class PassiveSelectionReader {
    private let axReader: AccessibilitySelectedText
    private let frontmostBundleID: () -> String?
    private let frontmostPID: () -> pid_t?
    private let boundsReader: () -> CGRect?
    private let enableManualAccessibility: (pid_t) -> Void
    private var enabledManualAXPIDs: Set<pid_t> = []

    init(
        axReader: AccessibilitySelectedText = AccessibilitySelectedText(),
        frontmostBundleID: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
        frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        boundsReader: @escaping () -> CGRect? = { AccessibilitySelectionBounds.frontmostSelectionBounds() },
        enableManualAccessibility: @escaping (pid_t) -> Void = { pid in
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    ) {
        self.axReader = axReader
        self.frontmostBundleID = frontmostBundleID
        self.frontmostPID = frontmostPID
        self.boundsReader = boundsReader
        self.enableManualAccessibility = enableManualAccessibility
    }

    func capture(excludedBundleIDs: Set<String>) -> SelectionCaptureResult? {
        guard AccessibilitySelectedText.isTrusted else { return nil }
        guard let pid = frontmostPID(), pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let bundleID = frontmostBundleID()
        if let bundleID, excludedBundleIDs.contains(bundleID) {
            return nil
        }
        var rawText = axReader.selectedText()
        if rawText == nil, !enabledManualAXPIDs.contains(pid) {
            enabledManualAXPIDs.insert(pid)
            enableManualAccessibility(pid)
            rawText = axReader.selectedText()
        }
        guard let rawText, WordQueryAnalyzer.isValidAutoSelection(rawText) else {
            return nil
        }
        return SelectionCaptureResult(
            text: rawText,
            anchorRect: boundsReader(),
            bundleIdentifier: bundleID
        )
    }
}

/// Active reader used when the user explicitly clicks the trigger icon, holds Option, or presses ⌃⌥⇧D.
@MainActor final class ActiveSelectionReader {
    private let axAndAppleScriptChain: SelectedTextStrategyChain
    private let fullChain: SelectedTextStrategyChain
    private let frontmostBundleID: () -> String?
    private let frontmostPID: () -> pid_t?
    private let boundsReader: () -> CGRect?

    init(
        copyCapture: ClipboardCopyCapture,
        frontmostBundleID: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
        frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        boundsReader: @escaping () -> CGRect? = { AccessibilitySelectionBounds.frontmostSelectionBounds() }
    ) {
        let ax = AccessibilitySelectedText()
        let appleScript = AppleScriptSelectedText()
        self.axAndAppleScriptChain = SelectedTextStrategyChain(strategies: [ax, appleScript])
        self.fullChain = SelectedTextStrategyChain(strategies: [
            ax,
            appleScript,
            MenuActionSelectedText(capture: copyCapture),
            SimulatedCopySelectedText(capture: copyCapture)
        ])
        self.frontmostBundleID = frontmostBundleID
        self.frontmostPID = frontmostPID
        self.boundsReader = boundsReader
    }

    var isAuthorized: Bool { axAndAppleScriptChain.isAuthorized }

    func capture(allowClipboardFallback: Bool) -> SelectionCaptureResult? {
        guard let pid = frontmostPID(), pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let chain = allowClipboardFallback ? fullChain : axAndAppleScriptChain
        guard let text = chain.selectedText() else { return nil }
        return SelectionCaptureResult(
            text: text,
            anchorRect: boundsReader(),
            bundleIdentifier: frontmostBundleID()
        )
    }
}
