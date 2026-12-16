import AppKit
import SwiftUI
import Combine
import TrayletCore

@MainActor final class TranslationController: NSObject, ObservableObject, NSWindowDelegate {
    let configuration: TranslationConfiguration
    let flow = TranslationFlow()
    var onOpenSettings: ((TranslationLanguagePackPair?) -> Void)?
    var onOpenOCR: ((RasterImage?) -> Void)?
    var onCaptureOCR: (() -> Void)?
    var onOpenImageDataInOCR: ((Data) -> Void)?
    var windowTitle: String { L("翻译") }
    @Published private(set) var lastSourceImage: RasterImage?
    @Published private(set) var systemWork: TranslationWork?
    @Published private(set) var systemPhraseWork: TranslationWork?
    @Published private(set) var preparingResources = false
    @Published private(set) var needsSystemLanguageSettings = false
    @Published private(set) var notice = ""
    /// The last selected-text read was blocked because macOS Accessibility trust is missing.
    @Published private(set) var accessibilityNotice = false
    /// True for the source box, false for the translation box, nil when nothing is being read aloud.
    @Published private(set) var speakingSource: Bool?
    /// Identifier of a phonetic pill or example sentence currently being spoken aloud.
    @Published private(set) var speakingIdentifier: String?
    /// The engine the Translate button and the icon row currently use; it starts as the default engine.
    @Published private(set) var selectedEngine: TranslationEngineChoice
    static let defaultInputHeight: CGFloat = 136
    static let compactInputHeight: CGFloat = 92
    static let minInputHeight: CGFloat = 68

