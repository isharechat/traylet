import AppKit
import SwiftUI
import Combine
import ImageIO
import UniformTypeIdentifiers
import VisionKit
import TrayletCore

struct LiveTextAnalysis: Equatable {
    let id: UUID
    let platformAnalysis: ImageAnalysis?

    init(_ platformAnalysis: ImageAnalysis) {
        self.id = UUID()
        self.platformAnalysis = platformAnalysis
    }

    init(testingID: UUID) {
        self.id = testingID
        self.platformAnalysis = nil
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.platformAnalysis === rhs.platformAnalysis
    }
}

protocol LiveTextAnalyzing: Sendable {
    var isSupported: Bool { get }
    @MainActor func analyze(cgImage: CGImage?, nsImage: NSImage?) async throws -> LiveTextAnalysis?
}

struct VisionKitLiveTextAnalyzer: LiveTextAnalyzing {
    var isSupported: Bool { ImageAnalyzer.isSupported }

    @MainActor func analyze(cgImage: CGImage?, nsImage: NSImage?) async throws -> LiveTextAnalysis? {
        guard isSupported else { return nil }
        let analyzer = ImageAnalyzer()
        let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
        let analysis: ImageAnalysis
        if let cgImage {
            analysis = try await analyzer.analyze(cgImage, orientation: .up, configuration: configuration)
        } else if let nsImage {
            analysis = try await analyzer.analyze(nsImage, orientation: .up, configuration: configuration)
        } else {
            return nil
        }
        return LiveTextAnalysis(analysis)
    }
}

@MainActor final class OCRController: NSObject, ObservableObject, NSWindowDelegate {
    let configuration: OCRConfiguration
    @Published private(set) var image: RasterImage?
    @Published private(set) var previewImage: NSImage?
    @Published private(set) var liveTextImageID = UUID()
    @Published private(set) var liveTextAnalysis: LiveTextAnalysis?
    @Published var text = ""
    @Published private(set) var rawText = ""
    @Published var selectedEngine: OCREngineChoice
    @Published var selectedPreset: OCRAIPreset
    @Published private(set) var phase: OCRPhase = .idle
    @Published private(set) var notice = ""
    @Published var showsPreview = true
    @Published private(set) var speaking = false
    @Published var zoom: ClipboardImageZoom = .fit
    @Published var previewRatio: CGFloat = Design.Layout.ocrPreviewRatio

    var onTranslate: ((String, RasterImage?) -> Void)?
    var onRecapture: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    var windowTitle: String { L("OCR 识别") }
    var isPresented: Bool { panel?.isVisible == true }
    var windowLevel: NSWindow.Level? { panel?.level }
    var hasBuiltPanelForTesting: Bool { panel != nil }
    var idleReleaseDelay: Duration = .seconds(10)
    private(set) var isChoosingImage = false
    var recognitionTaskHandle: Task<Void, Never>? { recognitionTask }
    var liveTextTaskHandle: Task<Void, Never>? { liveTextTask }

