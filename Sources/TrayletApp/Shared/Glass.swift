import AppKit
import Combine
import SwiftUI

/// Shared switch for the Liquid Glass look. Glass is the default; the user can turn it off, and reduced
/// transparency or increased contrast always fall back to solid surfaces.
@MainActor final class AppearanceState: ObservableObject {
    static let shared = AppearanceState()
    @Published var glassEnabled = true
    /// True when windows should draw on system glass right now.
    var glassActive: Bool {
        glassEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency && !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
}

/// Liquid Glass on macOS 26+, a system material on macOS 15, and a solid surface when glass is off or the
/// accessibility settings ask for it.
struct GlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var interactive = false
    var elevated = false
    @ObservedObject private var state = AppearanceState.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder func body(content: Content) -> some View {
        if state.glassEnabled && !reduceTransparency && contrast != .increased {
            if #available(macOS 26, *) {
                if interactive {
                    content.glassEffect(.regular.interactive(), in: shape)
                } else {
                    content.glassEffect(.regular, in: shape)
                }
            } else {
                content
                    .background(.regularMaterial, in: shape)
                    .overlay(shape.strokeBorder(specularStroke, lineWidth: 0.75))
                    .shadow(color: elevated ? .black.opacity(colorScheme == .dark ? 0.36 : 0.14) : .clear,
                            radius: elevated ? 10 : 0, y: elevated ? 4 : 0)
            }
        } else {
            content.background(Design.SolidSurface.capsuleFill(for: colorScheme), in: shape)
                .overlay(
                    shape.strokeBorder(
                        Design.SolidSurface.capsuleStroke(for: colorScheme, highContrast: contrast == .increased),
                        lineWidth: contrast == .increased ? 2 : 0.75
                    )
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.18 : 0.04), radius: 2, y: 0.5)
        }
    }
    private var specularStroke: LinearGradient {
        let top = Color.white.opacity(colorScheme == .dark ? 0.24 : 0.72)
        let bottom = Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.45 : 0.35)
        return LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom)
    }
}

extension View {
    /// Glass drawn behind the view instead of around it, so the content (text, buttons, icons) is never part of the glass layer.
    func v2GlassBackground<S: InsettableShape>(in shape: S, interactive: Bool = false, elevated: Bool = false) -> some View {
        background { Color.clear.modifier(GlassSurface(shape: shape, interactive: interactive, elevated: elevated)) }
    }
}

/// 36pt macOS 27 Liquid Glass capsule container for toolbar control groups and search bars.
struct Mac27GlassCapsule<Content: View>: View {
    var spacing: CGFloat = 4
    var horizontalPadding: CGFloat = 4
    var height: CGFloat = Design.Layout.capsuleHeight
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: spacing, content: content)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .v2GlassBackground(in: Capsule(), interactive: true)
    }
}

/// Integrated unified toolbar with subtle translucent edge and bottom hairline.
struct Mac27ToolbarBar<Content: View>: View {
    var leadingPadding: CGFloat = 16
    var trailingPadding: CGFloat = 14
    var showDivider: Bool = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 8, content: content)
            .padding(.leading, leadingPadding)
            .padding(.trailing, trailingPadding)
            .frame(height: Design.Layout.toolbarHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mac27BarBackground()
            .overlay(alignment: .bottom) {
                if showDivider { Divider() }
            }
    }
}

/// Adaptive window surface background: translucent in glass mode, harmonious neutral fill in solid mode.
struct Mac27PaneSurface: ViewModifier {
    enum Kind { case sidebar, content, bar }
    let kind: Kind
    @ObservedObject private var appearance = AppearanceState.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    private var usesGlass: Bool { appearance.glassActive && !reduceTransparency && contrast != .increased }

    func body(content: Content) -> some View {
        content.background {
            switch kind {
            case .sidebar:
                if !usesGlass {
                    Design.SolidSurface.sidebar(for: colorScheme)
                }
            case .content:
                if usesGlass {
                    Color(nsColor: .textBackgroundColor)
                } else {
                    Design.SolidSurface.content(for: colorScheme)
                }
            case .bar:
                if usesGlass {
                    Rectangle().fill(.bar)
                } else {
                    Rectangle().fill(Design.SolidSurface.toolbar(for: colorScheme))
                }
            }
        }
    }
}