    @Published var isPinned = false {
        didSet {
            guard isPinned != oldValue else { return }
            applyPinState()
        }
    }
    @Published var inputHeight: CGFloat = TranslationController.defaultInputHeight
    @Published var queryAnalysis = WordQueryAnalyzer.analyze("", splitIdentifiers: true)
    @Published private(set) var activeIdentifierToken: String?
    @Published private(set) var useOriginalIdentifier = false
    @Published private(set) var identifierPhraseOutput: String?
    private var lastDefault: TranslationEngineChoice
    private var lastDetailedEngine: TranslationEngineChoice?
    private var lastPlainEngine: TranslationEngineChoice?
    private let writer: any TextOutputWriting
    private let availability: any TranslationResourceChecking
    private let recognizer: any TranslationRecognizing
    private let speech: any TranslationSpeaking
    private let localDictionary: any LocalDictionaryLookingUp
    private let presentWindow: (NSPanel) -> Void
    private var panel: NSPanel?
    private var backing: GlassWindowBacking?
    private var dismissal: NSObjectProtocol?
    private var requestTask: Task<Void, Never>?
    private var phraseTask: Task<Void, Never>?
    private var recognitionTask: Task<Void, Never>?
    private var enrichmentTask: Task<Void, Never>?
    private var idleReleaseTask: Task<Void, Never>?
    private var savedPanelFrame: NSRect?
    var idleReleaseDelay: Duration = .seconds(10)
    var hasBuiltPanelForTesting: Bool { panel != nil }
    private var observers: Set<AnyCancellable> = []
    private var suppressAutoSpeakOnce = false
    private var hasCustomInputHeight = false
    private var isProgrammaticMove = false
    private struct RetryContext {
        let work: TranslationWork
        let configurationRevision: UUID
    }
    @Published private var retryContext: RetryContext?
    init(configuration: TranslationConfiguration = TranslationConfiguration(), writer: any TextOutputWriting = SystemClipboardWriter(), availability: any TranslationResourceChecking = TranslationSystemResources(), recognizer: any TranslationRecognizing = TranslationVisionOCR(), speech: any TranslationSpeaking = TranslationLocalSpeech(),
         localDictionary: any LocalDictionaryLookingUp = AppleLocalDictionaryService(),
         presentWindow: @escaping (NSPanel) -> Void = { FloatingWindow.presentPanel($0) }) {
        self.configuration = configuration; selectedEngine = configuration.engine; lastDefault = configuration.engine; self.writer = writer; self.availability = availability; self.recognizer = recognizer; self.speech = speech; self.localDictionary = localDictionary
        self.presentWindow = presentWindow
        super.init()
        self.speech.onFinish = { [weak self] in
            self?.speakingSource = nil
            self?.speakingIdentifier = nil
        }
        configuration.$revision.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            cancel(); flow.markOutputStale()
            // Choosing another default in Settings makes it the window's engine too.
            if configuration.engine != lastDefault || !configuration.availableEngines.contains(selectedEngine) { selectedEngine = configuration.engine }
            lastDefault = configuration.engine
            refreshQueryAnalysis(resetIdentifierSelection: false)
        }.store(in: &observers)
        configuration.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateMinimumSize() }
        }.store(in: &observers)
        flow.$input.removeDuplicates().dropFirst().sink { [weak self] newInput in
            guard let self else { return }
            if !self.notice.isEmpty { self.notice = "" }
            self.invalidateWork()
            self.refreshQueryAnalysis(for: newInput, resetIdentifierSelection: true)
        }.store(in: &observers)
        flow.$source.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.invalidateWork()
            Task { @MainActor [weak self] in self?.updateMinimumSize() }
        }.store(in: &observers)
        flow.$target.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.invalidateWork()
            Task { @MainActor [weak self] in self?.updateMinimumSize() }
        }.store(in: &observers)
        Localization.shared.$languageCode.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.panel?.title = self.windowTitle
                self.updateMinimumSize()
            }
        }.store(in: &observers)
    }
    /// Every visible engine icon must fit beside the language and Translate controls at the smallest window width.
    private func updateMinimumSize() {
        guard let panel else { return }
        // Match the native callout labels, capsule padding, chevrons and fixed controls.
        // A constant Chinese width truncates Translate after switching to English.
        let font = NSFont.preferredFont(forTextStyle: .callout)
        func textWidth(_ value: String) -> CGFloat { (L(value) as NSString).size(withAttributes: [.font: font]).width }
        func languageWidth(_ code: String) -> CGFloat {
            textWidth(TranslationWorkspaceView.languages.first { $0.0 == code }?.1 ?? code) + 20 + 4 + 9
        }
        let count = max(1, configuration.visibleEngines.count)
        let engines = CGFloat(count) * Design.iconButton + CGFloat(count - 1) * 6 + 8
        let left = languageWidth(flow.source) + Design.iconButton + languageWidth(flow.target) + 16
        let right = textWidth("翻译") + 32
        let centered = engines + max(left, right) * 2 + Design.Space.m * 2 + 24
        let width = ceil(max(CGFloat(468 + 34 * count), centered))
        panel.minSize = NSSize(width: width, height: 420)
        if panel.contentLayoutRect.width < width {
            isProgrammaticMove = true
            defer { isProgrammaticMove = false }
            panel.setContentSize(NSSize(width: width, height: panel.contentLayoutRect.height))
        }
    }
    var displayedEngines: [TranslationEngineChoice] {
        configuration.visibleEngines(
            forDetailedWord: shouldUseDetailedWordMode && flow.viewMode == .detailed,
            preserving: selectedEngine
        )
    }
    func setSelectedEngineWithoutSubmitting(_ engine: TranslationEngineChoice) {
        guard configuration.availableEngines.contains(engine) else { return }
        selectedEngine = engine
    }
    func setViewMode(_ mode: TranslationOutputDisplayMode) {
        guard flow.viewMode != mode else { return }
        flow.viewMode = mode
        switch mode {
        case .detailed:
            if configuration.hideNonDetailedEngines && !configuration.supportsDetailedWord(selectedEngine) {
                lastPlainEngine = selectedEngine
                let preferred = lastDetailedEngine.flatMap {
                    configuration.availableEngines.contains($0) && configuration.supportsDetailedWord($0) ? $0 : nil
                } ?? configuration.availableEngines.first(where: { configuration.supportsDetailedWord($0) })
                if let preferred {
                    select(preferred)
                    return
                }
            }
            if shouldUseDetailedWordMode, flow.dictionaryEntry == nil, flow.hasTranslatableContent, flow.phase == .idle {
                startSubmission()
            }
        case .plain:
            if configuration.supportsDetailedWord(selectedEngine) {
                lastDetailedEngine = selectedEngine
            }
            if let plainEngine = lastPlainEngine,
               plainEngine != selectedEngine,
               configuration.availableEngines.contains(plainEngine) {
                select(plainEngine)
            }
        }
    }
    /// Picks another engine from the icon row; existing source text is translated right away.
    func select(_ engine: TranslationEngineChoice) {
        guard flow.phase != .recognizing, configuration.availableEngines.contains(engine) else { return }
        if flow.viewMode == .detailed, configuration.supportsDetailedWord(engine) {
            lastDetailedEngine = engine
        } else if flow.viewMode == .plain {
            lastPlainEngine = configuration.supportsDetailedWord(engine) ? nil : engine
        }
        let changed = selectedEngine != engine
        if changed {
            // Invalidate the old host and clear the previous engine's translation
            // before scheduling the replacement task, so the output box starts empty.
            cancel(); flow.clearOutput()
        }
        selectedEngine = engine
        if !flow.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, changed || flow.phase != .translating {
            startSubmission()
        }
    }
    var panelFrame: NSRect? {
        guard isPresented, let panel else { return nil }
        return panel.frame
    }

    var panelLevel: NSWindow.Level? {
        panel?.level
    }

    func togglePin() {
        isPinned.toggle()
    }

    func restoreIfPinned() {
        guard isPresented, isPinned, let panel else { return }
        panel.orderFrontRegardless()
    }

    func setInputHeight(_ height: CGFloat, maxHeight: CGFloat) {
        hasCustomInputHeight = true
        inputHeight = min(max(height, Self.minInputHeight), max(Self.minInputHeight, maxHeight))
    }

    func resetInputHeight() {
        hasCustomInputHeight = false
        inputHeight = Self.defaultInputHeight
    }

    private func ensurePanel(size: NSSize = NSSize(width: 580, height: 600)) -> (panel: NSPanel, created: Bool) {
        if let panel {
            return (panel, false)
        }
        let created = FloatingWindow.makePanel(
            title: windowTitle,
            size: size,
            delegate: self,
            rootView: TranslationWorkspaceView(controller: self, flow: flow, configuration: configuration),
            canHide: { [weak self] in self?.preparingResources != true && self?.isPinned != true },
            onHide: { [weak self] in self?.close() }
        )
        created.panel.isMovable = true
        created.panel.isMovableByWindowBackground = true
        created.panel.acceptsMouseMovedEvents = true
        panel = created.panel; backing = created.backing; dismissal = created.dismissal
        applyPinState()
        return (created.panel, true)
    }

    private func applyPinState() {
        guard let panel else { return }
        panel.isFloatingPanel = true
        panel.level = isPinned ? FloatingImagePanel.pinnedLevel : .floating
        panel.collectionBehavior = isPinned
            ? FloatingImagePanel.persistentCollectionBehavior
            : [.moveToActiveSpace, .fullScreenAuxiliary]
        if isPresented && isPinned {
            panel.orderFrontRegardless()
        }
    }

    func present(text: String = "", image: RasterImage? = nil, decoded: CGImage? = nil, sourceImage: RasterImage? = nil, autoSubmit: Bool = false) {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        cancel(); notice = ""; accessibilityNotice = false; selectedEngine = configuration.engine
        lastPlainEngine = nil; flow.viewMode = .detailed
        flow.clearHistory()
        if !hasCustomInputHeight { inputHeight = Self.defaultInputHeight }
        if let image { lastSourceImage = image }
        else if let sourceImage { lastSourceImage = sourceImage }
        else if !text.isEmpty { lastSourceImage = nil }
        if image == nil, !text.isEmpty { flow.input = text; flow.clearOutput() }
        let (activePanel, createdNewPanel) = ensurePanel()
        updateMinimumSize()
        if createdNewPanel {
            isProgrammaticMove = true
            if let saved = savedPanelFrame {
                let visible = SelectionPopoverGeometry.targetScreenVisibleFrame(anchorRect: nil, mousePoint: NSPoint(x: saved.midX, y: saved.midY))
                let size = NSSize(width: max(activePanel.minSize.width, saved.width), height: max(activePanel.minSize.height, saved.height))
                let clampedX = min(max(saved.origin.x, visible.minX), max(visible.minX, visible.maxX - size.width))
                let clampedY = min(max(saved.origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
                activePanel.setFrame(NSRect(origin: NSPoint(x: clampedX, y: clampedY), size: size), display: false)
            } else {
                activePanel.center()
            }
            isProgrammaticMove = false
        }
        applyPinState()
        presentWindow(activePanel)
        if let image { beginImageInput(image, decoded: decoded) }
        else if autoSubmit, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { startSubmission() }
    }

    func presentSelection(text: String, anchorRect: CGRect?, mousePoint: CGPoint, accessibilityNotice: Bool = false) {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        let wasVisible = isPresented
        let analysis = WordQueryAnalyzer.analyze(text, splitIdentifiers: configuration.splitCodeIdentifiers)
        let wantsDetailed = configuration.detailedWordEnabled && analysis.isWordOrPhrase
        cancel(); notice = ""; flow.clearHistory()
        flow.viewMode = .detailed
        if !text.isEmpty { lastSourceImage = nil }
        if !wasVisible {
            selectedEngine = configuration.engine
            lastPlainEngine = nil
        }
        if wantsDetailed,
           configuration.hideNonDetailedEngines,
           !configuration.supportsDetailedWord(selectedEngine),
           let preferred = configuration.availableEngines.first(where: { configuration.supportsDetailedWord($0) }) {
            lastPlainEngine = selectedEngine
            setSelectedEngineWithoutSubmitting(preferred)
        }
        if !hasCustomInputHeight {
            inputHeight = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? Self.defaultInputHeight
                : Self.compactInputHeight
        }
        if accessibilityNotice {
            flow.input = ""
            flow.clearOutput()
            showAccessibilityNotice()
        } else {
            clearAccessibilityNotice()
            flow.input = text
            flow.clearOutput()
        }

        let (activePanel, _) = ensurePanel()
        updateMinimumSize()
        if !wasVisible || !isPinned {
            let targetSize = CGSize(
                width: max(activePanel.minSize.width, 520),
                height: max(activePanel.minSize.height, wantsDetailed ? 560 : 480)
            )
            let visibleFrame = SelectionPopoverGeometry.targetScreenVisibleFrame(anchorRect: anchorRect, mousePoint: mousePoint)
            let origin = SelectionPopoverGeometry.popoverOrigin(
                anchorRect: anchorRect,
                mousePoint: mousePoint,
                popoverSize: targetSize,
                visibleFrame: visibleFrame
            )
            isProgrammaticMove = true
            activePanel.setFrame(NSRect(origin: origin, size: targetSize), display: true)
            isProgrammaticMove = false
        }
        applyPinState()
        if wasVisible && isPinned {
            activePanel.orderFrontRegardless()
        } else {
            presentWindow(activePanel)
        }
        if !accessibilityNotice, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            startSubmission()
        }
    }
    func openOCR() {
        if let lastSourceImage {
            onOpenOCR?(lastSourceImage)
            close()
        } else {
            close()
            onCaptureOCR?()
        }
    }
    func handleDroppedImage(from url: URL) {
        guard let data = OCRController.readBoundedImageFile(from: url) else { return }
        onOpenImageDataInOCR?(data)
    }
    func handleDroppedImageData(_ data: Data) {
        onOpenImageDataInOCR?(data)
    }
    func showAccessibilityNotice() { accessibilityNotice = true }
    func clearAccessibilityNotice() { if accessibilityNotice { accessibilityNotice = false } }
    func refreshAccessibilityNotice() {
        if accessibilityNotice && AccessibilitySelectedText.isTrusted { accessibilityNotice = false }
    }
    func openAccessibilitySettings() { AccessibilitySelectedText.openSettings() }
    @discardableResult func beginImageInput(_ image: RasterImage, decoded: CGImage? = nil) -> Task<Void, Never> {
        cancel(); notice = ""
        lastSourceImage = image
        let id = flow.beginRecognition()
        let task = Task { [weak self, recognizer] in
            guard !Task.isCancelled else { return }
            do {
                let result: String
                if let decoded {
                    guard decoded.width == image.width, decoded.height == image.height else { throw FeatureIssue.invalidInput("无法读取截图。") }
                    result = try await recognizer.recognize(image, decoded: decoded)
                } else { result = try await recognizer.recognize(image) }
                guard !Task.isCancelled else { return }
                self?.flow.finishRecognition(id, text: result)
            }
            catch {
                if !Task.isCancelled {
                    self?.flow.failRecognition(id, tooLong: (error as? FeatureIssue) == .invalidInput("识别文字过长。"))
                }
            }
        }
        recognitionTask = task
        return task
    }
    func close() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        cancel()
        isPinned = false
        panel?.orderOut(nil)
        let delay = idleReleaseDelay
        idleReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.releaseDormantResources()
        }
    }

    func releaseDormantResources() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        guard !isPresented, !preparingResources,
              requestTask == nil, recognitionTask == nil, phraseTask == nil, enrichmentTask == nil else {
            return
        }
        if let panel {
            savedPanelFrame = panel.frame
        }
        if let dismissal {
            NotificationCenter.default.removeObserver(dismissal)
            self.dismissal = nil
        }
        backing?.detach()
        backing = nil
        if let panel {
            panel.delegate = nil
            panel.contentView = nil
            panel.close()
            self.panel = nil
        }
        lastSourceImage = nil
        flow.clearHistory()
        identifierPhraseOutput = nil
        MemoryReclaimer.reclaimDeferred()
    }
    var isPresented: Bool { panel?.isVisible == true }
    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        guard !isProgrammaticMove, isPresented, !isPinned else { return }
        isPinned = true
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        close()
    }
    func cancel() {
        let wasRecognizing = flow.phase == .recognizing
        invalidateWork(); flow.cancel()
        if wasRecognizing { notice = "已取消截图文字识别；已有原文和译文已保留。" }
    }
    private func invalidateWork() {
        if retryContext != nil { retryContext = nil }
        requestTask?.cancel(); requestTask = nil; phraseTask?.cancel(); phraseTask = nil; recognitionTask?.cancel(); recognitionTask = nil; enrichmentTask?.cancel(); enrichmentTask = nil
        // Runs per keystroke; unchanged values are not reassigned so the window is not redrawn for nothing.
        if systemWork != nil { systemWork = nil }
        if systemPhraseWork != nil { systemPhraseWork = nil }
        if preparingResources { preparingResources = false }
        if needsSystemLanguageSettings { needsSystemLanguageSettings = false }
        speech.stop()
        if speakingSource != nil { speakingSource = nil }
        if speakingIdentifier != nil { speakingIdentifier = nil }
    }

    var effectiveQueryText: String {
        if !useOriginalIdentifier,
           let split = queryAnalysis.identifierSplit,
           let token = activeIdentifierToken ?? split.tokens.first {
            return token
        }
        if queryAnalysis.isWordOrPhrase, !queryAnalysis.normalizedTerm.isEmpty {
            return queryAnalysis.normalizedTerm
        }
        return flow.input
    }

    var shouldUseDetailedWordMode: Bool {
        configuration.detailedWordEnabled && queryAnalysis.isWordOrPhrase && !effectiveQueryText.isEmpty
    }

    private func refreshQueryAnalysis(for text: String? = nil, resetIdentifierSelection: Bool) {
        let sourceText = text ?? flow.input
        let next = WordQueryAnalyzer.analyze(sourceText, splitIdentifiers: configuration.splitCodeIdentifiers)
        queryAnalysis = next
        if let split = next.identifierSplit {
            if resetIdentifierSelection || activeIdentifierToken == nil || !split.tokens.contains(activeIdentifierToken ?? "") {
                activeIdentifierToken = split.tokens.first
                useOriginalIdentifier = false
            }
        } else {
            activeIdentifierToken = nil
            useOriginalIdentifier = false
            identifierPhraseOutput = nil
        }
    }

    func selectIdentifierToken(_ token: String) {
        guard let split = queryAnalysis.identifierSplit, split.tokens.contains(token) else { return }
        useOriginalIdentifier = false
        activeIdentifierToken = token
        suppressAutoSpeakOnce = true
        startSubmission()
    }

    func toggleOriginalIdentifier() {
        guard queryAnalysis.identifierSplit != nil else { return }
        useOriginalIdentifier.toggle()
        suppressAutoSpeakOnce = true
        startSubmission()
    }

    func lookupRelatedTerm(_ term: String) {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.caseInsensitiveCompare(effectiveQueryText) != .orderedSame else { return }
        let current = effectiveQueryText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty { flow.pushHistory(current) }
        suppressAutoSpeakOnce = false
        flow.viewMode = .detailed
        flow.input = cleaned
        startSubmission()
    }

    func goBackInHistory() {
        guard let targetTerm = flow.popBack(currentTerm: effectiveQueryText) else { return }
        suppressAutoSpeakOnce = true
        flow.input = targetTerm
        startSubmission()
    }

    func goForwardInHistory() {
        guard let targetTerm = flow.popForward(currentTerm: effectiveQueryText) else { return }
        suppressAutoSpeakOnce = true
        flow.input = targetTerm
        startSubmission()
    }

    func copyFullEntry() {
        if let entry = flow.dictionaryEntry {
            copy(entry.formattedMarkdown())
        } else {
            copy(flow.output)
        }
    }

    func openInSystemDictionary() {
        let term = flow.dictionaryEntry?.headword ?? effectiveQueryText
        guard let url = AppleLocalDictionaryService.systemDictionaryURL(for: term) else { return }
        NSWorkspace.shared.open(url)
    }

    /// The submission started by the Translate button or an engine icon, so callers and tests can wait for it.
    var submissionTask: Task<Void, Never>? { requestTask }
    /// The image action is independently awaitable; preparing history pixels does not finish OCR.
    var imageInputTask: Task<Void, Never>? { recognitionTask }
    /// A failed submission can be retried only while its text, language pair, engine and configuration still match.
    /// OCR failures and invalid input are not replayed as unrelated translation requests.
    var canRetrySubmission: Bool {
        guard let retryContext, case .failed = flow.phase else { return false }
        let work = retryContext.work
        return retryContext.configurationRevision == configuration.revision && work.text == effectiveQueryText
            && work.source == flow.source && work.target == flow.target && work.engine == selectedEngine
            && configuration.availableEngines.contains(work.engine)
    }
    func retrySubmission() {
        guard canRetrySubmission else { return }
        // Consume synchronously; a second click cannot enqueue another retry or replay a stale preview.
        cancel()
        startSubmission()
    }
    private func failSubmission(_ work: TranslationWork, message: String) {
        guard flow.isCurrent(work) else { return }
        retryContext = RetryContext(work: work, configurationRevision: configuration.revision)
        flow.fail(work, message: message)
    }
    func startSubmission() {
        guard flow.phase != .recognizing else { return }
        requestTask?.cancel()
        requestTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.submit()
        }
    }
    func submit() async {
        guard !Task.isCancelled, flow.phase != .recognizing else { return }
        if retryContext != nil { retryContext = nil }
        systemWork = nil; systemPhraseWork = nil; enrichmentTask?.cancel(); enrichmentTask = nil; preparingResources = false; needsSystemLanguageSettings = false; notice = ""
        refreshQueryAnalysis(resetIdentifierSelection: false)
        let detailedMode = shouldUseDetailedWordMode && flow.viewMode == .detailed
        let queryText = effectiveQueryText
        guard let work = flow.begin(engine: selectedEngine, overrideText: queryText, detailedWord: detailedMode) else { return }

        startIdentifierPhraseTranslationIfNeeded(engine: work.engine, source: work.resolvedSource ?? work.source, target: work.target)

        if work.engine != .system {
            do {
                guard let action = work.engine.translateAction else { return }
                let useRemoteDetailed = detailedMode && ((work.engine == .google) || (work.engine == .ai && configuration.aiDetailedWordEnabled))
                let request = try configuration.makeRequest(action, content: work.text, source: work.source, target: work.target, detailedWord: useRemoteDetailed)
                await performSend(request, work: work)
            } catch {
                // A local endpoint/model/credential validation error requires configuration changes,
                // rather than replaying the unchanged request from the error row.
                flow.fail(work, message: TranslationAIFailure.safeMessage(error))
            }
            return
        }
        do {
            let resource = try await availability.status(text: work.text, source: work.resolvedSource ?? "auto", target: work.target)
            guard flow.isCurrent(work), !Task.isCancelled else { return }
            switch resource {
            case .installed: systemWork = work
            case .downloadable:
                flow.requireResource(work)
            case .unsupported:
                if detailedMode, configuration.preferLocalDictionary,
                   let localEntry = await lookupLocalDictionary(term: work.text, source: work.resolvedSource, target: work.target),
                   flow.isCurrent(work), !Task.isCancelled {
                    let summary = localEntry.summaryTranslation.isEmpty ? (localEntry.rawSystemDefinition ?? work.text) : localEntry.summaryTranslation
                    flow.complete(work, text: summary, dictionary: localEntry)
                    autoSpeakIfNeeded(for: localEntry.headword)
                } else {
                    flow.fail(work, message: "系统暂不支持此语言对；可更换语言或明确选择 AI。")
                }
            }
        } catch TranslationResourceCheckError.unableToIdentifyLanguage {
            failSubmission(work, message: "无法识别原文语言，请选择明确的原文语言后重试。")
        } catch { failSubmission(work, message: "无法检查系统语言资源，请稍后重试。") }
    }
    func prepareLanguages() {
        guard let work = flow.active, flow.phase == .resourceRequired else { return }
        guard work.resolvedSource != nil else { notice = "无法识别原文语言，请选择明确的原文语言后重新提交。"; return }
        needsSystemLanguageSettings = false
        preparingResources = true; flow.startConfirmed(work); systemWork = work
    }
    /// Opens Translation settings, where language packs can be checked and downloaded ahead of time.
    func openLanguageSettings() {
        let source = flow.source == "auto" ? flow.detectedLanguage : flow.source
        let pair = source.map { TranslationLanguagePackPair(source: $0, target: flow.target) }
        onOpenSettings?(pair)
    }
    func openSystemLanguageSettings() {
        TranslationSystemResources.openSystemLanguageSettings()
    }
    func finishSystem(_ work: TranslationWork, text: String) {
        guard flow.isCurrent(work), systemWork == work else { return }
        systemWork = nil; preparingResources = false; needsSystemLanguageSettings = false
        var finalEntry: WordDictionaryEntry?
        if work.detailedWord, configuration.preferLocalDictionary,
           let local = localDictionary.lookup(work.text, sourceLanguage: work.resolvedSource, targetLanguage: work.target) {
            finalEntry = WordDictionaryEntry(
                headword: local.headword,
                sourceKind: local.sourceKind,
                dictionaryLabel: local.dictionaryLabel,
                tags: local.tags,
                phonetics: local.phonetics,
                summaryTranslation: text.isEmpty ? local.summaryTranslation : text,
                definitions: local.definitions,
                inflections: local.inflections,
                collocations: local.collocations,
                examples: local.examples,
                synonyms: local.synonyms,
                antonyms: local.antonyms,
                etymology: local.etymology,
                rawSystemDefinition: local.rawSystemDefinition
            )
        }
        flow.complete(work, text: text, dictionary: finalEntry)
        if work.detailedWord { autoSpeakIfNeeded(for: finalEntry?.headword ?? work.text) }
    }
    func finishSystemPhrase(_ work: TranslationWork, text: String) {
        guard systemPhraseWork == work else { return }
        systemPhraseWork = nil
        identifierPhraseOutput = text
    }
    func failSystemPhrase(_ work: TranslationWork) {
        guard systemPhraseWork == work else { return }
        systemPhraseWork = nil
    }
    func failSystem(_ work: TranslationWork, reason: TranslationSystemSessionFailure = .unavailable) {
        guard flow.isCurrent(work), systemWork == work else { return }
        let wasPreparing = preparingResources
        systemWork = nil; preparingResources = false
        if !wasPreparing && reason == .notInstalled {
            flow.requireResource(work)
            return
        }
        needsSystemLanguageSettings = reason == .notInstalled
        failSubmission(work, message: reason.message(unavailable: "系统翻译未完成。请检查语言资源后重试，或更换语言。"))
    }
    private func performSend(_ request: TranslationAIRequest, work: TranslationWork) async {
        guard !Task.isCancelled, work.engine != .system,
              request.settings == configuration.settings(for: work.engine), work.text == request.content else { return }
        do {
            let result = try await configuration.client.perform(request)
            guard !Task.isCancelled, request.settings == configuration.settings(for: work.engine), flow.isCurrent(work) else { return }
            let resultText: String
            var remoteEntry: WordDictionaryEntry?
            switch result {
            case .text(let text):
                resultText = text
            case .detailed(let text, let entry):
                resultText = text
                remoteEntry = entry
            case .models, .connected:
                throw TranslationAIFailure.malformed
            }

            guard !Task.isCancelled, flow.isCurrent(work) else { return }
            flow.complete(work, text: resultText, dictionary: remoteEntry)
            if work.detailedWord { autoSpeakIfNeeded(for: remoteEntry?.headword ?? work.text) }

            if work.detailedWord, configuration.preferLocalDictionary {
                enrichmentTask?.cancel()
                let baseRemote = remoteEntry
                enrichmentTask = Task { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    guard let localEntry = await self.lookupLocalDictionary(term: work.text, source: work.resolvedSource, target: work.target),
                          !Task.isCancelled else { return }
                    let finalEntry: WordDictionaryEntry
                    if let remote = baseRemote {
                        finalEntry = remote.merged(with: localEntry)
                    } else {
                        finalEntry = WordDictionaryEntry(
                            headword: localEntry.headword,
                            sourceKind: localEntry.sourceKind,
                            dictionaryLabel: localEntry.dictionaryLabel,
                            tags: localEntry.tags,
                            phonetics: localEntry.phonetics,
                            summaryTranslation: resultText,
                            definitions: localEntry.definitions,
                            inflections: localEntry.inflections,
                            collocations: localEntry.collocations,
                            examples: localEntry.examples,
                            synonyms: localEntry.synonyms,
                            antonyms: localEntry.antonyms,
                            etymology: localEntry.etymology,
                            rawSystemDefinition: localEntry.rawSystemDefinition
                        )
                    }
                    self.flow.enrichCompleted(work, dictionary: finalEntry)
                }
            }
        } catch { failSubmission(work, message: TranslationAIFailure.safeMessage(error)) }
    }

    private func startIdentifierPhraseTranslationIfNeeded(engine: TranslationEngineChoice, source: String, target: String) {
        phraseTask?.cancel()
        phraseTask = nil
        systemPhraseWork = nil
        guard configuration.detailedWordEnabled,
              !useOriginalIdentifier,
              let split = queryAnalysis.identifierSplit else {
            identifierPhraseOutput = nil
            return
        }
        let phrase = split.joinedPhrase
        if engine == .system {
            let phraseWork = TranslationWork(id: UUID(), text: phrase, source: source, target: target, engine: .system)
            phraseTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                let status = try? await self.availability.status(text: phrase, source: source, target: target)
                guard !Task.isCancelled, status == .installed else { return }
                self.systemPhraseWork = phraseWork
            }
            return
        }
        guard let action = engine.translateAction,
              let request = try? configuration.makeRequest(action, content: phrase, source: source, target: target, detailedWord: false) else {
            return
        }
        phraseTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if let result = try? await self.configuration.client.perform(request),
               !Task.isCancelled,
               self.queryAnalysis.identifierSplit == split {
                switch result {
                case .text(let text), .detailed(let text, _):
                    self.identifierPhraseOutput = text
                case .models, .connected:
                    break
                }
            }
        }
    }

    private func lookupLocalDictionary(term: String, source: String?, target: String) async -> WordDictionaryEntry? {
        let service = localDictionary
        return await Task.detached(priority: .userInitiated) {
            service.lookup(term, sourceLanguage: source, targetLanguage: target)
        }.value
    }

    private func autoSpeakIfNeeded(for term: String) {
        let shouldSuppress = suppressAutoSpeakOnce
        suppressAutoSpeakOnce = false
        guard !shouldSuppress,
              let language = configuration.wordAutoSpeak.speechLanguage,
              !term.isEmpty else { return }
        try? speech.speak(term, language: language)
        speakingSource = true
        speakingIdentifier = nil
    }

    func clearOutput() { cancel(); flow.clearOutput() }
    func copy(_ text: String) {
        notice = writer.copyText(text).textCopyNotice
    }
    /// Starts reading a box aloud, or stops if that box is already being read.
    func toggleSpeaking(_ text: String, language: String, source: Bool) {
        if speakingSource == source { stopSpeaking(); return }
        do {
            try speech.speak(text, language: language)
            speakingSource = source
            speakingIdentifier = nil
            notice = ""
        } catch {
            speakingSource = nil
            speakingIdentifier = nil
            notice = (error as? FeatureIssue)?.localizedDescription ?? "朗读无法开始，请检查本机语音资源。"
        }
    }
    func speakSnippet(_ text: String, language: String, id: String) {
        if speakingIdentifier == id { stopSpeaking(); return }
        do {
            try speech.speak(text, language: language)
            speakingSource = nil
            speakingIdentifier = id
            notice = ""
        } catch {
            speakingSource = nil
            speakingIdentifier = nil
            notice = (error as? FeatureIssue)?.localizedDescription ?? "朗读无法开始，请检查本机语音资源。"
        }
    }
    func stopSpeaking() { speech.stop(); speakingSource = nil; speakingIdentifier = nil }
}
