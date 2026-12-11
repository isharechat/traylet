import AppKit
import Foundation
import SwiftUI
import Translation
import Vision
import ImageIO
import AVFoundation
import NaturalLanguage
import OSLog
import TrayletCore

private let systemTaskLogger = Logger(subsystem: "local.traylet.app", category: "TranslationSystemTask")

enum TranslationResourceState: Sendable { case installed, downloadable, unsupported }
enum TranslationResourceCheckError: Error, Equatable, Sendable {
    case unableToIdentifyLanguage
}
enum TranslationSystemSessionFailure: Equatable, Sendable {
    case notInstalled
    case unsupportedPairing
    case unableToIdentifyLanguage
    case cancelled
    case unavailable

    static func classify(_ error: Error) -> TranslationSystemSessionFailure {
        if error is CancellationError { return .cancelled }
        if (error as? CocoaError)?.code == .userCancelled { return .cancelled }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            return .cancelled
        }
        switch error {
        case TranslationError.unsupportedLanguagePairing,
             TranslationError.unsupportedSourceLanguage,
             TranslationError.unsupportedTargetLanguage:
            return .unsupportedPairing
        case TranslationError.unableToIdentifyLanguage:
            return .unableToIdentifyLanguage
        default:
            break
        }
        if #available(macOS 26.0, *) {
            switch error {
            case TranslationError.notInstalled:
                return .notInstalled
            case TranslationError.alreadyCancelled:
                return .cancelled
            default:
                break
            }
        }
        return .unavailable
    }

    func message(unavailable: String) -> String {
        switch self {
        case .notInstalled: "未能自动下载语言包。请在“系统设置 → 通用 → 语言与地区”中下载所需语言后重试。"
        case .unsupportedPairing: "系统不支持当前语言对，请更换原文或译文语言。"
        case .unableToIdentifyLanguage: "无法识别原文语言，请选择明确的原文语言后重试。"
        case .cancelled: "已取消。"
        case .unavailable: unavailable
        }
    }
}
protocol TranslationResourceChecking: Sendable {
    func status(text: String, source: String, target: String) async throws -> TranslationResourceState
}
struct TranslationSystemResources: TranslationResourceChecking {
    func status(text: String, source: String, target: String) async throws -> TranslationResourceState {
        let availability = LanguageAvailability()
        let targetLanguage = Locale.Language(identifier: target)
        let state: LanguageAvailability.Status
        if source == "auto" {
            do {
                state = try await availability.status(for: text, to: targetLanguage)
            } catch TranslationError.unableToIdentifyLanguage {
                guard let resolved = TranslationLanguageDetector.sample(text).flatMap(TranslationLanguageDetector.detectOrInfer) else {
                    throw TranslationResourceCheckError.unableToIdentifyLanguage
                }
                state = await availability.status(from: Locale.Language(identifier: resolved), to: targetLanguage)
            }
        } else {
            state = await availability.status(from: Locale.Language(identifier: source), to: targetLanguage)
        }
        switch state { case .installed: return .installed; case .supported: return .downloadable; default: return .unsupported }
    }

    @MainActor static func openSystemLanguageSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}
protocol TranslationRecognizing: Sendable {
    func recognize(_ image: RasterImage) async throws -> String
    func recognize(_ image: RasterImage, decoded: CGImage) async throws -> String
}
extension TranslationRecognizing {
    func recognize(_ image: RasterImage, decoded: CGImage) async throws -> String {
        try await recognize(image)
    }
}
struct TranslationVisionOCR: TranslationRecognizing {
    /// The synchronous Vision adapter can be replaced with a deterministic processor in tests.
    /// Cancellation stops awaiting callers promptly; it cannot force this processor to return.
    typealias Processor = @Sendable (CGImage, VNRecognizeTextRequest) throws -> String
    private let processor: Processor
    private static let queue = DispatchQueue(label: "Traylet.Translation.Vision", qos: .userInitiated)
    init(processor: @escaping Processor = Self.process) { self.processor = processor }

