import AppKit
import Foundation
import Testing
@testable import TrayletApp
import TrayletCore

@Suite("Selection Translation & Detailed Word Flow") @MainActor
struct SelectionTranslationTests {
    @Test func configurationDefaultsAreSafeAndPersistAcrossReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-selection-cfg-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("translation.json")

        let config = TranslationConfiguration(storageURL: file, client: RecordingTranslationAI())
        #expect(!config.selectionTranslationEnabled)
        #expect(config.selectionTriggerMode == .icon)
        #expect(config.selectionIconInteraction == .click)
        #expect(config.selectionForceCopyFallback)
        #expect(config.detailedWordEnabled && config.preferLocalDictionary && config.aiDetailedWordEnabled && config.splitCodeIdentifiers)
        #expect(config.wordAutoSpeak == .off)

        config.selectionTranslationEnabled = true
        config.selectionTriggerMode = .modifierKey
        config.selectionIconInteraction = .hover
        config.wordAutoSpeak = .uk
        config.addSelectionExcludedApplications(["com.apple.Terminal", "  ", "dev.warp.Warp-Stable"])

        let reopened = TranslationConfiguration(storageURL: file, client: RecordingTranslationAI())
        #expect(reopened.selectionTranslationEnabled)
        #expect(reopened.selectionTriggerMode == .modifierKey)
        #expect(reopened.selectionIconInteraction == .hover)
        #expect(reopened.wordAutoSpeak == .uk)
        #expect(reopened.selectionExcludedApplications == ["com.apple.Terminal", "dev.warp.Warp-Stable"])

