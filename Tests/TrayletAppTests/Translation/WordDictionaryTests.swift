import Foundation
import Testing
@testable import TrayletApp

@Suite("Word Dictionary & Parsers")
struct WordDictionaryTests {
    @Test func appleDictionaryParserExtractsPhoneticsPOSAndSections() throws {
        let sample = """
        resilient | rɪˈzɪliənt | BrE /rɪˈzɪliənt/ AmE /rɪˈzɪljənt/
        ▶ adjective
        1. able to withstand or recover quickly from difficult conditions: resilient economy
        2. 有弹性的，有复原力的
        PHRASES
        resilient to  对……有适应力
        DERIVATIVES
        resilience noun, resiliently adverb
        ORIGIN
        mid 17th century: from Latin resilire 'leap back'.
        """
        let entry = try #require(AppleLocalDictionaryService.parseDefinitionText(sample, query: "resilient"))
        #expect(entry.headword == "resilient")
        #expect(entry.sourceKind == .appleDictionary)
        try #require(entry.phonetics.count == 2)
        #expect(entry.phonetics[0].speechLanguage == "en-GB")
        #expect(entry.phonetics[1].speechLanguage == "en-US")
        #expect(entry.definitions.first?.partOfSpeech == "adj.")
        #expect(entry.collocations.first?.phrase == "resilient to")
        #expect(entry.inflections.contains(where: { $0.form == "resilience" }))
        #expect(entry.etymology?.contains("resilire") == true)
    }

    @Test func appleDictionaryParserSplitsSingleLineMacOSFormatIntoSectionsLinesExamplesAndRejectsFalseMatches() throws {
        let translateRaw = "translate | BrE trɑːnzˈleɪt, tranzˈleɪt, AmE trænzˈleɪt, træn(t)sˈleɪt | A. transitive verb ① (express in a different language) 翻译 fānyì ‹book, text›▸ how do you translate this word? 这个词怎么译？ ② (convert) 转换 zhuǎnhuàn ‹measurement›▸ to translate sth into sth; 将某物转变为某物 jiāng mǒu wù zhuǎnbiàn wéi mǒu wù B. intransitive verb ① (express meaning in different language) 翻译 fānyì▸ you speak in your native language, and I'll translate 你说母语，我来翻译 ② (be able to be translated) 可译 kě yì"
        let translateEntry = try #require(AppleLocalDictionaryService.parseDefinitionText(translateRaw, query: "translate"))
        #expect(translateEntry.headword == "translate")
        try #require(translateEntry.phonetics.count == 2)
        #expect(translateEntry.phonetics[0].notation == "/trɑːnzˈleɪt/")
        #expect(translateEntry.phonetics[1].notation == "/trænzˈleɪt/")
        try #require(translateEntry.definitions.count == 2)
        #expect(translateEntry.definitions[0].partOfSpeech == "vt.")
        #expect(translateEntry.definitions[0].meanings.count == 2)
        #expect(translateEntry.definitions[1].partOfSpeech == "vi.")
        #expect(translateEntry.definitions[1].meanings.count == 2)
        #expect(translateEntry.collocations.contains(where: { $0.phrase == "to translate sth into sth" }))
        #expect(translateEntry.examples.contains(where: { $0.source == "how do you translate this word?" && $0.translation == "这个词怎么译？" }))
        #expect(translateEntry.formattedMarkdown().contains("### vt."))
        #expect(translateEntry.formattedMarkdown().contains("1. (express in a different language)"))

        let chineseRaw = "系统 xìtǒng ①名 由同类事物结合成的有组织的整体。 ②形 有条理的；成系统的。"
        let chineseEntry = try #require(AppleLocalDictionaryService.parseDefinitionText(chineseRaw, query: "系统"))
        #expect(chineseEntry.headword == "系统")
        #expect(chineseEntry.phonetics.first?.notation == "xìtǒng")
        try #require(chineseEntry.definitions.count == 2)
        #expect(chineseEntry.definitions[0].partOfSpeech == "n.")
        #expect(chineseEntry.definitions[1].partOfSpeech == "adj.")

        let falseMatch = "瞤 rún （瞤）〈文〉①动 眼皮跳动。 ②动 肌肉抽搐。"
        #expect(AppleLocalDictionaryService.parseDefinitionText(falseMatch, query: "run") == nil)
    }

