import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TrayletCore

struct TranslationConfigurationView: View {
    @ObservedObject var configuration: TranslationConfiguration
    @ObservedObject private var localization = Localization.shared
    @StateObject private var languagePacks: TranslationLanguagePackController
    @State private var showsStorageRecovery = false
    @State private var showsModelPicker = false
    @State private var promptExpanded: Bool
    @State private var expanded: Set<TranslationEngineChoice>
    @State private var dragging: TranslationEngineChoice?
    @State private var hoveredEngine: TranslationEngineChoice?
    @State private var endpointDraft: String
    @State private var modelDraft: String
    @State private var credentialDraft: String
    @State private var deeplKeyDraft: String
    @State private var customPromptDraft: String
    @State private var debounceTask: Task<Void, Never>?
    @State private var exclusionsDraft = ""
    @State private var excludedAppsExpanded = false
    @State private var accessibilityTrusted = AccessibilitySelectedText.isTrusted
    @FocusState private var modelFieldFocused: Bool
    private let canReuseOCR: Bool
    private let onReuseOCR: (() -> Void)?

    init(configuration: TranslationConfiguration, expanded: Set<TranslationEngineChoice> = [],
         languagePacks: TranslationLanguagePackController = TranslationLanguagePackController(),
         canReuseOCR: Bool = false,
         onReuseOCR: (() -> Void)? = nil) {
        self.configuration = configuration
        self.canReuseOCR = canReuseOCR
        self.onReuseOCR = onReuseOCR
        _promptExpanded = State(initialValue: !configuration.customPrompt.isEmpty)
        _expanded = State(initialValue: expanded)
        _languagePacks = StateObject(wrappedValue: languagePacks)
        _endpointDraft = State(initialValue: configuration.endpoint)
        _modelDraft = State(initialValue: configuration.model)
        _credentialDraft = State(initialValue: configuration.credential)
        _deeplKeyDraft = State(initialValue: configuration.deeplKey)
        _customPromptDraft = State(initialValue: configuration.customPrompt)
    }
    var body: some View {
        Form {
            selectionSection
            detailedWordSection
            Section(L("翻译引擎")) {
                engineRow(configuration.engine)
                configurationRows(configuration.engine)
                ForEach(configuration.sortableEngines) { engine in
                    engineRow(engine)
                        .onDrop(of: [.text], delegate: EngineDropDelegate(target: engine, configuration: configuration, dragging: $dragging))
                    configurationRows(engine)
                }
                LabeledContent(L("常驻图标数")) {
                    HStack(spacing: 6) {
                        Text("\(configuration.maxVisible)").monospacedDigit()
                        Stepper(L("常驻图标数"), value: $configuration.maxVisible, in: TranslationConfiguration.visibleRange).labelsHidden()
                    }
                    .help(L("翻译窗口会按此数量加宽最小宽度，保证最小窗口下图标全部可见；超出个数的引擎不显示。"))
                }
            }
            TranslationLanguagePackSettings(controller: languagePacks)
            ConfigStorageRecoverySection(configuration: configuration, showsRecovery: $showsStorageRecovery)
        }
        .formStyle(.grouped)
        .background {
            if let request = languagePacks.request {
                TranslationLanguagePackHost(request: request) { outcome in
                    _ = languagePacks.completeDownload(request.id, outcome: outcome)
                }
                .id(request.id)
            }
        }
        .onDisappear { flushDrafts(); configuration.cancel(); languagePacks.cancel() }
        .onChange(of: configuration.endpoint) { _, value in if endpointDraft != value { endpointDraft = value } }
        .onChange(of: configuration.model) { _, value in if modelDraft != value { modelDraft = value } }
        .onChange(of: configuration.credential) { _, value in if credentialDraft != value { credentialDraft = value } }
        .onChange(of: configuration.deeplKey) { _, value in if deeplKeyDraft != value { deeplKeyDraft = value } }
        .onChange(of: configuration.customPrompt) { _, value in if customPromptDraft != value { customPromptDraft = value } }
        .onAppear {
            accessibilityTrusted = AccessibilitySelectedText.isTrusted
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            flushDrafts()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibilityTrusted = AccessibilitySelectedText.isTrusted
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.accessibility.api"))) { _ in
            accessibilityTrusted = AccessibilitySelectedText.isTrusted
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                accessibilityTrusted = AccessibilitySelectedText.isTrusted
            }
        }
        .task(id: accessibilityTrusted) {
            guard !accessibilityTrusted else { return }
            while !Task.isCancelled && !accessibilityTrusted {
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { break }
                let trusted = AccessibilitySelectedText.isTrusted
                if trusted != accessibilityTrusted {
                    accessibilityTrusted = trusted
                }
            }
        }
        .configStorageRecoveryAlert(
            for: configuration,
            isPresented: $showsStorageRecovery,
            message: "将保留当前 v2 配置文件的独立备份，恢复系统翻译默认值，并清除本机加密保存的 API Key。不会读取或修改旧版本配置或其他数据。"
        )
    }

    private var selectionSection: some View {
        Section(L("划词翻译")) {
            LabeledContent(L("鼠标划词")) {
                HStack(spacing: 8) {
                    if !accessibilityTrusted {
                        StatusPill(text: L("未授权"), tint: .orange)
                        Button(L("前往授权")) {
                            AccessibilitySelectedText.requestTrust()
                            accessibilityTrusted = AccessibilitySelectedText.isTrusted
                            if !accessibilityTrusted {
                                AccessibilitySelectedText.openSettings()
                            }
                        }
                        .controlSize(.small)
                    } else if configuration.selectionTranslationEnabled {
                        StatusPill(text: L("已授权"), tint: .green)
                    }
                    Toggle(L("鼠标划词"), isOn: Binding(
                        get: { configuration.selectionTranslationEnabled },
                        set: { next in
                            configuration.selectionTranslationEnabled = next
                            accessibilityTrusted = AccessibilitySelectedText.isTrusted
                            if next, !accessibilityTrusted {
                                AccessibilitySelectedText.requestTrust()
                            }
                        }
                    ))
                    .labelsHidden()
                }
            }
            .help(L("划选文本后自动弹出翻译图标；快捷取词请使用「输入翻译」快捷键"))

            if configuration.selectionTranslationEnabled {
                Picker(L("触发方式"), selection: $configuration.selectionTriggerMode) {
                    ForEach(SelectionTriggerMode.allCases) { mode in
                        Text(L(mode.title)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                if configuration.selectionTriggerMode == .icon {
                    Picker(L("图标交互"), selection: $configuration.selectionIconInteraction) {
                        ForEach(SelectionIconInteraction.allCases) { interaction in
                            Text(L(interaction.title)).tag(interaction)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Toggle(L("强力取词"), isOn: $configuration.selectionForceCopyFallback)
                    .help(L("无障碍不可用时兜底复制取词并自动恢复剪贴板，不污染剪贴板历史"))

                let excluded = configuration.selectionExcludedApplications.sorted()
                DisclosureGroup(isExpanded: $excludedAppsExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            TextField(L("排除应用"), text: $exclusionsDraft, prompt: Text(verbatim: "com.apple.Terminal"))
                                .labelsHidden()
                                .onSubmit { addExcludedApplications() }
                            Button { addExcludedApplications() } label: {
                                Image(systemName: "plus")
                            }
                            .disabled(exclusionsDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .help(L("添加"))
                            .accessibilityLabel(L("添加"))
                            Button(L("选择应用…")) { chooseExcludedApplication() }
                                .controlSize(.small)
                        }
                        if !excluded.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 6)], alignment: .leading, spacing: 6) {
                                ForEach(excluded, id: \.self) { bundleID in
                                    let name = appDisplayName(for: bundleID)
                                    HStack(spacing: 4) {
                                        Text(name)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Button {
                                            configuration.removeSelectionExcludedApplication(bundleID)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help(L("移除"))
                                        .accessibilityLabel(L("移除") + " " + name)
                                    }
                                    .help(bundleID)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                                }
                            }
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    HStack(spacing: 6) {
                        Text(L("排除应用"))
                        Spacer()
                        if !excluded.isEmpty {
                            Text("\(excluded.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var detailedWordSection: some View {
        Section(L("详词翻译")) {
            Toggle(L("详词卡片"), isOn: $configuration.detailedWordEnabled)
                .help(L("单词或短语自动展示音标、词性释义、变形、搭配、例句与同反义词"))

            if configuration.detailedWordEnabled {
                Toggle(isOn: $configuration.preferLocalDictionary) {
                    HStack(spacing: 6) {
                        Text(L("Apple 系统词典"))
                        StatusPill(text: L("离线"), tint: .green)
                    }
                }

                Toggle(L("AI 结构化详词"), isOn: $configuration.aiDetailedWordEnabled)

                Toggle(L("隐藏非详词引擎"), isOn: $configuration.hideNonDetailedEngines)
                    .help(L("详词模式下自动隐藏 DeepL、MyMemory 等仅支持纯译文的引擎"))

                Toggle(L("代码标识符拆词"), isOn: $configuration.splitCodeIdentifiers)
                    .help(L("自动拆分 camelCase、snake_case、kebab-case 命名"))

                Picker(L("自动朗读"), selection: $configuration.wordAutoSpeak) {
                    ForEach(WordAutoSpeakMode.allCases) { mode in
                        Text(L(mode.title)).tag(mode)
                    }
                }
            }
        }
    }

    private func addExcludedApplications() {
        let items = exclusionsDraft
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !items.isEmpty else { return }
        exclusionsDraft = ""
        configuration.addSelectionExcludedApplications(items)
    }

    private func chooseExcludedApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        let bundleIDs = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        guard !bundleIDs.isEmpty else { return }
        configuration.addSelectionExcludedApplications(bundleIDs)
    }

    private func appDisplayName(for bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
           let bundle = Bundle(url: url),
           let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
               ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
           !name.isEmpty {
            return name
        }
        return bundleID
    }
    /// Checkbox, icon and name, then the configure pill and a drag handle; the pinned default shows a badge instead of the handle.
    private func engineRow(_ engine: TranslationEngineChoice) -> some View {
        let isDefault = configuration.engine == engine
        let enabled = configuration.isEnabled(engine)
        let configurable = engine == .ai || engine == .deepl
        let open = configurable && expanded.contains(engine)
        let title = L(TranslationWorkspaceView.engineTitle(engine))
        let list = configuration.sortableEngines
        return HStack(spacing: 10) {
            Toggle(title, isOn: Binding(get: { enabled }, set: { configuration.setEnabled(engine, $0) }))
                .labelsHidden().toggleStyle(.checkbox).disabled(engine == .system || isDefault)
            TranslationEngineIcon(engine: engine, size: 18).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                engineBadge(engine)
            }
            Spacer(minLength: 8)
            if configurable {
                EngineConfigureButton(open: open, title: title) {
                    withAnimation(Design.Animation.snappy) { if open { expanded.remove(engine) } else { expanded.insert(engine) } }
                }
            }
            EngineDefaultControl(
                isDefault: isDefault,
                title: title,
                revealOnHover: true,
                rowHovering: hoveredEngine == engine
            ) {
                configuration.engine = engine
            }
            if !isDefault {
                Image(systemName: "line.3.horizontal").font(.system(size: 13, weight: .medium)).foregroundStyle(.tertiary)
                    .frame(width: 24, height: 28).contentShape(Rectangle())
                    .help(L("拖动调整顺序")).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 36).contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredEngine = engine
            } else if hoveredEngine == engine {
                hoveredEngine = nil
            }
        }
        .onDrag {
            guard !isDefault else { return NSItemProvider() }
            dragging = engine
            return NSItemProvider(object: engine.rawValue as NSString)
        }
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            if !isDefault { Button(L("设为默认") + " " + title) { configuration.engine = engine } }
            if !isDefault, list.first != engine { Button(L("上移") + " " + title) { configuration.move(engine, by: -1) } }
            if !isDefault, list.last != engine { Button(L("下移") + " " + title) { configuration.move(engine, by: 1) } }
        }
    }
    private var isAIConfigured: Bool {
        isAIConfigurationReady(provider: configuration.provider, endpoint: endpointDraft, credential: credentialDraft)
    }

    private var isDeepLConfigured: Bool {
        !deeplKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A short capsule badge under an engine title, replacing the previous verbose subtitle.
    private func engineBadge(_ engine: TranslationEngineChoice) -> some View {
        let (label, tint): (String, Color) = switch engine {
        case .system: ("离线", .green)
        case .ai: isAIConfigured ? ("已配置", .green) : ("未配置", .orange)
        case .deepl: isDeepLConfigured ? ("已配置", .green) : ("未配置", .orange)
        case .google, .myMemory: ("免密钥", .secondary)
        }
        return StatusPill(text: L(label), tint: tint)
    }
    /// An open engine's settings are ordinary form rows right under it, indented past the checkbox.
    @ViewBuilder private func configurationRows(_ engine: TranslationEngineChoice) -> some View {
        if (engine == .ai || engine == .deepl) && expanded.contains(engine) {
            Group { if engine == .ai { aiConfiguration } else { deeplConfiguration } }
                .padding(.leading, 32)
        }
    }
    @ViewBuilder private var aiConfiguration: some View {
        AIProviderConfigFields(
            configuration: configuration,
            endpoint: debouncedBinding($endpointDraft),
            model: debouncedBinding($modelDraft),
            credential: debouncedBinding($credentialDraft),
            showsModelPicker: $showsModelPicker,
            modelFieldFocused: $modelFieldFocused,
            identifierPrefix: "translation",
            onCommit: flushDrafts
        )
        DisclosureGroup(L("自定义提示词"), isExpanded: $promptExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                PromptTextEditor(text: debouncedBinding($customPromptDraft), placeholder: L("留空使用默认提示词，支持 {source} 与 {target}"))
                if !customPromptDraft.isEmpty {
                    HStack {
                        Spacer()
                        Button(L("恢复默认提示词")) {
                            customPromptDraft = ""
                            configuration.customPrompt = ""
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                    }
                }
            }
            .padding(.top, 4)
        }
        AIConfigActionRow(
            configuration: configuration,
            identifierPrefix: "translation",
            onCommit: flushDrafts,
            onFocusModel: { modelFieldFocused = true },
            reuseTitle: onReuseOCR == nil ? nil : "复用 AI OCR 配置",
            reuseDisabled: !canReuseOCR,
            onReuse: onReuseOCR
        )
    }
    @ViewBuilder private var deeplConfiguration: some View {
        SecureField(L("API Key"), text: debouncedBinding($deeplKeyDraft), prompt: Text(verbatim: "••••••••"))
            .onSubmit { flushDrafts() }
        HStack {
            Spacer()
            AISettingsActionButton(
                isRunning: configuration.isRunning(.deeplTranslate),
                feedback: configuration.feedback(for: .deeplTranslate),
                isBusy: configuration.isBusy || deeplKeyDraft.isEmpty,
                idle: "测试连接",
                running: "测试中…",
                success: "连接成功",
                failure: "连接失败",
                help: "发送固定短句 Hello. 测试连接，不发送原文、截图或剪贴板。",
                identifier: "translation.test-deepl"
            ) {
                flushDrafts()
                configuration.runSettingsAction(.deeplTranslate)
            }
        }
    }
    private func debouncedBinding(_ draft: Binding<String>) -> Binding<String> {
        debouncedDraftBinding(draft, task: $debounceTask, commit: flushDrafts)
    }
    private func flushDrafts() {
        debounceTask?.cancel(); debounceTask = nil
        if configuration.endpoint != endpointDraft { configuration.endpoint = endpointDraft }
        if configuration.model != modelDraft { configuration.model = modelDraft }
        if configuration.credential != credentialDraft { configuration.credential = credentialDraft }
        if configuration.deeplKey != deeplKeyDraft { configuration.deeplKey = deeplKeyDraft }
        if configuration.customPrompt != customPromptDraft { configuration.customPrompt = customPromptDraft }
    }
}

enum TranslationModelFilter {
    static func matching(_ models: [String], query: String) -> [String] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return models }
        return models.filter { $0.localizedCaseInsensitiveContains(term) }
    }
}

struct TranslationModelPicker: View {
    let models: [String]
    @Binding var selection: String
    @Binding var isPresented: Bool
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    private var matches: [String] { TranslationModelFilter.matching(models, query: query) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("选择模型")).font(.headline)
                Spacer()
                if !models.isEmpty {
                    Text("\(matches.count)/\(models.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)
            if models.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.system(size: 18)).foregroundStyle(.tertiary)
                    Text(L("尚未获取模型")).font(.callout).foregroundStyle(.secondary)
                    Text(L("点击模型栏刷新图标获取可用模型列表。")).font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, minHeight: 88)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("搜索模型"), text: $query, prompt: Text(L("输入模型名称筛选")))
                        .labelsHidden().textFieldStyle(.plain).focused($searchFocused)
                    if !query.isEmpty {
                        Button { query = ""; searchFocused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain).help(L("清除搜索")).accessibilityLabel(L("清除搜索"))
                    }
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 10).padding(.bottom, 8)
                Divider()
                if matches.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 18)).foregroundStyle(.tertiary)
                        Text(L("没有匹配的模型")).font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 88)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches, id: \.self) { model in
                                TranslationModelRow(model: model, selected: selection == model) {
                                    selection = model
                                    isPresented = false
                                }
                            }
                        }.padding(.vertical, 4)
                    }
                    .frame(height: min(CGFloat(matches.count) * 32 + 8, 240))
                }
            }
        }
        .frame(width: 360)
        .task {
            await Task.yield()
            if !models.isEmpty { searchFocused = true }
        }
        .onExitCommand { isPresented = false }
    }
}

private struct TranslationModelRow: View {
    let model: String
    let selected: Bool
    let choose: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: choose) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 14)
                Text(model).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(selected ? Color.accentColor.opacity(0.12) : hovering ? Color.primary.opacity(0.06) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(model)
        .accessibilityValue(L(selected ? "已选择" : "未选择"))
    }
}

/// Reorders live as the dragged row passes over another, so the list shows the drop position before release.
private struct EngineDropDelegate: DropDelegate {
    let target: TranslationEngineChoice
    let configuration: TranslationConfiguration
    @Binding var dragging: TranslationEngineChoice?
    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        MainActor.assumeIsolated { withAnimation(.snappy(duration: 0.2)) { configuration.move(dragging, to: target) } }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { dragging = nil; return true }
}
