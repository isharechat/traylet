import AppKit
import Foundation
import Testing
import TrayletCore
@testable import TrayletApp

@Suite("OCR Controller") @MainActor struct OCRControllerTests {
    @Test func recognizesWithVisionAppliesPostProcessingAndAutoCopy() async throws {
        let config = OCRConfiguration()
        config.mergeLineBreaks = true
        config.autoCopy = true
        let writer = FakeOCRWriter()
        let vision = FakeVisionRecognizer(result: "第一行\n第二行")
        let controller = OCRController(
            configuration: config,
            visionRecognizer: vision,
            aiRecognizer: FakeAIRecognizer(result: "AI"),
            writer: writer,
            speech: FakeOCRSpeech(),
            presentWindow: { _ in }
        )

        let image = try makeSampleRasterImage()
        controller.present(image: image, autoRecognize: true)
        await controller.recognitionTaskHandle?.value

        #expect(controller.phase == .ready)
        #expect(controller.text == "第一行第二行")
        #expect(writer.copied == ["第一行第二行"])
        #expect(controller.notice.isEmpty)
    }

    @Test func switchesBetweenVisionAndAIAndSendsToTranslation() async throws {
        let config = OCRConfiguration()
        let controller = OCRController(
            configuration: config,
            visionRecognizer: FakeVisionRecognizer(result: "Vision Text"),
            aiRecognizer: FakeAIRecognizer(result: "AI Markdown"),
            writer: FakeOCRWriter(),
            speech: FakeOCRSpeech(),
            presentWindow: { _ in }
        )

        var translatedPayload: (String, RasterImage?)?
        controller.onTranslate = { text, image in translatedPayload = (text, image) }

        let image = try makeSampleRasterImage()
        controller.present(image: image, autoRecognize: true)
        await controller.recognitionTaskHandle?.value
        #expect(controller.text == "Vision Text")

        controller.selectEngine(.ai)
        await controller.recognitionTaskHandle?.value
        #expect(controller.text == "AI Markdown")

        controller.sendToTranslation()
        #expect(translatedPayload?.0 == "AI Markdown")
        #expect(translatedPayload?.1 == image)
    }

    @Test func sendToTranslationClosesPresentedPanelSynchronouslyWhilePreservingState() async throws {
        _ = NSApplication.shared
        let controller = OCRController(
            configuration: OCRConfiguration(),
            visionRecognizer: FakeVisionRecognizer(result: "Recognized OCR"),
            aiRecognizer: FakeAIRecognizer(result: "AI"),
            writer: FakeOCRWriter(),
            speech: FakeOCRSpeech(),
            presentWindow: { panel in
                panel.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                panel.orderBack(nil)
            }
        )
        defer { controller.close() }

        var translatedPayload: (String, RasterImage?)?
        var wasPresentedDuringCallback: Bool?
        controller.onTranslate = { text, image in
            wasPresentedDuringCallback = controller.isPresented
            translatedPayload = (text, image)
        }

        let image = try makeSampleRasterImage()
        controller.present(image: image, autoRecognize: true, elevatedAboveEditor: true)
        await controller.recognitionTaskHandle?.value
        #expect(controller.isPresented)
        #expect(controller.windowLevel == NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1))

        controller.sendToTranslation()
        #expect(wasPresentedDuringCallback == true)
        #expect(!controller.isPresented)
        #expect(controller.windowLevel == .normal)
        #expect(translatedPayload?.0 == "Recognized OCR")
        #expect(translatedPayload?.1 == image)
        #expect(controller.text == "Recognized OCR")
        #expect(controller.image == image)
    }

    @Test func switchingEngineClearsParsedContentImmediately() async throws {
        let config = OCRConfiguration()
        let gatedAI = GatedOCRAIRecognizer(result: "AI Result")
        let controller = OCRController(
            configuration: config,
            visionRecognizer: FakeVisionRecognizer(result: "Vision Result"),
            aiRecognizer: gatedAI,
            writer: FakeOCRWriter(),
            speech: FakeOCRSpeech(),
            presentWindow: { _ in }
        )

        let image = try makeSampleRasterImage()
        controller.present(image: image, autoRecognize: true)
        await controller.recognitionTaskHandle?.value
        controller.copyText()
        #expect(controller.text == "Vision Result")
        #expect(controller.rawText == "Vision Result")
        #expect(!controller.notice.isEmpty)

        controller.selectEngine(.ai)
        #expect(controller.text.isEmpty)
        #expect(controller.rawText.isEmpty)
        #expect(controller.notice.isEmpty)
        #expect(controller.phase == .recognizing)

        await gatedAI.waitUntilStarted()
        await gatedAI.release()
        await controller.recognitionTaskHandle?.value
        #expect(controller.text == "AI Result")

        let idleController = OCRController(
            configuration: config,
            visionRecognizer: FakeVisionRecognizer(result: "Vision"),
            aiRecognizer: FakeAIRecognizer(result: "AI"),
            writer: FakeOCRWriter(),
            speech: FakeOCRSpeech(),
            presentWindow: { _ in }
        )
        idleController.text = "Edited text"
        idleController.selectEngine(.ai)
        #expect(idleController.text.isEmpty)
        #expect(idleController.rawText.isEmpty)
        #expect(idleController.notice.isEmpty)
        #expect(idleController.phase == .idle)
    }