    var logicalImageSize: CGSize {
        let scale = max(1.0, panel?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        if let image {
            return CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        }
        return previewImage?.size ?? .zero
    }

    private let visionRecognizer: any TranslationRecognizing
    private let aiRecognizer: any OCRAIRecognizing
    private let liveTextAnalyzer: any LiveTextAnalyzing
    private let writer: any TextOutputWriting
    private let speech: any TranslationSpeaking
    private let presentWindow: (NSPanel) -> Void
    private let chooseImageFile: @MainActor (NSPanel?, @escaping @MainActor (URL?) -> Void) -> Void
    private var panel: NSPanel?
    private var backing: GlassWindowBacking?
    private var dismissal: NSObjectProtocol?
    private var recognitionTask: Task<Void, Never>?
    private var liveTextTask: Task<Void, Never>?
    private var idleReleaseTask: Task<Void, Never>?
    private var operationID: UUID?
    private var decodedImage: CGImage?
    private var observers: Set<AnyCancellable> = []

    init(
        configuration: OCRConfiguration = OCRConfiguration(),
        visionRecognizer: any TranslationRecognizing = TranslationVisionOCR(),
        aiRecognizer: any OCRAIRecognizing = OCROpenAIClient(),
        writer: any TextOutputWriting = SystemClipboardWriter(),
        speech: any TranslationSpeaking = TranslationLocalSpeech(),
        liveTextAnalyzer: any LiveTextAnalyzing = VisionKitLiveTextAnalyzer(),
        presentWindow: @escaping (NSPanel) -> Void = { FloatingWindow.presentPanel($0) },
        chooseImageFile: @escaping @MainActor (NSPanel?, @escaping @MainActor (URL?) -> Void) -> Void = OCRController.presentImageOpenPanel
    ) {
        self.configuration = configuration
        self.selectedEngine = configuration.defaultEngine
        self.selectedPreset = configuration.preset
        self.visionRecognizer = visionRecognizer
        self.aiRecognizer = aiRecognizer
        self.liveTextAnalyzer = liveTextAnalyzer
        self.writer = writer
        self.speech = speech
        self.presentWindow = presentWindow
        self.chooseImageFile = chooseImageFile
        super.init()

        self.speech.onFinish = { [weak self] in self?.speaking = false }
        Localization.shared.$languageCode.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.panel?.title = self.windowTitle
            }
        }.store(in: &observers)
    }

    func present(
        image: RasterImage? = nil,
        decoded: CGImage? = nil,
        autoRecognize: Bool = true,
        elevatedAboveEditor: Bool = false
    ) {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        ensurePanel()
        if let panel {
            if elevatedAboveEditor {
                panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            } else {
                panel.level = .normal
                panel.collectionBehavior = []
            }
        }
        notice = ""
        if let image {
            setImage(image, decoded: decoded)
            selectedEngine = configuration.defaultEngine
            selectedPreset = configuration.preset
            if autoRecognize {
                recognize()
            } else {
                phase = text.isEmpty ? .idle : .ready
            }
        } else if let existing = self.image, self.previewImage == nil {
            self.previewImage = NSImage(data: existing.pngData)
        }
        if let panel { presentWindow(panel) }
    }

    func setImage(_ image: RasterImage, decoded: CGImage? = nil) {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        cancelLiveTextAnalysis()
        let imageID = UUID()
        self.liveTextImageID = imageID
        self.image = image
        if let decoded, decoded.width == image.width, decoded.height == image.height {
            self.decodedImage = decoded
            self.previewImage = NSImage(cgImage: decoded, size: NSSize(width: image.width, height: image.height))
        } else {
            self.decodedImage = nil
            self.previewImage = NSImage(data: image.pngData)
        }
        self.zoom = .fit
        startLiveTextAnalysis(for: imageID)
    }

    @discardableResult
    func recognize(engine: OCREngineChoice? = nil) -> Task<Void, Never>? {
        if let engine { selectedEngine = engine }
        guard let image else {
            phase = .failed("请先截图或导入图片。")
            return nil
        }
        cancelRecognition()
        notice = ""
        let id = UUID()
        operationID = id
        phase = .recognizing

        let usedEngine = selectedEngine
        let usedPreset = selectedPreset
        let aiSettings = configuration.effectiveSettings
        let prompt = configuration.effectivePrompt(for: usedPreset)
        let shouldMerge = configuration.mergeLineBreaks
        let shouldAutoCopy = configuration.autoCopy
        let decoded = decodedImage

        let task = Task { [weak self, visionRecognizer, aiRecognizer] in
            guard !Task.isCancelled else { return }
            do {
                let result: String
                switch usedEngine {
                case .vision:
                    if let decoded {
                        result = try await visionRecognizer.recognize(image, decoded: decoded)
                    } else {
                        result = try await visionRecognizer.recognize(image)
                    }
                case .ai:
                    let request = OCRAIRequest(settings: aiSettings, imageData: image.pngData, prompt: prompt)
                    result = try await aiRecognizer.recognize(request)
                }
                guard !Task.isCancelled, let self, self.operationID == id else { return }
                self.rawText = result
                self.text = shouldMerge ? OCRTextPostProcessor.mergeLineBreaks(result) : result
                self.phase = .ready
                self.operationID = nil
                self.recognitionTask = nil
                if shouldAutoCopy, !self.text.isEmpty {
                    self.copyText(silent: true)
                }
            } catch {
                guard !Task.isCancelled, let self, self.operationID == id else { return }
                let message = Self.errorMessage(for: error)
                self.phase = .failed(message)
                self.operationID = nil
                self.recognitionTask = nil
            }
        }
        recognitionTask = task
        return task
    }

    func selectEngine(_ engine: OCREngineChoice) {
        let changed = selectedEngine != engine
        selectedEngine = engine
        if changed {
            cancelRecognition()
            stopSpeaking()
            text = ""
            rawText = ""
            notice = ""
            if image != nil {
                recognize(engine: engine)
            } else {
                phase = .idle
            }
        } else if image != nil && phase != .recognizing {
            recognize(engine: engine)
        }
    }

    func selectPreset(_ preset: OCRAIPreset) {
        let changed = selectedPreset != preset
        selectedPreset = preset
        if image != nil && selectedEngine == .ai && changed {
            recognize(engine: .ai)
        }
    }

    func applyMergeLineBreaks() {
        guard !text.isEmpty else { return }
        text = OCRTextPostProcessor.mergeLineBreaks(text)
        notice = "已合并换行。"
    }

    func copyText(silent: Bool = false) {
        guard !text.isEmpty else { return }
        let outcome = writer.copyText(text)
        guard !silent else { return }
        notice = outcome.textCopyNotice
    }

    func clear() {
        cancelRecognition()
        cancelLiveTextAnalysis()
        text = ""
        rawText = ""
        notice = ""
        phase = .idle
        stopSpeaking()
    }

    func toggleSpeaking() {
        if speaking {
            stopSpeaking()
            return
        }
        guard !text.isEmpty else { return }
        do {
            try speech.speak(text, language: "auto")
            speaking = true
            notice = ""
        } catch {
            speaking = false
            notice = (error as? FeatureIssue)?.localizedDescription ?? "朗读无法开始，请检查本机语音资源。"
        }
    }

    func stopSpeaking() {
        speech.stop()
        speaking = false
    }

    func sendToTranslation() {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        let currentText = text
        let currentImage = image
        if let panel, panel.level != .normal {
            panel.level = .normal
            panel.collectionBehavior = []
        }
        onTranslate?(currentText, currentImage)
        close()
    }

    func recapture() {
        onRecapture?()
    }

    func openSettings() {
        onOpenSettings?()
    }

    func chooseImage() {
        guard !isChoosingImage, panel?.attachedSheet == nil else { return }
        isChoosingImage = true
        chooseImageFile(panel) { [weak self] url in
            guard let self else { return }
            self.isChoosingImage = false
            if let panel = self.panel, panel.isVisible {
                self.presentWindow(panel)
            }
            if let url {
                self.importImage(from: url)
            }
        }
    }

    private static func presentImageOpenPanel(for hostPanel: NSPanel?, completion: @escaping @MainActor (URL?) -> Void) {
        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [.png, .jpeg, .tiff, .bmp, .gif, .heic]
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false
        if let hostPanel, hostPanel.isVisible {
            openPanel.beginSheetModal(for: hostPanel) { result in
                completion(result == .OK ? openPanel.url : nil)
            }
        } else {
            if let hostPanel {
                openPanel.level = NSWindow.Level(rawValue: max(openPanel.level.rawValue, hostPanel.level.rawValue + 1))
                openPanel.collectionBehavior = hostPanel.collectionBehavior
            }
            NSApp.activate(ignoringOtherApps: true)
            openPanel.begin { result in
                completion(result == .OK ? openPanel.url : nil)
            }
        }
    }

    static func readBoundedImageFile(from url: URL, maxBytes: Int = 128 * 1_024 * 1_024) -> Data? {
        guard url.isFileURL else { return nil }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile != false else { return nil }
        if let fileSize = values?.fileSize, fileSize > maxBytes { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1),
              !data.isEmpty,
              data.count <= maxBytes else { return nil }
        return data
    }

    func importImage(from url: URL) {
        guard let data = Self.readBoundedImageFile(from: url) else {
            phase = .failed("无法读取所选图片文件。")
            return
        }
        importImageData(data)
    }

    func importImageData(_ data: Data) {
        guard !data.isEmpty, data.count <= 128 * 1_024 * 1_024 else {
            phase = .failed("图片尺寸超出安全限制。")
            return
        }
        if let direct = try? RasterImage(pngData: data) {
            setImage(direct)
            recognize()
            return
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) >= 1 else {
            phase = .failed("不支持的图片格式或文件已损坏。")
            return
        }
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else {
            phase = .failed("图片尺寸超出安全限制。")
            return
        }
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            phase = .failed("不支持的图片格式或文件已损坏。")
            return
        }
        guard let pngData = cgImage.pngData() else {
            phase = .failed("无法转换图片格式。")
            return
        }
        guard let raster = try? RasterImage(pngData: pngData) else {
            phase = .failed("图片尺寸超出安全限制。")
            return
        }
        setImage(raster, decoded: cgImage)
        recognize()
    }

    func cancel() {
        cancelRecognition()
        cancelLiveTextAnalysis()
        stopSpeaking()
    }

    func close() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        isChoosingImage = false
        if let panel {
            if let sheet = panel.attachedSheet {
                panel.endSheet(sheet)
            }
            panel.orderOut(nil)
            panel.level = .normal
            panel.collectionBehavior = []
        }
        cancel()
        decodedImage = nil
        previewImage = nil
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
        guard !isPresented, !isChoosingImage, recognitionTask == nil, liveTextTask == nil else { return }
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
        image = nil
        decodedImage = nil
        previewImage = nil
        liveTextAnalysis = nil
        text = ""
        rawText = ""
        phase = .idle
        notice = ""
        MemoryReclaimer.reclaimDeferred()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        close()
    }

    private func startLiveTextAnalysis(for imageID: UUID) {
        guard liveTextAnalyzer.isSupported else { return }
        let cgImage = decodedImage
        let nsImage = previewImage
        guard cgImage != nil || nsImage != nil else { return }
        let analyzer = liveTextAnalyzer
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = try? await analyzer.analyze(cgImage: cgImage, nsImage: nsImage)
            guard !Task.isCancelled, let self, self.liveTextImageID == imageID else { return }
            self.liveTextAnalysis = result
            self.liveTextTask = nil
        }
        liveTextTask = task
    }

    private func cancelLiveTextAnalysis() {
        liveTextTask?.cancel()
        liveTextTask = nil
        liveTextAnalysis = nil
    }

    private func cancelRecognition() {
        operationID = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        if phase == .recognizing {
            phase = text.isEmpty ? .idle : .ready
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let created = FloatingWindow.makePanel(
            title: windowTitle,
            size: Self.initialPanelSize(visibleFrame: NSScreen.main?.visibleFrame),
            minSize: Design.Layout.ocrMinWindowSize,
            delegate: self,
            rootView: OCRWorkspaceView(controller: self),
            canHide: { [weak self] in self?.isChoosingImage != true },
            onHide: { [weak self] in self?.close() }
        )
        panel = created.panel
        backing = created.backing
        dismissal = created.dismissal
    }

    static func initialPanelSize(visibleFrame: CGRect?) -> NSSize {
        let preferred = Design.Layout.ocrWindowSize
        let minimum = Design.Layout.ocrMinWindowSize
        guard let visibleFrame, visibleFrame.width > 0, visibleFrame.height > 0 else {
            return preferred
        }
        let width = min(preferred.width, max(minimum.width, floor(visibleFrame.width - 48)))
        let height = min(preferred.height, max(minimum.height, floor(visibleFrame.height - 48)))
        return NSSize(width: width, height: height)
    }

    private static func errorMessage(for error: Error) -> String {
        if let issue = error as? FeatureIssue {
            return issue.localizedDescription
        }
        return TranslationAIFailure.safeMessage(error)
    }
}