    func recognize(_ image: RasterImage) async throws -> String {
        try await recognize(input: .encoded(image.pngData))
    }
    func recognize(_ image: RasterImage, decoded: CGImage) async throws -> String {
        try Task.checkCancellation()
        guard decoded.width == image.width, decoded.height == image.height else {
            throw FeatureIssue.invalidInput("图片尺寸不匹配。")
        }
        return try await recognize(input: .decoded(decoded))
    }
    private func recognize(input: Job.Input) async throws -> String {
        try Task.checkCancellation()
        let job = Job(input: input, processor: processor)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job.install(continuation)
                // Only the job is captured: cancellation drops queued image data immediately.
                Self.queue.async { autoreleasepool { job.run() } }
            }
        } onCancel: { job.cancel() }
    }
    private static func process(_ image: CGImage, _ request: VNRecognizeTextRequest) throws -> String {
        try VNImageRequestHandler(cgImage: image).perform([request])
        var text = ""
        for observation in (request.results ?? []).sorted(by: { $0.boundingBox.midY > $1.boundingBox.midY }) {
            guard let line = observation.topCandidates(1).first?.string else { continue }
            let separator = text.isEmpty ? "" : "\n"
            guard text.utf8.count + separator.utf8.count + line.utf8.count <= 128 * 1_024 else {
                throw FeatureIssue.invalidInput("识别文字过长。")
            }
            text += separator + line
        }
        return text
    }

    /// The lock covers ownership of input, continuation and request, never decode or Vision.
    /// One queue covers all recognizer instances, including old work still finishing after cancel.
    private final class Job: @unchecked Sendable {
        enum Input { case encoded(Data), decoded(CGImage) }
        private let lock = NSLock()
        private var input: Input?
        private var continuation: CheckedContinuation<String, any Error>?
        private var request: VNRecognizeTextRequest?
        private var cancelled = false
        private let processor: Processor
        init(input: Input, processor: @escaping Processor) { self.input = input; self.processor = processor }
        func install(_ continuation: CheckedContinuation<String, any Error>) {
            let wasCancelled = lock.withLock {
                if cancelled { return true }
                self.continuation = continuation
                return false
            }
            if wasCancelled { continuation.resume(throwing: CancellationError()) }
        }
        func cancel() {
            let pending = lock.withLock {
                cancelled = true
                input = nil
                let pending = (continuation, request)
                continuation = nil
                request = nil
                return pending
            }
            pending.0?.resume(throwing: CancellationError())
            // VNRequest.h: cancel tries to abort as soon as possible; it is not a join.
            pending.1?.cancel()
        }
        func run() {
            guard let input = lock.withLock({ let value = self.input; self.input = nil; return value }) else { return }
            do {
                let pixels: CGImage
                switch input {
                case .decoded(let decoded): pixels = decoded
                case .encoded(let data):
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        throw FeatureIssue.invalidInput("无法读取截图。")
                    }
                    pixels = decoded
                }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.automaticallyDetectsLanguage = true
                let shouldRun = lock.withLock {
                    guard !cancelled else { return false }
                    self.request = request
                    return true
                }
                guard shouldRun else { return }
                let text = try processor(pixels, request)
                guard text.utf8.count <= 128 * 1_024 else { throw FeatureIssue.invalidInput("识别文字过长。") }
                finish(.success(text))
            } catch { finish(.failure(error)) }
        }
        private func finish(_ result: Result<String, any Error>) {
            let continuation = lock.withLock {
                let pending = self.continuation
                self.continuation = nil
                request = nil
                return pending
            }
            continuation?.resume(with: result)
        }
    }
}
@MainActor protocol TranslationSpeaking: AnyObject {
    func speak(_ text: String, language: String) throws
    func stop()
    /// Called on the main actor when an utterance finishes by itself.
    var onFinish: (@MainActor () -> Void)? { get set }
}
@MainActor final class TranslationLocalSpeech: NSObject, TranslationSpeaking, AVSpeechSynthesizerDelegate {
    private var synthesizer: AVSpeechSynthesizer?
    var onFinish: (@MainActor () -> Void)?
    func speak(_ text: String, language: String) throws {
        stop()
        guard !text.isEmpty, text.utf8.count <= 128 * 1024 else { throw FeatureIssue.invalidInput("没有可朗读的正文，或正文过长。") }
        var language = language
        if language == "auto" {
            let recognizer = NLLanguageRecognizer(); recognizer.processString(text)
            language = recognizer.dominantLanguage?.rawValue ?? Locale.current.language.languageCode?.identifier ?? "en"
        }
        let normalized = language.replacingOccurrences(of: "_", with: "-")
        let voices = AVSpeechSynthesisVoice.speechVoices()
        guard let voice = voices.first(where: { $0.language.caseInsensitiveCompare(normalized) == .orderedSame })
                ?? voices.first(where: { $0.language.lowercased().hasPrefix(String(normalized.prefix(2)).lowercased()) }) else {
            throw FeatureIssue.unavailable("当前语言没有可用的本机语音，请在系统设置中检查语音资源。")
        }
        let synth = AVSpeechSynthesizer(); synthesizer = synth; synth.delegate = self
        let utterance = AVSpeechUtterance(string: text); utterance.voice = voice
        synth.speak(utterance)
    }
    func stop() { synthesizer?.delegate = nil; synthesizer?.stopSpeaking(at: .immediate); synthesizer = nil }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finishedID = ObjectIdentifier(synthesizer)
        Task { @MainActor [weak self] in
            guard let self, self.synthesizer.map(ObjectIdentifier.init) == finishedID else { return }
            self.onFinish?()
        }
    }
}

