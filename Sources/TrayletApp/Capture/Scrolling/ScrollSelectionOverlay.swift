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
        case .autoDown: english ? "Auto ↓" : "自动 ↓"
        case .autoUp: english ? "Auto ↑" : "自动 ↑"
        case .manual: english ? "Manual" : "手动"
        }
    }
}

@MainActor final class ScrollOverlayModel: ObservableObject {
    @Published var choice: ScrollModeChoice = .autoDown
    @Published var accessibilityGranted: Bool = AccessibilitySelectedText.isTrusted
    @Published var statusNote: String = ""
    @Published var isCapturing: Bool = false
    @Published var waitingForLazyLoad: Bool = false
    @Published var manualMismatchWarning: Bool = false
    @Published var pixelWidth: Int = 0
    @Published var pixelHeight: Int = 0
    @Published var capturedFrames: Int = 0
    @Published var previewThumbnail: CGImage?
}

enum ScrollHUDLayout {
    static func hudFrame(
        forSelectionAppKit selection: CGRect,
        in screenFrame: CGRect,
        hudSize: CGSize = CGSize(width: 184, height: 324)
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
    private var panel: ScrollOverlayPanel?
    private var canvas: ScrollSelectionCanvasView?
    private var hudPanel: ScrollHUDPanel?
    private var hudBacking: GlassWindowBacking?
    private var screenFrame: CGRect = .zero
    private var screenScale: CGFloat = 2

    let model = ScrollOverlayModel()
    var onStartCapture: ((CGRect, ScrollModeChoice) -> Void)?
    var onFinishCapture: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRequestAccessibility: (() -> Void)?

    var isOpen: Bool { panel != nil }

    func present(on screen: NSScreen, initialChoice: ScrollModeChoice) {
        close()
        screenFrame = screen.frame
        screenScale = screen.backingScaleFactor
        model.choice = initialChoice
        model.accessibilityGranted = AccessibilitySelectedText.isTrusted
        model.statusNote = ""
        model.isCapturing = false
        model.waitingForLazyLoad = false
        model.manualMismatchWarning = false
        model.pixelWidth = 0
        model.pixelHeight = 0
        model.capturedFrames = 0
        model.previewThumbnail = nil

        let view = ScrollSelectionCanvasView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            scale: screen.backingScaleFactor,
            model: model
        )
        view.onSelectionChanged = { [weak self] rect in
            self?.updateSelectionMetrics(rect)
        }
        view.onStart = { [weak self] in
            self?.handleStartRequest()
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
        window.backgroundColor = .clear
        window.hasShadow = false
        window.acceptsMouseMovedEvents = true
        window.contentView = view

        panel = window
        canvas = view
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
    }

    func enterCapturingMode(forGlobalSelection selectionAppKit: CGRect) {
        guard let panel, let canvas else { return }
        model.isCapturing = true
        model.statusNote = ""
        canvas.setCapturing(true)
        panel.ignoresMouseEvents = true

        let hudSize = CGSize(width: 184, height: 324)
        let hudRect = ScrollHUDLayout.hudFrame(forSelectionAppKit: selectionAppKit, in: screenFrame, hudSize: hudSize)

        let hudView = ScrollProgressHUDView(
            model: model,
            onFinish: { [weak self] in self?.onFinishCapture?() },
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

    func updateProgress(width: Int, height: Int, frames: Int, waitingForLazyLoad: Bool, manualMismatchWarning: Bool = false, thumbnail: CGImage?) {
        model.pixelWidth = width
        model.pixelHeight = height
        model.capturedFrames = frames
        model.waitingForLazyLoad = waitingForLazyLoad
        model.manualMismatchWarning = manualMismatchWarning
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
        hudPanel?.orderOut(nil)
        hudPanel?.close()
        hudPanel = nil
        hudBacking = nil

        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        canvas = nil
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

    private func handleStartRequest() {
        guard let rect = canvas?.selectionRect, rect.width >= 64, rect.height >= 64 else {
            model.statusNote = L("请框选更大的滚动区域（至少 64×64 pt）。")
            return
        }
        let globalAppKit = CGRect(
            x: screenFrame.minX + rect.minX,
            y: screenFrame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        onStartCapture?(globalAppKit, model.choice)
    }
}

private final class ScrollOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class ScrollHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Selection Canvas

@MainActor private final class ScrollSelectionCanvasView: NSView {
    private enum DragMode {
        case selecting(CGPoint)
        case moving(CGPoint, CGRect)
        case resizing(EditingDocument.Handle, CGSize)
    }

    private let backingScale: CGFloat
    private let model: ScrollOverlayModel
    private(set) var selectionRect: CGRect?
    private var drag: DragMode?
    private var isCapturing = false
    private var track: NSTrackingArea?

    private var prepBarHost: EditingBarHost<ScrollPrepToolbarView>!
    private var hintHost: EditingBarHost<ScrollIntroHintView>!

    var onSelectionChanged: ((CGRect?) -> Void)?
    var onStart: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRequestAccessibility: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !isCapturing }

    init(frame: CGRect, scale: CGFloat, model: ScrollOverlayModel) {
        self.backingScale = scale
        self.model = model
        super.init(frame: frame)

        prepBarHost = EditingBarHost(rootView: ScrollPrepToolbarView(
            model: model,
            onStart: { [weak self] in self?.onStart?() },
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
        if case .selecting = drag {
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

        guard let r = selectionRect, r.width > 0, r.height > 0 else { return }
        NSColor.clear.setFill()
        r.fill(using: .copy)

        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: r)
        border.lineWidth = 1.5
        border.stroke()

        // Handles
        if case .selecting = drag { } else {
            for (_, p) in handles(for: r) {
                let circle = NSBezierPath(ovalIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
                NSColor.white.setFill()
                circle.fill()
                NSColor.controlAccentColor.setStroke()
                circle.lineWidth = 1.5
                circle.stroke()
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
        let p = convert(event.locationInWindow, from: nil)
        if !prepBarHost.isHidden, prepBarHost.frame.contains(p) { return }

        if let r = selectionRect {
            if let handle = hitHandle(at: p, in: r), let anchor = handles(for: r).first(where: { $0.0 == handle })?.1 {
                drag = .resizing(handle, CGSize(width: anchor.x - p.x, height: anchor.y - p.y))
                return
            }
            if r.contains(p) {
                drag = .moving(p, r)
                return
            }
        }
        // Start fresh selection.
        selectionRect = CGRect(origin: p, size: .zero)
        drag = .selecting(p)
        model.statusNote = ""
        needsDisplay = true
        needsLayout = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isCapturing, let drag else { return }
        let p = clampPoint(convert(event.locationInWindow, from: nil))
        switch drag {
        case .selecting(let start):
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
        if case .selecting = drag {
            if let r = selectionRect, r.width < 16 || r.height < 16 {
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
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func keyDown(with event: NSEvent) {
        guard !isCapturing else { return }
        if event.keyCode == 53 { // Escape
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            onStart?()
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
        [
            (.northWest, CGPoint(x: r.minX, y: r.minY)),
            (.north, CGPoint(x: r.midX, y: r.minY)),
            (.northEast, CGPoint(x: r.maxX, y: r.minY)),
            (.east, CGPoint(x: r.maxX, y: r.midY)),
            (.southEast, CGPoint(x: r.maxX, y: r.maxY)),
            (.south, CGPoint(x: r.midX, y: r.maxY)),
            (.southWest, CGPoint(x: r.minX, y: r.maxY)),
            (.west, CGPoint(x: r.minX, y: r.midY))
        ]
    }

    private func hitHandle(at p: CGPoint, in r: CGRect) -> EditingDocument.Handle? {
        handles(for: r).first { hypot($0.1.x - p.x, $0.1.y - p.y) <= 9 }?.0
    }

    private func updateCursor(at p: CGPoint) {
        if !prepBarHost.isHidden && prepBarHost.frame.contains(p) {
            NSCursor.arrow.set()
            return
        }
        guard let r = selectionRect else {
            NSCursor.crosshair.set()
            return
        }
        if let handle = hitHandle(at: p, in: r) {
            let pos: NSCursor.FrameResizePosition = switch handle {
            case .northWest: .topLeft
            case .north: .top
            case .northEast: .topRight
            case .east: .right
            case .southEast: .bottomRight
            case .south: .bottom
            case .southWest: .bottomLeft
            case .west: .left
            }
            NSCursor.frameResize(position: pos, directions: .all).set()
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
        Text(L("拖动框选滚动内容区域 · Esc 取消"))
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
    let onStart: () -> Void
    let onCancel: () -> Void
    let onRequestAccessibility: () -> Void

    private var english: Bool { localization.english }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(ScrollModeChoice.allCases) { option in
                    let selected = model.choice == option
                    Button {
                        model.choice = option
                        model.statusNote = ""
                    } label: {
                        Text(option.title(english: english))
                            .font(.callout.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(selected ? Color.primary.opacity(0.12) : Color.clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06), in: Capsule())

            if model.choice.captureMode == .auto && !model.accessibilityGranted {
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

            Button(action: onStart) {
                HStack(spacing: 4) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text(L("开始"))
                        .font(.callout.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("开始滚动截图 (Return)"))

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help(L("取消 Esc"))
            .accessibilityLabel(L("取消"))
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
    let onFinish: () -> Void
    let onCancel: () -> Void

    private var english: Bool { localization.english }

    private var statusTitle: String {
        if model.manualMismatchWarning {
            return L("滚动过快，请略微回调以衔接")
        }
        if model.waitingForLazyLoad {
            return L("等待页面加载…")
        }
        switch model.choice {
        case .autoDown: return L("自动向下滚动…")
        case .autoUp: return L("自动向上滚动…")
        case .manual: return L("手动滚动中 · 点击完成结束")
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

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("\(model.pixelWidth) × \(model.pixelHeight)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                    Spacer()
                    StatusPill(text: "\(model.capturedFrames)", tint: .accentColor)
                }
                Text(statusTitle)
                    .font(.caption)
                    .foregroundStyle(model.manualMismatchWarning ? .orange : .secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Button(action: onFinish) {
                    Text(L("完成"))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("完成并编辑长图 (Return)"))

                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help(L("放弃并取消 (Esc)"))
                .accessibilityLabel(L("取消"))
            }
        }
        .padding(12)
        .frame(width: 184, height: 324)
        .environment(\.locale, Locale(identifier: english ? "en" : "zh-Hans"))
    }
}
