import CoreServices.DictionaryServices
import Foundation
import NaturalLanguage

protocol LocalDictionaryLookingUp: Sendable {
    func lookup(_ term: String, sourceLanguage: String?, targetLanguage: String) -> WordDictionaryEntry?
}

struct AppleLocalDictionaryService: LocalDictionaryLookingUp {
    typealias RawLookup = @Sendable (String) -> String?
    private let rawLookup: RawLookup

    init(rawLookup: @escaping RawLookup = AppleLocalDictionaryService.systemLookup) {
        self.rawLookup = rawLookup
    }

    func lookup(_ term: String, sourceLanguage: String?, targetLanguage: String) -> WordDictionaryEntry? {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.utf8.count <= 256 else { return nil }

        if let raw = rawLookup(cleaned), let parsed = Self.parseDefinitionText(raw, query: cleaned) {
            return parsed
        }

        if let lemma = Self.lemma(for: cleaned, sourceLanguage: sourceLanguage),
           lemma.caseInsensitiveCompare(cleaned) != .orderedSame,
           let raw = rawLookup(lemma),
           let parsed = Self.parseDefinitionText(raw, query: lemma) {
            return parsed
        }
        return nil
    }

    static func systemLookup(_ term: String) -> String? {
        let nsString = term as NSString
        let range = CFRange(location: 0, length: nsString.length)
        guard let definition = DCSCopyTextDefinition(nil, nsString, range) else { return nil }
        let text = definition.takeRetainedValue() as String
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func systemDictionaryURL(for term: String) -> URL? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        return URL(string: "dict://\(encoded)")
    }

    static func lemma(for term: String, sourceLanguage: String?) -> String? {
        guard !term.contains(where: \.isWhitespace) else { return nil }
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = term
        if let sourceLanguage, sourceLanguage != "auto" {
            tagger.setLanguage(NLLanguage(rawValue: sourceLanguage), range: term.startIndex..<term.endIndex)
        }
        let (tag, _) = tagger.tag(at: term.startIndex, unit: .word, scheme: .lemma)
        let candidate = tag?.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidate, !candidate.isEmpty else { return nil }
        return candidate
    }

