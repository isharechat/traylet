import AppKit
import SwiftUI
import Foundation
import Testing
@testable import TrayletApp

@Suite("Translation English presentation", .serialized) @MainActor
struct TranslationLocalizationTests {
    @Test func englishTitleAndActionsKeepUserTextUntouched() async throws {
        let configuration = TranslationConfiguration(client: LocalizationLiteralAI())
        let controller = TranslationController(configuration: configuration, writer: TranslationFakeWriter(), availability: TranslationFakeAvailability(), speech: TranslationFakeSpeech())
        controller.flow.input = "发送"
        configuration.model = "模型-发送"
        // No suspension while shared UI language is changed, so other MainActor tests cannot interleave.
        let previous = Localization.shared.languageCode
        defer { Localization.shared.languageCode = previous }
        Localization.shared.languageCode = "en"
        #expect(controller.windowTitle == "Translate")
        #expect(L("复制原文") == "Copy Source")
        #expect(L("复制译文") == "Copy Translation")
        #expect(L("清空译文") == "Clear Translation")
        #expect(L("备份并恢复默认配置") == "Back Up and Restore Defaults")
        #expect(L("发送") == "Send")
        #expect(L("获取成功") == "Models Fetched")
        #expect(L("连接失败") == "Connection Failed")
        #expect(L("从已获取的模型中选择") == "Choose from fetched models")
        #expect(L("尚未获取模型") == "No Models Fetched")
        #expect(L("先点击“获取模型”获取可用模型列表。") == "Choose “Fetch Models” to load the available model list.")
        #expect(L("搜索模型") == "Search Models")
        #expect(L("输入模型名称筛选") == "Filter by model name")
        #expect(L("没有匹配的模型") == "No Matching Models")
        #expect(L("打开系统语言设置") == "Open Language Settings")
        #expect(L("未能自动下载语言包。请在“系统设置 → 通用 → 语言与地区”中下载所需语言后重试。") == "Could not automatically download the language pack. Download the required languages in System Settings > General > Language & Region, then try again.")
        #expect(controller.flow.input == "发送")
        #expect(configuration.model == "模型-发送")
        let preview = try configuration.makeRequest(.translate, content: controller.flow.input)
        #expect(preview.content == "发送")
        Localization.shared.languageCode = "zh-Hans"
        #expect(controller.windowTitle == "翻译")
    }

}

struct LocalizationLiteralAI: TranslationAIClient {
    func perform(_ request: TranslationAIRequest) async throws -> TranslationAIResult { .text("发送") }
}
