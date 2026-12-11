import Foundation

enum TranslationQueryKind: String, Equatable, Sendable {
    case word
    case phrase
    case sentence
}

enum CodeIdentifierStyle: String, Equatable, Sendable {
    case camelCase
    case snakeCase
    case kebabCase
}

struct CodeIdentifierSplit: Equatable, Sendable {
    let original: String
    let tokens: [String]
    let style: CodeIdentifierStyle

    var joinedPhrase: String {
        tokens.joined(separator: " ")
    }
}

struct WordQueryAnalysis: Equatable, Sendable {
    let original: String
    let normalizedTerm: String
    let kind: TranslationQueryKind
    let identifierSplit: CodeIdentifierSplit?

    var isWordOrPhrase: Bool {
        kind == .word || kind == .phrase
    }
}

enum WordQueryAnalyzer {
    private static let englishJoiners: Set<String> = ["of", "in", "the", "a", "an", "to", "by", "at", "on", "for"]

    static func analyze(_ rawText: String, splitIdentifiers: Bool = true) -> WordQueryAnalysis {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return WordQueryAnalysis(original: rawText, normalizedTerm: "", kind: .sentence, identifierSplit: nil)
        }

        let normalized = normalizeTerm(trimmed)
        if splitIdentifiers, let split = splitCodeIdentifier(normalized) {
            return WordQueryAnalysis(
                original: rawText,
                normalizedTerm: normalized,
                kind: .word,
                identifierSplit: split
            )
        }

        let kind = classify(normalized)
        return WordQueryAnalysis(
            original: rawText,
            normalizedTerm: normalized,
            kind: kind,
            identifierSplit: nil
        )
    }

    /// Filters non-translatable noise for automatic mouse-selection triggers (pure numbers, URLs, paths, single Latin symbols).
    static func isValidAutoSelection(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 5_000 else { return false }

        let lower = trimmed.lowercased()
        if !trimmed.contains(where: \.isWhitespace) {
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") || lower.hasPrefix("mailto:") {
                return false
            }
            if lower.hasPrefix("www.") && trimmed.contains(".") {
                return false
            }
            if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") {
                return false
            }
        }

        let hasLetterOrIdeograph = trimmed.unicodeScalars.contains { scalar in
            CharacterSet.letters.contains(scalar) || isCJK(scalar)
        }
        guard hasLetterOrIdeograph else { return false }

        if trimmed.count == 1, let scalar = trimmed.unicodeScalars.first, !isCJK(scalar) {
            return false
        }
        return true
    }

    static func splitCodeIdentifier(_ token: String) -> CodeIdentifierSplit? {
        guard !token.isEmpty, token.count <= 80, !token.contains(where: \.isWhitespace) else {
            return nil
        }

        if token.contains("_") {
            let parts = token.split(separator: "_", omittingEmptySubsequences: true).map(String.init)
            let alphanumeric = parts.filter { $0.unicodeScalars.allSatisfy(isIdentifierScalar) }
            guard alphanumeric.count == parts.count, parts.count >= 2 else { return nil }
            let formatted = parts.map(formatIdentifierToken)
            return CodeIdentifierSplit(original: token, tokens: formatted, style: .snakeCase)
        }

        if token.contains("-") {
            let parts = token.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
            let validParts = parts.allSatisfy { $0.unicodeScalars.allSatisfy(isIdentifierScalar) }
            guard validParts, parts.count >= 2 else { return nil }
            let hasUpperOrDigit = token.contains(where: { $0.isUppercase || $0.isNumber })
            let hasEnglishJoiner = parts.dropFirst().dropLast().contains { englishJoiners.contains($0.lowercased()) }
            guard (parts.count >= 3 || hasUpperOrDigit) && !hasEnglishJoiner else { return nil }
            return CodeIdentifierSplit(original: token, tokens: parts.map(formatIdentifierToken), style: .kebabCase)
        }

        guard token.unicodeScalars.allSatisfy(isIdentifierScalar),
              token.contains(where: \.isLowercase),
              token.contains(where: \.isUppercase) else {
            return nil
        }

        let tokens = splitCamelTokens(token)
        guard tokens.count >= 2 else { return nil }
        return CodeIdentifierSplit(original: token, tokens: tokens.map(formatIdentifierToken), style: .camelCase)
    }

    private static func splitCamelTokens(_ token: String) -> [String] {
        let chars = Array(token)
        guard !chars.isEmpty else { return [] }
        var result: [String] = []
        var current = ""

        for index in chars.indices {
            let ch = chars[index]
            if !current.isEmpty {
                let prev = chars[index - 1]
                let next: Character? = index + 1 < chars.count ? chars[index + 1] : nil
                let isLowerToUpper = prev.isLowercase && ch.isUppercase
                let isAcronymEnd = prev.isUppercase && ch.isUppercase && (next?.isLowercase == true)
                let isDigitBoundary = (prev.isNumber != ch.isNumber) && !ch.isLowercase
                if isLowerToUpper || isAcronymEnd || isDigitBoundary {
                    result.append(current)
                    current = ""
                }
            }
            current.append(ch)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func formatIdentifierToken(_ token: String) -> String {
        let isAcronym = token.count >= 2 && token.allSatisfy { $0.isUppercase || $0.isNumber }
        return isAcronym ? token : token.lowercased()
    }

    private static func isIdentifierScalar(_ scalar: UnicodeScalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar)
    }

    private static func normalizeTerm(_ text: String) -> String {
        var value = text
        let pairs: [(Character, Character)] = [
            ("\"", "\""), ("'", "'"), ("`", "`"),
            ("“", "”"), ("‘", "’"), ("(", ")"), ("[", "]")
        ]
        for (open, close) in pairs where value.count >= 2 && value.first == open && value.last == close {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !value.contains(where: \.isNewline),
           !value.contains(where: \.isWhitespace),
           value.count <= 60,
           let last = value.last,
           [".", ",", ";", ":", "。", "，", "；", "："].contains(last) {
            let body = String(value.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            let isCJKWord = !body.unicodeScalars.contains(where: isCJK) || body.count <= 4
            if !body.isEmpty, isCJKWord, !body.contains(where: { $0 == "." || $0 == "。" }) {
                value = body
            }
        }
        return value
    }

    private static func classify(_ text: String) -> TranslationQueryKind {
        if text.contains(where: \.isNewline) || text.count > 80 {
            return .sentence
        }
        let sentencePunctuation = CharacterSet(charactersIn: ",;:?!，。！？；：")
        if text.unicodeScalars.contains(where: { sentencePunctuation.contains($0) }) {
            return .sentence
        }
        if text.contains(where: \.isWhitespace), text.contains(".") {
            return .sentence
        }

        let containsCJK = text.unicodeScalars.contains(where: isCJK)
        if containsCJK {
            let words = text.split(whereSeparator: \.isWhitespace)
            if words.count <= 1 {
                if text.count <= 4 { return .word }
                if text.count <= 8 { return .phrase }
                return .sentence
            }
            return words.count <= 3 && text.count <= 16 ? .phrase : .sentence
        }

        let words = text.split(whereSeparator: \.isWhitespace)
        if words.count == 1 && text.count <= 40 {
            return .word
        }
        if (2...4).contains(words.count) && text.count <= 48 {
            return .phrase
        }
        return .sentence
    }

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x309F,
             0x30A0...0x30FF,
             0x31F0...0x31FF,
             0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xAC00...0xD7AF,
             0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }
}
