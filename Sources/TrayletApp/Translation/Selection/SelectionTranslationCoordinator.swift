import AppKit
import Combine

@MainActor final class SelectionTranslationCoordinator {
    let configuration: TranslationConfiguration
    let translation: TranslationController
    let triggerPill: SelectionTriggerPillController
    let monitor: GlobalSelectionMonitor

    private let passiveReader: PassiveSelectionReader
    private let activeReader: ActiveSelectionReader
    private let writer: any TextOutputWriting
    private let speech: any TranslationSpeaking
    private var observations: Set<AnyCancellable> = []
    private var pendingCapture: SelectionCaptureResult?
    private var pendingMousePoint: CGPoint = .zero
    private var evaluationTask: Task<Void, Never>?

    init(
        configuration: TranslationConfiguration,
        translation: TranslationController,
        copyCapture: ClipboardCopyCapture,
        writer: any TextOutputWriting = SystemClipboardWriter(),
        speech: any TranslationSpeaking = TranslationLocalSpeech()
    ) {
        self.configuration = configuration
        self.translation = translation
        self.writer = writer
        self.speech = speech
        self.passiveReader = PassiveSelectionReader()
        self.activeReader = ActiveSelectionReader(copyCapture: copyCapture)
        self.triggerPill = SelectionTriggerPillController()
        self.monitor = GlobalSelectionMonitor()

        monitor.isPointInsideOwnOverlay = { [weak self] point in
            guard let self else { return false }
            if let pillFrame = self.triggerPill.frame, pillFrame.contains(point) { return true }
            if let windowFrame = self.translation.panelFrame, windowFrame.contains(point) { return true }
            return false
        }

        monitor.hasPendingPresentation = { [weak self] in
            guard let self else { return false }
            return self.triggerPill.isVisible || self.pendingCapture != nil || self.evaluationTask != nil
        }

        monitor.onAction = { [weak self] action in
            self?.handleGestureAction(action)
        }

        triggerPill.onTranslate = { [weak self] in
            self?.openPopoverFromPendingOrActive()
        }
        triggerPill.onSpeak = { [weak self] in
            self?.speakPendingText()
        }
        triggerPill.onCopy = { [weak self] in
            self?.copyPendingText()
        }

        configuration.$selectionTranslationEnabled.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncMonitoring() }
        }.store(in: &observations)

        configuration.$selectionTriggerMode.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncMonitoring() }
        }.store(in: &observations)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.syncMonitoring() }
            }
            .store(in: &observations)

        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.accessibility.api"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncMonitoring()
                    try? await Task.sleep(for: .milliseconds(250))
                    self?.syncMonitoring()
                }
            }
            .store(in: &observations)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.syncMonitoring() }
            }
            .store(in: &observations)
    }

    func start() {
        syncMonitoring()
    }

    func syncMonitoring() {
        monitor.update(
            enabled: configuration.selectionTranslationEnabled,
            triggerMode: configuration.selectionTriggerMode
        )
        if !configuration.selectionTranslationEnabled || configuration.selectionTriggerMode == .shortcutOnly {
            evaluationTask?.cancel()
            evaluationTask = nil
            triggerPill.hide()
            pendingCapture = nil
        }
    }

    func hideTriggerPill() {
        triggerPill.hide()
    }

    func restoreFloatingPanels() {
        translation.restoreIfPinned()
    }

    func shutdown() {
        evaluationTask?.cancel()
        evaluationTask = nil
        monitor.stop()
        triggerPill.shutdown()
        speech.stop()
    }

    private func handleGestureAction(_ action: SelectionGestureAction) {
        switch action {
        case .dismissPendingIcon:
            evaluationTask?.cancel()
            evaluationTask = nil
            triggerPill.hide()
            pendingCapture = nil
        case .evaluateIcon(let mouseLocation):
            evaluationTask?.cancel()
            evaluationTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(70))
                guard !Task.isCancelled, let self, self.configuration.selectionTranslationEnabled else { return }
                var capture = self.passiveReader.capture(excludedBundleIDs: self.configuration.selectionExcludedApplications)
                if capture == nil {
                    try? await Task.sleep(for: .milliseconds(90))
                    guard !Task.isCancelled, self.configuration.selectionTranslationEnabled else { return }
                    capture = self.passiveReader.capture(excludedBundleIDs: self.configuration.selectionExcludedApplications)
                }
                guard let capture else {
                    self.triggerPill.hide()
                    self.pendingCapture = nil
                    return
                }
                self.pendingCapture = capture
                self.pendingMousePoint = mouseLocation
                if self.translation.isPresented && self.translation.isPinned {
                    self.translation.presentSelection(text: capture.text, anchorRect: capture.anchorRect, mousePoint: mouseLocation)
                    return
                }
                self.triggerPill.show(
                    text: capture.text,
                    anchorRect: capture.anchorRect,
                    mousePoint: mouseLocation,
                    interaction: self.configuration.selectionIconInteraction
                )
            }
        case .evaluateDirectPopover(let mouseLocation):
            evaluationTask?.cancel()
            evaluationTask = nil
            triggerPill.hide()
            if let capture = passiveReader.capture(excludedBundleIDs: configuration.selectionExcludedApplications) {
                translation.presentSelection(text: capture.text, anchorRect: capture.anchorRect, mousePoint: mouseLocation)
                return
            }
            if let fallback = activeReader.capture(allowClipboardFallback: configuration.selectionForceCopyFallback),
               let bundleID = fallback.bundleIdentifier,
               !configuration.selectionExcludedApplications.contains(bundleID) {
                translation.presentSelection(text: fallback.text, anchorRect: fallback.anchorRect, mousePoint: mouseLocation)
            }
        }
    }

    private func openPopoverFromPendingOrActive() {
        if let pendingCapture {
            translation.presentSelection(text: pendingCapture.text, anchorRect: pendingCapture.anchorRect, mousePoint: pendingMousePoint)
            self.pendingCapture = nil
            return
        }
        if let capture = activeReader.capture(allowClipboardFallback: configuration.selectionForceCopyFallback) {
            translation.presentSelection(text: capture.text, anchorRect: capture.anchorRect, mousePoint: pendingMousePoint)
        }
    }

    private func speakPendingText() {
        guard let text = pendingCapture?.text, !text.isEmpty else { return }
        let lang = TranslationLanguageDetector.sample(text).flatMap(TranslationLanguageDetector.detectOrInfer) ?? "en-US"
        try? speech.speak(text, language: lang)
    }

    private func copyPendingText() {
        guard let text = pendingCapture?.text, !text.isEmpty else { return }
        _ = writer.copyText(text)
    }
}