    @Test func translationPreservesSourceImageAndJumpsBackToOCR() async throws {
        let translation = TranslationController(presentWindow: { _ in })
        var openedImage: RasterImage?
        translation.onOpenOCR = { image in openedImage = image }

        let image = try makeSampleRasterImage()
        translation.present(text: "Hello", sourceImage: image, autoSubmit: false)
        #expect(translation.lastSourceImage == image)
        translation.openOCR()
        #expect(openedImage == image)
    }

    @Test func importImageRejectsEmptyAndMissingFilesCleanly() {
        let controller = OCRController(
            configuration: OCRConfiguration(),
            visionRecognizer: FakeVisionRecognizer(result: "ok"),
            aiRecognizer: FakeAIRecognizer(result: "ok"),
            writer: FakeOCRWriter(),
            speech: FakeOCRSpeech(),
            presentWindow: { _ in }
        )

        controller.importImageData(Data())
        if case .failed = controller.phase {
        } else {
            Issue.record("Expected .failed for empty image data")
        }

        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID()).png")
        controller.importImage(from: missingURL)
        if case .failed = controller.phase {
        } else {
            Issue.record("Expected .failed for missing image file")
        }
    }

    @Test func chooseImageGuardsReentrantCallsAndImportsSelectedURL() async throws {
        var pendingCompletions: [@MainActor (URL?) -> Void] = []
        var pickerCalls = 0
        let controller = OCRController(
            configuration: OCRConfiguration(),
            visionRecognizer: FakeVisionRecognizer(result: "Chosen Text"),
            aiRecognizer: FakeAIRecognizer(result: "AI"),
            writer: FakeOCRWriter(),
            speech: FakeOCRSpeech(),
            presentWindow: { _ in },
            chooseImageFile: { _, completion in
                pickerCalls += 1
                pendingCompletions.append(completion)
            }
        )

        controller.chooseImage()
        controller.chooseImage()
        #expect(pickerCalls == 1)
        #expect(controller.isChoosingImage)

        pendingCompletions.removeFirst()(nil)
        #expect(!controller.isChoosingImage)
        #expect(controller.image == nil)
        #expect(controller.phase == .idle)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-ocr-choose-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("sample.png")
        try makeSampleRasterImage().pngData.write(to: fileURL)

        controller.chooseImage()
        #expect(pickerCalls == 2)
        #expect(controller.isChoosingImage)

        pendingCompletions.removeFirst()(fileURL)
        #expect(!controller.isChoosingImage)
        await controller.recognitionTaskHandle?.value
        #expect(controller.image != nil)
        #expect(controller.text == "Chosen Text")
        #expect(controller.phase == .ready)
    }

    @Test func elevatedOCRTransitionsDismissBlockingEditorAndAvoidOverElevatingNormalEditor() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-ocr-transitions-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let regularWindows = RegularWindowSession(
            applyPolicy: { _ in },
            isAppHidden: { false },
            unhideApp: {},
            schedulePostTransition: { _ in }
        )
        let stubSource = StubScreenCapture()
        let capture = CaptureSession(source: stubSource)
        let coordinator = AppCoordinator(
            directory: dir,
            regularWindows: regularWindows,
            presentRegularWindow: { _ in },
            capture: capture
        )
        var prefs = coordinator.preferences.value
        prefs.hasCompletedWelcome = true
        try coordinator.preferences.save(prefs)

        let pixels = PerformanceProbes.screenshot(width: 40, height: 30)
        let sample = try makeSampleRasterImage()

        // 1. Full-screen .screenSaver editor elevates OCR panel, and sending to translation dismisses the editor.
        coordinator.editor.present(pixels: pixels, screenFrame: CGRect(x: 0, y: 0, width: 40, height: 30), initiallyFullScreen: true)
        #expect(coordinator.editor.windowLevel == .screenSaver)
        coordinator.editor.onOCR?(sample, true)
        #expect(coordinator.ocr.windowLevel == NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1))

        await coordinator.ocr.recognitionTaskHandle?.value
        coordinator.ocr.text = "Hello OCR"
        coordinator.ocr.sendToTranslation()
        #expect(!coordinator.editor.isOpen)
        #expect(!coordinator.ocr.isPresented)
        #expect(coordinator.ocr.windowLevel == .normal)
        #expect(coordinator.translation.flow.input == "Hello OCR")
        coordinator.translation.close()
        coordinator.ocr.close()

        // 2. Opening Settings from elevated OCR dismisses the blocking .screenSaver editor.
        coordinator.editor.present(pixels: pixels, screenFrame: CGRect(x: 0, y: 0, width: 40, height: 30), initiallyFullScreen: true)
        coordinator.editor.onOCR?(sample, true)
        coordinator.ocr.openSettings()
        #expect(!coordinator.editor.isOpen)
        #expect(coordinator.settings.navigation.current == .ocr)
        coordinator.settings.close()
        coordinator.ocr.close()

        // 3. Recapturing from elevated OCR closes both editor and OCR before starting a fresh capture.
        coordinator.editor.present(pixels: pixels, screenFrame: CGRect(x: 0, y: 0, width: 40, height: 30), initiallyFullScreen: true)
        coordinator.editor.onOCR?(sample, true)
        coordinator.ocr.recapture()
        #expect(!coordinator.editor.isOpen)
        #expect(!coordinator.ocr.isPresented)
        for _ in 0..<20 where stubSource.calls == 0 {
            await Task.yield()
        }
        #expect(stubSource.calls == 1)
        capture.cancel()
        coordinator.editor.cancel(restoreFocus: false)

        // 4. Normal-level editor (e.g. imported image) keeps OCR at .normal and stays open when opening Settings.
        let importedPixels = try makeSampleCGImage(width: sample.width, height: sample.height)
        #expect(coordinator.editor.presentImported(
            image: sample,
            decoded: importedPixels,
            availableFrame: CGRect(x: 0, y: 0, width: 800, height: 600)
        ))
        #expect(coordinator.editor.windowLevel == .normal)
        coordinator.editor.onOCR?(sample, true)
        #expect(coordinator.ocr.windowLevel == .normal)
        coordinator.ocr.openSettings()
        #expect(coordinator.editor.isOpen)
        #expect(coordinator.settings.navigation.current == .ocr)

        coordinator.capture.cancel()
        coordinator.editor.cancel(restoreFocus: false)
        coordinator.ocr.close()
        coordinator.translation.close()
        coordinator.settings.close()
        await coordinator.clipboard.shutdownAndWait()
    }

    private func makeSampleCGImage(width: Int = 8, height: Int = 8) throws -> CGImage {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try #require(rep.cgImage)
    }

    private func makeSampleRasterImage() throws -> RasterImage {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 8,
            pixelsHigh: 8,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        let png = try #require(rep.representation(using: .png, properties: [:]))
        return try RasterImage(pngData: png)
    }
}

private struct FakeVisionRecognizer: TranslationRecognizing {
    let result: String
    func recognize(_ image: RasterImage) async throws -> String { result }
}

private struct FakeAIRecognizer: OCRAIRecognizing {
    let result: String
    func recognize(_ request: OCRAIRequest) async throws -> String { result }
}

private actor GatedOCRAIRecognizer: OCRAIRecognizing {
    let result: String
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    init(result: String) { self.result = result }

    func recognize(_ request: OCRAIRequest) async throws -> String {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
        return result
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

@MainActor private final class FakeOCRWriter: TextOutputWriting {
    var copied: [String] = []
    func copyText(_ text: String) -> CopyOutcome {
        copied.append(text)
        return .copied
    }
}

@MainActor private final class FakeOCRSpeech: TranslationSpeaking {
    var onFinish: (@MainActor @Sendable () -> Void)?
    func speak(_ text: String, language: String) throws {}
    func stop() {}
}

@MainActor private final class StubScreenCapture: ScreenCapturing {
    var calls = 0
    func capture(_ target: CaptureTarget) async throws -> Capture {
        calls += 1
        return Capture(pixels: PerformanceProbes.screenshot(width: 40, height: 30))
    }
}
