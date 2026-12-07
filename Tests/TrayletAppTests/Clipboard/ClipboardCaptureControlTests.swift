import AppKit
import SwiftUI
import Testing
@testable import TrayletApp

@Suite("Clipboard Capture Controls") @MainActor struct ClipboardCaptureControlTests {
    @Test func privateBoardRoundTripPreservesFormatsAndSeparatesSelfCopyFromIgnoredExternalCopy() async throws {
        let name = NSPasteboard.Name("local.traylet.capture-roundtrip." + UUID().uuidString)
        let board = NSPasteboard(name: name); board.clearContents()
        defer { board.releaseGlobally() }
        let native = ClipboardNativeWriter(privatePasteboardName: name)
        let controller = ClipboardController(source: ClipboardNativeSource(privatePasteboardName: name, application: { "synthetic.app" }), writer: native)
        await controller.enable()
        var text = ClipboardContent.text("Synthetic rich text")
        text.representations["public.html"] = Data("<b>Synthetic rich text</b>".utf8)
        #expect(native.write([text], marker: "external") == .copied(generation: board.changeCount))
        await controller.refresh()
        let original = try #require(controller.entries.first)
        controller.setIgnoringNextCopy(true)
        #expect(controller.copy(original.id))
        await controller.refresh()
        #expect(controller.ignoringNextCopy && controller.entries == [original])
        let image = ClipboardContent(representations: ["public.png": try EditingTests.fixture().pngData, ClipboardContent.textType: Data("Synthetic image caption".utf8)])
        #expect(native.write([image], marker: "external") == .copied(generation: board.changeCount))
        await controller.refresh()
        #expect(!controller.ignoringNextCopy && controller.entries == [original])
        var settings = controller.settings; settings.captureText = false
        await controller.updateSettings(settings)
        #expect(native.write([image], marker: "external") == .copied(generation: board.changeCount))
        await controller.refresh()
        #expect(controller.entries.first?.items == [image])
        let kept = controller.entries
        settings.captureImages = false
        await controller.updateSettings(settings)
        #expect(native.write([.text("disabled")], marker: "external") == .copied(generation: board.changeCount))
        await controller.refresh()
        #expect(controller.entries == kept)
        settings.captureText = true
        await controller.updateSettings(settings)
        #expect(native.write([text], marker: "external") == .copied(generation: board.changeCount))
        await controller.refresh()
        #expect(controller.entries.first?.items == [text] && controller.entries.first?.id == original.id)
        controller.stop()
    }
    @Test func changingCaptureTypesDoesNotBackfillTheCurrentBoardOrConsumeAnArmedIgnore() async throws {
        let source = MemoryClipboardSource()
        let controller = ClipboardController(source: source, writer: MemoryClipboardWriter())
        await controller.enable()
        var settings = controller.settings; settings.captureText = false; settings.captureImages = false
        await controller.updateSettings(settings)
        source.value = .init(generation: 1, items: [.text("before type enabled")], application: "synthetic.app")
        settings.captureText = true
        await controller.updateSettings(settings); await controller.refresh()
        #expect(controller.entries.isEmpty && source.reads == 0)
        controller.setIgnoringNextCopy(true)
        settings.captureImages = true
        await controller.updateSettings(settings)
        #expect(controller.ignoringNextCopy)
        source.value = .init(generation: 2, items: [.text("ignored after type change")], application: "synthetic.app")
        await controller.refresh()
        #expect(!controller.ignoringNextCopy && controller.entries.isEmpty && source.reads == 0)
    }
    @Test func existingPreferencesKeepExplicitChoicesAndNewTypesRoundTripWithoutEnablingRecording() async throws {
        let old = Data(#"{"maximumCount":23,"retentionDays":4,"excludedApplications":["excluded.app"]}"#.utf8)
        var settings = try JSONDecoder().decode(ClipboardSettings.self, from: old)
        #expect(settings.maximumCount == 23 && settings.retentionDays == 4)
        #expect(settings.excludedApplications == ["excluded.app"] && settings.captureText && settings.captureImages)
        settings.captureText = false; settings.captureImages = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-capture-types-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = ClipboardArchive(directory: directory)
        try await archive.saveSettings(settings)
        let source = MemoryClipboardSource()
        let reopened = ClipboardController(source: source, writer: MemoryClipboardWriter(), archive: archive)
        await reopened.loadPreferences()
        #expect(reopened.settings == settings)
        #expect(!reopened.enabled && !reopened.ignoringNextCopy && source.reads == 0)
        await reopened.shutdown()
    }
    @Test func nativeMixedCopyIsRejectedBeforeAnyDelayedRepresentationIsRequested() throws {
        let name = NSPasteboard.Name("local.traylet.capture-control." + UUID().uuidString)
        let board = NSPasteboard(name: name)
        defer { board.releaseGlobally() }
        let delayed = DelayedCaptureText()
        let text = NSPasteboardItem()
        try #require(text.setDataProvider(delayed, forTypes: [.string]))
        let image = NSPasteboardItem()
        try #require(image.setData(try EditingTests.fixture().pngData, forType: .png))
        board.clearContents(); try #require(board.writeObjects([text, image]), "Private board unavailable; never use general as fallback")
        let source: any ClipboardSource = ClipboardNativeSource(privatePasteboardName: name, application: { "synthetic.app" })
        #expect(delayed.requests == 0)
        let result = source.read(expectedGeneration: board.changeCount, excluding: [], policy: .init(text: true, images: false))
        #expect(result == nil)
        #expect(delayed.requests == 0)
    }
    @Test func recordingTypesAffectNewCopiesAndKeepPreviouslyRecordedEntriesAndFormats() async throws {
        let source = MemoryClipboardSource()
        let controller = ClipboardController(source: source, writer: MemoryClipboardWriter())
        await controller.enable()
        source.value = .init(generation: 1, items: [.text("keep prior")], application: "synthetic.app")
        await controller.refresh()
        let prior = try #require(controller.entries.first)
        var settings = controller.settings; settings.captureText = false
        await controller.updateSettings(settings)
        source.value = .init(generation: 2, items: [.text("disabled text")], application: "synthetic.app")
        await controller.refresh()
        #expect(controller.entries == [prior])
        let pixels = try EditingTests.fixture().pngData
        let image = ClipboardContent(representations: ["public.png": pixels, ClipboardContent.textType: Data("image caption".utf8)])
        source.value = .init(generation: 3, items: [image], application: "synthetic.app")
        await controller.refresh()
        #expect(controller.entries.first?.items == [image])
        #expect(controller.entries.last == prior)
        let kept = controller.entries
        source.value = .init(generation: 4, items: [.text("mixed text"), image], application: "synthetic.app")
        await controller.refresh()
        #expect(controller.entries == kept) // A mixed copy is never saved as a partial reconstruction.
    }
    @Test(arguments: ["sensitive", "excluded", "unsupported"])
    func ignoredExternalChangesConsumeTheExclusionWithoutReadingBodies(_ kind: String) async {
        let source = MemoryClipboardSource()
        var settings = ClipboardSettings(); settings.excludedApplications = ["excluded.app"]
        let controller = ClipboardController(source: source, writer: MemoryClipboardWriter(), settings: settings)
        await controller.enable(); controller.setIgnoringNextCopy(true)
        source.value = .init(generation: 1, items: kind == "unsupported" ? [] : [.text("synthetic")], application: kind == "excluded" ? "excluded.app" : "synthetic.app", sensitive: kind == "sensitive")
        await controller.refresh()
        #expect(!controller.ignoringNextCopy && controller.entries.isEmpty && source.reads == 0)
        source.value = .init(generation: 2, items: [.text("next ordinary")], application: "synthetic.app")
        await controller.refresh()
        #expect(controller.entries.first?.plainText == "next ordinary")
    }
    @Test(arguments: [false, true]) func selfCopiesDoNotConsumeTheNextExternalExclusion(skipSelfObservation: Bool) async throws {
        let source = MemoryClipboardSource(), writer = MemoryClipboardWriter()
        let controller = ClipboardController(source: source, writer: writer)
        await controller.enable()
        source.value = .init(generation: 1, items: [.text("original")], application: "synthetic.app")
        await controller.refresh()
        let original = try #require(controller.entries.first)
        controller.setIgnoringNextCopy(true)
        #expect(controller.copy(original.id))
        source.value = .init(generation: 10, items: writer.writes[0], application: "synthetic.app", marker: writer.markers[0])
        if !skipSelfObservation { await controller.refresh() }
        #expect(controller.ignoringNextCopy && source.reads == 1)
        source.value = .init(generation: 11, items: [.text("external")], application: "synthetic.app")
        await controller.refresh()
        #expect(!controller.ignoringNextCopy && source.reads == 1 && controller.entries == [original])
        source.value = .init(generation: 12, items: [.text("after external exclusion")], application: "synthetic.app")
        await controller.refresh()
        #expect(source.reads == 2 && controller.entries.first?.plainText == "after external exclusion")
    }
    @Test func cancellingAnArmedIgnoreDoesNotBackfillAnUnobservedCopy() async {
        let source = MemoryClipboardSource()
        let controller = ClipboardController(source: source, writer: MemoryClipboardWriter())
        await controller.enable()
        controller.setIgnoringNextCopy(true)
        source.value = .init(generation: 1, items: [.text("before cancel")], application: "synthetic.app")
        controller.setIgnoringNextCopy(false)
        await controller.refresh()
        #expect(controller.entries.isEmpty && source.reads == 0)
        source.value = .init(generation: 2, items: [.text("after cancel")], application: "synthetic.app")
        await controller.refresh()
        #expect(controller.entries.compactMap(\.plainText) == ["after cancel"])
    }
    @Test func nextExternalChangeIsSkippedBeforeReadingItsBodyThenNormalRecordingResumes() async {
        let source = MemoryClipboardSource()
        let controller = ClipboardController(source: source, writer: MemoryClipboardWriter())
        await controller.enable()
        controller.setIgnoringNextCopy(true)
        source.value = .init(generation: 1, items: [.text("ignored synthetic")], application: "synthetic.app")
        await controller.refresh()
        #expect(controller.entries.isEmpty && !controller.ignoringNextCopy)
        #expect(source.reads == 0)
        source.value = .init(generation: 2, items: [.text("next synthetic")], application: "synthetic.app")
        await controller.refresh()
        #expect(controller.entries.compactMap(\.plainText) == ["next synthetic"])
        #expect(source.reads == 1)
    }
}

private final class DelayedCaptureText: NSObject, NSPasteboardItemDataProvider {
    private let lock = NSLock()
    private var count = 0
    var requests: Int { lock.withLock { count } }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        lock.withLock { count += 1 }
        item.setString("Synthetic delayed content", forType: type)
    }
}
