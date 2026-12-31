import AppKit
import SwiftUI

/// Zoom state and bounded step arithmetic for the clipboard image lightbox preview.
enum ClipboardImageZoom: Equatable, Sendable {
    case fit
    case scale(CGFloat)

    static let minScale: CGFloat = 0.25
    static let maxScale: CGFloat = 4.0
    static let factor: CGFloat = 1.25

    static func clamped(_ value: CGFloat) -> CGFloat {
        let finite = value.isFinite ? value : 1.0
        return min(maxScale, max(minScale, finite))
    }

    func zoomIn(currentFitScale: CGFloat = 1.0) -> ClipboardImageZoom {
        .scale(Self.clamped(effectiveScale(currentFitScale: currentFitScale) * Self.factor))
    }

    func zoomOut(currentFitScale: CGFloat = 1.0) -> ClipboardImageZoom {
        .scale(Self.clamped(effectiveScale(currentFitScale: currentFitScale) / Self.factor))
    }

    func effectiveScale(currentFitScale: CGFloat = 1.0) -> CGFloat {
        switch self {
        case .fit: currentFitScale > 0 && currentFitScale.isFinite ? currentFitScale : 1.0
        case .scale(let value): Self.clamped(value)
        }
    }

    func displayPercentage(currentFitScale: CGFloat = 1.0) -> Int {
        max(1, Int((effectiveScale(currentFitScale: currentFitScale) * 100).rounded()))
    }

    static func clampedPanOffset(
        proposed: CGSize,
        imageSize: CGSize,
        viewportSize: CGSize
    ) -> CGSize {
        func clampAxis(_ offset: CGFloat, imageSpan: CGFloat, viewportSpan: CGFloat) -> CGFloat {
            guard offset.isFinite, imageSpan.isFinite, viewportSpan.isFinite else { return 0 }
            let limit: CGFloat = if imageSpan > viewportSpan {
                (imageSpan - viewportSpan) / 2 + 16
            } else {
                max(0, (viewportSpan - imageSpan) / 2)
            }
            return min(limit, max(-limit, offset))
        }
        return CGSize(
            width: clampAxis(proposed.width, imageSpan: imageSize.width, viewportSpan: viewportSize.width),
            height: clampAxis(proposed.height, imageSpan: imageSize.height, viewportSpan: viewportSize.height)
        )
    }
}

/// Thumbnail grid card used when the Clipboard window is filtered to the Images category.
@MainActor struct ClipboardImageGridCard<MenuContent: View>: View {
    let entry: ClipboardEntry
    let controller: ClipboardController
    let selected: Bool
    let relativeTime: String
    let onSelect: () -> Void
    let onCopyAndClose: () -> Void
    let onToggleFavorite: () -> Void
    let onCopy: () -> Void
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var thumbnail: NSImage?
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Color.primary.opacity(0.05)
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        if let thumbnail {
                            Image(nsImage: thumbnail)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 20))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Design.Radius.control))
                    .overlay(
                        RoundedRectangle(cornerRadius: Design.Radius.control)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.35), lineWidth: 0.5)
                    )

                if hovering {
                    ClipboardEntryHoverActions(
                        favorite: entry.favorite,
                        favoriteOffTint: nil,
                        onToggleFavorite: onToggleFavorite,
                        onCopy: onCopy
                    )
                    .padding(3)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5))
                    .padding(5)
                }
            }

            HStack(spacing: 4) {
                Text(entry.application)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if entry.favorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.yellow)
                        .accessibilityLabel(L("已收藏"))
                }
                Text(relativeTime)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 2)
        }
        .padding(6)
        .background(
            selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(hovering ? 0.06 : 0.03),
            in: RoundedRectangle(cornerRadius: Design.Radius.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Design.Radius.card)
                .strokeBorder(
                    selected ? Color.accentColor : Color(nsColor: .separatorColor).opacity(hovering ? 0.55 : 0.35),
                    lineWidth: selected ? 1.5 : 0.5
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: Design.Radius.card))
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { onCopyAndClose() }
        .onTapGesture(count: 1) { onSelect() }
        .contextMenu { menuContent() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("图片") + ", " + entry.application)
        .task(id: entry.id) {
            thumbnail = nil
            var data = entry.imageData
            if data == nil { data = await controller.loadBody(for: entry.id)?.lazy.compactMap(\.imageData).first }
            guard let data else { return }
            thumbnail = await ClipboardThumbnails.image(data, key: entry.digest, maxPixels: 400)
        }
    }
}

/// Shared OCR / Screenshot Translate / Edit Image buttons for single-image and multi-image clipboard entries.
struct ClipboardImageActionButtons: View {
    let feature: ClipboardFeature
    let entryID: UUID
    let indices: [Int]
    let disabled: Bool
    var size: CGFloat = 24
    var iconSize: CGFloat = 12

    var body: some View {
        actionButton(symbol: "text.viewfinder", label: "OCR 识别", help: "OCR 识别") { feature.openOCRImage(entryID, itemIndex: $0) }
        actionButton(symbol: "character.bubble", label: "截图翻译", help: "截图翻译") { feature.recognizeImage(entryID, itemIndex: $0) }
        actionButton(symbol: "pencil", label: "编辑图片", help: "编辑副本，保留历史原件") { feature.editImage(entryID, itemIndex: $0) }
    }

    @ViewBuilder private func actionButton(
        symbol: String,
        label: String,
        help: String,
        action: @escaping (Int) -> Void
    ) -> some View {
        if indices.count == 1, let index = indices.first {
            WorkspaceIconButton(symbol: symbol, label: label, help: help, size: size, iconSize: iconSize, disabled: disabled) {
                action(index)
            }
        } else {
            Menu {
                ForEach(Array(indices.enumerated()), id: \.element) { offset, index in
                    Button(String(format: L("图片 %d"), offset + 1)) { action(index) }
                }
            } label: {
                Image(systemName: symbol)
                    .font(.system(size: iconSize, weight: .regular))
                    .frame(width: size, height: size)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(disabled)
            .opacity(disabled ? 0.4 : 1)
            .help(L(help))
            .accessibilityLabel(L(label))
        }
    }
}

/// Shared hover action bar (favorite, copy) for clipboard rows and image grid cards.
struct ClipboardEntryHoverActions: View {
    let favorite: Bool
    let favoriteOffTint: Color?
    let onToggleFavorite: () -> Void
    let onCopy: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            WorkspaceIconButton(
                symbol: favorite ? "star.fill" : "star",
                label: favorite ? "取消收藏" : "收藏",
                tint: favorite ? .yellow : favoriteOffTint,
                size: 22,
                iconSize: 11,
                action: onToggleFavorite
            )
            CopyIconButton(label: "复制", size: 22, iconSize: 11, action: onCopy)
        }
    }
}
