import AppKit
import Foundation
import Testing
@testable import TrayletApp
import TrayletCore

@Suite("Translation controller") @MainActor
struct TranslationControllerTests {
    @Test func engineIconClearsPreviousOutputAndKeepsTheBoxEmptyOnFailure() async throws {
        let config = TranslationConfiguration(client: EngineSwitchOfflineAI())
        config.setEnabled(.google, true)
        let controller = TranslationController(configuration: config, writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"; controller.flow.source = "en"
        await controller.submit()
        controller.finishSystem(try #require(controller.systemWork), text: "你好")
        #expect(controller.flow.outputIsCurrent)
        controller.select(.google)
        #expect(controller.selectedEngine == .google && controller.flow.output.isEmpty)
        #expect(!controller.flow.outputIsCurrent, "The old engine's result must be cleared before the replacement task runs")
        await controller.submissionTask?.value
        if case .failed = controller.flow.phase {} else { Issue.record("The synthetic offline engine should fail") }
        #expect(controller.flow.output.isEmpty && !controller.flow.outputIsCurrent)
        controller.cancel()
    }

    @Test func engineIconRejectsOldSystemCompletionBeforeReplacementTaskStarts() async throws {
        let config = TranslationConfiguration(client: RecordingTranslationAI())
        config.setEnabled(.google, true)
        let controller = TranslationController(configuration: config, writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"; controller.flow.source = "en"
        await controller.submit()
        let obsolete = try #require(controller.systemWork)
        controller.select(.google)
        controller.finishSystem(obsolete, text: "obsolete system response")
        #expect(controller.flow.output.isEmpty && controller.systemWork == nil)
        await controller.submissionTask?.value
        #expect(controller.flow.output == "你好。")
        controller.cancel()
    }

    @Test func systemTranslationFailureSurfacesTheDownloadAuthorizationReason() async throws {
        let controller = TranslationController(configuration: TranslationConfiguration(client: RecordingTranslationAI()), writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"; controller.flow.source = "en"
        await controller.submit()
        let work = try #require(controller.systemWork)
        controller.failSystem(work, reason: .notInstalled)
        #expect(controller.flow.phase == .resourceRequired)
        #expect(controller.flow.active == work)
        #expect(controller.systemWork == nil)
        #expect(!controller.needsSystemLanguageSettings)

        controller.prepareLanguages()
        let preparedWork = try #require(controller.systemWork)
        controller.failSystem(preparedWork, reason: .notInstalled)
        #expect(controller.flow.phase == .failed("未能自动下载语言包。请在“系统设置 → 通用 → 语言与地区”中下载所需语言后重试。"))
        #expect(controller.needsSystemLanguageSettings)
        #expect(controller.canRetrySubmission)

        controller.cancel()
        #expect(!controller.needsSystemLanguageSettings)
    }

    @Test func engineChangeMarksCompletedOutputAsPreviousResult() async throws {
        let config = TranslationConfiguration(client: RecordingTranslationAI())
        let controller = TranslationController(configuration: config, writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"
        await controller.submit()
        controller.finishSystem(try #require(controller.systemWork), text: "你好")
        #expect(controller.flow.outputIsCurrent)
        config.engine = .ai
        #expect(controller.flow.output == "你好")
        #expect(!controller.flow.outputIsCurrent)
    }
    @Test func inputChangeRejectsAIResultAlreadyInFlight() async throws {
        let client = TranslationSuspendedAI()
        let config = TranslationConfiguration(client: client)
        config.engine = .ai; config.model = "chosen"
        let controller = TranslationController(configuration: config, writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "First"
        let task = Task { await controller.submit() }
        await client.waitUntilStarted()
        controller.flow.input = "Second"
        await client.resolve(.text("obsolete"))
        await task.value
        #expect(controller.flow.output.isEmpty)
        #expect(controller.flow.phase == .idle)
    }
    @Test func configurationChangeCancelsSystemHost() async throws {
        let config = TranslationConfiguration(client: RecordingTranslationAI())
        let controller = TranslationController(configuration: config, writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"
        await controller.submit()
        let work = try #require(controller.systemWork)
        config.engine = .ai
        #expect(controller.systemWork == nil)
        controller.finishSystem(work, text: "stale")
        #expect(controller.flow.output.isEmpty)
    }
    @Test func resourcesNeedExplicitPreparationAndKnownSource() async throws {
        let controller = TranslationController(writer: TranslationFakeWriter(), availability: TranslationDownloadableResources(), speech: TranslationFakeSpeech())
        var settingsOpened = 0
        var requestedPair: TranslationLanguagePackPair?
        controller.onOpenSettings = { requestedPair = $0; settingsOpened += 1 }
        controller.flow.input = "12345"
        await controller.submit()
        #expect(controller.flow.phase == .resourceRequired)
        #expect(controller.systemWork == nil)
        controller.openLanguageSettings()
        #expect(settingsOpened == 1)
        #expect(requestedPair == nil)
        controller.prepareLanguages()
        #expect(controller.systemWork == nil)
        controller.flow.source = "en"
        await controller.submit()
        controller.openLanguageSettings()
        #expect(settingsOpened == 2)
        #expect(requestedPair == TranslationLanguagePackPair(source: "en", target: "zh-Hans"))
        controller.prepareLanguages()
        #expect(controller.systemWork != nil)
        #expect(controller.preparingResources)
        controller.clearOutput()
        #expect(controller.systemWork == nil)
        #expect(controller.flow.input == "12345")
    }
    @Test func shortAutoTextResolvesToEnglishBeforeAvailabilityCheck() async {
        let availability = TranslationRecordingAvailability(result: .success(.installed))
        let controller = TranslationController(writer: TranslationFakeWriter(), availability: availability, speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"
        await controller.submit()
        #expect(await availability.lastSource == "en")
        #expect(controller.flow.detectedLanguage == "en")
        #expect(controller.systemWork != nil)
    }
    @Test func unidentifiableAutoTextUsesActionableFailure() async {
        let availability = TranslationRecordingAvailability(result: .failure(.unableToIdentifyLanguage))
        let controller = TranslationController(writer: TranslationFakeWriter(), availability: availability, speech: TranslationFakeSpeech())
        controller.flow.input = "12345"
        await controller.submit()
        #expect(await availability.lastSource == "auto")
        #expect(controller.flow.phase == .failed("无法识别原文语言，请选择明确的原文语言后重试。"))
    }
    @Test func presentingSelectedTextPrefillsTheSourceAndClearsPreviousOutput() throws {
        let controller = TranslationController(writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech(), presentWindow: { _ in })
        controller.flow.input = "Previous source"
        let previous = try #require(controller.flow.begin(engine: .system))
        controller.flow.complete(previous, text: "Previous translation")

        controller.present(text: "Text selected by the mouse")

        #expect(controller.flow.input == "Text selected by the mouse")
        #expect(controller.flow.output.isEmpty)
        #expect(controller.flow.phase == .idle)
    }
    @Test func accessibilityNoticeStaysUntilTheNextPresentation() {
        let controller = TranslationController(writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech(), presentWindow: { _ in })
        controller.showAccessibilityNotice()
        #expect(controller.accessibilityNotice)
        controller.present(text: "Text selected by the mouse")
        #expect(!controller.accessibilityNotice)
        #expect(controller.flow.input == "Text selected by the mouse")
        controller.showAccessibilityNotice()
        controller.present()
        #expect(!controller.accessibilityNotice)
    }
    @Test func configurationChangeRejectsInFlightAIResult() async throws {
        let client = TranslationSuspendedAI()
        let config = TranslationConfiguration(client: client)
        config.engine = .ai; config.model = "first"
        let controller = TranslationController(configuration: config, writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"
        let task = Task { await controller.submit() }
        await client.waitUntilStarted()
        config.model = "second"
        await client.resolve(.text("obsolete"))
        await task.value
        #expect(controller.flow.output.isEmpty)
        #expect(controller.flow.phase == .idle)
    }
    @Test func closingHostRejectsCompletionAndReopenUsesNewIdentity() async throws {
        let controller = TranslationController(configuration: TranslationConfiguration(client: RecordingTranslationAI()), writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "Hello"
        await controller.submit()
        let first = try #require(controller.systemWork)
        controller.close()
        controller.finishSystem(first, text: "stale")
        #expect(controller.flow.output.isEmpty)
        await controller.submit()
        let next = try #require(controller.systemWork)
        #expect(first.id != next.id)
        controller.finishSystem(next, text: "你好")
        #expect(controller.flow.output == "你好")
    }
    @Test func presentedPanelDoesNotHideOnDeactivateAndCancellationClearsPreparing() async throws {
        _ = NSApplication.shared
        var capturedPanel: NSPanel?
        let controller = TranslationController(writer: TranslationFakeWriter(), availability: TranslationDownloadableResources(), speech: TranslationFakeSpeech(), presentWindow: { capturedPanel = $0 })
        controller.present(text: "Hello")
        let panel = try #require(capturedPanel)
        #expect(!panel.hidesOnDeactivate)
        controller.flow.source = "en"
        await controller.submit()
        controller.prepareLanguages()
        let work = try #require(controller.systemWork)
        #expect(controller.preparingResources)
        controller.failSystem(work, reason: .cancelled)
        #expect(!controller.preparingResources)
        #expect(controller.flow.phase == .failed("已取消。"))
        controller.close()
    }
    @Test func installedSystemTranslationBypassesSwiftUITranslationTaskExceptWhenPreparingDownloads() {
        let explicit = TranslationWork(id: UUID(), text: "Hello", source: "en", target: "zh-Hans", engine: .system)
        let autoEnglish = TranslationWork(id: UUID(), text: "Hello world", source: "auto", target: "zh-Hans", engine: .system)
        let ambiguousAuto = TranslationWork(id: UUID(), text: "test", source: "auto", target: "zh-Hans", engine: .system)
        let numeric = TranslationWork(id: UUID(), text: "12345", source: "auto", target: "zh-Hans", engine: .system)

        #expect(explicit.installedSourceIdentifier == "en")
        #expect(autoEnglish.installedSourceIdentifier == "en")
        #expect(ambiguousAuto.installedSourceIdentifier == "en")
        #expect(numeric.installedSourceIdentifier == nil)
        #expect(!TranslationSystemTaskHost.usesDirectInstalledSession(for: explicit, prepare: true))
        #expect(!TranslationSystemTaskHost.usesDirectInstalledSession(for: numeric, prepare: false))
        if #available(macOS 26.0, *) {
            #expect(TranslationSystemTaskHost.usesDirectInstalledSession(for: explicit, prepare: false))
            #expect(TranslationSystemTaskHost.usesDirectInstalledSession(for: autoEnglish, prepare: false))
        } else {
            #expect(!TranslationSystemTaskHost.usesDirectInstalledSession(for: explicit, prepare: false))
        }
    }
    @Test func openOCRClosesPresentedTranslationPanelSynchronously() throws {
        _ = NSApplication.shared
        let controller = TranslationController(
            writer: TranslationFakeWriter(),
            availability: TranslationFakeAvailability(),
            speech: TranslationFakeSpeech(),
            presentWindow: { panel in
                panel.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                panel.orderBack(nil)
            }
        )
        defer { controller.close() }

        var openedImage: RasterImage?
        var captureCount = 0
        controller.onOpenOCR = { openedImage = $0 }
        controller.onCaptureOCR = { captureCount += 1 }

        let rep = try #require(NSBitmapImageRep(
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
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let image = try RasterImage(pngData: png)

        controller.present(text: "Hello", sourceImage: image, autoSubmit: false)
        #expect(controller.isPresented)
        controller.openOCR()
        #expect(!controller.isPresented)
        #expect(openedImage == image)

        controller.present(text: "Text only", autoSubmit: false)
        #expect(controller.isPresented)
        controller.openOCR()
        #expect(!controller.isPresented)
        #expect(captureCount == 1)
    }
}
private struct EngineSwitchOfflineAI: TranslationAIClient {
    func perform(_ request: TranslationAIRequest) async throws -> TranslationAIResult { throw URLError(.notConnectedToInternet) }
}
@MainActor final class TranslationFakeWriter: TextOutputWriting {
    var copied: [String] = []
    func copyText(_ text: String) -> CopyOutcome { copied.append(text); return .copied }
}
struct TranslationFakeAvailability: TranslationResourceChecking {
    func status(text: String, source: String, target: String) async throws -> TranslationResourceState { .installed }
}
@MainActor final class TranslationFakeSpeech: TranslationSpeaking {
    var onFinish: (@MainActor () -> Void)?
    func speak(_ text: String, language: String) throws {}
    func stop() {}
}

struct TranslationDownloadableResources: TranslationResourceChecking {
    func status(text: String, source: String, target: String) async throws -> TranslationResourceState { .downloadable }
}
private actor TranslationRecordingAvailability: TranslationResourceChecking {
    private let result: Result<TranslationResourceState, TranslationResourceCheckError>
    private(set) var lastSource: String?

    init(result: Result<TranslationResourceState, TranslationResourceCheckError>) {
        self.result = result
    }

    func status(text: String, source: String, target: String) async throws -> TranslationResourceState {
        lastSource = source
        return try result.get()
    }
}
actor TranslationSuspendedAI: TranslationAIClient {
    private var response: CheckedContinuation<TranslationAIResult, Never>?
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    func perform(_ request: TranslationAIRequest) async throws -> TranslationAIResult {
        started = true; waiter?.resume(); waiter = nil
        return await withCheckedContinuation { response = $0 }
    }
    func waitUntilStarted() async { if !started { await withCheckedContinuation { waiter = $0 } } }
    func resolve(_ result: TranslationAIResult) { response?.resume(returning: result); response = nil }
}
