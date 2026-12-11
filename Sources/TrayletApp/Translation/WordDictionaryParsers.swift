import Foundation

enum TranslationGoogleDictionaryParser {
    static func parse(object: [Any], query: String, sourceLanguage: String?) -> (text: String, entry: WordDictionaryEntry?)? {
        guard let rows = object.first as? [Any] else { return nil }
        let mainText = rows
            .compactMap { ($0 as? [Any])?.first as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mainText.isEmpty else { return nil }

        let detectedSource = (object.count > 2 ? object[2] as? String : nil) ?? sourceLanguage
        let speechLang = defaultSpeechLanguage(for: detectedSource)

        var phonetics: [WordPhonetic] = []
        for row in rows {
            guard let items = row as? [Any], items.count >= 4 else { continue }
            if let sourceTranslit = items[3] as? String,
               !sourceTranslit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let clean = sourceTranslit.trimmingCharacters(in: .whitespacesAndNewlines)
                let formatted = clean.hasPrefix("/") ? clean : "/\(clean)/"
                phonetics.append(WordPhonetic(accent: "音标", notation: formatted, speechLanguage: speechLang))
                break
            }
        }

        var definitionGroups: [WordDefinitionGroup] = []
        var englishGlossByPOS: [String: [String]] = [:]

        if object.count > 12, let mdList = object[12] as? [[Any]] {
            for posEntry in mdList {
                guard let rawPOS = posEntry.first as? String else { continue }
                let pos = WordDictionaryEntry.normalizedPartOfSpeech(rawPOS)
                if posEntry.count > 1, let defs = posEntry[1] as? [[Any]] {
                    let glosses = defs.compactMap { $0.first as? String }
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if !glosses.isEmpty {
                        englishGlossByPOS[pos, default: []].append(contentsOf: glosses.prefix(2))
                    }
                }
            }
        }

        if object.count > 1, let bdList = object[1] as? [[Any]] {
            for posEntry in bdList {
                guard let rawPOS = posEntry.first as? String else { continue }
                let pos = WordDictionaryEntry.normalizedPartOfSpeech(rawPOS)
                var meanings: [String] = []
                if posEntry.count > 1, let terms = posEntry[1] as? [String] {
                    meanings = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                }
                if meanings.isEmpty, posEntry.count > 2, let detailed = posEntry[2] as? [[Any]] {
                    meanings = detailed.compactMap { $0.first as? String }.filter { !$0.isEmpty }
                }
                let glosses = englishGlossByPOS.removeValue(forKey: pos) ?? []
                if !meanings.isEmpty || !glosses.isEmpty {
                    definitionGroups.append(WordDefinitionGroup(
                        partOfSpeech: pos,
                        meanings: Array(meanings.prefix(6)),
                        englishDefinitions: Array(glosses.prefix(2))
                    ))
                }
            }
        }

        for (pos, glosses) in englishGlossByPOS.sorted(by: { $0.key < $1.key }) where !glosses.isEmpty {
            definitionGroups.append(WordDefinitionGroup(partOfSpeech: pos, meanings: [], englishDefinitions: Array(glosses.prefix(2))))
        }

        var synonyms: [String] = []
        if object.count > 11, let ssList = object[11] as? [[Any]] {
            for posEntry in ssList {
                guard posEntry.count > 1, let groups = posEntry[1] as? [[Any]] else { continue }
                for group in groups {
                    if let words = group.first as? [String] {
                        for word in words where !word.isEmpty && !synonyms.contains(word) {
                            synonyms.append(word)
                            if synonyms.count >= 8 { break }
                        }
                    }
                    if synonyms.count >= 8 { break }
                }
                if synonyms.count >= 8 { break }
            }
        }

        var examples: [WordExample] = []
        if object.count > 13, let exRoot = object[13] as? [Any], let exList = exRoot.first as? [[Any]] {
            for item in exList.prefix(3) {
                guard let rawSource = item.first as? String else { continue }
                let cleanSource = stripHTML(rawSource)
                let cleanTarget = (item.count > 1 ? item[1] as? String : nil).map(stripHTML) ?? ""
                if !cleanSource.isEmpty {
                    examples.append(WordExample(source: cleanSource, translation: cleanTarget))
                }
            }
        }

        let entry = WordDictionaryEntry(
            headword: query.trimmingCharacters(in: .whitespacesAndNewlines),
            sourceKind: .googleDictionary,
            dictionaryLabel: "Google 词典",
            phonetics: phonetics,
            summaryTranslation: mainText,
            definitions: definitionGroups,
            examples: examples,
            synonyms: synonyms
        )
        return (mainText, entry.isRich ? entry : nil)
    }