    static func parseDefinitionText(_ raw: String, query: String) -> WordDictionaryEntry? {
        let normalizedRaw = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedRaw.isEmpty else { return nil }

        var headword = query
        var working = normalizedRaw
        var phonetics: [WordPhonetic] = []

        if let firstPipe = working.firstIndex(of: "|"),
           let secondPipe = working[working.index(after: firstPipe)...].firstIndex(of: "|") {
            let prefix = working[..<firstPipe].trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty, prefix.count <= 48, !prefix.contains("\n") {
                headword = prefix
            }
            let rawPhonetic = working[working.index(after: firstPipe)..<secondPipe]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            working = String(working[working.index(after: secondPipe)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = working.components(separatedBy: "\n").first ?? ""
            let linePhonetics = parsePhonetics(firstLine, allowGenericFallback: false)
            if !linePhonetics.isEmpty {
                phonetics = linePhonetics
                if let newline = working.firstIndex(of: "\n") {
                    working = String(working[working.index(after: newline)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else {
                phonetics = parsePhonetics(rawPhonetic, allowGenericFallback: true)
            }
        } else if let chineseHeader = extractChineseHeadwordAndPinyin(from: working) {
            headword = chineseHeader.headword
            phonetics = [WordPhonetic(accent: "拼音", notation: chineseHeader.pinyin, speechLanguage: "zh-CN")]
            working = chineseHeader.body
        } else {
            phonetics = parsePhonetics(working.components(separatedBy: "\n").first ?? "", allowGenericFallback: true)
        }

        let isASCIIQuery = query.unicodeScalars.allSatisfy(\.isASCII) && query.contains(where: \.isLetter)
        if isASCIIQuery,
           headword.unicodeScalars.contains(where: isCJK),
           headword.caseInsensitiveCompare(query) != .orderedSame {
            return nil
        }

        let (bodyWithoutOrigin, etymology) = splitTrailingSection(working, marker: "ORIGIN")
        let (bodyWithoutDerivatives, derivativesText) = splitTrailingSection(bodyWithoutOrigin, marker: "DERIVATIVES")
        let (mainBody, phrasesText) = splitTrailingSection(bodyWithoutDerivatives, marker: "PHRASES")

        let parsedBody = parseMainBody(mainBody)
        var collocations = parseCollocations(phrasesText)
        for item in parsedBody.collocations where collocations.count < 6 {
            if !collocations.contains(where: { $0.phrase.caseInsensitiveCompare(item.phrase) == .orderedSame }) {
                collocations.append(item)
            }
        }
        var inflections = parseInflections(derivativesText, raw: normalizedRaw)
        for item in parsedBody.inflections where !inflections.contains(where: { $0.label == item.label && $0.form == item.form }) {
            inflections.insert(item, at: 0)
        }

        let summary: String
        if let firstGroup = parsedBody.definitions.first, !firstGroup.meanings.isEmpty {
            summary = firstGroup.meanings.prefix(2).joined(separator: "；")
        } else {
            summary = mainBody
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
                .map { String($0.prefix(160)) } ?? ""
        }

        return WordDictionaryEntry(
            headword: headword,
            sourceKind: .appleDictionary,
            dictionaryLabel: "Apple 系统词典 (离线)",
            phonetics: phonetics,
            summaryTranslation: summary,
            definitions: parsedBody.definitions,
            inflections: inflections,
            collocations: collocations,
            examples: parsedBody.examples,
            etymology: etymology,
            rawSystemDefinition: normalizedRaw
        )
    }

    private struct ParsedBody {
        var definitions: [WordDefinitionGroup]
        var inflections: [WordInflection]
        var collocations: [WordCollocation]
        var examples: [WordExample]
    }

    private static func extractChineseHeadwordAndPinyin(from text: String) -> (headword: String, pinyin: String, body: String)? {
        let pattern = #"^([^\s|]+)\s+([a-zA-Zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜüńňǹɑɡ,·]+)\s+(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let hwRange = Range(match.range(at: 1), in: text),
              let pyRange = Range(match.range(at: 2), in: text),
              let bodyRange = Range(match.range(at: 3), in: text) else {
            return nil
        }
        let hw = String(text[hwRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard hw.unicodeScalars.contains(where: isCJK) else { return nil }
        let py = String(text[pyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let body = String(text[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (hw, py, body)
    }

    private static func parsePhonetics(_ text: String, allowGenericFallback: Bool) -> [WordPhonetic] {
        var result: [WordPhonetic] = []

        func extract(_ patterns: [String]) -> String? {
            for pattern in patterns {
                if let regex = try? NSRegularExpression(pattern: pattern),
                   let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let range = Range(match.range(at: 1), in: text) {
                    let raw = String(text[range])
                    let primary = raw.split(separator: ",").first.map(String.init) ?? raw
                    let cleaned = primary.trimmingCharacters(in: CharacterSet(charactersIn: "/; "))
                    if !cleaned.isEmpty {
                        return cleaned
                    }
                }
            }
            return nil
        }

        if let bre = extract([
            #"(?:BrE|英)\s*/([^/\n]+)/"#,
            #"(?:BrE|英)\s+([^/\|\n]+?)(?=\s*(?:,\s*(?:NAmE|AmE|美)\b|\||$|\n))"#
        ]) {
            result.append(WordPhonetic(accent: "英", notation: "/\(bre)/", speechLanguage: "en-GB"))
        }
        if let ame = extract([
            #"(?:NAmE|AmE|美)\s*/([^/\n]+)/"#,
            #"(?:NAmE|AmE|美)\s+([^/\|\n]+?)(?=\s*(?:\||$|\n))"#
        ]) {
            result.append(WordPhonetic(accent: "美", notation: "/\(ame)/", speechLanguage: "en-US"))
        }

        if allowGenericFallback, result.isEmpty, !text.isEmpty, text.count <= 48 {
            let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            if !cleaned.isEmpty, !cleaned.contains(" ") || cleaned.count <= 24 {
                result.append(WordPhonetic(accent: "音标", notation: "/\(cleaned)/", speechLanguage: "en-US"))
            }
        }
        return result
    }

    private static func splitTrailingSection(_ text: String, marker: String) -> (body: String, section: String?) {
        guard let range = text.range(of: marker) else { return (text, nil) }
        let before = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let after = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (before, after.isEmpty ? nil : after)
    }

    private static func splitSections(_ text: String) -> [String] {
        if text.contains("▶") {
            return text.components(separatedBy: "▶")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        let pattern = #"(?:^|\s)([A-Z])\.\s+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [text]
        }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var sectionStarts: [Range<String.Index>] = []
        var expectedScalar: UInt32 = UnicodeScalar("A").value
        for match in matches {
            guard let fullRange = Range(match.range, in: text),
                  let letterRange = Range(match.range(at: 1), in: text),
                  let scalar = text[letterRange].unicodeScalars.first?.value,
                  scalar == expectedScalar else {
                continue
            }
            sectionStarts.append(fullRange)
            expectedScalar += 1
        }
        guard !sectionStarts.isEmpty else {
            return [text]
        }

        var chunks: [String] = []
        for idx in sectionStarts.indices {
            let start = sectionStarts[idx].upperBound
            let end = idx + 1 < sectionStarts.count ? sectionStarts[idx + 1].lowerBound : text.endIndex
            let chunk = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { chunks.append(chunk) }
        }
        return chunks.isEmpty ? [text] : chunks
    }

    private static func parseMainBody(_ text: String) -> ParsedBody {
        let chunks = splitSections(text)
        let posTokens = [
            "transitive verb", "intransitive verb", "plural noun", "countable noun", "uncountable noun",
            "adverb phrase", "phrasal verb", "modal verb", "auxiliary verb",
            "adjective", "adverb", "preposition", "conjunction", "pronoun",
            "interjection", "exclamation", "determiner", "abbreviation",
            "noun", "verb", #"vt\."#, #"vi\."#, #"adj\."#, #"adv\."#, #"prep\."#, #"conj\."#, #"pron\."#, #"n\."#, #"v\."#
        ].joined(separator: "|")
        let fullPOSPattern = #"^([a-z][a-z\- ]{1,22}?)\s+(\b(?:"# + posTokens + #")\b)(?:\s+|$)"#
        let simplePOSPattern = #"^("# + posTokens + #")(?:\s+|$)"#
        let fullPOSRegex = try? NSRegularExpression(pattern: fullPOSPattern)
        let simplePOSRegex = try? NSRegularExpression(pattern: simplePOSPattern, options: [.caseInsensitive])

        var groups: [WordDefinitionGroup] = []
        var inflections: [WordInflection] = []
        var collocations: [WordCollocation] = []
        var examples: [WordExample] = []

        for chunk in chunks {
            var pos = ""
            var content = chunk

            if let regex = simplePOSRegex,
               let match = regex.firstMatch(in: chunk, range: NSRange(chunk.startIndex..., in: chunk)),
               let posRange = Range(match.range(at: 1), in: chunk),
               let fullRange = Range(match.range, in: chunk) {
                pos = WordDictionaryEntry.normalizedPartOfSpeech(String(chunk[posRange]))
                content = String(chunk[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let regex = fullPOSRegex,
                      let match = regex.firstMatch(in: chunk, range: NSRange(chunk.startIndex..., in: chunk)),
                      let posRange = Range(match.range(at: 2), in: chunk),
                      let fullRange = Range(match.range, in: chunk) {
                let normalized = WordDictionaryEntry.normalizedPartOfSpeech(String(chunk[posRange]))
                if let prefixRange = Range(match.range(at: 1), in: chunk) {
                    let subForm = String(chunk[prefixRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    pos = subForm.isEmpty ? normalized : "\(normalized) · \(subForm)"
                } else {
                    pos = normalized
                }
                content = String(chunk[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let extractedComparison = extractComparativeSuperlative(from: content)
            content = extractedComparison.cleaned
            for item in extractedComparison.inflections where !inflections.contains(where: { $0.label == item.label && $0.form == item.form }) {
                inflections.append(item)
            }

            let senses = splitSenses(content)
            var currentMeaningsByPOS: [(pos: String, meanings: [String])] = []

            func appendMeaning(_ meaning: String, toPOS itemPOS: String) {
                if let existingIdx = currentMeaningsByPOS.firstIndex(where: { $0.pos == itemPOS }) {
                    if currentMeaningsByPOS[existingIdx].meanings.count < 6 {
                        currentMeaningsByPOS[existingIdx].meanings.append(meaning)
                    }
                } else {
                    currentMeaningsByPOS.append((pos: itemPOS, meanings: [meaning]))
                }
            }

            for sense in senses {
                var sensePOS = pos
                var workingSense = sense
                if sensePOS.isEmpty,
                   let cjkPOSMatch = extractChineseLeadingPOS(from: workingSense) {
                    sensePOS = cjkPOSMatch.pos
                    workingSense = cjkPOSMatch.body
                }

                let segments = workingSense.components(separatedBy: "▸")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard let firstSegment = segments.first else { continue }

                var meaning = firstSegment.trimmingCharacters(in: CharacterSet(charactersIn: " ;；\t\n"))
                if segments.count == 1,
                   !meaning.unicodeScalars.contains(where: isCJK),
                   let colon = meaning.firstIndex(of: ":") {
                    meaning = String(meaning[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if !meaning.isEmpty {
                    appendMeaning(meaning, toPOS: sensePOS)
                }

                for snippet in segments.dropFirst() {
                    let parsed = splitBilingualSnippet(snippet)
                    guard !parsed.source.isEmpty else { continue }
                    if isCollocationSnippet(source: parsed.source, translation: parsed.translation) {
                        if collocations.count < 5,
                           !collocations.contains(where: { $0.phrase.caseInsensitiveCompare(parsed.source) == .orderedSame }) {
                            collocations.append(WordCollocation(phrase: parsed.source, translation: parsed.translation))
                        }
                    } else if examples.count < 5,
                              !examples.contains(where: { $0.source.caseInsensitiveCompare(parsed.source) == .orderedSame }) {
                        examples.append(WordExample(source: parsed.source, translation: parsed.translation))
                    }
                }
            }

            for bucket in currentMeaningsByPOS where !bucket.meanings.isEmpty {
                if let existingGroupIdx = groups.firstIndex(where: { !bucket.pos.isEmpty && $0.partOfSpeech == bucket.pos }) {
                    let merged = (groups[existingGroupIdx].meanings + bucket.meanings).prefix(6)
                    groups[existingGroupIdx] = WordDefinitionGroup(
                        partOfSpeech: bucket.pos,
                        meanings: Array(merged),
                        englishDefinitions: groups[existingGroupIdx].englishDefinitions
                    )
                } else if groups.count < 6 {
                    groups.append(WordDefinitionGroup(partOfSpeech: bucket.pos, meanings: Array(bucket.meanings.prefix(6))))
                }
            }
        }

        return ParsedBody(definitions: groups, inflections: inflections, collocations: collocations, examples: examples)
    }

    private static func extractComparativeSuperlative(from text: String) -> (cleaned: String, inflections: [WordInflection]) {
        var resultText = text
        var items: [WordInflection] = []
        let patterns: [(String, String)] = [
            ("比较级", #"comparative\s+form\s+([A-Za-z-]+)"#),
            ("最高级", #"superlative\s+form\s+([A-Za-z-]+)"#)
        ]
        for (label, pattern) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: resultText, range: NSRange(resultText.startIndex..., in: resultText)),
               let fullRange = Range(match.range, in: resultText),
               let wordRange = Range(match.range(at: 1), in: resultText) {
                items.append(WordInflection(label: label, form: String(resultText[wordRange])))
                resultText.removeSubrange(fullRange)
            }
        }
        return (resultText.trimmingCharacters(in: .whitespacesAndNewlines), items)
    }

    private static func splitSenses(_ content: String) -> [String] {
        var normalized = content.replacingOccurrences(of: #"\s*\n+\s*"#, with: " ", options: .regularExpression)
        normalized = normalized.replacingOccurrences(of: "[\u{2460}-\u{2473}\u{3251}-\u{325F}\u{32B1}-\u{32BF}]", with: "\n", options: .regularExpression)
        normalized = normalized.replacingOccurrences(of: #"(?:^|\s)(\d+)\.\s+"#, with: "\n", options: .regularExpression)
        let items = normalized
            .components(separatedBy: "\n")
            .flatMap { $0.components(separatedBy: "•") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return items.isEmpty ? (content.isEmpty ? [] : [content]) : items
    }

    private static func extractChineseLeadingPOS(from text: String) -> (pos: String, body: String)? {
        let pattern = #"^([名动形副代介连叹助量数])\s+(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let posRange = Range(match.range(at: 1), in: text),
              let bodyRange = Range(match.range(at: 2), in: text) else {
            return nil
        }
        return (
            WordDictionaryEntry.normalizedPartOfSpeech(String(text[posRange])),
            String(text[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func splitBilingualSnippet(_ raw: String) -> (source: String, translation: String) {
        let cleaned = raw.replacingOccurrences(of: #"→.*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return ("", "") }

        var seenLatin = false
        for idx in cleaned.indices {
            let scalar = cleaned[idx].unicodeScalars.first!
            if scalar.isASCII && CharacterSet.letters.contains(scalar) {
                seenLatin = true
                continue
            }
            if seenLatin && (isCJK(scalar) || cleaned[idx] == "（" || cleaned[idx] == "「" || cleaned[idx] == "《") {
                let src = String(cleaned[..<idx]).trimmingCharacters(in: CharacterSet(charactersIn: " ;；\t\n"))
                let dst = String(cleaned[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return (src, dst)
            }
        }
        return (cleaned, "")
    }

    private static func isCollocationSnippet(source: String, translation: String) -> Bool {
        if source.hasSuffix("?") || source.hasSuffix("!") { return false }
        if source.hasPrefix("to ") || source.contains(" sb") || source.contains(" sth") {
            return true
        }
        let wordCount = source.split(whereSeparator: \.isWhitespace).count
        return wordCount <= 3 && !translation.isEmpty && translation.count <= 24
    }

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    private static func parseCollocations(_ section: String?) -> [WordCollocation] {
        guard let section, !section.isEmpty else { return [] }
        let items = section.components(separatedBy: "•")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return items.prefix(4).compactMap { item in
            let parts = item.split(separator: "  ", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2 {
                return WordCollocation(phrase: parts[0], translation: parts[1])
            }
            return WordCollocation(phrase: item, translation: "")
        }
    }

    private static func parseInflections(_ derivatives: String?, raw: String) -> [WordInflection] {
        var result: [WordInflection] = []
        let labels: [(String, String)] = [
            ("过去式", #"(?:past|过去式)\s+([A-Za-z-]+)"#),
            ("过去分词", #"(?:past\s+participle|过去分词)\s+([A-Za-z-]+)"#),
            ("现在分词", #"(?:present\s+participle|现在分词)\s+([A-Za-z-]+)"#),
            ("复数", #"(?:plural|复数)\s+([A-Za-z-]+)"#)
        ]
        for (label, pattern) in labels {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
               let range = Range(match.range(at: 1), in: raw) {
                result.append(WordInflection(label: label, form: String(raw[range])))
            }
        }
        if let derivatives, !derivatives.isEmpty {
            let tokens = derivatives
                .components(separatedBy: CharacterSet(charactersIn: ",;\n•"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for token in tokens.prefix(4) {
                let words = token.split(separator: " ", maxSplits: 1).map(String.init)
                if words.count == 2 {
                    result.append(WordInflection(label: WordDictionaryEntry.normalizedPartOfSpeech(words[1]), form: words[0]))
                }
            }
        }
        return result
    }
}
