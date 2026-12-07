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
    static let languages = [("auto", "自动检测"), ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("en", "English"), ("ja", "日本語"), ("ko", "한국어"), ("fr", "Français"), ("de", "Deutsch"), ("es", "Español"), ("it", "Italiano"), ("pt", "Português"), ("ru", "Русский"), ("ar", "العربية"), ("hi", "हिन्दी"), ("vi", "Tiếng Việt"), ("th", "ไทย"), ("id", "Bahasa Indonesia"), ("tr", "Türkçe"), ("pl", "Polski"), ("uk", "Українська"), ("nl", "Nederlands")]

    private var usesGlass: Bool { appearance.glassActive && !reduceTransparency && contrast != .increased }

    var body: some View {
        VStack(spacing: 0) {
            integratedTitlebar
            textBand(input: true)
            controlBand
            textBand(input: false)
        }
        .mac27ContentSurface()
        .ignoresSafeArea(.container, edges: .top)
        .background { if let work = controller.systemWork { TranslationSystemTaskHost(work: work, prepare: controller.preparingResources, completed: controller.finishSystem, failed: controller.failSystem).id("\(work.id.uuidString)-\(controller.preparingResources)") } }
        .onDisappear { controller.cancel() }
    }

    private var integratedTitlebar: some View {
        ZStack {
            Text(L("翻译"))
                .font(.system(size: 13, weight: .bold))
            HStack {
                Spacer(minLength: 0)
                utilityCapsule
            }
            .padding(.leading, Design.Layout.trafficLightsClearance)
            .padding(.trailing, 12)
        }
        .frame(height: Design.Layout.toolbarHeight)
        .frame(maxWidth: .infinity)
        .mac27BarBackground()
    }

    /// Middle control band: left language switcher, centered 5-engine icon capsule, right Translate CTA.
    private var controlBand: some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                ZStack {
                    HStack {
                        languagePairCapsule
                        Spacer(minLength: 8)
                        translateActionButton
                    }
                    engineIcons
                }
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        languagePairCapsule
                        Spacer(minLength: 4)
                        translateActionButton
                    }
                    engineIcons
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(usesGlass ? Color.primary.opacity(0.03) : Design.SolidSurface.bandTint(for: colorScheme))
            Divider()
        }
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
    }

    private var utilityCapsule: some View {
        Mac27GlassCapsule(spacing: 2, horizontalPadding: 4) {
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

    private func textBand(input: Bool) -> some View {
        let text = input ? flow.input : flow.output
        let speaking = controller.speakingSource == input
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L(input ? "原文" : "译文"))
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
                        if !controller.notice.isEmpty {
                            Text(L(controller.notice)).font(.caption).textSelection(.enabled)
                        }
                        Text(flow.output)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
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
                Spacer(minLength: 8)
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
        .padding(.top, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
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
    /// One icon per enabled engine inside a shared 36pt macOS 27 Liquid Glass capsule tray, default first.
    private var engineIcons: some View {
        Mac27GlassCapsule(spacing: 6, horizontalPadding: 4) {
            ForEach(configuration.visibleEngines) { engine in
                let selected = controller.selectedEngine == engine
                Button {
                    withAnimation(Design.Animation.snappy) { controller.select(engine) }
                } label: {
                    TranslationEngineIcon(engine: engine, size: 15, tint: selected ? Color.accentColor : Color.primary)
                        .frame(width: Design.iconButton, height: Design.iconButton)
                        .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: Circle())
                        .contentShape(Circle())
                        .overlay(Circle().strokeBorder(Color.accentColor.opacity(selected ? 0.8 : 0), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(flow.phase == .recognizing)
                .help(String(format: L("翻译引擎：%@"), L(Self.engineTitle(engine)))).accessibilityLabel(L(Self.engineTitle(engine)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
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
