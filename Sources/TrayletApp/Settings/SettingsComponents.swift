import SwiftUI

/// A grouped list in the System Settings style: rows separated by hairlines inside one rounded card, with an optional footnote.
struct SettingsGroup<Content: View>: View {
    var footer: String?
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.xs + 2) {
            VStack(alignment: .leading, spacing: 0, content: content).padding(.horizontal, Design.Space.m + 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .v2GlassBackground(in: RoundedRectangle(cornerRadius: Design.Radius.card))
            if let footer { Text(footer).font(.caption).foregroundStyle(.secondary).padding(.horizontal, Design.Space.m + 2) }
        }
    }
}

/// Expand/collapse pill button for configurable AI/external engines.
struct EngineConfigureButton: View {
    let open: Bool
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3").font(.system(size: 11, weight: .medium))
                Text(L("配置")).font(.caption.weight(.medium))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(open ? 180 : 0))
            }
            .foregroundStyle(open ? Color.accentColor : Color.primary)
            .padding(.horizontal, 10).frame(height: 24)
            .background(
                open ? Color.accentColor.opacity(hovering ? 0.2 : 0.15)
                     : Color(nsColor: hovering ? .tertiarySystemFill : .quaternarySystemFill),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L(open ? "收起配置" : "展开配置"))
        .accessibilityLabel(L("配置") + " " + title)
        .accessibilityValue(L(open ? "已展开" : "已收起"))
    }
}

/// Shared default-engine status badge or "Set as Default" capsule action.
struct EngineDefaultControl: View {
    let isDefault: Bool
    let title: String
    var revealOnHover: Bool = false
    var rowHovering: Bool = true
    let onSelect: () -> Void
    @State private var hovering = false

