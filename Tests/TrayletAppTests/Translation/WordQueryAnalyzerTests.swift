import Testing
@testable import TrayletApp

@Suite("Word Query Analyzer")
struct WordQueryAnalyzerTests {
    @Test func classifiesWordsPhrasesAndSentencesAccurately() {
        let word = WordQueryAnalyzer.analyze("  \"resilient.\" ")
        #expect(word.kind == .word)
        #expect(word.normalizedTerm == "resilient")
        #expect(word.identifierSplit == nil)

        let phrase = WordQueryAnalyzer.analyze("liquid glass effect")
        #expect(phrase.kind == .phrase)

        let sentence = WordQueryAnalyzer.analyze("Liquid Glass adapts to its background, keeping controls legible.")
        #expect(sentence.kind == .sentence)

        let chineseWord = WordQueryAnalyzer.analyze("可观测性")
        #expect(chineseWord.kind == .word)

        let chineseWordWithPeriod = WordQueryAnalyzer.analyze("可观测性。")
        #expect(chineseWordWithPeriod.kind == .word)
        #expect(chineseWordWithPeriod.normalizedTerm == "可观测性")

        let shortSentence = WordQueryAnalyzer.analyze("Retry this synthetic sentence.")
        #expect(shortSentence.kind == .sentence)
        #expect(shortSentence.normalizedTerm == "Retry this synthetic sentence.")

        let chineseSentence = WordQueryAnalyzer.analyze("这是一个包含标点符号的完整句子。")
        #expect(chineseSentence.kind == .sentence)
    }

    @Test func splitsCodeIdentifiersWithoutBreakingHyphenatedEnglishWords() {
        let camel = WordQueryAnalyzer.analyze("fetchUserProfile")
        #expect(camel.kind == .word)
        #expect(camel.identifierSplit?.style == .camelCase)
        #expect(camel.identifierSplit?.tokens == ["fetch", "user", "profile"])
        #expect(camel.identifierSplit?.joinedPhrase == "fetch user profile")

        let acronym = WordQueryAnalyzer.analyze("parseHTTPResponse")
        #expect(acronym.identifierSplit?.tokens == ["parse", "HTTP", "response"])

        let snake = WordQueryAnalyzer.analyze("scroll_capture_driver")
        #expect(snake.identifierSplit?.style == .snakeCase)
        #expect(snake.identifierSplit?.tokens == ["scroll", "capture", "driver"])

        let kebab = WordQueryAnalyzer.analyze("my-custom-component")
        #expect(kebab.identifierSplit?.style == .kebabCase)
        #expect(kebab.identifierSplit?.tokens == ["my", "custom", "component"])

        let hyphenatedEnglish = WordQueryAnalyzer.analyze("well-known")
        #expect(hyphenatedEnglish.identifierSplit == nil)
        #expect(hyphenatedEnglish.kind == .word)

        let disabled = WordQueryAnalyzer.analyze("fetchUserProfile", splitIdentifiers: false)
        #expect(disabled.identifierSplit == nil)
    }

    @Test func autoSelectionFilterRejectsNoiseAndAcceptsValidWords() {
        #expect(!WordQueryAnalyzer.isValidAutoSelection(""))
        #expect(!WordQueryAnalyzer.isValidAutoSelection("   \n  "))
        #expect(!WordQueryAnalyzer.isValidAutoSelection("123456"))
        #expect(!WordQueryAnalyzer.isValidAutoSelection("a"))
        #expect(!WordQueryAnalyzer.isValidAutoSelection("https://example.com/docs"))
        #expect(!WordQueryAnalyzer.isValidAutoSelection("/usr/local/bin/traylet"))

        #expect(WordQueryAnalyzer.isValidAutoSelection("韧"))
        #expect(WordQueryAnalyzer.isValidAutoSelection("resilient"))
        #expect(WordQueryAnalyzer.isValidAutoSelection("Hello, world!"))
    }
}
