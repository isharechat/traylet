import AppKit
import ImageIO
import TrayletCore
import UniformTypeIdentifiers

enum CopyOutcome: Equatable, Sendable {
    case copied, changed, failed

    var textCopyNotice: String {
        switch self {
        case .copied: "已复制。"
        case .changed: "剪贴板在复制时发生变化，请重试。"
        case .failed: "复制失败，请重试；系统剪贴板可能已经清空。"
        }
    }
}

extension CGImage {
    nonisolated func pngData() -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, self, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

enum ImageDrop {
    static func handle(
        _ providers: [NSItemProvider],
        onFileURL: @escaping @MainActor (URL) -> Void,
        onImageData: @escaping @MainActor (Data) -> Void
    ) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in onFileURL(url) }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in onImageData(data) }
                }
                return true
            }
        }
        return false
    }
}

@MainActor protocol TextOutputWriting {
    func copyText(_ text: String) -> CopyOutcome
}

@MainActor protocol ImageOutputWriting {
    func copyImage(_ image: RasterImage) -> CopyOutcome
}

/// Write-only user actions; no prior clipboard body or credential is read.
@MainActor final class SystemClipboardWriter: TextOutputWriting, ImageOutputWriting {
    private let name: NSPasteboard.Name?
    init(privatePasteboardName: NSPasteboard.Name? = nil) { name = privatePasteboardName }

    func copyText(_ text: String) -> CopyOutcome {
        guard !text.isEmpty, text.utf8.count <= 4 * 1_024 * 1_024 else { return .failed }
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return .failed }
        return write(item)
    }

    func copyImage(_ image: RasterImage) -> CopyOutcome {
        let item = NSPasteboardItem()
        guard item.setData(image.pngData, forType: .png) else { return .failed }
        return write(item)
    }

    private func write(_ item: NSPasteboardItem) -> CopyOutcome {
        let board = name.map(NSPasteboard.init(name:)) ?? .general
        let generation = board.clearContents()
        guard board.changeCount == generation else { return .changed }
        let success = board.writeObjects([item])
        guard board.changeCount == generation else { return .changed }
        return success ? .copied : .failed
    }
}
