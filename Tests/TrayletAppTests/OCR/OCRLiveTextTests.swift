import AppKit
import Foundation
import Testing
import TrayletCore
@testable import TrayletApp

@Suite("OCR Live Text") @MainActor struct OCRLiveTextTests {
    @Test func settingImageStartsAnalysisPreferringDecodedCGImageAndKeepsResultAcrossEngineSwitch() async throws {
        let firstID = UUID()
        let secondID = UUID()
        let analyzer = RecordingLiveTextAnalyzer(results: [firstID, secondID])
        let controller = makeController(analyzer: analyzer)

        let image = try makeSampleRasterImage()
        let decoded = try makeSampleCGImage()
        controller.present(image: image, decoded: decoded, autoRecognize: true)
        await controller.recognitionTaskHandle?.value
        await controller.liveTextTaskHandle?.value

        let firstCall = await analyzer.call(at: 0)
        #expect(firstCall?.hadCGImage == true)
        #expect(firstCall?.hadNSImage == true)
        #expect(controller.liveTextAnalysis == LiveTextAnalysis(testingID: firstID))

        controller.selectEngine(.ai)
        await controller.recognitionTaskHandle?.value
        #expect(controller.text == "AI Text")
        #expect(controller.liveTextAnalysis == LiveTextAnalysis(testingID: firstID))
        #expect(await analyzer.callCount == 1)

        controller.setImage(image, decoded: nil)
        await controller.liveTextTaskHandle?.value

        let secondCall = await analyzer.call(at: 1)
        #expect(secondCall?.hadCGImage == false)
        #expect(secondCall?.hadNSImage == true)
        #expect(controller.liveTextAnalysis == LiveTextAnalysis(testingID: secondID))
    }

    @Test func rapidImageSwitchCancelsOldTaskAndDiscardsStaleResult() async throws {
        let staleID = UUID()
        let freshID = UUID()
        let analyzer = GatedLiveTextAnalyzer()
        let controller = makeController(analyzer: analyzer)

        let image1 = try makeSampleRasterImage()
        let image2 = try makeSampleRasterImage()

        controller.setImage(image1)
        let firstImageID = controller.liveTextImageID
        await analyzer.waitUntilStarted(callIndex: 0)

        controller.setImage(image2)
        let secondImageID = controller.liveTextImageID
        #expect(secondImageID != firstImageID)
        #expect(controller.liveTextAnalysis == nil)
        #expect(analyzer.wasCancelled(callIndex: 0))

        await analyzer.waitUntilStarted(callIndex: 1)
        // Release the stale first request even though it ignores cancellation, and confirm it is dropped.
        await analyzer.finish(callIndex: 0, with: staleID)
        await Task.yield()
        #expect(controller.liveTextAnalysis == nil)

        await analyzer.finish(callIndex: 1, with: freshID)
        await controller.liveTextTaskHandle?.value
        #expect(controller.liveTextAnalysis == LiveTextAnalysis(testingID: freshID))
    }

    @Test func clearCancelAndCloseCancelInFlightAnalysisAndClearState() async throws {
        let analyzer = GatedLiveTextAnalyzer()
        let controller = makeController(analyzer: analyzer)
        let image = try makeSampleRasterImage()

        controller.setImage(image)
        await analyzer.waitUntilStarted(callIndex: 0)
        controller.clear()
        #expect(controller.liveTextAnalysis == nil)
        #expect(controller.liveTextTaskHandle == nil)
        #expect(analyzer.wasCancelled(callIndex: 0))
        await analyzer.finish(callIndex: 0, with: UUID())
        await Task.yield()
        #expect(controller.liveTextAnalysis == nil)

        controller.setImage(image)
        await analyzer.waitUntilStarted(callIndex: 1)
        await analyzer.finish(callIndex: 1, with: UUID())
        await controller.liveTextTaskHandle?.value
        #expect(controller.liveTextAnalysis != nil)

        controller.cancel()
        #expect(controller.liveTextAnalysis == nil)

        controller.setImage(image)
        await analyzer.waitUntilStarted(callIndex: 2)
        controller.close()
        #expect(controller.liveTextAnalysis == nil)
        #expect(controller.liveTextTaskHandle == nil)
        #expect(analyzer.wasCancelled(callIndex: 2))
        await analyzer.finish(callIndex: 2, with: nil)
    }

