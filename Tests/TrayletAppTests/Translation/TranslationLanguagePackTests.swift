import Foundation
import Testing
import Translation
@testable import TrayletApp

@Suite("Translation language packs") @MainActor
struct TranslationLanguagePackTests {
    @Test func checksDownloadablePairThenConfirmsInstalledState() async throws {
        let availability = TranslationPackAvailability([.success(.downloadable), .success(.installed)])
        let controller = TranslationLanguagePackController(availability: availability)
        await controller.check().value
        #expect(controller.state == .downloadable)
        #expect(controller.canDownload)

        controller.download()
        let request = try #require(controller.request)
        #expect(controller.state == .preparing && !controller.canDownload)
        let confirmation = try #require(controller.completeDownload(request.id, outcome: .success))
        await confirmation.value

        #expect(controller.request == nil)
        #expect(controller.state == .installed)
        #expect(!controller.canDownload)
        #expect(availability.queries == [
            .init(source: "en", target: "zh-Hans"),
            .init(source: "en", target: "zh-Hans"),
        ])
    }

    @Test func unsupportedAndCheckFailuresStayActionableWithoutInstalling() async {
        let unsupported = TranslationPackAvailability([.success(.unsupported)])
        let controller = TranslationLanguagePackController(availability: unsupported)
        await controller.check().value
        #expect(controller.state == .unsupported)
        #expect(!controller.canDownload)

        let failing = TranslationPackAvailability([.failure(.unavailable)])
        let retryable = TranslationLanguagePackController(availability: failing)
        await retryable.check().value
        #expect(retryable.state == .failed("无法检查系统语言资源，请稍后重试。"))
        #expect(retryable.canDownload)
    }

    @Test func changingLanguagesOrDownloadFailureInvalidatesTheOldRequest() async throws {
        let availability = TranslationPackAvailability([
            .success(.downloadable),
            .success(.downloadable),
        ])
        let controller = TranslationLanguagePackController(availability: availability)
        await controller.check().value
        controller.download()
        let old = try #require(controller.request)
        controller.target = "ja"
        #expect(controller.request == nil && controller.state == .unknown)
        #expect(controller.completeDownload(old.id, outcome: .success) == nil)

        await controller.check().value
        controller.download()
        let current = try #require(controller.request)
        #expect(controller.completeDownload(current.id, outcome: .failure(.unavailable)) == nil)
        #expect(controller.request == nil)
        #expect(controller.state == .failed("语言包下载未完成。请检查网络或系统设置后重试。"))
    }

    @Test func downloadFailuresSurfaceSpecificGuidance() async throws {
        let availability = TranslationPackAvailability([.success(.downloadable), .success(.installed)])
        let controller = TranslationLanguagePackController(availability: availability)
        await controller.check().value
        controller.download()
        let request = try #require(controller.request)

        #expect(controller.completeDownload(request.id, outcome: .failure(.notInstalled)) == nil)
        #expect(controller.request == nil)
        #expect(controller.needsSystemSettings)
        #expect(controller.state == .failed("未能自动下载语言包。请在“系统设置 → 通用 → 语言与地区”中下载所需语言后重试。"))

        await controller.check().value
        #expect(!controller.needsSystemSettings)
        #expect(controller.state == .installed)
    }

    @Test func sameSourceAndTargetNeverStartsADownload() async {
        let controller = TranslationLanguagePackController(availability: TranslationPackAvailability([]))
        controller.target = controller.source
        await controller.check().value
        #expect(controller.state == .failed("请选择不同的原文和目标语言。"))
        #expect(!controller.canDownload)
        controller.download()
        #expect(controller.request == nil)
    }

    @Test func isDownloadingTracksActiveRequestAndCancellationRechecksAvailability() async throws {
        let availability = TranslationPackAvailability([
            .success(.downloadable),
            .success(.downloadable),
        ])
        let controller = TranslationLanguagePackController(availability: availability)
        #expect(!controller.isDownloading)

        await controller.check().value
        #expect(!controller.isDownloading)

        controller.download()
        let request = try #require(controller.request)
        #expect(controller.isDownloading)

        let recheck = try #require(controller.completeDownload(request.id, outcome: .failure(.cancelled)))
        await recheck.value
        #expect(!controller.isDownloading)
        #expect(controller.request == nil)
        #expect(controller.state == .downloadable)

        controller.download()
        #expect(controller.isDownloading)
        controller.cancel()
        #expect(!controller.isDownloading)
        #expect(controller.request == nil)
    }

    @Test func systemCancellationErrorsClassifyAsCancelled() {
        #expect(TranslationSystemSessionFailure.classify(CancellationError()) == .cancelled)
        #expect(TranslationSystemSessionFailure.classify(CocoaError(.userCancelled)) == .cancelled)
        #expect(TranslationSystemSessionFailure.classify(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)) == .cancelled)
        if #available(macOS 26.0, *) {
            #expect(TranslationSystemSessionFailure.classify(TranslationError.alreadyCancelled) == .cancelled)
        }
    }

    @Test func languagePackStatusPresentationMapsStatesOntoButtonAndNotice() {
        let unknown = TranslationLanguagePackStatusPresentation(state: .unknown)
        #expect(unknown.symbol == "questionmark.circle" && !unknown.isSpinner && unknown.inlineNotice == nil)
        #expect(unknown.label == "检查状态" && unknown.helpText == "尚未检查，点击检查当前语言对状态")

        let checking = TranslationLanguagePackStatusPresentation(state: .checking)
        #expect(checking.symbol == nil && checking.isSpinner && checking.label == "正在检查…")

        let installed = TranslationLanguagePackStatusPresentation(state: .installed)
        #expect(installed.symbol == "checkmark.circle.fill" && !installed.isSpinner && installed.inlineNotice == nil)

        let downloadable = TranslationLanguagePackStatusPresentation(state: .downloadable)
        #expect(downloadable.symbol == "arrow.down.circle.fill" && !downloadable.isSpinner && downloadable.inlineNotice == nil)

        let unsupported = TranslationLanguagePackStatusPresentation(state: .unsupported)
        #expect(unsupported.symbol == "xmark.circle.fill" && unsupported.inlineNotice == "当前语言对不受支持")

        let preparing = TranslationLanguagePackStatusPresentation(state: .preparing)
        #expect(preparing.isSpinner && preparing.label == "检查状态")

        let failed = TranslationLanguagePackStatusPresentation(state: .failed("无法检查"))
        #expect(failed.symbol == "exclamationmark.triangle.fill" && failed.inlineNotice == "无法检查")
    }
}

private enum TranslationPackAvailabilityError: Error, Sendable { case unavailable }

private struct TranslationPackQuery: Equatable, Sendable {
    let source: String
    let target: String
}

private final class TranslationPackAvailability: TranslationResourceChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<TranslationResourceState, TranslationPackAvailabilityError>]
    private var recorded: [TranslationPackQuery] = []

    init(_ results: [Result<TranslationResourceState, TranslationPackAvailabilityError>]) {
        self.results = results
    }

    var queries: [TranslationPackQuery] { lock.withLock { recorded } }

    func status(text: String, source: String, target: String) async throws -> TranslationResourceState {
        let result = try lock.withLock {
            recorded.append(.init(source: source, target: target))
            guard !results.isEmpty else { throw TranslationPackAvailabilityError.unavailable }
            return results.removeFirst()
        }
        return try result.get()
    }
}
