import Foundation

enum DictionarySourceKind: String, Equatable, Sendable {
    case appleDictionary
    case googleDictionary
    case aiDictionary
}

struct WordPhonetic: Equatable, Sendable, Identifiable {
    let accent: String
    let notation: String
    let speechLanguage: String

    var id: String { "\(accent)-\(notation)" }
}

struct WordDefinitionGroup: Equatable, Sendable, Identifiable {
    let partOfSpeech: String
    let meanings: [String]
    let englishDefinitions: [String]

    var id: String { "\(partOfSpeech)-\(meanings.joined(separator: "|"))" }

    init(partOfSpeech: String, meanings: [String], englishDefinitions: [String] = []) {
        self.partOfSpeech = partOfSpeech
        self.meanings = meanings
        self.englishDefinitions = englishDefinitions
    }
}

struct WordInflection: Equatable, Sendable, Identifiable {
    let label: String
    let form: String

    var id: String { "\(label)-\(form)" }
}

struct WordCollocation: Equatable, Sendable, Identifiable {
    let phrase: String
    let translation: String

    var id: String { "\(phrase)-\(translation)" }
}

struct WordExample: Equatable, Sendable, Identifiable {
    let source: String
    let translation: String

    var id: String { "\(source)-\(translation)" }
}

struct WordDictionaryEntry: Equatable, Sendable {
    let headword: String
    let sourceKind: DictionarySourceKind
    let dictionaryLabel: String
    let tags: [String]
    let phonetics: [WordPhonetic]
    let summaryTranslation: String
    let definitions: [WordDefinitionGroup]
    let inflections: [WordInflection]
    let collocations: [WordCollocation]
    let examples: [WordExample]
    let synonyms: [String]
    let antonyms: [String]
    let etymology: String?
    let rawSystemDefinition: String?

    init(
        headword: String,
        sourceKind: DictionarySourceKind,
        dictionaryLabel: String,
        tags: [String] = [],
        phonetics: [WordPhonetic] = [],
        summaryTranslation: String = "",
        definitions: [WordDefinitionGroup] = [],
        inflections: [WordInflection] = [],
        collocations: [WordCollocation] = [],
        examples: [WordExample] = [],
        synonyms: [String] = [],
        antonyms: [String] = [],
        etymology: String? = nil,
        rawSystemDefinition: String? = nil
    ) {
        self.headword = headword
        self.sourceKind = sourceKind
        self.dictionaryLabel = dictionaryLabel
        self.tags = tags
        self.phonetics = phonetics
        self.summaryTranslation = summaryTranslation
        self.definitions = definitions
        self.inflections = inflections
        self.collocations = collocations
        self.examples = examples
        self.synonyms = synonyms
        self.antonyms = antonyms
        self.etymology = etymology
        self.rawSystemDefinition = rawSystemDefinition
    }

    var isRich: Bool {
        !phonetics.isEmpty
            || !definitions.isEmpty
            || !inflections.isEmpty
            || !collocations.isEmpty
            || !examples.isEmpty
            || !synonyms.isEmpty
            || !antonyms.isEmpty
            || !(etymology?.isEmpty ?? true)
    }

    func merged(with fallback: WordDictionaryEntry?) -> WordDictionaryEntry {
        guard let fallback else { return self }

        var mergedPhonetics = phonetics
        for candidate in fallback.phonetics {
            let exists = mergedPhonetics.contains {
                $0.accent.caseInsensitiveCompare(candidate.accent) == .orderedSame
                    || $0.notation == candidate.notation
            }
            if !exists { mergedPhonetics.append(candidate) }
        }

        let mergedSummary = summaryTranslation.isEmpty ? fallback.summaryTranslation : summaryTranslation
        let mergedDefinitions = definitions.isEmpty ? fallback.definitions : definitions
        let mergedInflections = inflections.isEmpty ? fallback.inflections : inflections
        let mergedCollocations = collocations.isEmpty ? fallback.collocations : collocations
        let mergedExamples = examples.isEmpty ? fallback.examples : examples
        let mergedSynonyms = synonyms.isEmpty ? fallback.synonyms : synonyms
        let mergedAntonyms = antonyms.isEmpty ? fallback.antonyms : antonyms
        let mergedEtymology = (etymology?.isEmpty == false) ? etymology : fallback.etymology
        let mergedRaw = (rawSystemDefinition?.isEmpty == false) ? rawSystemDefinition : fallback.rawSystemDefinition

        return WordDictionaryEntry(
            headword: headword.isEmpty ? fallback.headword : headword,
            sourceKind: sourceKind,
            dictionaryLabel: dictionaryLabel,
            tags: tags.isEmpty ? fallback.tags : tags,
            phonetics: mergedPhonetics,
            summaryTranslation: mergedSummary,
            definitions: mergedDefinitions,
            inflections: mergedInflections,
            collocations: mergedCollocations,
            examples: mergedExamples,
            synonyms: mergedSynonyms,
            antonyms: mergedAntonyms,
            etymology: mergedEtymology,
            rawSystemDefinition: mergedRaw
        )
    }

