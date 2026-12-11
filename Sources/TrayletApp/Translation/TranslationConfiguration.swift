import Foundation
import Combine
import TrayletCore

enum TranslationActionFeedback: Equatable, Sendable {
    case success
    case failure(String)
}

enum SelectionTriggerMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case icon, modifierKey, shortcutOnly
    var id: String { rawValue }
    var title: String {
        switch self {
        case .icon: "划词图标"
        case .modifierKey: "按住 ⌥ 划词"
        case .shortcutOnly: "仅快捷键"
        }
    }
}

enum SelectionIconInteraction: String, Codable, CaseIterable, Identifiable, Sendable {
    case click, hover
    var id: String { rawValue }
    var title: String {
        switch self {
        case .click: "点击展开"
        case .hover: "悬停即译"
        }
    }
}

enum WordAutoSpeakMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off, us, uk
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "已关闭"
        case .us: "美音"
        case .uk: "英音"
        }
    }
    var speechLanguage: String? {
        switch self {
        case .off: nil
        case .us: "en-US"
        case .uk: "en-GB"
        }
    }
}

@MainActor final class TranslationConfiguration: ObservableObject, AIProviderConfiguring {
    /// Engines are configured side by side. The default engine always comes first in the window; the others follow `order`.
    @Published var engine: TranslationEngineChoice = .system {
        didSet { if !enabled.contains(engine) { enabled.insert(engine) }; changed() }
    }
    /// Engines shown in the translation window. System translation is always included.
    @Published private(set) var enabled: Set<TranslationEngineChoice> = [.system] {
        didSet { if !enabled.contains(engine) { engine = .system }; changed() }
    }
    @Published private(set) var order = TranslationConfiguration.defaultOrder { didSet { changed() } }
    /// Most engine icons the window shows; it is sized so they all fit even at its smallest width.
    @Published var maxVisible = 4 { didSet { if !(Self.visibleRange ~= maxVisible) { maxVisible = min(max(maxVisible, Self.visibleRange.lowerBound), Self.visibleRange.upperBound); return }; changed() } }
    static let defaultOrder: [TranslationEngineChoice] = [.system, .ai, .deepl, .google, .myMemory]
    static let visibleRange = 1...6
    var aiEnabled: Bool { get { enabled.contains(.ai) } set { setEnabled(.ai, newValue) } }
    var deeplEnabled: Bool { get { enabled.contains(.deepl) } set { setEnabled(.deepl, newValue) } }
    func isEnabled(_ engine: TranslationEngineChoice) -> Bool { enabled.contains(engine) }
    func setEnabled(_ engine: TranslationEngineChoice, _ on: Bool) {
        guard engine != .system else { return }
        if on { enabled.insert(engine) } else { enabled.remove(engine) }
    }
    /// Every engine except the pinned default, checked or not, in the saved order.
    var sortableEngines: [TranslationEngineChoice] { order.filter { $0 != engine } }
    func move(_ engine: TranslationEngineChoice, by offset: Int) {
        let list = sortableEngines
        guard offset != 0, let index = list.firstIndex(of: engine), list.indices.contains(index + offset) else { return }
        move(engine, to: list[index + offset])
    }
    /// Places `engine` where `target` is, shifting `target` away; used live while dragging.
    func move(_ engine: TranslationEngineChoice, to target: TranslationEngineChoice) {
        guard engine != target, engine != self.engine, target != self.engine,
              let from = order.firstIndex(of: engine), let to = order.firstIndex(of: target) else { return }
        var next = order
        next.remove(at: from)
        next.insert(engine, at: to)
        order = next
    }
    /// Default engine first, then the other enabled engines in the saved order.
    var availableEngines: [TranslationEngineChoice] { [engine] + order.filter { $0 != engine && enabled.contains($0) } }
    var visibleEngines: [TranslationEngineChoice] { Array(availableEngines.prefix(maxVisible)) }
    func supportsDetailedWord(_ engine: TranslationEngineChoice) -> Bool {
        switch engine {
        case .system: preferLocalDictionary
        case .google: true
        case .ai: aiDetailedWordEnabled
        case .deepl, .myMemory: false
        }
    }
    func visibleEngines(forDetailedWord: Bool, preserving current: TranslationEngineChoice? = nil) -> [TranslationEngineChoice] {
        guard forDetailedWord, hideNonDetailedEngines else { return visibleEngines }
        let detailed = availableEngines.filter { supportsDetailedWord($0) }
        guard !detailed.isEmpty else { return visibleEngines }
        var result = Array(detailed.prefix(maxVisible))
        if let current, !result.contains(current), availableEngines.contains(current) {
            result.insert(current, at: 0)
        }
        return result
    }
    @Published var deeplKey = "" { didSet { if deeplKey != oldValue { changed() } } }
    @Published var provider: TranslationAIProvider = .compatible {
        didSet {
            guard provider != oldValue else { return }
            if provider == .openAI { endpoint = "https://api.openai.com/v1" }
            changed()
        }
    }
    @Published var endpoint = "http://127.0.0.1:1234/v1" { didSet { if endpoint != oldValue { changed() } } }
    @Published var model = "" { didSet { if model != oldValue { changed(clearModels: false) } } }
    @Published var credential = "" { didSet { if credential != oldValue { changed() } } }
    @Published var customPrompt = "" { didSet { if customPrompt != oldValue { changed(clearModels: false) } } }
    @Published var selectionTranslationEnabled = false { didSet { if selectionTranslationEnabled != oldValue { changed(clearModels: false, invalidateTranslation: false) } } }
    @Published var selectionTriggerMode: SelectionTriggerMode = .icon { didSet { if selectionTriggerMode != oldValue { changed(clearModels: false, invalidateTranslation: false) } } }
    @Published var selectionIconInteraction: SelectionIconInteraction = .click { didSet { if selectionIconInteraction != oldValue { changed(clearModels: false, invalidateTranslation: false) } } }
    @Published var selectionForceCopyFallback = true { didSet { if selectionForceCopyFallback != oldValue { changed(clearModels: false, invalidateTranslation: false) } } }
    @Published private(set) var selectionExcludedApplications: Set<String> = [] { didSet { if selectionExcludedApplications != oldValue { changed(clearModels: false, invalidateTranslation: false) } } }
    @Published var detailedWordEnabled = true { didSet { if detailedWordEnabled != oldValue { changed(clearModels: false) } } }
    @Published var preferLocalDictionary = true { didSet { if preferLocalDictionary != oldValue { changed(clearModels: false) } } }
    @Published var aiDetailedWordEnabled = true { didSet { if aiDetailedWordEnabled != oldValue { changed(clearModels: false) } } }
    @Published var splitCodeIdentifiers = true { didSet { if splitCodeIdentifiers != oldValue { changed(clearModels: false) } } }
    @Published var hideNonDetailedEngines = true { didSet { if hideNonDetailedEngines != oldValue { changed(clearModels: false, invalidateTranslation: false) } } }
    @Published var wordAutoSpeak: WordAutoSpeakMode = .off { didSet { if wordAutoSpeak != oldValue { changed(clearModels: false, invalidateTranslation: false) } } }
    @Published private(set) var revision = UUID()
    @Published private(set) var models: [String] = []
    @Published private(set) var isBusy = false
    @Published private(set) var runningAction: TranslationAIAction?
    @Published private(set) var actionFeedback: [TranslationAIAction: TranslationActionFeedback] = [:]
    @Published private(set) var storageIssue: String?
    @Published private(set) var storageRecoveryRequested = false
    @Published private(set) var storageRecoveryNotice: String?
    let client: any TranslationAIClient
    private let storageURL: URL?
    private let credentialStore: (any TranslationCredentialStoring)?
    private var lastPersistedCredential = ""
    private var lastPersistedDeeplKey = ""
    private var operationID: UUID?
    private var task: Task<Void, Never>?
    private var loading = true
    private var recoveryBackupPath: String?
    private var lastSaved: Data?
    private struct Saved: Codable {
        let version: Int; let engine: TranslationEngineChoice; let provider: TranslationAIProvider; let endpoint: String; let model: String
        // Added with multi-engine support; files written before it decode with these absent.
        var aiEnabled: Bool? = nil; var deeplEnabled: Bool? = nil
        var enabled: [TranslationEngineChoice]? = nil; var order: [TranslationEngineChoice]? = nil; var maxVisible: Int? = nil
        var customPrompt: String? = nil
        // Added with selection translation & detailed word dictionary; absent in earlier v2 files.
        var selectionTranslationEnabled: Bool? = nil
        var selectionTriggerMode: SelectionTriggerMode? = nil
        var selectionIconInteraction: SelectionIconInteraction? = nil
        var selectionForceCopyFallback: Bool? = nil
        var selectionExcludedApplications: [String]? = nil
        var detailedWordEnabled: Bool? = nil
        var preferLocalDictionary: Bool? = nil
        var aiDetailedWordEnabled: Bool? = nil
        var splitCodeIdentifiers: Bool? = nil
        var hideNonDetailedEngines: Bool? = nil
        var wordAutoSpeak: WordAutoSpeakMode? = nil
    }
    init(storageURL: URL? = nil, client: any TranslationAIClient = TranslationOpenAIClient(), credentialStore: (any TranslationCredentialStoring)? = nil) {
        self.storageURL = storageURL; self.client = client; self.credentialStore = credentialStore
        if let storageURL {
            do {
                if let data = try TranslationConfigurationStore(url: storageURL).read() {
                    let saved = try JSONDecoder().decode(Saved.self, from: data)
                    guard saved.version == 2 else { throw TranslationAIFailure.malformed }
                    provider = saved.provider; endpoint = saved.endpoint; model = saved.model
                    // Older files only had the AI and DeepL switches; the selected engine always stays enabled.
                    var on: Set<TranslationEngineChoice> = Set(saved.enabled ?? []).union([.system])
                    if saved.enabled == nil {
                        if saved.aiEnabled ?? (saved.engine == .ai) { on.insert(.ai) }
                        if saved.deeplEnabled ?? (saved.engine == .deepl) { on.insert(.deepl) }
                    }
                    enabled = on
                    engine = saved.engine
                    if let saved = saved.order { order = saved + Self.defaultOrder.filter { !saved.contains($0) } }
                    maxVisible = saved.maxVisible ?? maxVisible
                    customPrompt = saved.customPrompt ?? ""
                    selectionTranslationEnabled = saved.selectionTranslationEnabled ?? false
                    selectionTriggerMode = saved.selectionTriggerMode ?? .icon
                    selectionIconInteraction = saved.selectionIconInteraction ?? .click
                    selectionForceCopyFallback = saved.selectionForceCopyFallback ?? true
                    selectionExcludedApplications = Self.normalizeExcludedApplications(saved.selectionExcludedApplications ?? [])
                    detailedWordEnabled = saved.detailedWordEnabled ?? true
                    preferLocalDictionary = saved.preferLocalDictionary ?? true
                    aiDetailedWordEnabled = saved.aiDetailedWordEnabled ?? true
                    splitCodeIdentifiers = saved.splitCodeIdentifiers ?? true
                    hideNonDetailedEngines = saved.hideNonDetailedEngines ?? true
                    wordAutoSpeak = saved.wordAutoSpeak ?? .off
                }
            } catch { storageIssue = "新版本翻译设置无法读取；当前使用默认值，原文件保留。" }
        }
        // Secrets are intentionally kept out of the preferences JSON; the local encrypted credential store holds them when supplied.
        if let credentialStore {
            credential = credentialStore.read(.aiAPIKey) ?? ""
            deeplKey = credentialStore.read(.deeplAPIKey) ?? ""
            lastPersistedCredential = credential
            lastPersistedDeeplKey = deeplKey
        }
        loading = false
    }
    var settings: TranslationAISettings { .init(endpoint: provider == .openAI ? "https://api.openai.com/v1" : endpoint, model: model, credential: credential, customPrompt: customPrompt) }
    var deeplSettings: TranslationAISettings { .init(endpoint: TranslationDeepLLanguages.endpoint(forKey: deeplKey), model: "", credential: deeplKey) }
    func settings(for engine: TranslationEngineChoice) -> TranslationAISettings {
        switch engine {
        case .deepl: deeplSettings
        case .google: .init(endpoint: "https://translate.googleapis.com", model: "", credential: "")
        case .myMemory: .init(endpoint: "https://api.mymemory.translated.net", model: "", credential: "")
        case .system, .ai: settings
        }
    }
    var localizedStorageRecoveryNotice: String? {
        Self.localizedRecoveryNotice(storageRecoveryNotice, backupPath: recoveryBackupPath)
    }
    static func localizedRecoveryNotice(_ notice: String?, backupPath: String?) -> String? {
        guard let notice else { return nil }
        if let backupPath { return String(format: L("已恢复默认配置，原文件备份：%@"), backupPath) }
        return L(notice)
    }
    static func applyActionResult(
        _ result: TranslationAIResult,
        action: TranslationAIAction,
        models: inout [String],
        feedback: inout [TranslationAIAction: TranslationActionFeedback]
    ) {
        switch result {
        case .models(let items):
            models = items
            feedback[.models] = items.isEmpty ? .failure("服务返回空模型列表；可手动填写。") : .success
        case .connected:
            feedback[.connection] = .success
        case .text, .detailed:
            feedback[action] = .success
        }
    }
    func makeRequest(_ action: TranslationAIAction, content: String = "", source: String = "auto", target: String = "zh-Hans", detailedWord: Bool = false) throws -> TranslationAIRequest {
        let used = settings(for: action.engine)
        _ = try used.url(for: action)
        return .init(id: UUID(), action: action, settings: used, content: content, source: source, target: target, detailedWord: detailedWord)
    }
    func feedback(for action: TranslationAIAction) -> TranslationActionFeedback? { actionFeedback[action] }
    func isRunning(_ action: TranslationAIAction) -> Bool { runningAction == action }
    /// Settings-page actions run directly; they never create a confirmation preview.
    func runSettingsAction(_ action: TranslationAIAction) {
        guard action == .models || action == .connection || action == .deeplTranslate else { return }
        cancel()
        task = Task { [weak self] in await self?.performSettingsAction(action) }
    }
    func performSettingsAction(_ action: TranslationAIAction) async {
        guard action == .models || action == .connection || action == .deeplTranslate, !isBusy else { return }
        let request: TranslationAIRequest
        do {
            request = action == .deeplTranslate
                ? try makeRequest(.deeplTranslate, content: "Hello.", source: "en", target: "zh-Hans")
                : try makeRequest(action)
        } catch {
            actionFeedback = [action: .failure(TranslationAIFailure.safeMessage(error))]
            return
        }
        actionFeedback = [:]
        runningAction = action
        operationID = request.id
        isBusy = true
        await execute(request)
    }
    private func execute(_ request: TranslationAIRequest) async {
        do {
            let result = try await client.perform(request)
            guard operationID == request.id, request.settings == settings(for: request.action.engine), !Task.isCancelled else { return }
            Self.applyActionResult(result, action: request.action, models: &models, feedback: &actionFeedback)
        } catch {
            guard operationID == request.id else { return }
            actionFeedback[request.action] = .failure(TranslationAIFailure.safeMessage(error))
        }
        if operationID == request.id { operationID = nil; isBusy = false; runningAction = nil }
    }
    func cancel() {
        task?.cancel(); task = nil; operationID = nil; isBusy = false
        runningAction = nil; actionFeedback = [:]; storageRecoveryRequested = false
    }
    func requestStorageRecovery() {
        guard storageURL != nil, storageIssue != nil else { return }
        cancel(); storageRecoveryRequested = true
    }
    func cancelStorageRecovery() { storageRecoveryRequested = false }
    func confirmStorageRecovery() {
        guard storageRecoveryRequested, let storageURL, storageIssue != nil else { return }
        cancel(); lastSaved = nil
        loading = true
        credential = ""; deeplKey = ""
        loading = false
        credentialStore?.remove(.aiAPIKey); credentialStore?.remove(.deeplAPIKey)
        lastPersistedCredential = ""; lastPersistedDeeplKey = ""
        models = []; revision = UUID()
        do {
            let defaults = Saved(version: 2, engine: .system, provider: .compatible, endpoint: "http://127.0.0.1:1234/v1", model: "")
            let backup = try TranslationConfigurationStore(url: storageURL).write(JSONEncoder().encode(defaults), preservingOriginal: true)
            loading = true
            engine = defaults.engine; provider = defaults.provider; endpoint = defaults.endpoint; model = defaults.model
            enabled = [.system]; order = Self.defaultOrder; maxVisible = 4; customPrompt = ""
            selectionTranslationEnabled = false; selectionTriggerMode = .icon; selectionIconInteraction = .click
            selectionForceCopyFallback = true; selectionExcludedApplications = []
            detailedWordEnabled = true; preferLocalDictionary = true; aiDetailedWordEnabled = true
            splitCodeIdentifiers = true; hideNonDetailedEngines = true; wordAutoSpeak = .off
            loading = false
            storageIssue = nil
            recoveryBackupPath = backup?.path
            storageRecoveryNotice = backup.map { "已恢复默认配置，原文件备份：\($0.path)" } ?? "已重建默认配置。"
        } catch {
            storageIssue = "恢复失败；原文件或同目录备份已保留。请检查目录权限及符号链接后重试。内存凭据已清除。"
            storageRecoveryNotice = nil
            recoveryBackupPath = nil
        }
    }
    static func normalizeExcludedApplications<S: Sequence>(_ values: S) -> Set<String> where S.Element == String {
        Set(
            values
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.utf8.count <= 255 }
                .sorted()
                .prefix(128)
        )
    }

    func addSelectionExcludedApplications(_ bundleIDs: [String]) {
        selectionExcludedApplications = Self.normalizeExcludedApplications(selectionExcludedApplications.union(bundleIDs))
    }

    func removeSelectionExcludedApplication(_ bundleID: String) {
        selectionExcludedApplications.remove(bundleID)
    }

    private func changed(clearModels: Bool = true, invalidateTranslation: Bool = true) {
        guard !loading else { return }
        persistCredentials()
        if invalidateTranslation {
            cancel()
            revision = UUID()
        }
        if clearModels { models = [] }
        guard let storageURL, storageIssue == nil else { return }
        // Malformed URLs can contain credentials; never store those as a preference.
        guard (try? settings.url(for: .models)) != nil else { return }
        do {
            let value = Saved(
                version: 2,
                engine: engine,
                provider: provider,
                endpoint: endpoint,
                model: model,
                enabled: Array(enabled),
                order: order,
                maxVisible: maxVisible,
                customPrompt: customPrompt,
                selectionTranslationEnabled: selectionTranslationEnabled,
                selectionTriggerMode: selectionTriggerMode,
                selectionIconInteraction: selectionIconInteraction,
                selectionForceCopyFallback: selectionForceCopyFallback,
                selectionExcludedApplications: selectionExcludedApplications.sorted(),
                detailedWordEnabled: detailedWordEnabled,
                preferLocalDictionary: preferLocalDictionary,
                aiDetailedWordEnabled: aiDetailedWordEnabled,
                splitCodeIdentifiers: splitCodeIdentifiers,
                hideNonDetailedEngines: hideNonDetailedEngines,
                wordAutoSpeak: wordAutoSpeak
            )
            let data = try JSONEncoder().encode(value)
            // Typing an API Key changes nothing on disk; skip the synced write instead of repeating it per keystroke.
            guard data != lastSaved else { return }
            try TranslationConfigurationStore(url: storageURL).write(data)
            lastSaved = data
        } catch { storageIssue = "翻译设置保存失败；当前更改仅保留在内存。" }
    }

    /// Writes only when a secret actually changed, so typing a key does not hit the local encrypted credential store per keystroke.
    private func persistCredentials() {
        guard let credentialStore else { return }
        if credential != lastPersistedCredential {
            credentialStore.write(credential, for: .aiAPIKey)
            lastPersistedCredential = credential
        }
        if deeplKey != lastPersistedDeeplKey {
            credentialStore.write(deeplKey, for: .deeplAPIKey)
            lastPersistedDeeplKey = deeplKey
        }
    }
}
