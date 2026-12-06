import AppKit
import SwiftUI

struct OCRConfigurationView: View {
    @ObservedObject var configuration: OCRConfiguration
    @ObservedObject private var localization = Localization.shared
    @State private var showsStorageRecovery = false
    @State private var showsModelPicker = false
    @State private var aiExpanded: Bool
    @State private var endpointDraft: String
    @State private var modelDraft: String
    @State private var credentialDraft: String
    @State private var promptDraft: String
    @State private var debounceTask: Task<Void, Never>?
    @FocusState private var modelFieldFocused: Bool
    private let canReuseTranslation: Bool
    private let onReuseTranslation: (() -> Void)?

    init(
        configuration: OCRConfiguration,
        aiExpanded: Bool = false,
        canReuseTranslation: Bool = false,
        onReuseTranslation: (() -> Void)? = nil
    ) {
        self.configuration = configuration
        self.canReuseTranslation = canReuseTranslation
        self.onReuseTranslation = onReuseTranslation
        _aiExpanded = State(initialValue: aiExpanded)
        _endpointDraft = State(initialValue: configuration.endpoint)
        _modelDraft = State(initialValue: configuration.model)
        _credentialDraft = State(initialValue: configuration.credential)
        _promptDraft = State(initialValue: configuration.customPrompt)
    }

    private var orderedEngines: [OCREngineChoice] {
        [configuration.defaultEngine] + OCREngineChoice.allCases.filter { $0 != configuration.defaultEngine }
    }

    var body: some View {
        Form {
            Section(L("后处理")) {
                Toggle(L("识别后自动复制"), isOn: $configuration.autoCopy)
                Toggle(L("默认合并换行"), isOn: $configuration.mergeLineBreaks)
            }
            .toggleStyle(.switch)

            Section(L("OCR 引擎")) {
                ForEach(orderedEngines) { engine in
                    engineRow(engine)
                    if engine == .ai && aiExpanded {
                        aiConfiguration
                            .padding(.leading, 32)
                    }
                }
            }

            ConfigStorageRecoverySection(configuration: configuration, showsRecovery: $showsStorageRecovery)
        }
        .formStyle(.grouped)
        .onDisappear { flushDrafts(); configuration.cancel() }
        .onChange(of: configuration.endpoint) { _, value in if endpointDraft != value { endpointDraft = value } }
        .onChange(of: configuration.model) { _, value in if modelDraft != value { modelDraft = value } }
        .onChange(of: configuration.credential) { _, value in if credentialDraft != value { credentialDraft = value } }
        .onChange(of: configuration.customPrompt) { _, value in if promptDraft != value { promptDraft = value } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            flushDrafts()
        }
        .configStorageRecoveryAlert(
            for: configuration,
            isPresented: $showsStorageRecovery,
            message: "将保留当前 v2 配置文件的独立备份，恢复默认 OCR 设置，并清除本机加密保存的 OCR API Key。"
        )
    }

    private func engineRow(_ engine: OCREngineChoice) -> some View {
        let isDefault = configuration.defaultEngine == engine
        let title = L(engine.title)
        let aiReady = isAIConfigurationReady(
            provider: configuration.provider,
            endpoint: endpointDraft,
            credential: credentialDraft
        )
        return HStack(spacing: 10) {
            engineIcon(engine)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                if engine == .vision {
                    StatusPill(text: L("离线"), tint: .green)
                } else {
                    StatusPill(
                        text: L(aiReady ? "已配置" : "需密钥"),
                        tint: aiReady ? .green : .accentColor
                    )
                }
            }
            Spacer(minLength: 8)
            if engine == .vision {
                HStack(spacing: 4) {
                    Text(L("高精度"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle(L("高精度"), isOn: $configuration.visionAccurate)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                }
            }
            if engine == .ai {
                EngineConfigureButton(open: aiExpanded, title: title) {
                    withAnimation(Design.Animation.snappy) { aiExpanded.toggle() }
                }
            }
            EngineDefaultControl(isDefault: isDefault, title: title) {
                configuration.defaultEngine = engine
            }
        }
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func engineIcon(_ engine: OCREngineChoice) -> some View {
        switch engine {
        case .vision:
            Image(systemName: "text.viewfinder")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.green)
        case .ai:
            TranslationEngineIcon(engine: .ai, size: 18)
        }
    }

    @ViewBuilder
    private var aiConfiguration: some View {
        AIProviderConfigFields(
            configuration: configuration,
            endpoint: debouncedBinding($endpointDraft),
            model: debouncedBinding($modelDraft),
            credential: debouncedBinding($credentialDraft),
            showsModelPicker: $showsModelPicker,
            modelFieldFocused: $modelFieldFocused,
            identifierPrefix: "ocr",
            onCommit: flushDrafts
        )
        Picker(L("默认模式"), selection: $configuration.preset) {
            ForEach(OCRAIPreset.allCases) { preset in
                Text(L(preset.title)).tag(preset)
            }
        }
        if configuration.preset == .custom {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L("自定义提示词")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !promptDraft.isEmpty {
                        Button(L("恢复默认提示词")) {
                            promptDraft = ""
                            configuration.customPrompt = ""
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                    }
                }
                PromptTextEditor(text: debouncedBinding($promptDraft), placeholder: L("留空使用默认提示词"))
            }
        }
        AIConfigActionRow(
            configuration: configuration,
            identifierPrefix: "ocr",
            onCommit: flushDrafts,
            onFocusModel: { modelFieldFocused = true },
            reuseTitle: onReuseTranslation == nil ? nil : "复用 AI 翻译配置",
            reuseDisabled: !canReuseTranslation,
            onReuse: onReuseTranslation
        )
    }

    private func debouncedBinding(_ draft: Binding<String>) -> Binding<String> {
        debouncedDraftBinding(draft, task: $debounceTask, commit: flushDrafts)
    }

    private func flushDrafts() {
        debounceTask?.cancel()
        debounceTask = nil
        if configuration.endpoint != endpointDraft { configuration.endpoint = endpointDraft }
        if configuration.model != modelDraft { configuration.model = modelDraft }
        if configuration.credential != credentialDraft { configuration.credential = credentialDraft }
        if configuration.customPrompt != promptDraft { configuration.customPrompt = promptDraft }
    }
}