    @Test func unsupportedOrFailingLiveTextDegradesGracefullyWithoutBlockingOCR() async throws {
        let unsupported = RecordingLiveTextAnalyzer(isSupported: false, results: [UUID()])
        let controller = makeController(analyzer: unsupported)
        let image = try makeSampleRasterImage()

        controller.present(image: image, autoRecognize: true)
        await controller.recognitionTaskHandle?.value
        await controller.liveTextTaskHandle?.value

        #expect(controller.phase == .ready)
        #expect(controller.text == "Vision Text")
        #expect(controller.liveTextAnalysis == nil)
        #expect(controller.liveTextTaskHandle == nil)
        #expect(await unsupported.callCount == 0)

        let failing = FailingLiveTextAnalyzer()
        let resilientController = makeController(analyzer: failing)
        resilientController.present(image: image, autoRecognize: true)
        await resilientController.recognitionTaskHandle?.value
        await resilientController.liveTextTaskHandle?.value

        #expect(resilientController.phase == .ready)
        #expect(resilientController.text == "Vision Text")
        #expect(resilientController.liveTextAnalysis == nil)
    }

    @Test func liveTextContainerConfiguresOverlaySupportDragExclusionAndIdempotentUpdates() {
        let unsupportedContainer = LiveTextContainerView(isSupported: false)
        #expect(unsupportedContainer.overlayView == nil)
        #expect(unsupportedContainer.imageView.imageScaling == .scaleProportionallyUpOrDown)
        #expect(unsupportedContainer.imageView.registeredDraggedTypes.isEmpty)

        let supportedContainer = LiveTextContainerView(isSupported: true)
        #expect(supportedContainer.overlayView != nil)
        #expect(supportedContainer.overlayView?.trackingImageView === supportedContainer.imageView)
        #expect(supportedContainer.overlayView?.preferredInteractionTypes == [.textSelection, .dataDetectors])
        #expect(supportedContainer.overlayView?.isSupplementaryInterfaceHidden == true)
        #expect(supportedContainer.imageView.registeredDraggedTypes.isEmpty)
        #expect(supportedContainer.overlayView?.registeredDraggedTypes.isEmpty == true)

        let firstImage = NSImage(size: NSSize(width: 200, height: 100))
        let secondImage = NSImage(size: NSSize(width: 400, height: 200))
        let imageID = UUID()
        let scrollView = LiveTextScrollView(container: supportedContainer)
        scrollView.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
        #expect(scrollView.allowsMagnification)
        #expect(scrollView.registeredDraggedTypes.isEmpty)
        #expect(scrollView.contentView.registeredDraggedTypes.isEmpty)
        #expect(scrollView.documentView === supportedContainer)

        let view1 = LiveTextImageView(
            image: firstImage,
            imageID: imageID,
            analysis: nil,
            naturalSize: NSSize(width: 200, height: 100),
            magnification: 0.75,
            isSupported: true
        )
        let coordinator = view1.makeCoordinator()
        view1.applyUpdates(to: supportedContainer, scrollView: scrollView, coordinator: coordinator, force: true)
        #expect(supportedContainer.imageView.image === firstImage)
        #expect(supportedContainer.frame.size == NSSize(width: 200, height: 100))
        #expect(abs(scrollView.magnification - 0.75) < 0.001)

        // Same imageID and analysis must not replace NSImageView.image during zoom or parent re-renders.
        let view2 = LiveTextImageView(
            image: secondImage,
            imageID: imageID,
            analysis: nil,
            naturalSize: NSSize(width: 200, height: 100),
            magnification: 1.5,
            isSupported: true
        )
        view2.applyUpdates(to: supportedContainer, scrollView: scrollView, coordinator: coordinator, force: false)
        #expect(supportedContainer.imageView.image === firstImage)
        #expect(abs(scrollView.magnification - 1.5) < 0.001)

        // Verify pointer hitTest reaches the container/overlay inside LiveTextScrollView.
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let hit = scrollView.hitTest(CGPoint(x: 250, y: 200))
        #expect(hit?.isDescendant(of: supportedContainer) == true)

        // A new imageID updates the rendered image and natural size.
        let nextID = UUID()
        let view3 = LiveTextImageView(
            image: secondImage,
            imageID: nextID,
            analysis: nil,
            naturalSize: NSSize(width: 400, height: 200),
            magnification: 1.0,
            isSupported: true
        )
        view3.applyUpdates(to: supportedContainer, scrollView: scrollView, coordinator: coordinator, force: false)
        #expect(supportedContainer.imageView.image === secondImage)
        #expect(supportedContainer.frame.size == NSSize(width: 400, height: 200))
        #expect(abs(scrollView.magnification - 1.0) < 0.001)
    }

    @Test func initialPanelSizeRespectsPreferredAndCompactScreensAndSetImageResetsZoomToFit() throws {
        #expect(OCRController.initialPanelSize(visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 940)) == NSSize(width: 1040, height: 660))
        #expect(OCRController.initialPanelSize(visibleFrame: CGRect(x: 0, y: 0, width: 820, height: 540)) == NSSize(width: 772, height: 492))
        #expect(OCRController.initialPanelSize(visibleFrame: CGRect(x: 0, y: 0, width: 700, height: 460)) == NSSize(width: 760, height: 480))

        let controller = makeController(analyzer: RecordingLiveTextAnalyzer(isSupported: false, results: []))
        controller.zoom = .scale(2.0)
        controller.setImage(try makeSampleRasterImage())
        #expect(controller.zoom == .fit)
    }