/// 32pt macOS 27 capsule segmented control with 24pt inner pills and subtle separators.
struct Mac27SegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Mac27GlassCapsule(spacing: 2, horizontalPadding: 4) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                let selected = selection == option
                if index > 0 {
                    let prevSelected = selection == options[index - 1]
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(selected || prevSelected ? 0 : 0.65))
                        .frame(width: 1, height: 14)
                }
                Button {
                    if reduceMotion {
                        selection = option
                    } else {
                        withAnimation(Design.Animation.snappy) { selection = option }
                    }
                } label: {
                    Text(title(option))
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(height: 24)
                        .background(
                            selected ? Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.09) : Color.clear,
                            in: Capsule()
                        )
                        .overlay {
                            if selected && contrast == .increased {
                                Capsule().strokeBorder(Color.primary.opacity(0.65), lineWidth: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
    }
}

extension View {
    func mac27SidebarSurface() -> some View { modifier(Mac27PaneSurface(kind: .sidebar)) }
    func mac27ContentSurface() -> some View { modifier(Mac27PaneSurface(kind: .content)) }
    func mac27BarBackground() -> some View { modifier(Mac27PaneSurface(kind: .bar)) }
}

/// Compact macOS-style capsule badge for status, metadata, and engine tags.
struct StatusPill: View {
    let text: String
    var tint: Color = .secondary
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(tint.opacity(0.11), in: Capsule())
            .overlay {
                if contrast == .increased {
                    Capsule().strokeBorder(tint.opacity(0.65), lineWidth: 1)
                }
            }
    }
}

/// 28pt circular workspace icon button with hover highlight and consistent accessibility labels.
struct WorkspaceIconButton: View {
    let symbol: String
    let label: String
    var help: String? = nil
    var tint: Color? = nil
    var size: CGFloat = Design.iconButton
    var iconSize: CGFloat = 13
    var disabled = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(tint ?? Color.primary)
                .frame(width: size, height: size)
                .background(hovering && !disabled ? Color.primary.opacity(0.08) : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .onHover { hovering = $0 }
        .help(L(help ?? label))
        .accessibilityLabel(L(label))
    }
}

/// Primary ⌘↩ gradient capsule CTA shared by OCR and Translation workspaces.
struct PrimaryActionCapsuleButton: View {
    let title: String
    var height: CGFloat = 32
    var horizontalPadding: CGFloat = 15
    var disabled = false
    let action: () -> Void
    @ObservedObject private var appearance = AppearanceState.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    private var usesGlass: Bool { appearance.glassActive && !reduceTransparency && contrast != .increased }

    private var labelColor: Color {
        guard disabled else { return .white }
        if contrast == .increased {
            return Color.primary.opacity(0.78)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.58 : 0.56)
    }

    private var disabledFill: Color {
        usesGlass
            ? Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.065)
            : Design.SolidSurface.capsuleFill(for: colorScheme)
    }

    private var disabledStroke: Color {
        usesGlass
            ? Color(nsColor: .separatorColor).opacity(contrast == .increased ? 0.85 : (colorScheme == .dark ? 0.5 : 0.45))
            : Design.SolidSurface.capsuleStroke(for: colorScheme, highContrast: contrast == .increased)
    }

    var body: some View {
        Button(action: action) {
            Text(L(title))
                .font(.callout.weight(.semibold))
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, horizontalPadding)
                .frame(height: height)
                .background {
                    if disabled {
                        Capsule().fill(disabledFill)
                    } else {
                        Capsule()
                            .fill(Color.accentColor.gradient)
                            .overlay {
                                if hovering {
                                    Capsule().fill(Color.white.opacity(0.10))
                                }
                            }
                    }
                }
                .overlay {
                    if disabled {
                        Capsule().strokeBorder(disabledStroke, lineWidth: contrast == .increased ? 1 : 0.75)
                    }
                }
                .shadow(color: Color.accentColor.opacity(disabled ? 0 : (hovering ? 0.34 : 0.25)), radius: 4, y: 1)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : Design.Animation.snappy, value: disabled)
        .help(L(title) + " ⌘↩")
    }
}

/// Compact inline orange warning banner with trailing action buttons.
struct InlineWarningBanner<Actions: View>: View {
    let message: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            Text(L(message)).font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            actions()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: Design.Radius.control))
    }
}

