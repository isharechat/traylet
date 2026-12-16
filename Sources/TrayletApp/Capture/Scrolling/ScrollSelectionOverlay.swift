import AppKit
import Combine
import SwiftUI

enum ScrollModeChoice: String, CaseIterable, Identifiable, Equatable {
    case autoDown, autoUp, manual
    var id: String { rawValue }

    var captureMode: ScrollCaptureMode {
        self == .manual ? .manual : .auto
    }

    var direction: ScrollDirection {
        self == .autoUp ? .up : .down
    }

    func title(english: Bool) -> String {
        switch self {
        case .autoDown: english ? "↓ Auto" : "↓ 自动"
        case .autoUp: english ? "↑ Auto" : "↑ 自动"
        case .manual: english ? "Manual" : "手动"
        }
    }
}

@MainActor final class ScrollOverlayModel: ObservableObject {
    @Published var choice: ScrollModeChoice = .autoDown
    @Published var accessibilityGranted: Bool = AccessibilitySelectedText.isTrusted
    @Published var statusNote: String = ""
    @Published var waitingForLazyLoad: Bool = false
    @Published var manualMismatchWarning: Bool = false
    @Published var pixelWidth: Int = 0
    @Published var pixelHeight: Int = 0
    @Published var capturedFrames: Int = 0
    @Published var previewThumbnail: CGImage?
    @Published var deliveryMode: ScrollDeliveryMode? = nil
}

@MainActor enum ScrollWindowDetector {
    static func windowRects(
        on screenFrame: CGRect,
        primaryScreenHeight: CGFloat,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap {
            convertWindowEntry($0, screenFrame: screenFrame, primaryScreenHeight: primaryScreenHeight, ownPID: ownPID)
        }
    }

    static func targetWindow(
        forSelectionAppKit selectionAppKit: CGRect,
        primaryScreenHeight: CGFloat,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> ScrollTargetWindow? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for entry in list {
            if let matched = matchWindowEntry(
                entry,
                selectionAppKit: selectionAppKit,
                primaryScreenHeight: primaryScreenHeight,
                ownPID: ownPID
            ) {
                return matched
            }
        }
        return nil
    }

    /// Matches a Quartz window dictionary entry whose AppKit bounds contain `selectionAppKit`'s midpoint.
    static func matchWindowEntry(
        _ entry: [String: Any],
        selectionAppKit: CGRect,
        primaryScreenHeight: CGFloat,
        ownPID: pid_t
    ) -> ScrollTargetWindow? {
        guard let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber else { return nil }
        let pid = pidNum.int32Value
        guard pid != ownPID else { return nil }
        guard let windowNum = entry[kCGWindowNumber as String] as? NSNumber else { return nil }
        let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
        guard layer == 0 else { return nil }
        let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
        guard alpha > 0.05 else { return nil }
        guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
              let quartzRect = CGRect(dictionaryRepresentation: boundsDict),
              quartzRect.width >= 80, quartzRect.height >= 80 else {
            return nil
        }
        let appKitRect = CGRect(
            x: quartzRect.minX,
            y: primaryScreenHeight - quartzRect.maxY,
            width: quartzRect.width,
            height: quartzRect.height
        )
        let center = CGPoint(x: selectionAppKit.midX, y: selectionAppKit.midY)
        guard appKitRect.contains(center) else { return nil }
        return ScrollTargetWindow(
            windowID: CGWindowID(windowNum.uint32Value),
            ownerPID: pid,
            frameAppKit: appKitRect,
            frameQuartz: quartzRect
        )
    }