    @Test func googleDictionaryParserBuildsRichEntryAndPreservesPlainMode() async throws {
        let detailedBody = """
        [
          [["有韧性的", "resilient", null, null, 1], [null, null, null, "rɪˈzɪliənt"]],
          [
            ["adjective", ["有弹性的", "有复原力的"], null, "resilient"]
          ],
          "en",
          null, null, null, null, null, null, null, null,
          [
            ["adjective", [[["flexible", "tough", "adaptable"], "1"]]]
          ],
          [
            ["adjective", [["able to recoil or spring back into shape", "he is resilient"]]]
          ],
          [
            [["<b>Resilient</b> systems recover quickly.", "<b>有韧性的</b>系统恢复很快。"]]
          ]
        ]
        """
        let transport = DictionaryStubHTTP(status: 200, body: detailedBody)
        let request = TranslationAIRequest(
            id: UUID(),
            action: .googleTranslate,
            settings: TranslationAISettings(endpoint: "https://translate.googleapis.com", model: "", credential: ""),
            content: "resilient",
            source: "en",
            target: "zh-Hans",
            detailedWord: true
        )
        let result = try await TranslationOpenAIClient(transport: transport).perform(request)
        guard case .detailed(let summary, let entry) = result else {
            Issue.record("Expected detailed Google dictionary result")
            return
        }
        #expect(summary == "有韧性的")
        #expect(entry.phonetics.first?.notation == "/rɪˈzɪliənt/")
        #expect(entry.definitions.first?.partOfSpeech == "adj.")
        #expect(entry.definitions.first?.meanings == ["有弹性的", "有复原力的"])
        #expect(entry.synonyms.contains("flexible"))
        #expect(entry.examples.first?.source == "Resilient systems recover quickly.")

        let sentURL = try #require(await transport.lastURL?.absoluteString)
        #expect(sentURL.contains("dt=bd") && sentURL.contains("dt=md") && sentURL.contains("dt=ex"))
    }

    @Test func aiDictionaryParserDecodesFencedJSONAndFallsBackOnPlainText() throws {
        let fenced = """
        ```json
        {
          "headword": "ubiquitous",
          "summary": "无处不在的",
          "tags": ["GRE", "TOEFL"],
          "phonetics": [
            {"accent": "英", "notation": "/juːˈbɪkwɪtəs/", "speechLanguage": "en-GB"},
            {"accent": "美", "notation": "/juːˈbɪkwɪtəs/", "speechLanguage": "en-US"}
          ],
          "definitions": [
            {"partOfSpeech": "adjective", "meanings": ["无处不在的", "普遍存在的"], "englishDefinitions": ["present everywhere"]}
          ],
          "inflections": [{"label": "名词", "form": "ubiquity"}],
          "collocations": [{"phrase": "ubiquitous computing", "translation": "普适计算"}],
          "examples": [{"source": "Smartphones are ubiquitous.", "translation": "智能手机无处不在。"}],
          "synonyms": ["omnipresent", "pervasive"],
          "antonyms": ["rare"],
          "etymology": "源自拉丁语 ubique"
        }
        ```
        """
        let parsed = try #require(TranslationAIDictionaryParser.parse(raw: fenced, query: "ubiquitous", sourceLanguage: "en"))
        let entry = try #require(parsed.entry)
        #expect(parsed.text == "无处不在的")
        #expect(entry.tags == ["GRE", "TOEFL"])
        #expect(entry.definitions.first?.partOfSpeech == "adj.")
        #expect(entry.inflections.first?.form == "ubiquity")
        #expect(entry.synonyms == ["omnipresent", "pervasive"])
        #expect(entry.antonyms == ["rare"])
        #expect(entry.formattedMarkdown().contains("# ubiquitous"))

        #expect(TranslationAIDictionaryParser.parse(raw: "普通纯译文结果", query: "hello", sourceLanguage: "en") == nil)
    }

    @Test func entryMergeFillsMissingPhoneticsAndFormsFromOfflineFallback() {
        let remote = WordDictionaryEntry(
            headword: "fetch",
            sourceKind: .googleDictionary,
            dictionaryLabel: "Google 词典",
            summaryTranslation: "获取",
            definitions: [WordDefinitionGroup(partOfSpeech: "v.", meanings: ["获取", "取来"])]
        )
        let local = WordDictionaryEntry(
            headword: "fetch",
            sourceKind: .appleDictionary,
            dictionaryLabel: "Apple 系统词典 (离线)",
            phonetics: [WordPhonetic(accent: "英", notation: "/fetʃ/", speechLanguage: "en-GB")],
            inflections: [WordInflection(label: "过去式", form: "fetched")],
            etymology: "Old English feccan"
        )
        let merged = remote.merged(with: local)
        #expect(merged.sourceKind == .googleDictionary)
        #expect(merged.phonetics.count == 1)
        #expect(merged.inflections.first?.form == "fetched")
        #expect(merged.etymology == "Old English feccan")
        #expect(merged.definitions.first?.meanings == ["获取", "取来"])
    }
}

private actor DictionaryStubHTTP: TranslationHTTPTransport {
    let status: Int
    let body: String
    private(set) var lastURL: URL?

    init(status: Int, body: String) {
        self.status = status
        self.body = body
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lastURL = request.url
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