    private func makeController(analyzer: any LiveTextAnalyzing) -> OCRController {
        OCRController(
            configuration: OCRConfiguration(),
            visionRecognizer: StaticVisionRecognizer(result: "Vision Text"),
            aiRecognizer: StaticAIRecognizer(result: "AI Text"),
            writer: NoopWriter(),
            speech: NoopSpeech(),
            liveTextAnalyzer: analyzer,
            presentWindow: { _ in }
        )
    }

    private func makeSampleCGImage() throws -> CGImage {
        let rep = try makeSampleBitmap()
        return try #require(rep.cgImage)
    }

    private func makeSampleRasterImage() throws -> RasterImage {
        let rep = try makeSampleBitmap()
        let png = try #require(rep.representation(using: .png, properties: [:]))
        return try RasterImage(pngData: png)
    }

    private func makeSampleBitmap() throws -> NSBitmapImageRep {
        try #require(NSBitmapImageRep(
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
        ))
    }
}

private actor RecordingLiveTextAnalyzer: LiveTextAnalyzing {
    struct Call: Sendable {
        let hadCGImage: Bool
        let hadNSImage: Bool
    }

    nonisolated let isSupported: Bool
    private var results: [UUID]
    private var calls: [Call] = []

    init(isSupported: Bool = true, results: [UUID]) {
        self.isSupported = isSupported
        self.results = results
    }

    var callCount: Int { calls.count }
    func call(at index: Int) -> Call? { index < calls.count ? calls[index] : nil }

    @MainActor func analyze(cgImage: CGImage?, nsImage: NSImage?) async throws -> LiveTextAnalysis? {
        let id = await recordAndNext(hadCGImage: cgImage != nil, hadNSImage: nsImage != nil)
        return id.map { LiveTextAnalysis(testingID: $0) }
    }

    private func recordAndNext(hadCGImage: Bool, hadNSImage: Bool) -> UUID? {
        calls.append(Call(hadCGImage: hadCGImage, hadNSImage: hadNSImage))
        return results.isEmpty ? UUID() : results.removeFirst()
    }
}

private actor GatedLiveTextAnalyzer: LiveTextAnalyzing {
    nonisolated let isSupported = true
    private var startedCount = 0
    private var startWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var finishWaiters: [Int: CheckedContinuation<UUID?, Never>] = [:]
    private let cancelled = CancelledSet()

    @MainActor func analyze(cgImage: CGImage?, nsImage: NSImage?) async throws -> LiveTextAnalysis? {
        let index = await registerStart()
        let resultID: UUID? = await withTaskCancellationHandler {
            await self.waitForRelease(index: index)
        } onCancel: { [cancelled] in
            cancelled.insert(index)
        }
        return resultID.map { LiveTextAnalysis(testingID: $0) }
    }

    func waitUntilStarted(callIndex: Int) async {
        if startedCount > callIndex { return }
        await withCheckedContinuation { startWaiters[callIndex] = $0 }
    }

    func finish(callIndex: Int, with id: UUID?) {
        finishWaiters.removeValue(forKey: callIndex)?.resume(returning: id)
    }

    nonisolated func wasCancelled(callIndex: Int) -> Bool {
        cancelled.contains(callIndex)
    }

    private func registerStart() -> Int {
        let index = startedCount
        startedCount += 1
        startWaiters.removeValue(forKey: index)?.resume()
        return index
    }

    private func waitForRelease(index: Int) async -> UUID? {
        await withCheckedContinuation { finishWaiters[index] = $0 }
    }
}

private final class CancelledSet: @unchecked Sendable {
    private let lock = NSLock()
    private var indices: Set<Int> = []

    func insert(_ index: Int) {
        lock.withLock { _ = indices.insert(index) }
    }

    func contains(_ index: Int) -> Bool {
        lock.withLock { indices.contains(index) }
    }
}

private struct FailingLiveTextAnalyzer: LiveTextAnalyzing {
    let isSupported = true
    @MainActor func analyze(cgImage: CGImage?, nsImage: NSImage?) async throws -> LiveTextAnalysis? {
        throw FeatureIssue.invalidInput("Live Text unavailable")
    }
}

private struct StaticVisionRecognizer: TranslationRecognizing {
    let result: String
    func recognize(_ image: RasterImage) async throws -> String { result }
}

private struct StaticAIRecognizer: OCRAIRecognizing {
    let result: String
    func recognize(_ request: OCRAIRequest) async throws -> String { result }
}

@MainActor private final class NoopWriter: TextOutputWriting {
    func copyText(_ text: String) -> CopyOutcome { .copied }
}

@MainActor private final class NoopSpeech: TranslationSpeaking {
    var onFinish: (@MainActor @Sendable () -> Void)?
    func speak(_ text: String, language: String) throws {}
    func stop() {}
}