    /// Converts a Quartz window dictionary entry to flipped local view coordinates on `screenFrame`,
    /// filtering out own-process, non-standard-layer, invisible, and tiny (< 80x80 pt) windows.
    static func convertWindowEntry(
        _ entry: [String: Any],
        screenFrame: CGRect,
        primaryScreenHeight: CGFloat,
        ownPID: pid_t
    ) -> CGRect? {
        if let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid == ownPID {
            return nil
        }
        let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
        guard layer == 0 else { return nil }
        let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
        guard alpha > 0.05 else { return nil }
        guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
              let quartzRect = CGRect(dictionaryRepresentation: boundsDict),
              quartzRect.width > 0, quartzRect.height > 0 else {
            return nil
        }
        let appKitRect = CGRect(
            x: quartzRect.minX,
            y: primaryScreenHeight - quartzRect.maxY,
            width: quartzRect.width,
            height: quartzRect.height
        )
        let clipped = appKitRect.intersection(screenFrame)
        guard !clipped.isNull, clipped.width >= 80, clipped.height >= 80 else {
            return nil
        }
        return CGRect(
            x: clipped.minX - screenFrame.minX,
            y: screenFrame.maxY - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        )
    }
}

enum ScrollHUDLayout {
    static func hudFrame(
        forSelectionAppKit selection: CGRect,
        in screenFrame: CGRect,
        hudSize: CGSize = CGSize(width: 220, height: 324)
    ) -> CGRect {
        let gap: CGFloat = 14
        let margin: CGFloat = 12
        let clampedY = max(
            screenFrame.minY + margin,
            min(screenFrame.maxY - hudSize.height - margin, selection.maxY - hudSize.height)
        )

        // Prefer right of selection, then left, then bottom/top, finally inside corner.
        if screenFrame.maxX - selection.maxX >= hudSize.width + gap + margin {
            return CGRect(x: selection.maxX + gap, y: clampedY, width: hudSize.width, height: hudSize.height)
        }
        if selection.minX - screenFrame.minX >= hudSize.width + gap + margin {
            return CGRect(x: selection.minX - gap - hudSize.width, y: clampedY, width: hudSize.width, height: hudSize.height)
        }

        let centeredX = max(
            screenFrame.minX + margin,
            min(screenFrame.maxX - hudSize.width - margin, selection.midX - hudSize.width / 2)
        )
        if selection.minY - screenFrame.minY >= hudSize.height + gap + margin {
            return CGRect(x: centeredX, y: selection.minY - gap - hudSize.height, width: hudSize.width, height: hudSize.height)
        }
        if screenFrame.maxY - selection.maxY >= hudSize.height + gap + margin {
            return CGRect(x: centeredX, y: selection.maxY + gap, width: hudSize.width, height: hudSize.height)
        }

        return CGRect(
            x: screenFrame.maxX - hudSize.width - margin,
            y: screenFrame.minY + margin,
            width: hudSize.width,
            height: hudSize.height
        )
    }
}

@MainActor final class ScrollSelectionOverlay {
    static let selectionBackdropColor = NSColor(white: 0, alpha: 0.005)
    static let selectionCutoutColor = NSColor(white: 0, alpha: 0.005)

    private var panel: ScrollOverlayPanel?
    private var canvas: ScrollSelectionCanvasView?
    private var hudPanel: ScrollHUDPanel?
    private var hudBacking: GlassWindowBacking?
    private var screenFrame: CGRect = .zero
    private var screenScale: CGFloat = 2

    var panelForTesting: ScrollOverlayPanel? { panel }
    var canvasForTesting: ScrollSelectionCanvasView? { canvas }

    let model = ScrollOverlayModel()
    var onStartCapture: ((CGRect, ScrollModeChoice) -> Void)?
    var onFinishCapture: ((ScrollFinishAction) -> Void)?
    var onCancel: (() -> Void)?
    var onRequestAccessibility: (() -> Void)?

    func present(on screen: NSScreen, initialChoice: ScrollModeChoice) {
        close()
        screenFrame = screen.frame
        screenScale = screen.backingScaleFactor
        model.choice = initialChoice
        model.accessibilityGranted = AccessibilitySelectedText.isTrusted
        model.statusNote = ""
        model.waitingForLazyLoad = false
        model.manualMismatchWarning = false
        model.pixelWidth = 0
        model.pixelHeight = 0
        model.capturedFrames = 0
        model.previewThumbnail = nil
        model.deliveryMode = nil

        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? screen.frame.height
        let candidateWindows = ScrollWindowDetector.windowRects(
            on: screen.frame,
            primaryScreenHeight: primaryHeight
        )
        let mouseLocation = NSEvent.mouseLocation
        let initialPointer = CGPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: screen.frame.maxY - mouseLocation.y
        )