/// Executes on-device system translation for a single `TranslationWork`.
/// When required language packs are already installed on macOS 26+, this runs
/// `TranslationSession(installedSource:target:)` directly without mounting SwiftUI's
/// `.translationTask` modifier (which spawns a transient system auxiliary window on macOS).
struct TranslationSystemTaskHost: View {
    let work: TranslationWork
    let prepare: Bool
    let completed: @MainActor (TranslationWork, String) -> Void
    let failed: @MainActor (TranslationWork, TranslationSystemSessionFailure) -> Void
    @State private var fallbackToPreparedHost = false

    static func usesDirectInstalledSession(for work: TranslationWork, prepare: Bool) -> Bool {
        if #available(macOS 26.0, *) {
            return !prepare && work.installedSourceIdentifier != nil
        }
        return false
    }

    @ViewBuilder var body: some View {
        if #available(macOS 26.0, *), !prepare, !fallbackToPreparedHost, let sourceIdentifier = work.installedSourceIdentifier {
            Color.clear
                .allowsHitTesting(false)
                .task {
                    await Self.runInstalled(
                        work: work,
                        source: Locale.Language(identifier: sourceIdentifier),
                        target: Locale.Language(identifier: work.target),
                        completed: completed,
                        fallback: { fallbackToPreparedHost = true },
                        failed: failed
                    )
                }
        } else {
            TranslationSystemPreparedTaskHost(
                work: work,
                prepare: prepare,
                completed: completed,
                failed: failed
            )
        }
    }

    @available(macOS 26.0, *)
    private final class InstalledSessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var session: TranslationSession?
        private var cancelled = false

        func attach(_ session: TranslationSession) -> Bool {
            lock.withLock {
                if cancelled { return false }
                self.session = session
                return true
            }
        }

        func cancel() {
            let session = lock.withLock { () -> TranslationSession? in
                cancelled = true
                let current = self.session
                self.session = nil
                return current
            }
            session?.cancel()
        }

        func clear() {
            lock.withLock {
                session = nil
            }
        }
    }

    @available(macOS 26.0, *)
    private nonisolated static func runInstalled(
        work: TranslationWork,
        source: Locale.Language,
        target: Locale.Language,
        completed: @escaping @MainActor (TranslationWork, String) -> Void,
        fallback: @escaping @MainActor () -> Void,
        failed: @escaping @MainActor (TranslationWork, TranslationSystemSessionFailure) -> Void
    ) async {
        let box = InstalledSessionBox()
        await withTaskCancellationHandler {
            let session = TranslationSession(installedSource: source, target: target)
            guard box.attach(session) else { return }
            defer { box.clear() }
            let ready = await session.isReady
            guard !Task.isCancelled else { return }
            guard ready else {
                systemTaskLogger.notice("直连系统翻译会话尚未就绪，回退到 SwiftUI translationTask 宿主，source=\(source.maximalIdentifier, privacy: .public), target=\(target.maximalIdentifier, privacy: .public)")
                await fallback()
                return
            }
            await runSession(
                session,
                prepare: false,
                logger: systemTaskLogger,
                failureLabel: "系统翻译失败",
                body: { session in
                    let response = try await session.translate(work.text)
                    try Task.checkCancellation()
                    await completed(work, response.targetText)
                },
                onFailure: { reason in
                    if reason == .notInstalled {
                        systemTaskLogger.notice("直连系统翻译报未安装，回退到 SwiftUI translationTask 宿主")
                        fallback()
                    } else {
                        failed(work, reason)
                    }
                }
            )
        } onCancel: {
            box.cancel()
        }
    }

    nonisolated static func runSession(
        _ session: TranslationSession,
        prepare: Bool,
        logger: Logger,
        failureLabel: String,
        body: (TranslationSession) async throws -> Void,
        onFailure: @MainActor (TranslationSystemSessionFailure) -> Void
    ) async {
        do {
            try Task.checkCancellation()
            if prepare {
                if #available(macOS 26.0, *) {
                    let ready = await session.isReady
                    try Task.checkCancellation()
                    if !ready {
                        guard session.canRequestDownloads else {
                            logger.error("系统不允许请求语言下载 (canRequestDownloads=false), source=\(session.sourceLanguage?.maximalIdentifier ?? "nil", privacy: .public), target=\(session.targetLanguage?.maximalIdentifier ?? "nil", privacy: .public)")
                            await onFailure(.notInstalled)
                            return
                        }
                        try await session.prepareTranslation()
                        try Task.checkCancellation()
                    }
                } else {
                    try await session.prepareTranslation()
                    try Task.checkCancellation()
                }
            }
            try await body(session)
        } catch {
            guard !Task.isCancelled else { return }
            logger.error("\(failureLabel, privacy: .public): \(String(describing: error), privacy: .public)")
            await onFailure(.classify(error))
        }
    }
}