    var body: some View {
        if isDefault {
            StatusPill(text: L("默认"), tint: .secondary)
        } else {
            let visible = !revealOnHover || rowHovering
            Button(action: onSelect) {
                Text(L("设为默认"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8).frame(height: 20)
                    .background(Color.accentColor.opacity(hovering ? 0.2 : 0.12), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .animation(Design.Animation.snappy, value: visible)
            .help(L("设为默认"))
            .accessibilityLabel(L("设为默认") + " " + title)
        }
    }
}

/// Returns true when an OpenAI-compatible provider has enough configuration to make requests.
func isAIConfigurationReady(provider: TranslationAIProvider, endpoint: String, credential: String) -> Bool {
    let trimmedCred = credential.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    if provider == .openAI {
        return !trimmedCred.isEmpty
    }
    guard !trimmedEndpoint.isEmpty else { return false }
    return !trimmedCred.isEmpty
        || trimmedEndpoint.contains("127.0.0.1")
        || trimmedEndpoint.contains("localhost")
        || trimmedEndpoint.contains("::1")
}

/// Unified model text field + dropdown popover picker for AI engines.
struct AIModelComboField: View {
    @Binding var model: String
    let models: [String]
    @Binding var showsPicker: Bool
    var focused: FocusState<Bool>.Binding
    let identifier: String
    let onCommit: () -> Void
    var isFetchingModels: Bool = false
    var onRefreshModels: (() -> Void)? = nil

    var body: some View {
        LabeledContent(L("模型")) {
            HStack(spacing: 0) {
                TextField(L("模型"), text: $model)
                    .labelsHidden().textFieldStyle(.plain).focused(focused)
                    .multilineTextAlignment(.leading)
                    .onSubmit(onCommit)
                    .padding(.horizontal, 8).frame(maxWidth: .infinity)
                if let onRefreshModels {
                    Divider().frame(height: 16)
                    Button(action: onRefreshModels) {
                        Group {
                            if isFetchingModels {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .foregroundStyle(Color.secondary)
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isFetchingModels)
                    .help(L("获取模型"))
                    .accessibilityLabel(L("获取模型"))
                    .accessibilityIdentifier("\(identifier).refresh")
                }
                Divider().frame(height: 16)
                Button { onCommit(); showsPicker.toggle() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showsPicker ? 180 : 0))
                        .foregroundStyle(showsPicker ? Color.accentColor : Color.secondary)
                        .frame(width: 28, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("从已获取的模型中选择"))
                .accessibilityLabel(L("选择模型"))
                .accessibilityValue(L(showsPicker ? "已展开" : "已收起"))
                .accessibilityIdentifier(identifier)
            }
            .frame(height: 24)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(focused.wrappedValue || showsPicker ? Color.accentColor.opacity(0.8) : Color(nsColor: .separatorColor), lineWidth: 1)
            }
            .popover(isPresented: $showsPicker, arrowEdge: .bottom) {
                TranslationModelPicker(
                    models: models,
                    selection: Binding(get: { model }, set: { model = $0; onCommit() }),
                    isPresented: $showsPicker
                )
            }
            .onDisappear { showsPicker = false }
        }
    }
}

/// Unified async action button (Fetch Models / Test Connection) with inline status feedback.
struct AISettingsActionButton: View {
    let isRunning: Bool
    let feedback: TranslationActionFeedback?
    let isBusy: Bool
    let idle: String
    let running: String
    let success: String
    let failure: String
    let help: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        let failureMessage: String? = if case .failure(let message)? = feedback { message } else { nil }
        Button(action: action) {
            HStack(spacing: 5) {
                if isRunning {
                    ProgressView().controlSize(.small)
                    Text(L(running))
                } else if case .success? = feedback {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(L(success))
                } else if failureMessage != nil {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                    Text(L(failure))
                } else {
                    Text(L(idle))
                }
            }.frame(minWidth: 82)
        }
        .disabled(isBusy)
        .help(L(failureMessage ?? help))
        .accessibilityIdentifier(identifier)
        .accessibilityValue(L(failureMessage ?? (feedback == .success ? success : isRunning ? running : idle)))
    }
}

/// Unified multi-line prompt editor with an inline placeholder when empty.
struct PromptTextEditor: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.callout)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 60, maxHeight: 110)
                .padding(4)
            if text.isEmpty {
                Text(placeholder)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: Design.Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Design.Radius.control).stroke(Color(nsColor: .separatorColor).opacity(0.4)))
    }
}

/// Shared interface for OCR and Translation AI settings controllers.
@MainActor protocol AIProviderConfiguring: ObservableObject {
    var provider: TranslationAIProvider { get set }
    var models: [String] { get }
    var isBusy: Bool { get }
    var storageIssue: String? { get }
    var storageRecoveryRequested: Bool { get }
    var storageRecoveryNotice: String? { get }
    var localizedStorageRecoveryNotice: String? { get }
    func isRunning(_ action: TranslationAIAction) -> Bool
    func feedback(for action: TranslationAIAction) -> TranslationActionFeedback?
    func runSettingsAction(_ action: TranslationAIAction)
    func requestStorageRecovery()
    func cancelStorageRecovery()
    func confirmStorageRecovery()
}

/// Shared OpenAI-compatible provider/endpoint/model/API-key fields for OCR and Translation settings.
struct AIProviderConfigFields<Config: AIProviderConfiguring>: View {
    @ObservedObject var configuration: Config
    @Binding var endpoint: String
    @Binding var model: String
    @Binding var credential: String
    @Binding var showsModelPicker: Bool
    var modelFieldFocused: FocusState<Bool>.Binding
    let identifierPrefix: String
    let onCommit: () -> Void