        let view = ScrollSelectionCanvasView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            scale: screen.backingScaleFactor,
            model: model,
            candidateWindows: candidateWindows,
            initialPointer: initialPointer
        )
        view.onSelectionChanged = { [weak self] rect in
            self?.updateSelectionMetrics(rect)
        }
        view.onStart = { [weak self] choice in
            self?.handleStartRequest(choice: choice)
        }
        view.onCancel = { [weak self] in
            self?.onCancel?()
        }
        view.onRequestAccessibility = { [weak self] in
            self?.onRequestAccessibility?()
        }

        let window = ScrollOverlayPanel(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = Self.selectionBackdropColor
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        window.onCancel = { [weak self] in
            self?.onCancel?()
        }
        window.setFrame(screen.frame, display: false)
        window.contentView = view

        panel = window
        canvas = view
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
    }

    func enterCapturingMode(forGlobalSelection selectionAppKit: CGRect) {
        guard let panel, let canvas else { return }
        model.statusNote = ""
        canvas.setCapturing(true)
        panel.allowsKeyFocus = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true

        let hudSize = CGSize(width: 220, height: 324)
        let hudRect = ScrollHUDLayout.hudFrame(forSelectionAppKit: selectionAppKit, in: screenFrame, hudSize: hudSize)

        let hudView = ScrollProgressHUDView(
            model: model,
            onFinish: { [weak self] action in self?.onFinishCapture?(action) },
            onCancel: { [weak self] in self?.onCancel?() }
        )
        let hosting = NSHostingView(rootView: hudView)
        let hud = ScrollHUDPanel(
            contentRect: hudRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.isReleasedWhenClosed = false
        hud.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hud.hidesOnDeactivate = false
        hud.isFloatingPanel = true

        hudBacking = GlassWindowBacking(window: hud, content: hosting, cornerRadius: 16)
        hudPanel = hud
        hud.orderFrontRegardless()
    }

    func hudContains(screenPoint: CGPoint) -> Bool {
        guard let hudPanel else { return false }
        return hudPanel.frame.contains(screenPoint)
    }

    func updateProgress(
        width: Int,
        height: Int,
        frames: Int,
        waitingForLazyLoad: Bool,
        manualMismatchWarning: Bool = false,
        deliveryMode: ScrollDeliveryMode? = nil,
        thumbnail: CGImage?
    ) {
        model.pixelWidth = width
        model.pixelHeight = height
        model.capturedFrames = frames
        model.waitingForLazyLoad = waitingForLazyLoad
        model.manualMismatchWarning = manualMismatchWarning
        model.deliveryMode = deliveryMode
        if let thumbnail { model.previewThumbnail = thumbnail }
    }

    func refreshAccessibilityState() {
        model.accessibilityGranted = AccessibilitySelectedText.isTrusted
        if model.accessibilityGranted {
            model.statusNote = ""
        }
    }

    func showNote(_ message: String) {
        model.statusNote = message
    }

    func close() {
        hudBacking?.detach()
        hudBacking = nil
        hudPanel?.orderOut(nil)
        hudPanel?.contentView = nil
        hudPanel?.close()
        hudPanel = nil

        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        canvas = nil
        model.previewThumbnail = nil
    }

    private func updateSelectionMetrics(_ rect: CGRect?) {
        guard let rect else {
            model.pixelWidth = 0
            model.pixelHeight = 0
            return
        }
        model.pixelWidth = Int((rect.width * screenScale).rounded())
        model.pixelHeight = Int((rect.height * screenScale).rounded())
    }

    private func handleStartRequest(choice: ScrollModeChoice?) {
        guard let rect = canvas?.selectionRect, rect.width >= 64, rect.height >= 64 else {
            model.statusNote = L("请框选更大的滚动区域（至少 64×64 pt）。")
            return
        }
        let selectedChoice = choice ?? model.choice
        let globalAppKit = CGRect(
            x: screenFrame.minX + rect.minX,
            y: screenFrame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        onStartCapture?(globalAppKit, selectedChoice)
    }
}

final class ScrollOverlayPanel: NSPanel {
    var allowsKeyFocus = true
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { allowsKeyFocus }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class ScrollHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Selection Canvas

@MainActor final class ScrollSelectionCanvasView: NSView {
    private enum DragMode {
        case selecting(start: CGPoint, previous: CGRect?, hovered: CGRect?, activated: Bool)
        case moving(CGPoint, CGRect)
        case resizing(EditingDocument.Handle, CGSize)
    }

    private let backingScale: CGFloat
    private let model: ScrollOverlayModel
    private let candidateWindows: [CGRect]
    private(set) var selectionRect: CGRect?
    private(set) var hoveredWindowRect: CGRect?
    private var drag: DragMode?
    private var lastDragPoint: CGPoint?
    private var isCapturing = false
    private var track: NSTrackingArea?

    private var prepBarHost: EditingBarHost<ScrollPrepToolbarView>!
    private var hintHost: EditingBarHost<ScrollIntroHintView>!

    var onSelectionChanged: ((CGRect?) -> Void)?
    var onStart: ((ScrollModeChoice?) -> Void)?
    var onCancel: (() -> Void)?
    var onRequestAccessibility: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !isCapturing }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !isCapturing }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isCapturing else { return nil }
        let local = convert(point, from: superview)
        if !prepBarHost.isHidden, prepBarHost.frame.contains(local) {
            return super.hitTest(point)
        }
        return bounds.contains(local) ? self : nil
    }

    init(frame: CGRect, scale: CGFloat, model: ScrollOverlayModel, candidateWindows: [CGRect] = [], initialPointer: CGPoint? = nil) {
        self.backingScale = scale
        self.model = model
        self.candidateWindows = candidateWindows
        if let initialPointer {
            self.hoveredWindowRect = candidateWindows.first(where: { $0.contains(initialPointer) })
        }
        super.init(frame: frame)

        prepBarHost = EditingBarHost(rootView: ScrollPrepToolbarView(
            model: model,
            onStartChoice: { [weak self] choice in self?.onStart?(choice) },
            onCancel: { [weak self] in self?.onCancel?() },
            onRequestAccessibility: { [weak self] in self?.onRequestAccessibility?() }
        ))
        prepBarHost.sizingOptions = [.intrinsicContentSize]
        prepBarHost.isHidden = true
        addSubview(prepBarHost)

        hintHost = EditingBarHost(rootView: ScrollIntroHintView())
        hintHost.sizingOptions = [.intrinsicContentSize]
        addSubview(hintHost)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setCapturing(_ capturing: Bool) {
        isCapturing = capturing
        drag = nil
        prepBarHost.isHidden = true
        hintHost.isHidden = true
        needsDisplay = true
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let track { removeTrackingArea(track) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseMoved, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        track = area
        addTrackingArea(area)
    }

    override func layout() {
        super.layout()
        let hintSize = hintHost.intrinsicContentSize
        hintHost.frame = CGRect(
            x: max(12, (bounds.width - hintSize.width) / 2),
            y: 28,
            width: hintSize.width,
            height: hintSize.height
        )
        hintHost.isHidden = isCapturing || selectionRect != nil
        positionPrepBar()
    }

    private func positionPrepBar() {
        guard !isCapturing, let r = selectionRect, r.width >= 20, r.height >= 20 else {
            prepBarHost.isHidden = true
            return
        }
        if case .selecting(_, _, _, true) = drag {
            prepBarHost.isHidden = true
            return
        }
        prepBarHost.isHidden = false
        let size = CGSize(
            width: min(max(180, prepBarHost.intrinsicContentSize.width), max(0, bounds.width - 16)),
            height: EditingToolbarMetrics.barHeight
        )
        let x = max(8, min(bounds.width - size.width - 8, r.midX - size.width / 2))
        let belowY = r.maxY + 12
        let y: CGFloat
        if belowY + size.height <= bounds.height - 8 {
            y = belowY
        } else if r.minY - size.height - 12 >= 8 {
            y = r.minY - size.height - 12
        } else {
            y = max(8, r.maxY - size.height - 12)
        }
        prepBarHost.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)

        if isCapturing {
            if let r = selectionRect {
                let outer = r.insetBy(dx: -2, dy: -2)
                NSColor.controlAccentColor.setStroke()
                let border = NSBezierPath(rect: outer)
                border.lineWidth = 2
                border.stroke()
            }
            return
        }

        NSColor.black.withAlphaComponent(0.38).setFill()
        bounds.fill(using: .copy)

        guard let r = selectionRect ?? hoveredWindowRect, r.width > 0, r.height > 0 else { return }
        ScrollSelectionOverlay.selectionCutoutColor.setFill()
        r.fill(using: .copy)

        if selectionRect != nil {
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(rect: r)
            border.lineWidth = 2
            border.stroke()
        } else {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
            let border = NSBezierPath(rect: r)
            border.lineWidth = 1.5
            border.stroke()
        }

        // Handles (shown only once user has confirmed/created a selection)
        if selectionRect != nil {
            if case .selecting(_, _, _, true) = drag { } else {
                for (_, p) in clampedHandles(for: r) {
                    let circle = NSBezierPath(ovalIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
                    NSColor.white.setFill()
                    circle.fill()
                    NSColor.controlAccentColor.setStroke()
                    circle.lineWidth = 1.5
                    circle.stroke()
                }
            }
        }

        // Dimensions pill
        let pxW = Int((r.width * backingScale).rounded())
        let pxH = Int((r.height * backingScale).rounded())
        let label = "\(pxW) × \(pxH)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 8
        let padY: CGFloat = 3
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2
        let pillX = max(4, min(bounds.width - pillW - 4, r.minX))
        let pillY = r.minY >= pillH + 8 ? r.minY - pillH - 6 : r.minY + 6
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        NSColor(white: 0.08, alpha: 0.78).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2).fill()
        (label as NSString).draw(at: CGPoint(x: pillRect.minX + padX, y: pillRect.minY + padY), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isCapturing else { return }
        window?.makeFirstResponder(self)
        let p = clampPoint(convert(event.locationInWindow, from: nil))
        if !prepBarHost.isHidden, prepBarHost.frame.contains(p) { return }
        lastDragPoint = p

        if let r = selectionRect {
            if let handle = hitHandle(at: p, in: r), let anchor = handles(for: r).first(where: { $0.0 == handle })?.1 {
                drag = .resizing(handle, CGSize(width: anchor.x - p.x, height: anchor.y - p.y))
                return
            }
            if r.contains(p) {
                if event.clickCount >= 2 && r.width >= 64 && r.height >= 64 {
                    onStart?(nil)
                    return
                }
                drag = .moving(p, r)
                return
            }
        }
        drag = .selecting(
            start: p,
            previous: selectionRect,
            hovered: selectionRect == nil ? hoveredWindowRect : nil,
            activated: false
        )
        model.statusNote = ""
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isCapturing, drag != nil else { return }
        let p = clampPoint(convert(event.locationInWindow, from: nil))
        applyDrag(to: p)
    }

    private func applyDrag(to p: CGPoint) {
        guard let drag else { return }
        lastDragPoint = p
        switch drag {
        case .selecting(let start, let previous, let hovered, let activated):
            if !activated && hypot(p.x - start.x, p.y - start.y) < 4 {
                return
            }
            self.drag = .selecting(start: start, previous: previous, hovered: hovered, activated: true)
            hoveredWindowRect = nil
            let raw = CGRect(
                x: min(start.x, p.x),
                y: min(start.y, p.y),
                width: abs(p.x - start.x),
                height: abs(p.y - start.y)
            )
            selectionRect = snapped(raw)
        case .moving(let start, let original):
            let dx = p.x - start.x
            let dy = p.y - start.y
            let nextOrigin = CGPoint(
                x: max(0, min(bounds.width - original.width, original.minX + dx)),
                y: max(0, min(bounds.height - original.height, original.minY + dy))
            )
            selectionRect = snapped(CGRect(origin: nextOrigin, size: original.size))
        case .resizing(let handle, let offset):
            guard let r = selectionRect else { return }
            let target = clampPoint(CGPoint(x: p.x + offset.width, y: p.y + offset.height))
            var minX = r.minX, minY = r.minY, maxX = r.maxX, maxY = r.maxY
            let minSpan: CGFloat = 24
            if [.northWest, .west, .southWest].contains(handle) { minX = min(target.x, maxX - minSpan) }
            if [.northEast, .east, .southEast].contains(handle) { maxX = max(target.x, minX + minSpan) }
            if [.northWest, .north, .northEast].contains(handle) { minY = min(target.y, maxY - minSpan) }
            if [.southWest, .south, .southEast].contains(handle) { maxY = max(target.y, minY + minSpan) }
            selectionRect = snapped(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        }
        onSelectionChanged?(selectionRect)
        updateCursor(at: p)
        needsDisplay = true
        needsLayout = true
    }

    override func mouseUp(with event: NSEvent) {
        guard !isCapturing else { return }
        let p = clampPoint(convert(event.locationInWindow, from: nil))
        defer { lastDragPoint = nil }
        if drag != nil, lastDragPoint != p {
            applyDrag(to: p)
        }
        if case .selecting(let start, let previous, let hovered, let activated) = drag {
            let moved = hypot(p.x - start.x, p.y - start.y)
            if !activated || moved < 6 {
                if previous == nil, let win = hovered, win.width >= 64, win.height >= 64 {
                    selectionRect = snapped(win)
                    hoveredWindowRect = nil
                } else {
                    selectionRect = previous
                }
            } else if let r = selectionRect, r.width < 16 || r.height < 16 {
                selectionRect = nil
            }
        }
        drag = nil
        onSelectionChanged?(selectionRect)
        updateCursor(at: p)
        needsDisplay = true
        needsLayout = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isCapturing else { return }
        let p = convert(event.locationInWindow, from: nil)
        if selectionRect == nil && drag == nil {
            let hit = candidateWindows.first(where: { $0.contains(p) })
            if hit != hoveredWindowRect {
                hoveredWindowRect = hit
                needsDisplay = true
            }
        }
        updateCursor(at: p)
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isCapturing else { return }
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func cursorUpdate(with event: NSEvent) {
        guard !isCapturing else { return }
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isCapturing, drag == nil, let r = selectionRect, r.width >= 64, r.height >= 64 else {
            super.scrollWheel(with: event)
            return
        }
        let dy = abs(event.scrollingDeltaY)
        let dx = abs(event.scrollingDeltaX)
        guard dy >= 1.0, dy >= dx else { return }
        onStart?(.manual)
    }

    override func cancelOperation(_ sender: Any?) {
        guard !isCapturing else { return }
        onCancel?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isCapturing else { return super.performKeyEquivalent(with: event) }
        if event.keyCode == 53 {
            onCancel?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !isCapturing else { return }
        if event.keyCode == 53 { // Escape
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if selectionRect == nil, let hovered = hoveredWindowRect, hovered.width >= 64, hovered.height >= 64 {
                selectionRect = snapped(hovered)
                hoveredWindowRect = nil
                onSelectionChanged?(selectionRect)
                needsDisplay = true
                needsLayout = true
            }
            onStart?(nil)
            return
        }
        if selectionRect != nil, [51, 117].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            selectionRect = nil
            onSelectionChanged?(nil)
            needsDisplay = true
            needsLayout = true
            return
        }
        guard var r = selectionRect else { super.keyDown(with: event); return }
        let stepPx: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let stepPt = stepPx / backingScale
        let resizing = event.modifierFlags.contains(.command)
        var changed = true
        switch event.keyCode {
        case 123: // Left
            if resizing { r.size.width = max(24, r.width - stepPt) }
            else { r.origin.x = max(0, r.minX - stepPt) }
        case 124: // Right
            if resizing { r.size.width = min(bounds.width - r.minX, r.width + stepPt) }
            else { r.origin.x = min(bounds.width - r.width, r.minX + stepPt) }
        case 125: // Down
            if resizing { r.size.height = min(bounds.height - r.minY, r.height + stepPt) }
            else { r.origin.y = min(bounds.height - r.height, r.minY + stepPt) }
        case 126: // Up
            if resizing { r.size.height = max(24, r.height - stepPt) }
            else { r.origin.y = max(0, r.minY - stepPt) }
        default:
            changed = false
        }
        if changed {
            selectionRect = snapped(r)
            onSelectionChanged?(selectionRect)
            needsDisplay = true
            needsLayout = true
        } else {
            super.keyDown(with: event)
        }
    }

    private func snapped(_ rect: CGRect) -> CGRect {
        let s = max(1, backingScale)
        let x1 = max(0, floor(rect.minX * s))
        let y1 = max(0, floor(rect.minY * s))
        let x2 = min(floor(bounds.width * s), max(x1 + 1, ceil(rect.maxX * s)))
        let y2 = min(floor(bounds.height * s), max(y1 + 1, ceil(rect.maxY * s)))
        return CGRect(x: x1 / s, y: y1 / s, width: (x2 - x1) / s, height: (y2 - y1) / s)
    }

    private func clampPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: max(0, min(bounds.width, p.x)), y: max(0, min(bounds.height, p.y)))
    }

    private func handles(for r: CGRect) -> [(EditingDocument.Handle, CGPoint)] {
        EditingDocument.Handle.points(for: r)
    }

    private func clampedHandles(for r: CGRect) -> [(EditingDocument.Handle, CGPoint)] {
        let minX = min(4, bounds.width)
        let maxX = max(minX, bounds.width - 4)
        let minY = min(4, bounds.height)
        let maxY = max(minY, bounds.height - 4)
        return handles(for: r).map { handle, p in
            (handle, CGPoint(x: max(minX, min(maxX, p.x)), y: max(minY, min(maxY, p.y))))
        }
    }

    private func hitHandle(at p: CGPoint, in r: CGRect) -> EditingDocument.Handle? {
        clampedHandles(for: r).enumerated()
            .filter { hypot($0.element.1.x - p.x, $0.element.1.y - p.y) <= 9 }
            .min { lhs, rhs in
                let l = hypot(lhs.element.1.x - p.x, lhs.element.1.y - p.y)
                let rr = hypot(rhs.element.1.x - p.x, rhs.element.1.y - p.y)
                return l == rr ? lhs.offset < rhs.offset : l < rr
            }?.element.0
    }

    private func updateCursor(at p: CGPoint) {
        if !prepBarHost.isHidden && prepBarHost.frame.contains(p) {
            NSCursor.arrow.set()
            return
        }
        switch drag {
        case .selecting:
            NSCursor.crosshair.set()
            return
        case .moving:
            NSCursor.closedHand.set()
            return
        case .resizing(let handle, _):
            handle.resizeCursor.set()
            return
        case nil:
            break
        }
        guard let r = selectionRect else {
            NSCursor.crosshair.set()
            return
        }
        if let handle = hitHandle(at: p, in: r) {
            handle.resizeCursor.set()
        } else if r.contains(p) {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }
}

// MARK: - SwiftUI Floating Bars & Progress HUD

private struct ScrollIntroHintView: View {
    @ObservedObject private var localization = Localization.shared
    var body: some View {
        Text(L("单击选中窗口，或拖动框选滚动区域 · Esc 取消"))
            .font(.callout.weight(.medium))
            .padding(.horizontal, 14)
            .frame(height: 32)
            .v2GlassBackground(in: Capsule(), interactive: false, elevated: true)
            .environment(\.locale, Locale(identifier: localization.english ? "en" : "zh-Hans"))
    }
}

private struct ScrollPrepToolbarView: View {
    @ObservedObject var model: ScrollOverlayModel
    @ObservedObject private var localization = Localization.shared
    let onStartChoice: (ScrollModeChoice) -> Void
    let onCancel: () -> Void
    let onRequestAccessibility: () -> Void

    private var english: Bool { localization.english }

    private func helpText(for option: ScrollModeChoice) -> String {
        switch option {
        case .autoDown:
            return model.accessibilityGranted
                ? L("点击立即向下自动滚动采集")
                : L("自动滚动需要辅助功能权限，点击授权；或切换为手动滚动")
        case .autoUp:
            return model.accessibilityGranted
                ? L("点击立即向上自动滚动采集")
                : L("自动滚动需要辅助功能权限，点击授权；或切换为手动滚动")
        case .manual:
            return L("点击进入手动采集，也可直接拨动滚轮开始")
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(ScrollModeChoice.allCases) { option in
                    let isPreferred = (option == model.choice) && (option.captureMode == .manual || model.accessibilityGranted)
                    Button {
                        onStartChoice(option)
                    } label: {
                        HStack(spacing: 4) {
                            if isPreferred {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            Text(option.title(english: english))
                                .font(.callout.weight(isPreferred ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isPreferred ? Color.white : Color.primary)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background(isPreferred ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(helpText(for: option))
                }
            }

            if !model.accessibilityGranted {
                Button(action: onRequestAccessibility) {
                    Image(systemName: "accessibility")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.orange)
                        .frame(width: 28, height: 28)
                        .background(Color.orange.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .help(L("自动滚动需要辅助功能权限，点击授权；或切换为手动滚动"))
                .accessibilityLabel(L("请求辅助功能权限"))
            }

            if !model.statusNote.isEmpty {
                Text(model.statusNote)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

            Divider().frame(height: 18)

            ScrollCancelCircleButton(help: "取消 Esc", action: onCancel)
        }
        .padding(.horizontal, 8)
        .frame(height: EditingToolbarMetrics.barHeight)
        .fixedSize(horizontal: true, vertical: false)
        .v2GlassBackground(in: Capsule(), interactive: true, elevated: true)
        .environment(\.locale, Locale(identifier: english ? "en" : "zh-Hans"))
    }
}

private struct ScrollProgressHUDView: View {
    @ObservedObject var model: ScrollOverlayModel
    @ObservedObject private var localization = Localization.shared
    let onFinish: (ScrollFinishAction) -> Void
    let onCancel: () -> Void

    private var english: Bool { localization.english }

    private var statusTitle: String {
        if model.manualMismatchWarning {
            return L("滚动过快")
        }
        if model.waitingForLazyLoad {
            return L("等待加载…")
        }
        if model.choice.captureMode == .auto, model.deliveryMode == .foregroundHID {
            return L("前台滚动")
        }
        switch model.choice {
        case .autoDown: return L("自动向下")
        case .autoUp: return L("自动向上")
        case .manual: return L("手动")
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(0.06))
                if let cgImage = model.previewThumbnail {
                    Image(nsImage: NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(4)
                } else {
                    VStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L("准备采集…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 204)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.75)
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("\(model.pixelWidth) × \(model.pixelHeight)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                    StatusPill(text: String(format: L("%d 帧"), model.capturedFrames), tint: .accentColor)
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.manualMismatchWarning ? Color.orange : Color.green)
                            .frame(width: 6, height: 6)
                        Text(statusTitle)
                            .font(.caption)
                            .foregroundStyle(model.manualMismatchWarning ? .orange : .secondary)
                            .lineLimit(1)
                    }
                }
            }

            HStack(spacing: 6) {
                Button { onFinish(.copy) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text(L("复制"))
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("完成并直接复制到剪贴板 (⌘C)"))

                Button { onFinish(.edit) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .medium))
                        Text(L("编辑"))
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(Color.primary.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("完成并打开标注编辑器 (Return)"))

                ScrollCancelCircleButton(help: "放弃并取消 (Esc)", fillOpacity: 0.07, action: onCancel)
            }
        }
        .padding(12)
        .frame(width: 220, height: 324)
        .environment(\.locale, Locale(identifier: english ? "en" : "zh-Hans"))
    }
}

private struct ScrollCancelCircleButton: View {
    let help: String
    var fillOpacity: Double = 0.06
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(fillOpacity), in: Circle())
        }
        .buttonStyle(.plain)
        .help(L(help))
        .accessibilityLabel(L("取消"))
    }
}