private struct TranslationSystemPreparedTaskHost: View {
    let work: TranslationWork
    let prepare: Bool
    let completed: @MainActor (TranslationWork, String) -> Void
    let failed: @MainActor (TranslationWork, TranslationSystemSessionFailure) -> Void
    @State private var configuration: TranslationSession.Configuration

    init(
        work: TranslationWork,
        prepare: Bool,
        completed: @escaping @MainActor (TranslationWork, String) -> Void,
        failed: @escaping @MainActor (TranslationWork, TranslationSystemSessionFailure) -> Void
    ) {
        self.work = work
        self.prepare = prepare
        self.completed = completed
        self.failed = failed
        _configuration = State(initialValue: .init(source: work.resolvedSource.map(Locale.Language.init(identifier:)), target: Locale.Language(identifier: work.target)))
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .translationTask(configuration, action: Self.action(work: work, prepare: prepare, completed: completed, failed: failed))
    }

    private nonisolated static func action(
        work: TranslationWork,
        prepare: Bool,
        completed: @escaping @MainActor (TranslationWork, String) -> Void,
        failed: @escaping @MainActor (TranslationWork, TranslationSystemSessionFailure) -> Void
    ) -> (TranslationSession) async -> Void {
        { session in
            await TranslationSystemTaskHost.runSession(
                session,
                prepare: prepare,
                logger: systemTaskLogger,
                failureLabel: "系统翻译失败",
                body: { session in
                    let response = try await session.translate(work.text)
                    try Task.checkCancellation()
                    await completed(work, response.targetText)
                },
                onFailure: { reason in
                    failed(work, reason)
                }
            )
        }
    }
}
