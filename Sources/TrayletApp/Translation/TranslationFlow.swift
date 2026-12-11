import Foundation
import Combine
import NaturalLanguage
import TrayletCore

struct TranslationWork: Equatable, Sendable, Identifiable {
    let id: UUID
    let text: String
    let source: String
    let target: String
    let engine: TranslationEngineChoice
    let detailedWord: Bool

    init(
        id: UUID,
        text: String,
        source: String,
        target: String,
        engine: TranslationEngineChoice,
        detailedWord: Bool = false
    ) {
        self.id = id
        self.text = text
        self.source = source
        self.target = target
        self.engine = engine
        self.detailedWord = detailedWord
    }

    /// Automatic detection can be ambiguous for short text. Resolve a stable
    /// source for the system session and availability check before giving up.
    var resolvedSource: String? {
        guard source == "auto" else { return source }
        return TranslationLanguageDetector.sample(text).flatMap(TranslationLanguageDetector.detectOrInfer)
    }

    /// Resolves a concrete source language identifier when invoking an installed
    /// system translation session without a SwiftUI `.translationTask` host.
    var installedSourceIdentifier: String? {
        resolvedSource
    }
}

enum TranslationOutputDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case detailed, plain
    var id: String { rawValue }
    var title: String { self == .detailed ? "词典" : "译文" }
}

enum TranslationFlowPhase: Equatable { case idle, recognizing, translating, resourceRequired, failed(String) }

/// The input revision is the ownership of every asynchronous result, including OCR.
@MainActor final class TranslationFlow: ObservableObject {
    @Published var input = "" { didSet { if input != oldValue { updateHasContent(); clearOutputState(); cancel(); refreshDetection() } } }
    @Published private(set) var hasTranslatableContent = false
    @Published var source = "auto" { didSet { if source != oldValue { cancel(); refreshDetection() } } }
    /// Language recognized in the source text while the source language is "auto"; shown beside the source box icons.
    @Published private(set) var detectedLanguage: String?
    @Published var target = "zh-Hans" { didSet { if target != oldValue { cancel() } } }
    @Published private(set) var output = ""
    @Published private(set) var dictionaryEntry: WordDictionaryEntry?
    @Published var viewMode: TranslationOutputDisplayMode = .detailed
    @Published private(set) var historyBack: [String] = []
    @Published private(set) var historyForward: [String] = []
    @Published private(set) var phase: TranslationFlowPhase = .idle
    @Published private(set) var active: TranslationWork?
    private var recognitionID: UUID?
    /// The text sample the current detection came from; typing past it does not run recognition again.
    private var detectionSample: String?
    private var outputWork: TranslationWork?
    var canGoBack: Bool { !historyBack.isEmpty }
    var canGoForward: Bool { !historyForward.isEmpty }
    var outputIsCurrent: Bool {
        outputWork.map { work in
            work.source == source && work.target == target
        } ?? false
    }
    private func updateHasContent() {
        let next = input.contains { !$0.isWhitespace }
        if next != hasTranslatableContent { hasTranslatableContent = next }
    }

