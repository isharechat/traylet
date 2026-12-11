import SwiftUI

struct WordDictionaryCardView: View {
    @ObservedObject var controller: TranslationController
    let entry: WordDictionaryEntry
    var compact: Bool = false

    @State private var etymologyExpanded = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            if let split = controller.queryAnalysis.identifierSplit {
                identifierSplitBanner(split)
            }

            VStack(alignment: .leading, spacing: compact ? 10 : 12) {
                headwordSection
                if shouldShowSummaryLine {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("译文"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(entry.summaryTranslation)
                            .font(compact ? .body.weight(.semibold) : .headline.weight(.semibold))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !entry.definitions.isEmpty {
                    Divider()
                    definitionsSection
                } else if !entry.summaryTranslation.isEmpty {
                    Divider()
                    Text(entry.summaryTranslation)
                        .font(.body)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !entry.inflections.isEmpty {
                    Divider()
                    inflectionsSection
                }

                if !entry.collocations.isEmpty {
                    Divider()
                    collocationsSection
                }

                if !entry.examples.isEmpty {
                    Divider()
                    examplesSection
                }

                if !entry.synonyms.isEmpty || !entry.antonyms.isEmpty {
                    Divider()
                    synonymsAntonymsSection
                }

                if let etymology = entry.etymology, !etymology.isEmpty {
                    Divider()
                    etymologySection(etymology)
                }
            }
            .padding(compact ? 12 : 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                colorScheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.92),
                in: RoundedRectangle(cornerRadius: Design.Radius.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Design.Radius.card)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.75)
            )

            if let phraseOutput = controller.identifierPhraseOutput,
               !phraseOutput.isEmpty,
               controller.queryAnalysis.identifierSplit != nil,
               !controller.useOriginalIdentifier {
                identifierPhraseCard(phraseOutput)
            }
        }
    }

    private func identifierSplitBanner(_ split: CodeIdentifierSplit) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(split.original)
                    .font(.caption.monospaced().weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button {
                    controller.toggleOriginalIdentifier()
                } label: {
                    Text(L(controller.useOriginalIdentifier ? "查拆词" : "查原词"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 5) {
                Text(L("已识别代码命名 · 拆词："))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach(split.tokens, id: \.self) { token in
                    let selected = !controller.useOriginalIdentifier && controller.activeIdentifierToken == token
                    Button {
                        controller.selectIdentifierToken(token)
                    } label: {
                        Text(token)
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? .white : Color.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(0.07)),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: Design.Radius.control))
        .overlay(
            RoundedRectangle(cornerRadius: Design.Radius.control)
                .strokeBorder(Color.accentColor.opacity(0.2), lineWidth: 0.75)
        )
    }

    private var headwordSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.headword)
                    .font(.system(size: compact ? 18 : 20, weight: .bold))
                    .textSelection(.enabled)
                if !entry.tags.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(entry.tags.prefix(4).enumerated()), id: \.offset) { index, tag in
                            StatusPill(text: tag, tint: tagTint(at: index))
                        }
                    }
                }
                Spacer(minLength: 4)
                StatusPill(
                    text: L(entry.dictionaryLabel),
                    tint: entry.sourceKind == .appleDictionary ? .green : .accentColor
                )
            }

            if !entry.phonetics.isEmpty {
                FlowLayoutChips(spacing: 6) {
                    ForEach(entry.phonetics) { phonetic in
                        let speaking = controller.speakingIdentifier == "phonetic-\(phonetic.id)"
                        Button {
                            controller.speakSnippet(entry.headword, language: phonetic.speechLanguage, id: "phonetic-\(phonetic.id)")
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(phonetic.accent) \(phonetic.notation)")
                                    .font(.caption.monospaced())
                                Image(systemName: speaking ? "stop.fill" : "speaker.wave.2")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.055), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(L("点击朗读该发音"))
                    }
                }
            }
        }
    }

    private var shouldShowSummaryLine: Bool {
        let summary = entry.summaryTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty, !entry.definitions.isEmpty else { return false }
        if let firstMeaning = entry.definitions.first?.meanings.first,
           firstMeaning.contains(summary) || summary.contains(firstMeaning) {
            return false
        }
        return true
    }

    private var definitionsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L("词典释义"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(entry.definitions) { group in
                VStack(alignment: .leading, spacing: 5) {
                    if !group.partOfSpeech.isEmpty && group.meanings.count > 1 {
                        posBadge(group.partOfSpeech)
                    }

                    if group.meanings.count == 1, let onlyMeaning = group.meanings.first {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            if !group.partOfSpeech.isEmpty {
                                posBadge(group.partOfSpeech)
                            }
                            Text(onlyMeaning)
                                .font(compact ? .callout.weight(.medium) : .body.weight(.medium))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        ForEach(Array(group.meanings.enumerated()), id: \.offset) { index, meaning in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(index + 1).")
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 16, alignment: .trailing)
                                Text(meaning)
                                    .font(compact ? .callout.weight(.medium) : .body.weight(.medium))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    ForEach(group.englishDefinitions, id: \.self) { gloss in
                        Text(gloss)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, group.meanings.count > 1 ? 22 : (group.partOfSpeech.isEmpty ? 0 : 34))
                    }
                }
            }
        }
    }

    private func posBadge(_ pos: String) -> some View {
        Text(pos)
            .font(.caption2.weight(.bold))
            .foregroundStyle(posTint(pos))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(posTint(pos).opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
    }

    private var inflectionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("词态变形"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            FlowLayoutChips(spacing: 6) {
                ForEach(entry.inflections) { item in
                    Button {
                        controller.lookupRelatedTerm(item.form)
                    } label: {
                        HStack(spacing: 4) {
                            Text(item.label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(item.form)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.045), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help(L("点击查询该词形"))
                }
            }
        }
    }

    private var collocationsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L("常用搭配"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(entry.collocations) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Button {
                        controller.lookupRelatedTerm(item.phrase)
                    } label: {
                        Text(item.phrase)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    if !item.translation.isEmpty {
                        Text("— \(item.translation)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private var examplesSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L("双语例句"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(entry.examples.enumerated()), id: \.element.id) { index, example in
                let speakID = "example-\(index)"
                let speaking = controller.speakingIdentifier == speakID
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .top, spacing: 6) {
                        Text(highlightedExample(example.source, term: entry.headword))
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button {
                            let speechLang = controller.flow.source == "auto" ? (controller.flow.detectedLanguage ?? "en-US") : controller.flow.source
                            controller.speakSnippet(example.source, language: speechLang, id: speakID)
                        } label: {
                            Image(systemName: speaking ? "stop.fill" : "speaker.wave.2")
                                .font(.system(size: 11))
                                .foregroundStyle(speaking ? Color.accentColor : .secondary)
                                .frame(width: 22, height: 22)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(L("朗读例句"))
                    }
                    if !example.translation.isEmpty {
                        Text(example.translation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var synonymsAntonymsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !entry.synonyms.isEmpty {
                relatedChipsRow(title: "同义词", terms: entry.synonyms, tint: .accentColor)
            }
            if !entry.antonyms.isEmpty {
                relatedChipsRow(title: "反义词", terms: entry.antonyms, tint: .orange)
            }
        }
    }

    private func relatedChipsRow(title: String, terms: [String], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(title))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            FlowLayoutChips(spacing: 5) {
                ForEach(terms, id: \.self) { term in
                    Button {
                        controller.lookupRelatedTerm(term)
                    } label: {
                        Text(term)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(tint.opacity(0.11), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("点击查询该词"))
                }
            }
        }
    }

    private func etymologySection(_ etymology: String) -> some View {
        DisclosureGroup(isExpanded: $etymologyExpanded) {
            Text(etymology)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.top, 4)
                .fixedSize(horizontal: false, vertical: true)
        } label: {
            Text(L("词根词源"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }

    private func identifierPhraseCard(_ phraseTranslation: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("短语整体译文"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(phraseTranslation)
                .font(.callout.weight(.medium))
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035), in: RoundedRectangle(cornerRadius: Design.Radius.control))
    }

    private func highlightedExample(_ sentence: String, term: String) -> AttributedString {
        var attr = AttributedString(sentence)
        guard !term.isEmpty else { return attr }
        var searchStart = attr.startIndex
        while searchStart < attr.endIndex,
              let range = attr[searchStart..<attr.endIndex].range(of: term, options: [.caseInsensitive]) {
            attr[range].foregroundColor = .accentColor
            attr[range].font = .callout.weight(.semibold)
            searchStart = range.upperBound
        }
        return attr
    }

    private func tagTint(at index: Int) -> Color {
        switch index % 3 {
        case 0: .accentColor
        case 1: .purple
        default: .teal
        }
    }

    private func posTint(_ pos: String) -> Color {
        let base = pos.lowercased().split(separator: " ").first.map(String.init) ?? pos.lowercased()
        switch base {
        case "n.": return .teal
        case "v.", "vt.", "vi.": return .accentColor
        case "adj.": return .purple
        case "adv.": return .orange
        case "int.": return .pink
        default: return .secondary
        }
    }
}

private struct FlowLayoutChips: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