    var body: some View {
        Picker(L("提供商"), selection: $configuration.provider) {
            ForEach(TranslationAIProvider.allCases) { Text(L($0.title)).tag($0) }
        }
        TextField(L("服务地址"), text: $endpoint, prompt: Text(verbatim: "https://example.com/v1"))
            .disabled(configuration.provider == .openAI)
            .onSubmit(onCommit)
            .help(L("本机 HTTP 仅支持 localhost、127.0.0.1 或 ::1"))
        AIModelComboField(
            model: $model,
            models: configuration.models,
            showsPicker: $showsModelPicker,
            focused: modelFieldFocused,
            identifier: "\(identifierPrefix).model-list",
            onCommit: onCommit,
            isFetchingModels: configuration.isRunning(.models),
            onRefreshModels: {
                onCommit()
                modelFieldFocused.wrappedValue = true
                configuration.runSettingsAction(.models)
            }
        )
        .onChange(of: configuration.models) { _, next in showsModelPicker = !next.isEmpty }
        .onChange(of: configuration.feedback(for: .models)) { _, feedback in
            if case .success? = feedback, !configuration.models.isEmpty { showsModelPicker = true }
        }
        SecureField(L("API Key"), text: $credential, prompt: Text(verbatim: "••••••••"))
            .onSubmit(onCommit)
    }
}

/// Shared action row for OpenAI-compatible AI settings (optional cross-reuse + test connection).
struct AIConfigActionRow<Config: AIProviderConfiguring>: View {
    @ObservedObject var configuration: Config
    let identifierPrefix: String
    let onCommit: () -> Void
    let onFocusModel: () -> Void
    var reuseTitle: String? = nil
    var reuseDisabled: Bool = false
    var onReuse: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let reuseTitle, let onReuse {
                Button(L(reuseTitle)) {
                    onCommit()
                    onReuse()
                }
                .buttonStyle(.link)
                .controlSize(.small)
                .disabled(reuseDisabled)
            }
            Spacer()
            AISettingsActionButton(
                isRunning: configuration.isRunning(.connection), feedback: configuration.feedback(for: .connection),
                isBusy: configuration.isBusy, idle: "测试连接", running: "测试中…", success: "连接成功", failure: "连接失败",
                help: "请求当前服务的模型列表，不发送原文、截图或剪贴板。", identifier: "\(identifierPrefix).test-connection"
            ) { onCommit(); _ = onFocusModel; configuration.runSettingsAction(.connection) }
        }
    }
}

/// Shared corrupted-config recovery section for OCR and Translation settings.
struct ConfigStorageRecoverySection<Config: AIProviderConfiguring>: View {
    @ObservedObject var configuration: Config
    @Binding var showsRecovery: Bool

    var body: some View {
        if configuration.storageIssue != nil || configuration.storageRecoveryNotice != nil {
            Section {
                if let issue = configuration.storageIssue {
                    Label(L(issue), systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    Button(L("备份并恢复默认配置")) {
                        configuration.requestStorageRecovery()
                        showsRecovery = configuration.storageRecoveryRequested
                    }
                }
                if let notice = configuration.storageRecoveryNotice {
                    Text(configuration.localizedStorageRecoveryNotice ?? notice).textSelection(.enabled)
                }
            }
        }
    }
}

extension View {
    func configStorageRecoveryAlert<Config: AIProviderConfiguring>(
        for configuration: Config,
        isPresented: Binding<Bool>,
        message: String
    ) -> some View {
        alert(L("备份并恢复默认配置？"), isPresented: isPresented) {
            Button(L("取消"), role: .cancel) { configuration.cancelStorageRecovery() }
            Button(L("备份并恢复")) { configuration.confirmStorageRecovery() }
        } message: {
            Text(L(message))
        }
    }
}

@MainActor func debouncedDraftBinding(
    _ draft: Binding<String>,
    task: Binding<Task<Void, Never>?>,
    commit: @escaping @MainActor () -> Void
) -> Binding<String> {
    Binding(get: { draft.wrappedValue }, set: { next in
        guard draft.wrappedValue != next else { return }
        draft.wrappedValue = next
        task.wrappedValue?.cancel()
        task.wrappedValue = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            commit()
        }
    })
}