    private static func stripHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func defaultSpeechLanguage(for code: String?) -> String {
        switch code?.lowercased() {
        case "en", nil: "en-US"
        case "ja": "ja-JP"
        case "ko": "ko-KR"
        case "fr": "fr-FR"
        case "de": "de-DE"
        case "zh-cn", "zh-hans": "zh-CN"
        case "zh-tw", "zh-hant": "zh-TW"
        default: code ?? "en-US"
        }
    }
}

enum TranslationAIDictionaryParser {
    private struct Payload: Decodable {
        struct PhoneticItem: Decodable {
            let accent: String?
            let notation: String?
            let speechLanguage: String?
        }
        struct DefinitionItem: Decodable {
            let partOfSpeech: String?
            let meanings: [String]?
            let englishDefinitions: [String]?
        }
        struct InflectionItem: Decodable {
            let label: String?
            let form: String?
        }
        struct CollocationItem: Decodable {
            let phrase: String?
            let translation: String?
        }
        struct ExampleItem: Decodable {
            let source: String?
            let translation: String?
        }

        let headword: String?
        let summary: String?
        let tags: [String]?
        let phonetics: [PhoneticItem]?
        let definitions: [DefinitionItem]?
        let inflections: [InflectionItem]?
        let collocations: [CollocationItem]?
        let examples: [ExampleItem]?
        let synonyms: [String]?
        let antonyms: [String]?
        let etymology: String?
    }

    static func parse(raw: String, query: String, sourceLanguage: String?) -> (text: String, entry: WordDictionaryEntry?)? {
        guard let jsonString = extractJSONObject(from: raw),
              let data = jsonString.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }

        let defaultSpeech = sourceLanguage ?? "en-US"
        let phonetics: [WordPhonetic] = (payload.phonetics ?? []).compactMap { item in
            let notation = (item.notation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !notation.isEmpty else { return nil }
            let accent = (item.accent ?? "音标").trimmingCharacters(in: .whitespacesAndNewlines)
            let lang: String
            if let explicit = item.speechLanguage, !explicit.isEmpty {
                lang = explicit
            } else if accent.contains("英") || accent.lowercased().contains("uk") || accent.lowercased().contains("br") {
                lang = "en-GB"
            } else if accent.contains("美") || accent.lowercased().contains("us") || accent.lowercased().contains("am") {
                lang = "en-US"
            } else {
                lang = defaultSpeech
            }
            return WordPhonetic(accent: accent, notation: notation, speechLanguage: lang)
        }

        let definitions: [WordDefinitionGroup] = (payload.definitions ?? []).compactMap { group in
            let meanings = (group.meanings ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let glosses = (group.englishDefinitions ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !meanings.isEmpty || !glosses.isEmpty else { return nil }
            let pos = WordDictionaryEntry.normalizedPartOfSpeech(group.partOfSpeech ?? "")
            return WordDefinitionGroup(partOfSpeech: pos, meanings: meanings, englishDefinitions: glosses)
        }

        let inflections: [WordInflection] = (payload.inflections ?? []).compactMap { item in
            let label = (item.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let form = (item.form ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !form.isEmpty else { return nil }
            return WordInflection(label: label.isEmpty ? "变形" : label, form: form)
        }

        let collocations: [WordCollocation] = (payload.collocations ?? []).compactMap { item in
            let phrase = (item.phrase ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let translation = (item.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else { return nil }
            return WordCollocation(phrase: phrase, translation: translation)
        }

        let examples: [WordExample] = (payload.examples ?? []).compactMap { item in
            let source = (item.source ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let translation = (item.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty else { return nil }
            return WordExample(source: source, translation: translation)
        }

        let summaryCandidate = (payload.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = !summaryCandidate.isEmpty
            ? summaryCandidate
            : (definitions.first?.meanings.prefix(2).joined(separator: "；") ?? query)

        let headword = (payload.headword ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = WordDictionaryEntry(
            headword: headword.isEmpty ? query.trimmingCharacters(in: .whitespacesAndNewlines) : headword,
            sourceKind: .aiDictionary,
            dictionaryLabel: "AI 详词",
            tags: (payload.tags ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            phonetics: phonetics,
            summaryTranslation: summary,
            definitions: definitions,
            inflections: inflections,
            collocations: collocations,
            examples: examples,
            synonyms: (payload.synonyms ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            antonyms: (payload.antonyms ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            etymology: payload.etymology?.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        guard entry.isRich else { return nil }
        return (summary, entry)
    }

    private static func extractJSONObject(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        return String(trimmed[start...end])
    }
}