/// Invisible keyboard-shortcut trigger for SwiftUI windows.
struct HiddenShortcut: View {
    let key: KeyEquivalent
    var modifiers: EventModifiers = []
    let action: () -> Void
    init(_ key: KeyEquivalent, modifiers: EventModifiers = [], action: @escaping () -> Void) {
        self.key = key; self.modifiers = modifiers; self.action = action
    }
    var body: some View {
        Button(action: action) { EmptyView() }
            .keyboardShortcut(key, modifiers: modifiers)
            .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
}

/// Copy button that briefly confirms with a green checkmark after copying.
struct CopyIconButton: View {
    let label: String
    var help: String? = nil
    var size: CGFloat = Design.iconButton
    var iconSize: CGFloat = 13
    var prominent = false
    var disabled = false
    let action: () -> Void
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        if prominent {
            Button {
                triggerCopy()
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(copied ? AnyShapeStyle(Color.green.gradient) : AnyShapeStyle(Color.accentColor.gradient), in: Circle())
                    .shadow(color: (copied ? Color.green : Color.accentColor).opacity(disabled ? 0 : 0.28), radius: 4, y: 1)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .opacity(disabled ? 0.4 : 1)
            .help(L(help ?? label))
            .accessibilityLabel(L(label))
            .onDisappear { resetTask?.cancel() }
        } else {
            WorkspaceIconButton(
                symbol: copied ? "checkmark" : "doc.on.doc",
                label: label,
                help: help,
                tint: copied ? .green : nil,
                size: size,
                iconSize: iconSize,
                disabled: disabled,
                action: triggerCopy
            )
            .onDisappear { resetTask?.cancel() }
        }
    }

    private func triggerCopy() {
        action()
        resetTask?.cancel()
        withAnimation(Design.Animation.snappy) { copied = true }
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            withAnimation(Design.Animation.snappy) { copied = false }
        }
    }
}

/// Puts a window's SwiftUI content on system glass (or a solid window background) and follows the setting live.
/// `cornerRadius` rounds the surface for borderless panels; 0 keeps the native full-window look.
@MainActor final class GlassWindowBacking {
    static func hostingView<Content: View>(_ rootView: Content, fullBleed: Bool = true) -> NSHostingView<Content> {
        let hosting = NSHostingView(rootView: rootView)
        if fullBleed {
            hosting.safeAreaRegions = []
        }
        return hosting
    }

    private weak var window: NSWindow?
    private var content: NSView
    private let cornerRadius: CGFloat
    private let fullBleedTitlebar: Bool
    private var observers: Set<AnyCancellable> = []
    init(window: NSWindow, content: NSView, cornerRadius: CGFloat = 0, fullBleedTitlebar: Bool = false) {
        self.window = window; self.content = content; self.cornerRadius = cornerRadius; self.fullBleedTitlebar = fullBleedTitlebar
        apply()
        AppearanceState.shared.$glassEnabled.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply() } }
        }.store(in: &observers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }.store(in: &observers)
    }
    func replaceContent(_ view: NSView) { content.removeFromSuperview(); content = view; apply() }
    func detach() {
        observers.removeAll()
        content.removeFromSuperview()
        if let contentView = window?.contentView {
            if #available(macOS 26, *), let glass = contentView as? NSGlassEffectView {
                glass.contentView = nil
            }
            contentView.subviews.forEach { $0.removeFromSuperview() }
        }
        window?.contentView = nil
        window = nil
    }
    func apply() {
        guard let window else { return }
        content.removeFromSuperview()
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.titlebarAppearsTransparent = true
        if fullBleedTitlebar {
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
        }
        let contentContainer: NSView
        if AppearanceState.shared.glassActive {
            window.isOpaque = false; window.backgroundColor = .clear
            let container = NSView()
            contentContainer = container
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView(); glass.cornerRadius = cornerRadius; glass.contentView = container
                window.contentView = glass
            } else {
                let effect = NSVisualEffectView(); effect.material = .underWindowBackground
                effect.blendingMode = .behindWindow; effect.state = .active
                window.contentView = effect
                if cornerRadius > 0 { effect.maskImage = Self.roundedMask(size: Self.contentSize(of: window), radius: cornerRadius) }
                container.frame = effect.bounds; container.autoresizingMask = [.width, .height]; effect.addSubview(container)
            }
        } else if cornerRadius > 0 {
            window.isOpaque = false; window.backgroundColor = .clear
            let solid = RoundedSolidView(cornerRadius: cornerRadius)
            contentContainer = solid
            window.contentView = solid
        } else {
            window.isOpaque = true; window.backgroundColor = Design.SolidSurface.windowNSColor
            let container = NSView()
            contentContainer = container
            window.contentView = container
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(content)
        if !fullBleedTitlebar, let guide = window.contentLayoutGuide as? NSLayoutGuide {
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                content.topAnchor.constraint(equalTo: guide.topAnchor),
                content.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
            ])
        } else {
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                content.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                content.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
            ])
        }
    }
    private static func contentSize(of window: NSWindow) -> CGSize {
        window.contentRect(forFrameRect: window.frame).size
    }
    private static func roundedMask(size: CGSize, radius: CGFloat) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.black.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: radius, yRadius: radius).fill()
        image.unlockFocus()
        return image
    }
}

/// A transparent container that paints a rounded solid window background when glass is off.
private final class RoundedSolidView: NSView {
    let cornerRadius: CGFloat
    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        Design.SolidSurface.windowNSColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