    func formattedMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(headword)")
        if !tags.isEmpty {
            lines.append(tags.joined(separator: " · "))
        }
        if !phonetics.isEmpty {
            lines.append(phonetics.map { "\($0.accent) \($0.notation)" }.joined(separator: "  "))
        }
        if !summaryTranslation.isEmpty {
            lines.append("")
            lines.append("**摘要**: \(summaryTranslation)")
        }
        if !definitions.isEmpty {
            lines.append("")
            lines.append("## 释义")
            for group in definitions {
                if !group.partOfSpeech.isEmpty {
                    lines.append("### \(group.partOfSpeech)")
                }
                if group.meanings.count > 1 {
                    for (idx, meaning) in group.meanings.enumerated() {
                        lines.append("\(idx + 1). \(meaning)")
                    }
                } else if let meaning = group.meanings.first {
                    lines.append("- \(meaning)")
                }
                for gloss in group.englishDefinitions {
                    lines.append("  - \(gloss)")
                }
            }
        }
        if !inflections.isEmpty {
            lines.append("")
            lines.append("## 词态变形")
            lines.append(inflections.map { "\($0.label): \($0.form)" }.joined(separator: " · "))
        }
        if !collocations.isEmpty {
            lines.append("")
            lines.append("## 常用搭配")
            for item in collocations {
                lines.append("- \(item.phrase) — \(item.translation)")
            }
        }
        if !examples.isEmpty {
            lines.append("")
            lines.append("## 双语例句")
            for example in examples {
                lines.append("- \(example.source)")
                if !example.translation.isEmpty {
                    lines.append("  \(example.translation)")
                }
            }
        }
        if !synonyms.isEmpty {
            lines.append("")
            lines.append("**同义词**: \(synonyms.joined(separator: ", "))")
        }
        if !antonyms.isEmpty {
            lines.append("**反义词**: \(antonyms.joined(separator: ", "))")
        }
        if let etymology, !etymology.isEmpty {
            lines.append("")
            lines.append("**词根词源**: \(etymology)")
        }
        return lines.joined(separator: "\n")
    }

    static func normalizedPartOfSpeech(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "noun", "n", "n.", "plural noun", "countable noun", "uncountable noun", "名": return "n."
        case "transitive verb", "vt", "vt.": return "vt."
        case "intransitive verb", "vi", "vi.": return "vi."
        case "verb", "v", "v.", "phrasal verb", "modal verb", "auxiliary verb", "动": return "v."
        case "adjective", "adj", "adj.", "形": return "adj."
        case "adverb", "adv", "adv.", "adverb phrase", "副": return "adv."
        case "preposition", "prep", "prep.", "介": return "prep."
        case "conjunction", "conj", "conj.", "连": return "conj."
        case "pronoun", "pron", "pron.", "代": return "pron."
        case "interjection", "int", "int.", "interj", "interj.", "exclamation", "excl", "excl.", "叹": return "int."
        case "determiner", "det", "det.", "article", "art", "art.": return "det."
        case "abbreviation", "abbr", "abbr.": return "abbr."
        case "量": return "量词"
        case "数": return "数词"
        case "助": return "助词"
        default: return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
