import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TrayletCore

struct TranslationWorkspaceView: View {
    @ObservedObject var controller: TranslationController
    @ObservedObject var flow: TranslationFlow
    @ObservedObject var configuration: TranslationConfiguration
    @ObservedObject private var localization = Localization.shared
    @ObservedObject private var appearance = AppearanceState.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme
    @State private var dragStartInputHeight: CGFloat?
    @State private var hoveringResizeHandle = false
    @Namespace private var engineCapsuleNamespace
    @Namespace private var viewModeNamespace
    static let languages = [("auto", "自动检测"), ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("en", "English"), ("ja", "日本語"), ("ko", "한국어"), ("fr", "Français"), ("de", "Deutsch"), ("es", "Español"), ("it", "Italiano"), ("pt", "Português"), ("ru", "Русский"), ("ar", "العربية"), ("hi", "हिन्दी"), ("vi", "Tiếng Việt"), ("th", "ไทย"), ("id", "Bahasa Indonesia"), ("tr", "Türkçe"), ("pl", "Polski"), ("uk", "Українська"), ("nl", "Nederlands")]

    private var usesGlass: Bool { appearance.glassActive && !reduceTransparency && contrast != .increased }

    var body: some View {
        VStack(spacing: 0) {
            integratedTitlebar
            GeometryReader { proxy in
                let maxInputHeight = max(TranslationController.minInputHeight, proxy.size.height - 230)
                let currentInputHeight = min(max(controller.inputHeight, TranslationController.minInputHeight), maxInputHeight)
                VStack(spacing: 0) {
                    textBand(input: true)
                        .frame(height: currentInputHeight)
                    inputResizeHandle(currentHeight: currentInputHeight, maxHeight: maxInputHeight)
                    controlBand
                    textBand(input: false)
                }
            }
        }
        .mac27ContentSurface()
        .ignoresSafeArea(.container, edges: .top)
        .background {
            if let work = controller.systemWork {
                TranslationSystemTaskHost(work: work, prepare: controller.preparingResources, completed: controller.finishSystem, failed: controller.failSystem)
                    .id("\(work.id.uuidString)-\(controller.preparingResources)")
            }
            if let phraseWork = controller.systemPhraseWork {
                TranslationSystemTaskHost(work: phraseWork, prepare: false, completed: controller.finishSystemPhrase, failed: { work, _ in controller.failSystemPhrase(work) })
                    .id("phrase-\(phraseWork.id.uuidString)")
            }
        }
        .onDisappear { controller.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshAccessibilityNotice()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.accessibility.api"))) { _ in
            controller.refreshAccessibilityNotice()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                controller.refreshAccessibilityNotice()
            }
        }
        .task(id: controller.accessibilityNotice) {
            guard controller.accessibilityNotice else { return }
            while !Task.isCancelled && controller.accessibilityNotice {
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { break }
                controller.refreshAccessibilityNotice()
            }
        }
    }

    private var integratedTitlebar: some View {
        ZStack {
            Text(L("翻译"))
                .font(.system(size: 13, weight: .bold))
            HStack {
                if flow.canGoBack || flow.canGoForward {
                    Mac27GlassCapsule(spacing: 2, horizontalPadding: 3, height: 28) {
                        WorkspaceIconButton(symbol: "chevron.left", label: "上一词条", size: 22, iconSize: 11, disabled: !flow.canGoBack) {
                            controller.goBackInHistory()
                        }
                        WorkspaceIconButton(symbol: "chevron.right", label: "下一词条", size: 22, iconSize: 11, disabled: !flow.canGoForward) {
                            controller.goForwardInHistory()
                        }
                    }
                }
                Spacer(minLength: 0)
                utilityCapsule
            }
            .padding(.leading, Design.Layout.trafficLightsClearance)
            .padding(.trailing, 12)
        }
        .frame(height: Design.Layout.toolbarHeight)
        .frame(maxWidth: .infinity)
        .background { TranslationWindowDragArea().help(L("拖动移动浮窗")) }
        .mac27BarBackground()
    }

    private func inputResizeHandle(currentHeight: CGFloat, maxHeight: CGFloat) -> some View {
        let active = hoveringResizeHandle || dragStartInputHeight != nil
        return ZStack {
            Divider()
            Capsule()
                .fill(Color.primary.opacity(active ? 0.42 : 0.18))
                .frame(width: 36, height: 3.5)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 10)
        .contentShape(Rectangle())
        .overlay { ResizeUpDownCursorView() }
        .onHover { hoveringResizeHandle = $0 }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartInputHeight == nil {
                        dragStartInputHeight = currentHeight
                    }
                    let base = dragStartInputHeight ?? currentHeight
                    controller.setInputHeight(base + value.translation.height, maxHeight: maxHeight)
                }
                .onEnded { _ in
                    dragStartInputHeight = nil
                }
        )
        .onTapGesture(count: 2) {
            withAnimation(Design.Animation.snappy) {
                controller.resetInputHeight()
            }
        }
        .help(L("拖动调节输入框高度（双击恢复默认）"))
    }

    /// Middle control band: left language switcher, centered engine capsule, right word/plain toggle + Translate CTA.
    private var controlBand: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                CenteredControlBandLayout(spacing: 6) {
                    languagePairCapsule
                    engineIcons
                    rightControls
                }
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        languagePairCapsule
                        Spacer(minLength: 4)
                        rightControls
                    }
                    engineIcons
                }
            }
            .animation(Design.Animation.snappy, value: controller.selectedEngine)
            .animation(Design.Animation.snappy, value: controller.displayedEngines)
            .animation(Design.Animation.snappy, value: controller.shouldUseDetailedWordMode)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(usesGlass ? Color.primary.opacity(0.03) : Design.SolidSurface.bandTint(for: colorScheme))
            Divider()
        }
    }

    private var rightControls: some View {
        HStack(spacing: 6) {
            if controller.shouldUseDetailedWordMode {
                viewModeSwitch
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)))
            }
            translateActionButton
        }
        .fixedSize()
        .animation(Design.Animation.snappy, value: controller.shouldUseDetailedWordMode)
        .animation(Design.Animation.snappy, value: flow.viewMode)
    }

    private var viewModeSwitch: some View {
        HStack(spacing: 2) {
            ForEach(TranslationOutputDisplayMode.allCases) { mode in
                let selected = flow.viewMode == mode
                Button {
                    withAnimation(Design.Animation.snappy) {
                        controller.setViewMode(mode)
                    }
                } label: {
                    Text(L(mode.title))
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.09))
                                    .matchedGeometryEffect(id: "activeViewMode", in: viewModeNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .frame(height: 32)
        .v2GlassBackground(in: Capsule(), interactive: true)
        .fixedSize()
    }

    private var languagePairCapsule: some View {
        Mac27GlassCapsule(spacing: 2, horizontalPadding: 4) {
            languageMenu("原文语言", selection: $flow.source, includeAuto: true)
            WorkspaceIconButton(
                symbol: "arrow.left.arrow.right",
                label: "互换语言",
                iconSize: 12,
                disabled: flow.source == "auto"
            ) {
                flow.swapLanguages()
                if !flow.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   flow.phase != .recognizing {
                    controller.startSubmission()
                }
            }
            languageMenu("译文语言", selection: $flow.target, includeAuto: false)
        }
    }

    private var translateActionButton: some View {
        let unavailable = flow.phase == .recognizing || !flow.hasTranslatableContent
        return PrimaryActionCapsuleButton(title: "翻译", disabled: unavailable) {
            controller.startSubmission()
        }
        .keyboardShortcut(.return, modifiers: .command)
    }

    private var utilityCapsule: some View {
        Mac27GlassCapsule(spacing: 2, horizontalPadding: 4) {
            WorkspaceIconButton(
                symbol: controller.isPinned ? "pin.fill" : "pin",
                label: controller.isPinned ? "已置顶 · 点击取消" : "置顶浮窗",
                tint: controller.isPinned ? .accentColor : nil
            ) {
                controller.togglePin()
            }
            .background(controller.isPinned ? Color.accentColor.opacity(0.18) : Color.clear, in: Circle())
            WorkspaceIconButton(
                symbol: "text.viewfinder",
                label: controller.lastSourceImage != nil ? "在 OCR 识别窗口查看原图" : "OCR 识别"
            ) {
                controller.openOCR()
            }
            WorkspaceIconButton(symbol: "gearshape", label: "设置") {
                controller.openLanguageSettings()
            }
        }
    }

    private var showsDetailedCard: Bool {
        controller.shouldUseDetailedWordMode
            && flow.viewMode == .detailed
            && flow.dictionaryEntry != nil
    }

    private func textBand(input: Bool) -> some View {
        let text = input ? flow.input : flow.output
        let speaking = controller.speakingSource == input
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L(input ? "原文" : (showsDetailedCard ? "词典释义" : "译文")))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if input, let detected = flow.detectedLanguage, flow.source == "auto" {
                    StatusPill(
                        text: String(format: L("识别为：%@"), L(Self.languages.first { $0.0 == detected }?.1 ?? detected)),
                        tint: .secondary
                    )
                }
                if !input, !flow.output.isEmpty, !flow.outputIsCurrent {
                    StatusPill(text: L("内容已变更"), tint: .orange)
                }
                // Screenshot text recognition runs on the source, so its progress is shown here.
                if input, flow.phase == .recognizing {
                    ProgressView().controlSize(.mini)
                    Text(L("正在本机识别截图文字…")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if !input, controller.shouldUseDetailedWordMode, flow.dictionaryEntry != nil {
                    Button {
                        controller.openInSystemDictionary()
                    } label: {
                        Label(L("系统词典"), systemImage: "book.closed")
                            .font(.caption)
                    }
                    .controlSize(.small)
                    .help(L("在系统词典打开"))
                }
                if input, !flow.input.isEmpty {
                    Text(String(format: L("%d 字符"), flow.input.count))
                        .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }

            if input, controller.accessibilityNotice {
                InlineWarningBanner(message: "无法读取选中文本：请在系统设置中允许 Traylet 使用辅助功能，然后重新打开 Traylet。") {
                    Button(L("打开系统设置")) { controller.openAccessibilitySettings() }.controlSize(.small)
                }
            }

            if input {
                TextEditor(text: $flow.input)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel(L("原文输入"))
                    .padding(.horizontal, -5)
                    .onDrop(of: [.fileURL, .image, .png], isTargeted: nil) { providers in
                        ImageDrop.handle(providers, onFileURL: controller.handleDroppedImage(from:), onImageData: controller.handleDroppedImageData)
                    }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        status
                        if showsDetailedCard, let entry = flow.dictionaryEntry {
                            WordDictionaryCardView(controller: controller, entry: entry, compact: false)
                        } else {
                            Text(flow.output)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack(spacing: 4) {
                WorkspaceIconButton(
                    symbol: speaking ? "stop.fill" : "speaker.wave.2",
                    label: speaking ? "停止朗读" : (input ? "朗读原文" : "朗读译文"),
                    size: 26,
                    iconSize: 12,
                    disabled: text.isEmpty && !speaking
                ) {
                    controller.toggleSpeaking(text, language: input ? flow.source : flow.target, source: input)
                }
                CopyIconButton(
                    label: input ? "复制原文" : "复制译文",
                    size: 26,
                    iconSize: 12,
                    disabled: text.isEmpty
                ) {
                    controller.copy(text)
                }
                if !input, showsDetailedCard {
                    CopyIconButton(
                        label: "复制完整词条",
                        help: "复制完整词条",
                        size: 26,
                        iconSize: 12,
                        disabled: flow.dictionaryEntry == nil
                    ) {
                        controller.copyFullEntry()
                    }
                }
                Spacer(minLength: 8)
                if !input, !controller.notice.isEmpty {
                    Text(L(controller.notice))
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                }
                if !input, flow.active != nil || flow.phase == .recognizing {
                    Button(L("取消")) { controller.cancel() }.controlSize(.small)
                }
                if input {
                    WorkspaceIconButton(
                        symbol: "xmark.circle",
                        label: "清空输入",
                        size: 26,
                        iconSize: 12,
                        disabled: text.isEmpty
                    ) {
                        flow.input = ""
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, input ? 8 : 12)
        .padding(.bottom, input ? 4 : 8)
        .frame(maxWidth: .infinity, minHeight: input ? TranslationController.minInputHeight : 120, maxHeight: .infinity)
        .background(!input ? (usesGlass ? Color.primary.opacity(0.025) : Design.SolidSurface.bandTint(for: colorScheme)) : .clear)
    }

    /// The menu label is the selected language only, so each control is as narrow as its current value.
    private func languageMenu(_ title: String, selection: Binding<String>, includeAuto: Bool) -> some View {
        let choices = Self.languages.filter { includeAuto || $0.0 != "auto" }
        return Menu {
            ForEach(choices, id: \.0) { choice in
                Button { selection.wrappedValue = choice.0 } label: {
                    if selection.wrappedValue == choice.0 { Label(L(choice.1), systemImage: "checkmark") } else { Text(L(choice.1)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(L(choices.first { $0.0 == selection.wrappedValue }?.1 ?? selection.wrappedValue)).font(.callout).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8).frame(height: Design.iconButton).contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help(L(title)).accessibilityLabel(L(title))
    }
    static func engineTitle(_ engine: TranslationEngineChoice) -> String {
        switch engine { case .system: "系统翻译"; case .ai: "AI 翻译"; case .deepl: "DeepL 翻译"; case .google: "Google 翻译"; case .myMemory: "MyMemory 翻译" }
    }
    private static func shortEngineTitle(_ engine: TranslationEngineChoice) -> String {
        switch engine {
        case .system: "系统"
        case .ai: "AI"
        case .deepl: "DeepL"
        case .google: "Google"
        case .myMemory: "MyMemory"
        }
    }
    /// Selected engine expands with its short label while others stay compact; switches animate smoothly like the popover capsule.
    private var engineIcons: some View {
        Mac27GlassCapsule(spacing: 3, horizontalPadding: 4, height: 32) {
            ForEach(controller.displayedEngines) { engine in
                let selected = controller.selectedEngine == engine
                Button {
                    withAnimation(Design.Animation.snappy) { controller.select(engine) }
                } label: {
                    HStack(spacing: 4) {
                        TranslationEngineIcon(engine: engine, size: 13, tint: selected ? Color.accentColor : Color.primary)
                        if selected {
                            Text(L(Self.shortEngineTitle(engine)))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .leading)))
                        }
                    }
                    .padding(.horizontal, selected ? 9 : 6)
                    .frame(height: 24)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.accentColor.opacity(0.16))
                                .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 0.75))
                                .matchedGeometryEffect(id: "activeEngine", in: engineCapsuleNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(flow.phase == .recognizing)
                .help(String(format: L("翻译引擎：%@"), L(Self.engineTitle(engine))))
                .accessibilityLabel(L(Self.engineTitle(engine)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
        .animation(Design.Animation.snappy, value: controller.selectedEngine)
        .animation(Design.Animation.snappy, value: controller.displayedEngines)
    }
    @ViewBuilder private var status: some View {
        switch flow.phase {
        case .idle: EmptyView()
        case .recognizing: EmptyView()
        case .translating: HStack { ProgressView().controlSize(.small); Text(L(controller.preparingResources ? "正在准备语言资源并翻译…" : "正在翻译…")) }
        case .resourceRequired:
            VStack(alignment: .leading, spacing: 6) {
                Label(L("系统语言资源尚未安装。"), systemImage: "arrow.down.circle")
                HStack(spacing: 8) {
                    Button(L("前往设置下载语言包")) { controller.openLanguageSettings() }
                        .controlSize(.small)
                    Button(L("直接准备并翻译")) { controller.prepareLanguages() }
                        .controlSize(.small)
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(L(message), systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                if controller.needsSystemLanguageSettings || controller.canRetrySubmission {
                    HStack(spacing: 8) {
                        if controller.needsSystemLanguageSettings {
                            Button(L("打开系统语言设置")) { controller.openSystemLanguageSettings() }
                                .controlSize(.small)
                        }
                        if controller.canRetrySubmission {
                            Button(L("重试")) { controller.retrySubmission() }
                                .controlSize(.small)
                                .help(L("使用当前原文、语言和引擎重试"))
                                .accessibilityLabel(L("重试翻译"))
                        }
                    }
                }
            }
        }
    }
}

private struct TranslationWindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragNSView { DragNSView() }
    func updateNSView(_ nsView: DragNSView, context: Context) {}

    final class DragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

private struct ResizeUpDownCursorView: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorNSView { CursorNSView() }
    func updateNSView(_ nsView: CursorNSView, context: Context) {}

    final class CursorNSView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct CenteredControlBandLayout: Layout {
    var spacing: CGFloat = 6

    static func centerOriginX(
        boundsMinX: CGFloat,
        boundsWidth: CGFloat,
        leftWidth: CGFloat,
        centerWidth: CGFloat,
        rightWidth: CGFloat,
        spacing: CGFloat
    ) -> CGFloat {
        let minX = boundsMinX + leftWidth + spacing
        let maxX = boundsMinX + boundsWidth - rightWidth - spacing - centerWidth
        let idealX = boundsMinX + (boundsWidth - centerWidth) / 2
        guard minX <= maxX else { return (minX + maxX) / 2 }
        return min(max(idealX, minX), maxX)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let minWidth = sizes[0].width + sizes[1].width + sizes[2].width + spacing * 2
        let height = sizes.map(\.height).max() ?? 0
        let width: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            width = max(proposedWidth, minWidth)
        } else {
            width = minWidth
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let centerX = Self.centerOriginX(
            boundsMinX: bounds.minX,
            boundsWidth: bounds.width,
            leftWidth: sizes[0].width,
            centerWidth: sizes[1].width,
            rightWidth: sizes[2].width,
            spacing: spacing
        )
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(sizes[0]))
        subviews[1].place(at: CGPoint(x: centerX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(sizes[1]))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(sizes[2]))
    }
}
