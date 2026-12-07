import Foundation
import OSLog
import SwiftUI
import Translation

private let languagePackLogger = Logger(subsystem: "local.traylet.app", category: "TranslationLanguagePacks")

enum TranslationLanguagePackState: Equatable {
    case unknown
    case checking
    case installed
    case downloadable
    case unsupported
    case preparing
    case failed(String)
}

enum TranslationLanguagePackDownloadOutcome: Equatable, Sendable {
    case success
    case failure(TranslationSystemSessionFailure)
}

struct TranslationLanguagePackRequest: Equatable, Identifiable, Sendable {
    let id: UUID
    let source: String
    let target: String
}

struct TranslationLanguagePackPair: Equatable, Sendable {
    let source: String
    let target: String
}

@MainActor final class TranslationLanguagePackController: ObservableObject {
    @Published var source = "en" { didSet { if source != oldValue { reset() } } }
    @Published var target = "zh-Hans" { didSet { if target != oldValue { reset() } } }
    @Published private(set) var state = TranslationLanguagePackState.unknown
    @Published private(set) var request: TranslationLanguagePackRequest?
    @Published private(set) var needsSystemSettings = false
    private let availability: any TranslationResourceChecking
    private var checkTask: Task<Void, Never>?
    private var checkID = UUID()

    init(availability: any TranslationResourceChecking = TranslationSystemResources()) {
        self.availability = availability
    }

    var isDownloading: Bool {
        request != nil || state == .preparing
    }

    var canDownload: Bool {
        source != target && state != .checking && state != .preparing && state != .installed && state != .unsupported
    }

    func apply(_ pair: TranslationLanguagePackPair) {
        guard source != pair.source || target != pair.target else { return }
        reset()
        source = pair.source
        target = pair.target
    }

    @discardableResult
    func check() -> Task<Void, Never> {
        checkTask?.cancel()
        let id = UUID(), source = source, target = target
        checkID = id
        state = .checking
        needsSystemSettings = false
        let task = Task { @MainActor [weak self, availability] in
            guard source != target else {
                if let self, self.checkID == id { self.state = .failed("请选择不同的原文和目标语言。") }
                return
            }
            do {
                let result = try await availability.status(text: "", source: source, target: target)
                guard !Task.isCancelled, let self, self.checkID == id else { return }
                switch result {
                case .installed: self.state = .installed
                case .downloadable: self.state = .downloadable
                case .unsupported: self.state = .unsupported
                }
            } catch {
                guard !Task.isCancelled, let self, self.checkID == id else { return }
                self.state = .failed("无法检查系统语言资源，请稍后重试。")
            }
        }
        checkTask = task
        return task
    }

    func download() {
        guard source != target else {
            state = .failed("请选择不同的原文和目标语言。")
            return
        }
        guard canDownload else { return }
        checkTask?.cancel(); checkTask = nil
        checkID = UUID()
        request = TranslationLanguagePackRequest(id: UUID(), source: source, target: target)
        state = .preparing
        needsSystemSettings = false
    }

    @discardableResult
    func completeDownload(_ id: UUID, outcome: TranslationLanguagePackDownloadOutcome) -> Task<Void, Never>? {
        guard request?.id == id else { return nil }
        request = nil
        switch outcome {
        case .success, .failure(.cancelled):
            return check()
        case .failure(let reason):
            needsSystemSettings = reason == .notInstalled
            state = .failed(reason.message(unavailable: "语言包下载未完成。请检查网络或系统设置后重试。"))
            return nil
        }
    }

    func cancel() {
        checkTask?.cancel(); checkTask = nil
        checkID = UUID()
        request = nil
        needsSystemSettings = false
        if state == .checking || state == .preparing { state = .unknown }
    }

    private func reset() {
        cancel()
        needsSystemSettings = false
        state = .unknown
    }
}

struct TranslationLanguagePackStatusPresentation: Equatable {
    let symbol: String?
    let isSpinner: Bool
    let tint: Color
    let label: String
    let helpText: String
    let inlineNotice: String?

