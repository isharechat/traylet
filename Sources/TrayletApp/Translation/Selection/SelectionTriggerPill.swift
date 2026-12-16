import AppKit
import SwiftUI

@MainActor final class SelectionTriggerPillModel: ObservableObject {
    @Published var expanded = false
    @Published var interaction: SelectionIconInteraction = .click
}

@MainActor final class SelectionTriggerPillController {
    var onTranslate: (() -> Void)?
    var onSpeak: (() -> Void)?
    var onCopy: (() -> Void)?

    private let model = SelectionTriggerPillModel()
    private var panel: NSPanel?
    private var backing: GlassWindowBacking?
    private var autoHideTask: Task<Void, Never>?
    private var hoverTriggerTask: Task<Void, Never>?
    private var idleReleaseTask: Task<Void, Never>?
    private var baseOrigin: CGPoint = .zero
    private var currentVisibleFrame: CGRect = .zero
    private(set) var isVisible = false
    private(set) var currentText = ""
    var idleReleaseDelay: Duration = .seconds(10)
    var hasBuiltPanelForTesting: Bool { panel != nil }

    private static let compactSize = CGSize(width: 36, height: 34)
    private static let expandedSize = CGSize(width: 98, height: 34)

    var frame: NSRect? {
        guard isVisible, let panel, panel.isVisible else { return nil }
        return panel.frame
    }

    func show(text: String, anchorRect: CGRect?, mousePoint: CGPoint, interaction: SelectionIconInteraction) {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        currentText = text
        model.interaction = interaction
        model.expanded = false
        cancelTimers()

        ensurePanel()
        guard let panel else { return }

        let visibleFrame = SelectionPopoverGeometry.targetScreenVisibleFrame(anchorRect: anchorRect, mousePoint: mousePoint)
        currentVisibleFrame = visibleFrame
        let origin = SelectionPopoverGeometry.iconOrigin(
            anchorRect: anchorRect,
            mousePoint: mousePoint,
            iconSize: Self.compactSize,
            visibleFrame: visibleFrame
        )
        baseOrigin = origin
        panel.setFrame(NSRect(origin: origin, size: Self.compactSize), display: true)
        panel.level = FloatingImagePanel.pinnedLevel
        panel.orderFrontRegardless()
        isVisible = true
        scheduleAutoHide()
    }

    func hide() {
        cancelTimers()
        model.expanded = false
        isVisible = false
        currentText = ""
        panel?.orderOut(nil)
        idleReleaseTask?.cancel()
        let delay = idleReleaseDelay
        idleReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.releaseDormantResources()
        }
    }

    func releaseDormantResources() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        guard !isVisible else { return }
        backing?.detach()
        backing = nil
        if let panel {
            panel.contentView = nil
            panel.close()
            self.panel = nil
        }
    }

    func shutdown() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        hide()
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        backing?.detach()
        backing = nil
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let created = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.compactSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isReleasedWhenClosed = false
        created.hidesOnDeactivate = false
        created.canHide = false
        created.hasShadow = false
        created.backgroundColor = .clear
        created.isOpaque = false
        created.level = FloatingImagePanel.pinnedLevel
        created.collectionBehavior = FloatingImagePanel.persistentCollectionBehavior

        let root = SelectionTriggerPillView(
            model: model,
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            },
            onTranslate: { [weak self] in
                guard let self else { return }
                let action = self.onTranslate
                self.hide()
                action?()
            },
            onSpeak: { [weak self] in
                self?.onSpeak?()
                self?.scheduleAutoHide()
            },
            onCopy: { [weak self] in
                guard let self else { return }
                let action = self.onCopy
                self.hide()
                action?()
            }
        )
        let hosting = FirstMouseHostingView(rootView: root)
        hosting.safeAreaRegions = []
        created.contentView = hosting
        panel = created
    }

    private func handleHoverChanged(_ hovering: Bool) {
        if let panel, isVisible {
            let size = hovering ? Self.expandedSize : Self.compactSize
            let clamped = SelectionPopoverGeometry.clampOrigin(baseOrigin, size: size, visibleFrame: currentVisibleFrame)
            panel.setFrame(NSRect(origin: clamped, size: size), display: true)
        }
        withAnimation(Design.Animation.snappy) {
            model.expanded = hovering
        }
        if hovering {
            autoHideTask?.cancel()
            autoHideTask = nil
            if model.interaction == .hover {
                hoverTriggerTask?.cancel()
                hoverTriggerTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled, let self, self.isVisible, self.model.expanded else { return }
                    let action = self.onTranslate
                    self.hide()
                    action?()
                }
            }
        } else {
            hoverTriggerTask?.cancel()
            hoverTriggerTask = nil
            scheduleAutoHide()
        }
    }

    private func scheduleAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(4500))
            guard !Task.isCancelled, let self, self.isVisible, !self.model.expanded else { return }
            self.hide()
        }
    }

    private func cancelTimers() {
        autoHideTask?.cancel()
        autoHideTask = nil
        hoverTriggerTask?.cancel()
        hoverTriggerTask = nil
    }
}

private struct SelectionTriggerPillView: View {
    @ObservedObject var model: SelectionTriggerPillModel
    let onHoverChanged: (Bool) -> Void
    let onTranslate: () -> Void
    let onSpeak: () -> Void
    let onCopy: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onTranslate) {
                Image(systemName: "character.bubble.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Color.accentColor.gradient, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L("划词翻译"))
            .accessibilityLabel(L("划词翻译"))

            if model.expanded {
                WorkspaceIconButton(
                    symbol: "speaker.wave.2",
                    label: "朗读",
                    size: 26,
                    iconSize: 12,
                    action: onSpeak
                )
                WorkspaceIconButton(
                    symbol: "doc.on.doc",
                    label: "复制",
                    size: 26,
                    iconSize: 12,
                    action: onCopy
                )
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 32)
        .v2GlassBackground(in: Capsule(), interactive: true, elevated: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onHover(perform: onHoverChanged)
    }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