    func begin(engine: TranslationEngineChoice, overrideText: String? = nil, detailedWord: Bool = false) -> TranslationWork? {
        cancel()
        let text = overrideText ?? input
        guard text.contains(where: { !$0.isWhitespace }) else { return nil }
        guard text.utf8.count <= 128 * 1024 else { phase = .failed("原文过长，请缩短后重试。"); return nil }
        guard source != target else { phase = .failed("请选择不同的源语言和目标语言。"); return nil }
        let work = TranslationWork(id: UUID(), text: text, source: source, target: target, engine: engine, detailedWord: detailedWord)
        active = work
        phase = .translating
        return work
    }
    /// A newly recognized language that equals the target switches the target: Chinese text goes to English, English to Chinese.
    private func refreshDetection() {
        let sample = source == "auto" ? TranslationLanguageDetector.sample(input) : nil
        guard sample != detectionSample else { return }
        detectionSample = sample
        let detected = sample.flatMap(TranslationLanguageDetector.detectOrInfer)
        guard detected != detectedLanguage else { return }
        detectedLanguage = detected
        if let detected, let replacement = TranslationLanguageDetector.target(whenDetected: detected, current: target) { target = replacement }
    }
    func isCurrent(_ work: TranslationWork) -> Bool { active == work }
    func startConfirmed(_ work: TranslationWork) { if isCurrent(work) { phase = .translating } }
    func complete(_ work: TranslationWork, text: String, dictionary: WordDictionaryEntry? = nil) {
        guard isCurrent(work) else { return }
        outputWork = work
        output = text
        dictionaryEntry = dictionary
        active = nil
        phase = .idle
    }
    func enrichCompleted(_ work: TranslationWork, dictionary: WordDictionaryEntry) {
        guard outputWork == work, active == nil else { return }
        dictionaryEntry = dictionary
    }
    func fail(_ work: TranslationWork, message: String) {
        guard isCurrent(work) else { return }
        active = nil; phase = .failed(message)
    }
    func requireResource(_ work: TranslationWork) { if isCurrent(work) { phase = .resourceRequired } }
    func clearOutput() { cancel(); clearOutputState() }
    private func clearOutputState() {
        if outputWork != nil { outputWork = nil }
        if !output.isEmpty { output = "" }
        if dictionaryEntry != nil { dictionaryEntry = nil }
    }
    func pushHistory(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, historyBack.last != trimmed else { return }
        historyBack.append(trimmed)
        if historyBack.count > 32 { historyBack.removeFirst() }
        historyForward.removeAll()
    }
    func popBack(currentTerm: String) -> String? {
        guard let previous = historyBack.popLast() else { return nil }
        let current = currentTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty { historyForward.append(current) }
        return previous
    }
    func popForward(currentTerm: String) -> String? {
        guard let next = historyForward.popLast() else { return nil }
        let current = currentTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty { historyBack.append(current) }
        return next
    }
    func clearHistory() {
        historyBack.removeAll()
        historyForward.removeAll()
    }
    func markOutputStale() { outputWork = nil; objectWillChange.send() }
    /// Called on every keystroke, so it only publishes when there was something to cancel.
    func cancel() {
        recognitionID = nil
        if active != nil { active = nil }
        if phase != .idle { phase = .idle }
    }
    func beginRecognition() -> UUID {
        cancel(); let id = UUID(); recognitionID = id; phase = .recognizing; return id
    }
    func finishRecognition(_ id: UUID, text: String) {
        guard recognitionID == id else { return }
        guard text.utf8.count <= 128 * 1024 else { failRecognition(id, tooLong: true); return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            recognitionID = nil
            phase = .failed("未识别到文字，请重新截图或直接输入。")
            return
        }
        input = text; recognitionID = nil
        phase = .idle
    }
    func failRecognition(_ id: UUID, tooLong: Bool = false) {
        guard recognitionID == id else { return }
        recognitionID = nil
        phase = .failed(tooLong ? "识别文字过长，请缩小图片区域或直接输入。" : "本机文字识别失败，请重新截图或直接输入。")
    }
    func swapLanguages() {
        guard source != "auto" else { return }
        let old = source; source = target; target = old
        if !output.isEmpty {
            let nextInput = output
            input = nextInput
        }
    }
}

enum TranslationLanguageDetector {
    static let supported: Set<String> = ["zh-Hans", "zh-Hant", "en", "ja", "ko", "fr", "de", "es", "it", "pt", "ru", "ar", "hi", "vi", "th", "id", "tr", "pl", "uk", "nl"]
    /// The leading text recognition looks at; nil when there is nothing to recognize.
    static func sample(_ text: String) -> String? {
        let trimmed = String(text.prefix(1200)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(1000))
    }
    private final class SharedRecognizer: @unchecked Sendable {
        private let lock = NSLock()
        private let recognizer = NLLanguageRecognizer()
        func detect(_ sample: String) -> String? {
            lock.withLock {
                recognizer.reset()
                recognizer.processString(sample)
                guard let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value >= 0.5, supported.contains(best.key.rawValue) else { return nil }
                return best.key.rawValue
            }
        }
        func dominant(_ sample: String) -> String? {
            lock.withLock {
                recognizer.reset()
                recognizer.processString(sample)
                guard let language = recognizer.dominantLanguage, language != .undetermined else { return nil }
                return language.rawValue
            }
        }
    }
    private static let sharedRecognizer = SharedRecognizer()
    static func detect(sample: String) -> String? {
        sharedRecognizer.detect(sample)
    }
    static func dominantIdentifier(sample: String) -> String? {
        sharedRecognizer.dominant(sample)
    }
    /// Uses NaturalLanguage first, then a conservative script fallback for
    /// short strings such as "Hello" where confidence alone is too low.
    static func detectOrInfer(sample: String) -> String? {
        detect(sample: sample) ?? inferScript(sample)
    }
    private static func inferScript(_ sample: String) -> String? {
        let scalars = sample.unicodeScalars
        func contains(_ ranges: ClosedRange<UInt32>...) -> Bool {
            scalars.contains { scalar in ranges.contains { $0.contains(scalar.value) } }
        }
        if contains(0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D) { return "ja" }
        if contains(0x1100...0x11FF, 0xAC00...0xD7AF) { return "ko" }
        if contains(0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF) { return "zh-Hans" }
        if contains(0x0400...0x04FF) { return "ru" }
        if contains(0x0600...0x06FF, 0x0750...0x077F) { return "ar" }
        if contains(0x0900...0x097F) { return "hi" }
        if contains(0x0E00...0x0E7F) { return "th" }
        if contains(0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F, 0x1E00...0x1EFF) { return "en" }
        return nil
    }
    static func isChinese(_ code: String) -> Bool { code.hasPrefix("zh") }
    /// The replacement target when the detected language matches it; nil when the target already differs.
    static func target(whenDetected detected: String, current: String) -> String? {
        guard detected == current || (isChinese(detected) && isChinese(current)) else { return nil }
        return detected == "en" ? "zh-Hans" : "en"
    }
}