        reopened.removeSelectionExcludedApplication("com.apple.Terminal")
        #expect(reopened.selectionExcludedApplications == ["dev.warp.Warp-Stable"])
    }

    @Test func legacyV2TranslationConfigDecodesNewFieldsWithDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-selection-legacy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("translation.json")
        let legacyJSON = #"{"version":2,"engine":"system","provider":"compatible","endpoint":"http://127.0.0.1:1234/v1","model":""}"#
        try Data(legacyJSON.utf8).write(to: file)

        let config = TranslationConfiguration(storageURL: file, client: RecordingTranslationAI())
        #expect(config.storageIssue == nil)
        #expect(!config.selectionTranslationEnabled)
        #expect(config.selectionIconInteraction == .click)
        #expect(config.detailedWordEnabled && config.preferLocalDictionary)
    }

    @Test func gestureRecognizerHandlesDragDoubleClickAndTriggerModes() {
        var recognizer = SelectionGestureRecognizer()

        // Short single click dismisses pending icon.
        recognizer.handleMouseDown(at: CGPoint(x: 100, y: 100))
        recognizer.handleMouseDragged(to: CGPoint(x: 102, y: 101))
        #expect(recognizer.handleMouseUp(at: CGPoint(x: 102, y: 101), clickCount: 1, optionHeld: false, triggerMode: .icon) == .dismissPendingIcon)

        // Drag >= 8pt triggers icon evaluation.
        recognizer.handleMouseDown(at: CGPoint(x: 100, y: 100))
        recognizer.handleMouseDragged(to: CGPoint(x: 120, y: 100))
        #expect(recognizer.handleMouseUp(at: CGPoint(x: 120, y: 100), clickCount: 1, optionHeld: false, triggerMode: .icon) == .evaluateIcon(mouseLocation: CGPoint(x: 120, y: 100)))

        // Double click triggers icon evaluation even without drag.
        recognizer.handleMouseDown(at: CGPoint(x: 200, y: 200))
        #expect(recognizer.handleMouseUp(at: CGPoint(x: 200, y: 200), clickCount: 2, optionHeld: false, triggerMode: .icon) == .evaluateIcon(mouseLocation: CGPoint(x: 200, y: 200)))

        // Modifier mode requires Option key held.
        recognizer.handleMouseDown(at: CGPoint(x: 100, y: 100))
        recognizer.handleMouseDragged(to: CGPoint(x: 130, y: 100))
        #expect(recognizer.handleMouseUp(at: CGPoint(x: 130, y: 100), clickCount: 1, optionHeld: false, triggerMode: .modifierKey) == nil)

        recognizer.handleMouseDown(at: CGPoint(x: 100, y: 100))
        recognizer.handleMouseDragged(to: CGPoint(x: 130, y: 100))
        #expect(recognizer.handleMouseUp(at: CGPoint(x: 130, y: 100), clickCount: 1, optionHeld: true, triggerMode: .modifierKey) == .evaluateDirectPopover(mouseLocation: CGPoint(x: 130, y: 100)))

        // Shortcut-only mode suppresses all mouse gestures.
        recognizer.handleMouseDown(at: CGPoint(x: 100, y: 100))
        recognizer.handleMouseDragged(to: CGPoint(x: 130, y: 100))
        #expect(recognizer.handleMouseUp(at: CGPoint(x: 130, y: 100), clickCount: 1, optionHeld: true, triggerMode: .shortcutOnly) == nil)
    }

    @Test func geometryFlipsAboveSelectionAtBottomAndClampsInsideVisibleFrame() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let lowAnchor = CGRect(x: 1300, y: 20, width: 100, height: 24)
        let popoverSize = CGSize(width: 400, height: 300)

        let origin = SelectionPopoverGeometry.popoverOrigin(
            anchorRect: lowAnchor,
            mousePoint: CGPoint(x: 1350, y: 30),
            popoverSize: popoverSize,
            visibleFrame: visible
        )
        #expect(origin.y > lowAnchor.maxY)
        #expect(origin.x <= visible.maxX - popoverSize.width - 8)
        #expect(origin.x >= visible.minX + 8)

        let axConverted = AccessibilitySelectionBounds.axToAppKitRect(CGRect(x: 100, y: 200, width: 80, height: 20), primaryScreenHeight: 1000)
        #expect(axConverted == CGRect(x: 100, y: 780, width: 80, height: 20))
    }

    @Test func controllerEnrichesSystemWordWithLocalDictionaryAndTracksHistory() async throws {
        let config = TranslationConfiguration(client: RecordingTranslationAI())
        let fakeDict = FakeLocalDictionary(entries: [
            "resilient": WordDictionaryEntry(
                headword: "resilient",
                sourceKind: .appleDictionary,
                dictionaryLabel: "Apple 系统词典 (离线)",
                phonetics: [WordPhonetic(accent: "英", notation: "/rɪˈzɪliənt/", speechLanguage: "en-GB")],
                summaryTranslation: "有韧性的",
                definitions: [WordDefinitionGroup(partOfSpeech: "adj.", meanings: ["有韧性的", "能迅速恢复的"])],
                synonyms: ["adaptable"]
            ),
            "adaptable": WordDictionaryEntry(
                headword: "adaptable",
                sourceKind: .appleDictionary,
                dictionaryLabel: "Apple 系统词典 (离线)",
                summaryTranslation: "适应力强的",
                definitions: [WordDefinitionGroup(partOfSpeech: "adj.", meanings: ["适应力强的"])]
            )
        ])
        let controller = TranslationController(
            configuration: config,
            writer: TranslationFakeWriter(),
            availability: TranslationFakeAvailability(),
            speech: TranslationFakeSpeech(),
            localDictionary: fakeDict
        )

        controller.flow.input = "resilient"
        #expect(controller.shouldUseDetailedWordMode)
        await controller.submit()
        controller.finishSystem(try #require(controller.systemWork), text: "有弹性的")
        #expect(controller.flow.dictionaryEntry?.headword == "resilient")
        #expect(controller.flow.dictionaryEntry?.summaryTranslation == "有弹性的")
        #expect(controller.flow.dictionaryEntry?.phonetics.count == 1)

        controller.lookupRelatedTerm("adaptable")
        #expect(controller.flow.input == "adaptable")
        #expect(controller.flow.canGoBack && !controller.flow.canGoForward)
        await controller.submissionTask?.value
        controller.finishSystem(try #require(controller.systemWork), text: "适应性强的")
        #expect(controller.flow.dictionaryEntry?.headword == "adaptable")

        controller.goBackInHistory()
        #expect(controller.flow.input == "resilient")
        #expect(!controller.flow.canGoBack && controller.flow.canGoForward)

        controller.goForwardInHistory()
        #expect(controller.flow.input == "adaptable")
        controller.cancel()
    }

    @Test func unifiedControllerClearsStaleAccessibilityNoticeAndRecognizerHandlesCoalescedDrag() {
        var recognizer = SelectionGestureRecognizer()
        recognizer.handleMouseDown(at: CGPoint(x: 100, y: 100))
        // Even if macOS coalesced leftMouseDragged, >= 8pt delta between down and up still evaluates.
        #expect(recognizer.handleMouseUp(at: CGPoint(x: 124, y: 102), clickCount: 1, optionHeld: false, triggerMode: .icon) == .evaluateIcon(mouseLocation: CGPoint(x: 124, y: 102)))

        var presentedCount = 0
        let controller = TranslationController(
            configuration: TranslationConfiguration(client: RecordingTranslationAI()),
            writer: TranslationFakeWriter(),
            availability: TranslationFakeAvailability(),
            speech: TranslationFakeSpeech(),
            presentWindow: { _ in presentedCount += 1 }
        )
        controller.presentSelection(text: "", anchorRect: nil, mousePoint: CGPoint(x: 100, y: 100), accessibilityNotice: true)
        #expect(controller.accessibilityNotice)
        #expect(presentedCount == 1)

        controller.presentSelection(text: "hello", anchorRect: nil, mousePoint: CGPoint(x: 120, y: 100), accessibilityNotice: false)
        #expect(!controller.accessibilityNotice)
        #expect(presentedCount == 2)
        controller.close()
    }

    @Test func hidesNonDetailedEnginesAndUnifiedWindowSupportsResizingInputAndAutoPinOnMove() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-hide-engines-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("translation.json")

        let config = TranslationConfiguration(storageURL: file, client: RecordingTranslationAI())
        config.maxVisible = 6
        config.setEnabled(.ai, true)
        config.setEnabled(.deepl, true)
        config.setEnabled(.google, true)
        config.setEnabled(.myMemory, true)
        #expect(config.hideNonDetailedEngines)
        #expect(config.visibleEngines(forDetailedWord: true) == [.system, .ai, .google])
        #expect(config.visibleEngines(forDetailedWord: false) == [.system, .ai, .deepl, .google, .myMemory])

        config.hideNonDetailedEngines = false
        let reopened = TranslationConfiguration(storageURL: file, client: RecordingTranslationAI())
        #expect(!reopened.hideNonDetailedEngines)
        #expect(reopened.visibleEngines(forDetailedWord: true) == [.system, .ai, .deepl, .google, .myMemory])

        config.hideNonDetailedEngines = true
        config.deeplKey = "k:fx"
        config.engine = .deepl

        var presentedCount = 0
        let controller = TranslationController(
            configuration: config,
            writer: TranslationFakeWriter(),
            availability: TranslationFakeAvailability(),
            speech: TranslationFakeSpeech(),
            presentWindow: { panel in
                presentedCount += 1
                panel.displayIfNeeded()
                panel.orderFront(nil)
            }
        )
        // Word lookup switches away from non-detailed DeepL and uses compact input height.
        controller.presentSelection(text: "resilient", anchorRect: nil, mousePoint: CGPoint(x: 200, y: 200))
        #expect(config.supportsDetailedWord(controller.selectedEngine))
        #expect(controller.inputHeight == TranslationController.compactInputHeight)
        #expect(!controller.isPinned)
        #expect(controller.panelLevel == .floating)
        #expect(controller.panelFrame != nil)

        // Programmatic present does not pin, while manual move auto-pins above normal floating windows.
        let panel = try #require(NSApp.windows.first { $0.delegate === controller })
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))
        #expect(controller.isPinned)
        #expect(controller.panelLevel == FloatingImagePanel.pinnedLevel)

        // While pinned, a new selection refreshes content in place without calling presentWindow again.
        let beforeCount = presentedCount
        controller.presentSelection(text: "adaptable", anchorRect: nil, mousePoint: CGPoint(x: 240, y: 240))
        #expect(presentedCount == beforeCount)
        #expect(controller.flow.input == "adaptable")

        // Input height can be resized within bounds and reset back to default.
        controller.setInputHeight(260, maxHeight: 300)
        #expect(controller.inputHeight == 260)
        controller.setInputHeight(20, maxHeight: 300)
        #expect(controller.inputHeight == TranslationController.minInputHeight)
        controller.resetInputHeight()
        #expect(controller.inputHeight == TranslationController.defaultInputHeight)

        // Empty selection opens with default input height ready for immediate typing.
        controller.togglePin()
        #expect(!controller.isPinned)
        controller.presentSelection(text: "", anchorRect: nil, mousePoint: CGPoint(x: 200, y: 200), accessibilityNotice: false)
        #expect(controller.flow.input.isEmpty)
        #expect(controller.inputHeight == TranslationController.defaultInputHeight)
        controller.close()
    }

    @Test func viewModeSwitchLinksWithEngineVisibilityAndRemembersPlainEngine() async {
        let config = TranslationConfiguration(client: RecordingTranslationAI())
        config.maxVisible = 6
        config.setEnabled(.ai, true)
        config.setEnabled(.deepl, true)
        config.setEnabled(.google, true)
        config.deeplKey = "k:fx"
        config.engine = .deepl

        let controller = TranslationController(
            configuration: config,
            writer: TranslationFakeWriter(),
            availability: TranslationFakeAvailability(),
            speech: TranslationFakeSpeech(),
            presentWindow: { _ in }
        )

        // Word selection auto-switches off DeepL in detailed mode and hides DeepL from the bar.
        controller.presentSelection(text: "resilient", anchorRect: nil, mousePoint: CGPoint(x: 150, y: 150))
        #expect(controller.flow.viewMode == .detailed)
        #expect(controller.selectedEngine == .system)
        #expect(!controller.displayedEngines.contains(.deepl))

        // Switching to plain mode restores the remembered DeepL engine and shows it in displayedEngines.
        controller.setViewMode(.plain)
        #expect(controller.flow.viewMode == .plain)
        #expect(controller.selectedEngine == .deepl)
        #expect(controller.displayedEngines.contains(.deepl))
        await controller.submissionTask?.value
        #expect(controller.flow.viewMode == .plain)

        // Switching back to detailed mode hides DeepL again and returns to the detailed engine.
        controller.setViewMode(.detailed)
        #expect(controller.flow.viewMode == .detailed)
        #expect(controller.selectedEngine == .system)
        #expect(!controller.displayedEngines.contains(.deepl))
        controller.cancel()
    }

    @Test func outputDisplayModeTitlesAndLocalizationsAreIntuitive() {
        let original = Localization.shared.languageCode
        defer { Localization.shared.languageCode = original }

        #expect(TranslationOutputDisplayMode.detailed.title == "词典")
        #expect(TranslationOutputDisplayMode.plain.title == "译文")

        Localization.shared.languageCode = "en"
        #expect(L(TranslationOutputDisplayMode.detailed.title) == "Dictionary")
        #expect(L(TranslationOutputDisplayMode.plain.title) == "Translation")
        #expect(L("词典释义") == "Dictionary")
    }

    @Test func centeredControlBandKeepsEnginesGeometricallyCenteredAndNonOverlapping() {
        let boundsWidth: CGFloat = 556
        let leftWidth: CGFloat = 148
        let centerWidth: CGFloat = 112
        let spacing: CGFloat = 6

        let withoutSwitch = CenteredControlBandLayout.centerOriginX(
            boundsMinX: 0,
            boundsWidth: boundsWidth,
            leftWidth: leftWidth,
            centerWidth: centerWidth,
            rightWidth: 56,
            spacing: spacing
        )
        let withSwitch = CenteredControlBandLayout.centerOriginX(
            boundsMinX: 0,
            boundsWidth: boundsWidth,
            leftWidth: leftWidth,
            centerWidth: centerWidth,
            rightWidth: 144,
            spacing: spacing
        )

        let expectedCenter = (boundsWidth - centerWidth) / 2
        #expect(withoutSwitch == expectedCenter)
        #expect(withSwitch == expectedCenter)

        let tightRightWidth: CGFloat = 210
        let clampedOrigin = CenteredControlBandLayout.centerOriginX(
            boundsMinX: 0,
            boundsWidth: boundsWidth,
            leftWidth: leftWidth,
            centerWidth: centerWidth,
            rightWidth: tightRightWidth,
            spacing: spacing
        )
        #expect(clampedOrigin >= leftWidth + spacing)
        #expect(clampedOrigin + centerWidth <= boundsWidth - tightRightWidth - spacing)
    }

    @Test func togglingViewModeOrWordVsSentenceDoesNotExpandWindowWidth() {
        let config = TranslationConfiguration(client: RecordingTranslationAI())
        config.maxVisible = 6
        config.setEnabled(.ai, true)
        config.setEnabled(.deepl, true)
        config.setEnabled(.google, true)
        config.deeplKey = "k:fx"
        config.engine = .system

        var presentedPanel: NSPanel?
        let controller = TranslationController(
            configuration: config,
            writer: TranslationFakeWriter(),
            availability: TranslationFakeAvailability(),
            speech: TranslationFakeSpeech(),
            presentWindow: { panel in presentedPanel = panel }
        )

        controller.presentSelection(
            text: "This is a regular sentence for translation.",
            anchorRect: nil,
            mousePoint: CGPoint(x: 150, y: 150)
        )
        guard let panel = presentedPanel else {
            Issue.record("Expected panel to be presented")
            return
        }
        let baselineMinWidth = panel.minSize.width
        let baselineWidth = panel.frame.width

        controller.presentSelection(text: "resilient", anchorRect: nil, mousePoint: CGPoint(x: 150, y: 150))
        #expect(panel.minSize.width == baselineMinWidth)
        #expect(panel.frame.width == baselineWidth)

        controller.setViewMode(.plain)
        #expect(panel.minSize.width == baselineMinWidth)
        #expect(panel.frame.width == baselineWidth)

        controller.setViewMode(.detailed)
        #expect(panel.minSize.width == baselineMinWidth)
        #expect(panel.frame.width == baselineWidth)
        controller.close()
    }
}

private struct FakeLocalDictionary: LocalDictionaryLookingUp {
    let entries: [String: WordDictionaryEntry]
    func lookup(_ term: String, sourceLanguage: String?, targetLanguage: String) -> WordDictionaryEntry? {
        entries[term.lowercased()]
    }
}
