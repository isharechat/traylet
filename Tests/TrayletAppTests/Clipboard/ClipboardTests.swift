import AppKit
import Testing
@testable import TrayletApp

@Suite("Clipboard") @MainActor struct ClipboardTests {
    @Test(arguments: ["shutdown", "resize", "shrink", "clear"])
    func unloadedSessionDoesNotReplaceSavedBodies(action: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-reopen-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = MemoryClipboardSource()
        let first = ClipboardController(source: source, writer: MemoryClipboardWriter(), archive: ClipboardArchive(directory: directory))
        var settings = ClipboardSettings()
        await first.updateSettings(settings); await first.enable()
        for generation in 1...2 {
            source.value = .init(generation: generation, items: [.text("saved \(generation)")], application: "test.app")
            await first.refresh()
        }
        await first.shutdown(); await first.shutdown()
        let secondSource = MemoryClipboardSource()
        let second = ClipboardController(source: secondSource, writer: MemoryClipboardWriter(), archive: ClipboardArchive(directory: directory))
        await second.loadPreferences()
        #expect(!second.enabled && second.entries.isEmpty)
        switch action {
        case "resize": settings.maximumCount = 20; await second.updateSettings(settings)
        case "shrink": settings.maximumCount = 1; await second.updateSettings(settings)
        case "clear": await second.clear()
        default: break
        }
        await second.shutdown()
        #expect(secondSource.reads == 0)
        let third = ClipboardController(source: MemoryClipboardSource(), writer: MemoryClipboardWriter(), archive: ClipboardArchive(directory: directory))
        await third.loadPreferences(); await third.enable()
        let expected = action == "clear" ? [] : action == "shrink" ? ["saved 2"] : ["saved 2", "saved 1"]
        #expect(third.entries.compactMap(\.plainText) == expected)
        await third.shutdown()
    }
    @Test func historyIsPersistedWithoutASettingAndDetailFollowsSelection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-detail-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(directory: directory, source: source, writer: MemoryClipboardWriter())
        await feature.start(poll: false)
        #expect(!feature.showsDetail)
        source.value = .init(generation: 1, items: [.text("persist without a setting")], application: "test.app")
        await feature.controller.refresh()
        let id = try #require(feature.controller.entries.first?.id)
        #expect(!feature.showsDetail)
        feature.controller.selectedID = id
        #expect(feature.showsDetail)
        await feature.shutdownAndWait()
        #expect(try await ClipboardArchive(directory: directory).load().map(\.plainText) == ["persist without a setting"])
        let reopened = ClipboardController(source: MemoryClipboardSource(), writer: MemoryClipboardWriter(), archive: ClipboardArchive(directory: directory))
        await reopened.enable()
        #expect(reopened.entries.map(\.plainText) == ["persist without a setting"])
        await reopened.shutdown()
    }
    @Test func detailPopupIsPrebuiltAndReRendersForEachSelection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-detail-stale-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = NSApplication.shared
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(directory: directory, source: source, writer: MemoryClipboardWriter(),
                                       presentWindow: { _ in }, dismissWindow: { _ in })
        await feature.start(poll: false)
        for (generation, text) in ["first", "second"].enumerated() {
            source.value = .init(generation: generation + 1, items: [.text(text)], application: "test.app")
            await feature.controller.refresh()
        }
        let first = try #require(feature.controller.entries.last?.id)
        let second = try #require(feature.controller.entries.first?.id)
        feature.present()
        // The companion popup is built before the first selection, so the first click never pays construction cost.
        #expect(feature.isDetailPanelBuilt)
        feature.controller.selectedID = first
        try await Task.sleep(for: .milliseconds(20))
        #expect(feature.renderedDetailID == first)
        feature.controller.selectedID = second
        try await Task.sleep(for: .milliseconds(20))
        // The popup re-renders synchronously for the new selection instead of showing the previous entry.
        #expect(feature.renderedDetailID == second)
        feature.controller.selectedID = nil
        try await Task.sleep(for: .milliseconds(20))
        #expect(feature.renderedDetailID == nil)
        await feature.shutdownAndWait()
    }
    @Test(arguments: ["system", "/tmp", "/private/tmp"])
    func freshSystemTemporaryDirectoryHasNoPreferencesError(location: String) async throws {
        let root = location == "system" ? FileManager.default.temporaryDirectory : URL(fileURLWithPath: location)
        let directory = root.appendingPathComponent("traylet-clipboard-fresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(directory: directory, source: source, writer: MemoryClipboardWriter())
        await feature.controller.loadPreferences()
        #expect(feature.controller.message == nil)
        #expect(!feature.controller.enabled && feature.controller.entries.isEmpty)
        #expect(source.reads == 0)
        await feature.shutdownAndWait()
    }
    @Test func constructionDoesNotCaptureAndStartupDoesNotBackfill() async {
        let source = MemoryClipboardSource()
        source.value = ClipboardSnapshot(generation: 5, items: [.text("before enable")], application: "test.app")
        let controller = ClipboardController(source: source, writer: MemoryClipboardWriter())
        #expect(!controller.enabled)
        #expect(source.reads == 0)
        await controller.enable()
        await controller.refresh()
        #expect(controller.entries.isEmpty)
        #expect(source.reads == 0)
        source.value = ClipboardSnapshot(generation: 6, items: [.text("after enable")], application: "test.app")
        await controller.refresh()
        #expect(controller.entries.first?.plainText == "after enable")
    }
    @Test func retentionRemovesSavedBodyEvenWithoutNewCopy() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("traylet-clipboard-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = ClipboardArchive(directory: directory)
        let source = MemoryClipboardSource()
        let clock = ClipboardTestClock()
        let settings = ClipboardSettings()
        let controller = ClipboardController(source: source, writer: MemoryClipboardWriter(), archive: archive, settings: settings, clock: { clock.now })
        await controller.enable()
        source.value = ClipboardSnapshot(generation: 1, items: [.text("expire me")], application: "test.app")
        await controller.refresh()
        clock.now.addTimeInterval(8 * 86400)
        await controller.refresh()
        #expect(controller.entries.isEmpty)
        #expect(try await archive.load().isEmpty)
    }

    @Test func expiredCopyDoesNotLeaveSavedBodyAfterNextRefresh() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("traylet-clipboard-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = ClipboardArchive(directory: directory)
        let source = MemoryClipboardSource(); let writer = MemoryClipboardWriter(); let clock = ClipboardTestClock()
        let settings = ClipboardSettings()
        let controller = ClipboardController(source: source, writer: writer, archive: archive, settings: settings, clock: { clock.now })
        await controller.enable()
        source.value = .init(generation: 1, items: [.text("expire before copy")], application: "test.app")
        await controller.refresh()
        let id = try #require(controller.entries.first?.id)
        clock.now.addTimeInterval(8 * 86400)
        controller.copy(id)
        #expect(writer.writes.isEmpty)
        await controller.refresh()
        #expect(try await archive.load().isEmpty)
    }

    @Test func displaySingleLineTreatsCJKAsWrappableAndURLsAndBlobsAsSingleLine() {
        func display(_ text: String) -> ClipboardDisplay {
            ClipboardDisplay(ClipboardEntry(id: UUID(), digest: "display-" + text, items: [.text(text)], capturedAt: Date(), favorite: false, application: "test.app"))
        }
        // Chinese text has no spaces but must wrap by column width, not become one scrollable line.
        let cjk = String(repeating: "这是一个较长的中文段落用于验证换行判定。", count: 6)
        #expect(!display(cjk).singleLine)
        // A standalone URL stays one scrollable line even when short.
        #expect(display("https://example.com/" + String(repeating: "a", count: 120)).singleLine)
        #expect(display("https://example.com/path").kind == .link)
        // A long ASCII blob with no break points is one scrollable line.
        #expect(display(String(repeating: "abc123", count: 40)).singleLine)
        // Ordinary prose with spaces wraps normally.
        let prose = Array(repeating: "the quick brown fox", count: 20).joined(separator: " ")
        #expect(!display(prose).singleLine)
    }

    @Test func detailPanelMatchesListWindowStyleAndCloseAction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-detail-style-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = NSApplication.shared
        var dismissals = 0
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(directory: directory, source: source, writer: MemoryClipboardWriter(),
                                       presentWindow: { _ in }, dismissWindow: { _ in dismissals += 1 })
        await feature.start(poll: false)
        source.value = .init(generation: 1, items: [.text("detail sample")], application: "test.app")
        await feature.controller.refresh()
        feature.present()
        #expect(feature.isWindowFocused)
        let mainPanel = try #require(feature.mainPanelForTesting)
        #expect(mainPanel.styleMask.contains(.fullSizeContentView))
        #expect(!mainPanel.styleMask.contains(.closable))
        #expect(mainPanel.standardWindowButton(.closeButton)?.isHidden == true)
        #expect(mainPanel.standardWindowButton(.miniaturizeButton)?.isHidden == true)
        #expect(mainPanel.standardWindowButton(.zoomButton)?.isHidden == true)
        #expect(mainPanel.isMovableByWindowBackground)
        #expect(mainPanel.titleVisibility == .hidden)
        #expect(mainPanel.titlebarAppearsTransparent)
        #expect(mainPanel.titlebarSeparatorStyle == .none)
        let detail = try #require(feature.detailPanelForTesting)
        #expect(detail.styleMask.contains(.titled))
        #expect(!detail.styleMask.contains(.closable))
        #expect(detail.styleMask.contains(.resizable))
        #expect(detail.styleMask.contains(.nonactivatingPanel))
        #expect(detail.becomesKeyOnlyIfNeeded)
        #expect(detail.standardWindowButton(.closeButton)?.isHidden == true)
        #expect(detail.standardWindowButton(.miniaturizeButton)?.isHidden == true)
        #expect(detail.standardWindowButton(.zoomButton)?.isHidden == true)
        #expect(detail.title == L("剪贴板详情"))
        #expect(detail.minSize == NSSize(width: ClipboardFeature.minimumWidth, height: ClipboardFeature.minimumHeight))
        detail.close()
        #expect(dismissals == 1)
        #expect(!feature.isWindowFocused)
        await feature.shutdownAndWait()
    }

    @Test func outsideClickDismissesFloatingPanelsWhileInsideAndPopupClicksKeepOpen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-outside-click-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = NSApplication.shared
        var dismissals = 0
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(directory: directory, source: source, writer: MemoryClipboardWriter(),
                                       presentWindow: { _ in }, dismissWindow: { _ in dismissals += 1 })
        await feature.start(poll: false)
        source.value = .init(generation: 1, items: [.text("outside click sample")], application: "test.app")
        await feature.controller.refresh()
        feature.controller.selectedID = try #require(feature.controller.entries.first?.id)
        feature.present()
        try await Task.sleep(for: .milliseconds(20))

        let mainPanel = try #require(feature.mainPanelForTesting)
        let detailPanel = try #require(feature.detailPanelForTesting)
        #expect(feature.hasOutsideClickMonitorsForTesting)
        #expect(!feature.handleOutsideClick(at: mainPanel.frame.origin, targetWindow: mainPanel, requireVisible: false))
        #expect(dismissals == 0)
        #expect(!feature.handleOutsideClick(at: detailPanel.frame.origin, targetWindow: detailPanel, requireVisible: false))
        #expect(dismissals == 0)

        let popupWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
        popupWindow.isReleasedWhenClosed = false
        popupWindow.level = .popUpMenu
        #expect(!feature.handleOutsideClick(at: .zero, targetWindow: popupWindow, requireVisible: false))
        #expect(dismissals == 0)
        popupWindow.close()

        let otherWindow = NSWindow(contentRect: NSRect(x: -500, y: -500, width: 200, height: 150), styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        #expect(feature.handleOutsideClick(at: NSPoint(x: -500, y: -500), targetWindow: otherWindow, requireVisible: false))
        #expect(dismissals == 1)
        #expect(!feature.hasOutsideClickMonitorsForTesting)
        otherWindow.close()

        feature.present()
        #expect(feature.hasOutsideClickMonitorsForTesting)
        #expect(feature.handleOutsideClick(at: NSPoint(x: -500, y: -500), targetWindow: nil, requireVisible: false))
        #expect(dismissals == 2)

        await feature.shutdownAndWait()
        #expect(!feature.hasOutsideClickMonitorsForTesting)
    }

    @Test func detailPanelMatchesListWindowSizeInitiallyAndOnResize() async throws {
        #expect(ClipboardFeature.windowWidth == 380)
        #expect(ClipboardFeature.windowHeight == 520)
        #expect(ClipboardFeature.detailWidth == ClipboardFeature.windowWidth)
        #expect(ClipboardFeature.detailHeight == ClipboardFeature.windowHeight)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-detail-size-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = NSApplication.shared
        var capturedMainPanel: NSPanel?
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(directory: directory, source: source, writer: MemoryClipboardWriter(),
                                       presentWindow: { capturedMainPanel = $0 }, dismissWindow: { _ in })
        await feature.start(poll: false)
        source.value = .init(generation: 1, items: [.text("detail size sample")], application: "test.app")
        await feature.controller.refresh()
        let id = try #require(feature.controller.entries.first?.id)
        feature.present()
        let mainPanel = try #require(capturedMainPanel)
        let detail = try #require(feature.detailPanelForTesting)
        #expect(detail.frame.size == mainPanel.frame.size)
        feature.controller.selectedID = id
        try await Task.sleep(for: .milliseconds(20))
        #expect(detail.frame.size == mainPanel.frame.size)
        mainPanel.setFrame(NSRect(origin: mainPanel.frame.origin, size: NSSize(width: 460, height: 580)), display: false)
        #expect(detail.frame.size == mainPanel.frame.size)
        #expect(detail.frame.size == NSSize(width: 460, height: 580))
        detail.setFrame(NSRect(origin: detail.frame.origin, size: NSSize(width: 420, height: 540)), display: false)
        #expect(mainPanel.frame.size == detail.frame.size)
        #expect(mainPanel.frame.size == NSSize(width: 420, height: 540))
        await feature.shutdownAndWait()
    }

    @Test func backgroundCopyWhileDismissedDoesNotPopUpDetailPanel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-bg-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = NSApplication.shared
        var mainPresentations = 0
        var detailPresentations = 0
        var detailDismissals = 0
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(
            directory: directory,
            source: source,
            writer: MemoryClipboardWriter(),
            presentWindow: {
                mainPresentations += 1
                $0.orderFront(nil)
            },
            dismissWindow: { $0.orderOut(nil) },
            presentDetailWindow: {
                detailPresentations += 1
                $0.orderFront(nil)
            },
            dismissDetailWindow: {
                detailDismissals += 1
                $0.orderOut(nil)
            }
        )
        await feature.start(poll: false)
        source.value = .init(generation: 1, items: [.text("initial selection")], application: "test.app")
        await feature.controller.refresh()
        let firstID = try #require(feature.controller.entries.first?.id)

        feature.present()
        feature.controller.selectedID = firstID
        try await Task.sleep(for: .milliseconds(30))

        let mainPanel = try #require(feature.mainPanelForTesting)
        let detailPanel = try #require(feature.detailPanelForTesting)
        #expect(feature.isPresented)
        #expect(mainPresentations == 1)
        #expect(detailPresentations >= 1)
        #expect(mainPanel.isVisible)
        #expect(detailPanel.isVisible)
        #expect(detailPanel.parent === mainPanel)

        feature.dismiss()
        #expect(!feature.isPresented)
        #expect(!mainPanel.isVisible)
        #expect(!detailPanel.isVisible)
        #expect(detailPanel.parent == nil)
        #expect(feature.controller.selectedID == firstID)

        let presentationsAfterDismiss = detailPresentations
        let dismissalsAfterDismiss = detailDismissals
        source.value = .init(generation: 2, items: [.text("copied on secondary display")], application: "test.app")
        await feature.controller.refresh()
        try await Task.sleep(for: .milliseconds(50))

        #expect(feature.controller.entries.compactMap(\.plainText) == ["copied on secondary display", "initial selection"])
        #expect(mainPresentations == 1)
        #expect(detailPresentations == presentationsAfterDismiss)
        #expect(detailDismissals >= dismissalsAfterDismiss)
        #expect(!mainPanel.isVisible)
        #expect(!detailPanel.isVisible)
        #expect(detailPanel.parent == nil)

        feature.present()
        try await Task.sleep(for: .milliseconds(30))
        #expect(feature.isPresented)
        #expect(mainPresentations == 2)
        #expect(detailPresentations > presentationsAfterDismiss)
        #expect(mainPanel.isVisible)
        #expect(detailPanel.isVisible)
        #expect(detailPanel.parent === mainPanel)

        await feature.shutdownAndWait()
    }

    @Test func presentPositionsMainAndDetailPanelsOnActiveScreenAcrossDisplays() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-clipboard-multiscreen-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = NSApplication.shared

        let primary = ClipboardFeature.ScreenGeometry(
            frame: NSRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 0, y: 40, width: 1920, height: 1015)
        )
        let rightSecondary = ClipboardFeature.ScreenGeometry(
            frame: NSRect(x: 1920, y: 0, width: 2560, height: 1440),
            visibleFrame: NSRect(x: 1920, y: 0, width: 2560, height: 1415)
        )
        let leftSecondary = ClipboardFeature.ScreenGeometry(
            frame: NSRect(x: -1920, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: -1920, y: 0, width: 1920, height: 1055)
        )

        let pointer = ClipboardTestPointer(location: NSPoint(x: 3200, y: 720))
        let source = MemoryClipboardSource()
        let feature = ClipboardFeature(
            directory: directory,
            source: source,
            writer: MemoryClipboardWriter(),
            presentWindow: { _ in },
            dismissWindow: { _ in },
            screens: { [primary, rightSecondary, leftSecondary] },
            mouseLocation: { pointer.location },
            fallbackScreen: { primary }
        )
        await feature.start(poll: false)
        source.value = .init(generation: 1, items: [.text("multi screen entry")], application: "test.app")
        await feature.controller.refresh()
        feature.controller.selectedID = try #require(feature.controller.entries.first?.id)

        feature.present()
        let mainPanel = try #require(feature.mainPanelForTesting)
        let detailPanel = try #require(feature.detailPanelForTesting)
        #expect(mainPanel.collectionBehavior == [.moveToActiveSpace, .fullScreenAuxiliary])
        #expect(detailPanel.collectionBehavior == [.moveToActiveSpace, .fullScreenAuxiliary])
        #expect(rightSecondary.visibleFrame.contains(mainPanel.frame))
        #expect(rightSecondary.visibleFrame.contains(detailPanel.frame))

        let customOrigin = NSPoint(x: 2100, y: 200)
        mainPanel.setFrameOrigin(customOrigin)
        feature.dismiss()
        feature.present()
        #expect(mainPanel.frame.origin == customOrigin)
        #expect(rightSecondary.visibleFrame.contains(detailPanel.frame))

        feature.dismiss()
        pointer.location = NSPoint(x: 960, y: 540)
        feature.present()
        #expect(primary.visibleFrame.contains(mainPanel.frame))
        #expect(primary.visibleFrame.contains(detailPanel.frame))

        feature.dismiss()
        pointer.location = NSPoint(x: -960, y: 540)
        feature.present()
        #expect(leftSecondary.visibleFrame.contains(mainPanel.frame))
        #expect(leftSecondary.visibleFrame.contains(detailPanel.frame))

        await feature.shutdownAndWait()
    }

    @Test func clipboardStorageCopyRemovesEncryptionWording() {
        #expect(English.strings["历史始终保存在本机"] == "History is always saved locally")
        #expect(English.strings["按设置的数量与期限清理。"] == "Pruned by the configured count and retention period.")
        let allowedEncryptedCredentialCopy: Set<String> = [
            "本机加密保存",
            "将保留当前 v2 配置文件的独立备份，恢复系统翻译默认值，并清除本机加密保存的 API Key。不会读取或修改旧版本配置或其他数据。",
            "将保留当前 v2 配置文件的独立备份，恢复默认 OCR 设置，并清除本机加密保存的 OCR API Key。"
        ]
        for (source, translation) in English.strings where !allowedEncryptedCredentialCopy.contains(source) {
            #expect(!source.contains("加密"))
            #expect(!translation.localizedCaseInsensitiveContains("encrypt"))
        }
    }

}

@MainActor final class MemoryClipboardSource: ClipboardSource {
    var value = ClipboardSnapshot(generation: 0, items: [], application: "test.app")
    var reads = 0
    var afterRead: (() -> Void)?
    var generation: Int { value.generation }
    func read(expectedGeneration: Int, excluding: Set<String>) -> ClipboardSnapshot? {
        reads += 1
        let snapshot = value
        afterRead?()
        return snapshot.generation == expectedGeneration && !excluding.contains(value.application) ? snapshot : nil
    }
}
@MainActor final class MemoryClipboardWriter: ClipboardWriting {
    var writes: [[ClipboardContent]] = []
    var markers: [String] = []
    var result = ClipboardWriteResult.copied(generation: 10)
    func write(_ items: [ClipboardContent], marker: String) -> ClipboardWriteResult { writes.append(items); markers.append(marker); return result }
}

@MainActor final class ClipboardTestClock { var now = Date(timeIntervalSince1970: 1_000_000) }

@MainActor final class ClipboardTestPointer {
    var location: NSPoint
    init(location: NSPoint) { self.location = location }
}