    init(state: TranslationLanguagePackState) {
        let spec: (symbol: String?, tint: Color, help: String, notice: String?) = switch state {
        case .unknown: ("questionmark.circle", .secondary, "尚未检查，点击检查当前语言对状态", nil)
        case .checking: (nil, .secondary, "正在检查…", nil)
        case .installed: ("checkmark.circle.fill", .green, "已安装", nil)
        case .downloadable: ("arrow.down.circle.fill", .orange, "可下载", nil)
        case .unsupported: ("xmark.circle.fill", .red, "当前语言对不受支持", "当前语言对不受支持")
        case .preparing: (nil, .secondary, "正在下载…", nil)
        case .failed(let message): ("exclamationmark.triangle.fill", .red, message, message)
        }
        symbol = spec.symbol
        isSpinner = spec.symbol == nil
        tint = spec.tint
        label = state == .checking ? "正在检查…" : "检查状态"
        helpText = spec.help
        inlineNotice = spec.notice
    }
}

@MainActor
struct TranslationLanguagePackSettings: View {
    @ObservedObject var controller: TranslationLanguagePackController

    var body: some View {
        let presentation = TranslationLanguagePackStatusPresentation(state: controller.state)
        Section(L("系统语言包")) {
            Picker(L("原文语言"), selection: $controller.source) {
                ForEach(languages, id: \.0) { Text(L($0.1)).tag($0.0) }
            }
            Picker(L("译文语言"), selection: $controller.target) {
                ForEach(languages, id: \.0) { Text(L($0.1)).tag($0.0) }
            }
            LabeledContent(L("状态")) {
                HStack(spacing: 8) {
                    checkStatusButton(presentation)
                    downloadButton
                }
            }
            if let notice = presentation.inlineNotice {
                Label(L(notice), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.needsSystemSettings {
                    Button(L("打开系统语言设置")) {
                        TranslationSystemResources.openSystemLanguageSettings()
                    }
                    .controlSize(.small)
                }
            }
        }
        .task(id: "\(controller.source)->\(controller.target)") {
            if controller.state == .unknown {
                controller.check()
            }
        }
    }

    private var languages: [(String, String)] {
        TranslationWorkspaceView.languages.filter { $0.0 != "auto" }
    }

    private func checkStatusButton(_ presentation: TranslationLanguagePackStatusPresentation) -> some View {
        Button { controller.check() } label: {
            HStack(spacing: 5) {
                if presentation.isSpinner {
                    ProgressView().controlSize(.mini)
                } else if let symbol = presentation.symbol {
                    Image(systemName: symbol)
                        .foregroundStyle(presentation.tint)
                }
                Text(L(presentation.label))
            }
        }
        .controlSize(.small)
        .disabled(controller.state == .checking || controller.state == .preparing)
        .help(L(presentation.helpText))
        .accessibilityValue(L(presentation.helpText))
    }

    private var downloadButton: some View {
        Button { controller.download() } label: {
            if controller.state == .preparing {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(L("正在下载…"))
                }
            } else {
                Text(L("下载语言包"))
            }
        }
        .controlSize(.small)
        .disabled(!controller.canDownload)
        .help(L("语言包由 macOS 按系统批准流程下载并安装到本机；不会上传原文、截图或剪贴板。"))
    }
}

/// `TranslationSession.prepareTranslation` is the only system-approved download path.
/// The hidden host exists only while a request is active, so no session is retained.
struct TranslationLanguagePackHost: View {
    let request: TranslationLanguagePackRequest
    let finished: @MainActor (TranslationLanguagePackDownloadOutcome) -> Void
    @State private var configuration: TranslationSession.Configuration

    init(request: TranslationLanguagePackRequest, finished: @escaping @MainActor (TranslationLanguagePackDownloadOutcome) -> Void) {
        self.request = request
        self.finished = finished
        _configuration = State(initialValue: .init(source: Locale.Language(identifier: request.source), target: Locale.Language(identifier: request.target)))
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .translationTask(configuration, action: Self.action(finished: finished))
    }

    private nonisolated static func action(finished: @escaping @MainActor (TranslationLanguagePackDownloadOutcome) -> Void) -> (TranslationSession) async -> Void {
        { session in
            await TranslationSystemTaskHost.runSession(session, prepare: true, logger: languagePackLogger, failureLabel: "语言包下载失败", body: { _ in
                await finished(.success)
            }, onFailure: { reason in
                finished(.failure(reason))
            })
        }
    }
}
