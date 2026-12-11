import Foundation
import Testing
@testable import TrayletApp

@MainActor struct PreferencesTests {
    @Test func freshPreferencesHaveNoLegacyInputAndSaveOnlyAfterAnExplicitEdit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-v2-preferences-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("preferences.json")
        let store = PreferencesStore(file: file)
        #expect(store.value.appearance == .system)
        #expect(store.value.language == .system)
        #expect(store.value.glassEnabled)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        var edited = store.value
        edited.appearance = .dark
        try store.save(edited)
        #expect(PreferencesStore(file: file).value.appearance == .dark)
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func malformedOrFuturePreferencesAreNotSilentlyOverwritten() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-v2-bad-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = Data("{\"schemaVersion\":999}".utf8)
        try original.write(to: file)
        let store = PreferencesStore(file: file)
        #expect(store.failure != nil)
        #expect(throws: (any Error).self) { try store.save(store.value) }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func legacyFiveActionPreferencesBackfillOCRActionSafely() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-v2-legacy-shortcuts-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let legacyShortcuts = ShortcutAssignment.defaults.filter { $0.action != .ocr }
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "shortcuts": try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyShortcuts))
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: file)
        let store = PreferencesStore(file: file)
        #expect(store.failure == nil)
        #expect(ShortcutAssignment.valid(store.value.shortcuts))
        #expect(store.value.shortcuts.contains(where: { $0.action == .ocr }))
        #expect(store.value.shortcuts.contains(where: { $0.action == .scrollingCapture }))
    }

    @Test func legacySixActionPreferencesBackfillScrollingCaptureSafely() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-v2-legacy-6-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let legacyShortcuts = ShortcutAssignment.defaults.filter { $0.action != .scrollingCapture }
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "shortcuts": try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyShortcuts))
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: file)
        let store = PreferencesStore(file: file)
        #expect(store.failure == nil)
        #expect(ShortcutAssignment.valid(store.value.shortcuts))
        #expect(store.value.shortcuts.first(where: { $0.action == .scrollingCapture })?.chord == KeyChord(keyCode: 37, modifiers: [.control, .option, .shift]))
    }

    @Test func retiredSelectionTranslationShortcutIsIgnoredSafelyOnLoad() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-v2-retired-selection-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var rawShortcuts = try (JSONSerialization.jsonObject(with: JSONEncoder().encode(ShortcutAssignment.defaults)) as? [[String: Any]]) ?? []
        rawShortcuts.append(["action": "selectionTranslation", "chord": ["keyCode": 2, "modifiers": 7]])
        let payload: [String: Any] = [
            "schemaVersion": 2,
            "shortcuts": rawShortcuts
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: file)
        let store = PreferencesStore(file: file)
        #expect(store.failure == nil)
        #expect(ShortcutAssignment.valid(store.value.shortcuts))
        #expect(store.value.shortcuts.count == Action.allCases.count)
    }
}
