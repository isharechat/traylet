import AppKit
import Foundation
import ImageIO
import Testing
import TrayletCore
import UniformTypeIdentifiers
@testable import TrayletApp

@Suite("Memory Optimization Regressions") @MainActor struct MemoryOptimizationTests {
    @Test func brandIconIsDownsampledTo128PtRetinaWithoutTemplate() {
        #expect(Brand.icon.size == NSSize(width: 128, height: 128))
        #expect(!Brand.icon.isTemplate)
    }

    @Test func selectionMonitorSnapshotAvoidsUnsafeClickCountOnScrollAndKeyEvents() throws {
        let scrollCG = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0))
        let scrollEvent = try #require(NSEvent(cgEvent: scrollCG))
        let scrollSnapshot = GlobalSelectionMonitor.extractEventSnapshot(scrollEvent)
        #expect(scrollSnapshot == .init(type: .scrollWheel, clickCount: 0, optionHeld: false))

        let keyCG = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true))
        let keyEvent = try #require(NSEvent(cgEvent: keyCG))
        let keySnapshot = GlobalSelectionMonitor.extractEventSnapshot(keyEvent)
        #expect(keySnapshot == .init(type: .keyDown, clickCount: 0, optionHeld: false))

        let dragEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [.option],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let dragSnapshot = GlobalSelectionMonitor.extractEventSnapshot(dragEvent)
        #expect(dragSnapshot == .init(type: .leftMouseDragged, clickCount: 0, optionHeld: false))

        let upEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 80, y: 40),
            modifierFlags: [.option],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 2,
            pressure: 0
        ))
        let upSnapshot = GlobalSelectionMonitor.extractEventSnapshot(upEvent)
        #expect(upSnapshot == .init(type: .leftMouseUp, clickCount: 2, optionHeld: true))
    }

    @Test func outOfProcessVisionWorkerRecognizesTextHandlesInvalidInputAndSupportsCancellation() async throws {
        let workerURL = try locateTrayletExecutable()
        let (raster, _) = try makeTextFixture(text: "TRAYLET OCR 2026")
        let recognizer = TranslationVisionOCR(workerExecutableURL: workerURL)
        let output = try await recognizer.recognize(raster)
        #expect(output.localizedCaseInsensitiveContains("TRAYLET"))
        #expect(output.contains("2026"))

        // Invalid stdin bytes exit cleanly with status 4.
        let invalidProcess = Process()
        invalidProcess.executableURL = workerURL
        invalidProcess.arguments = ["--vision-ocr"]
        let inPipe = Pipe()
        invalidProcess.standardInput = inPipe
        invalidProcess.standardOutput = Pipe()
        invalidProcess.standardError = Pipe()
        try invalidProcess.run()
        try inPipe.fileHandleForWriting.write(contentsOf: Data("not-a-png".utf8))
        try inPipe.fileHandleForWriting.close()
        invalidProcess.waitUntilExit()
        #expect(invalidProcess.terminationStatus == 4)

        // Cancelled task fails promptly with CancellationError without blocking.
        let cancelledTask = Task {
            try await recognizer.recognize(raster)
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            Issue.record("Expected cancelled out-of-process OCR task to throw CancellationError")
        } catch is CancellationError {
        }
    }

    @Test func dormantControllersReleasePanelsAndImagesAndReopenCleanly() async throws {
        _ = NSApplication.shared

        // 1. OCRController
        let ocr = OCRController(
            configuration: OCRConfiguration(),
            visionRecognizer: FakeVision(text: "OCR Text"),
            aiRecognizer: FakeAI(text: "AI"),
            writer: NoopTextWriter(),
            speech: NoopSpeech(),
            liveTextAnalyzer: DisabledLiveText(),
            presentWindow: { panel in
                panel.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                panel.orderBack(nil)
            }
        )
        let (raster, cgImage) = try makeTextFixture(text: "SAMPLE")
        ocr.present(image: raster, decoded: cgImage, autoRecognize: false)
        #expect(ocr.hasBuiltPanelForTesting)
        #expect(ocr.previewImage != nil)
        ocr.close()
        #expect(ocr.windowLevel == .normal)
        #expect(ocr.previewImage == nil)
        #expect(ocr.image != nil)
        ocr.releaseDormantResources()
        #expect(!ocr.hasBuiltPanelForTesting)
        #expect(ocr.image == nil)
        #expect(ocr.liveTextAnalysis == nil)
        ocr.present(image: raster, decoded: cgImage, autoRecognize: false)
        #expect(ocr.hasBuiltPanelForTesting)
        #expect(ocr.previewImage != nil)
        ocr.close()
        ocr.releaseDormantResources()

        // 2. TranslationController
        let translation = TranslationController(
            writer: NoopTextWriter(),
            availability: FakeAvailability(),
            speech: NoopSpeech(),
            presentWindow: { panel in
                panel.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                panel.orderBack(nil)
            }
        )
        translation.present(text: "hello", sourceImage: raster, autoSubmit: false)
        #expect(translation.hasBuiltPanelForTesting)
        #expect(translation.lastSourceImage != nil)
        translation.close()
        translation.releaseDormantResources()
        #expect(!translation.hasBuiltPanelForTesting)
        #expect(translation.lastSourceImage == nil)
        translation.present(text: "reopened", autoSubmit: false)
        #expect(translation.hasBuiltPanelForTesting)
        #expect(translation.flow.input == "reopened")
        translation.close()
        translation.releaseDormantResources()

        // 3. SelectionTriggerPillController
        let pill = SelectionTriggerPillController()
        pill.show(text: "hello", anchorRect: nil, mousePoint: CGPoint(x: 200, y: 200), interaction: .click)
        #expect(pill.hasBuiltPanelForTesting)
        #expect(pill.isVisible)
        pill.hide()
        pill.releaseDormantResources()
        #expect(!pill.hasBuiltPanelForTesting)
        pill.show(text: "world", anchorRect: nil, mousePoint: CGPoint(x: 220, y: 220), interaction: .click)
        #expect(pill.hasBuiltPanelForTesting)
        pill.shutdown()

        // 4. SettingsController & AppCoordinator recovery/welcome windows
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-mem-settings-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let regularWindows = RegularWindowSession(
            applyPolicy: { _ in },
            isAppHidden: { false },
            unhideApp: {},
            schedulePostTransition: { _ in }
        )
        let coordinator = AppCoordinator(
            directory: dir,
            regularWindows: regularWindows,
            presentRegularWindow: { window in
                window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                window.orderBack(nil)
            }
        )
        coordinator.presentWelcomeForTesting()
        let welcome = try #require(coordinator.welcomeWindowForTesting)
        welcome.close()
        #expect(coordinator.welcomeWindowForTesting == nil)

        coordinator.presentPermissionRecoveryForTesting(losses: PermissionLoss(screenRecording: true, accessibility: false))
        let recovery = try #require(coordinator.recoveryWindowForTesting)
        recovery.close()
        #expect(coordinator.recoveryWindowForTesting == nil)

        let clipboard = ClipboardFeature(directory: dir, source: FakeClipboardSource(), writer: FakeClipboardWriter())
        let settings = SettingsController(
            preferences: PreferencesStore(),
            shortcuts: ShortcutManager(preferences: PreferencesStore(), driver: NoopShortcutDriver()),
            translation: TranslationConfiguration(),
            clipboard: clipboard,
            presentWindow: { window in
                window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                window.orderBack(nil)
            }
        )
        settings.present(section: .general)
        #expect(settings.hasBuiltWindowForTesting)
        settings.close()
        #expect(!settings.hasBuiltWindowForTesting)
        settings.present(section: .clipboard)
        #expect(settings.hasBuiltWindowForTesting)
        settings.close()
        await clipboard.shutdownAndWait()
        await coordinator.clipboard.shutdownAndWait()

        // 5. ClipboardFeature
        let clipDir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-mem-clip-\(UUID())")
        defer { try? FileManager.default.removeItem(at: clipDir) }
        let clipSource = FakeClipboardSource()
        let feature = ClipboardFeature(
            directory: clipDir,
            source: clipSource,
            writer: FakeClipboardWriter(),
            presentWindow: { $0.orderBack(nil) },
            dismissWindow: { $0.orderOut(nil) },
            presentDetailWindow: { $0.orderBack(nil) },
            dismissDetailWindow: { $0.orderOut(nil) }
        )
        await feature.start(poll: false)
        clipSource.value = .init(generation: 1, items: [.text("hello clipboard")], application: "test.app")
        await feature.controller.refresh()
        let firstID = try #require(feature.controller.entries.first?.id)
        feature.present()
        feature.controller.selectedID = firstID
        try await Task.sleep(for: .milliseconds(30))
        let mainPanel = try #require(feature.mainPanelForTesting)
        let customOrigin = NSPoint(x: 320, y: 280)
        mainPanel.setFrameOrigin(customOrigin)
        #expect(feature.detailPanelForTesting != nil)
        #expect(feature.renderedDetailID == firstID)

        feature.dismiss()
        #expect(feature.renderedDetailID == nil)
        feature.releaseDormantResources()
        #expect(feature.mainPanelForTesting == nil)
        #expect(feature.detailPanelForTesting == nil)

        feature.present()
        try await Task.sleep(for: .milliseconds(30))
        let rebuiltMain = try #require(feature.mainPanelForTesting)
        #expect(rebuiltMain.frame.origin == customOrigin)
        #expect(feature.controller.selectedEntry?.id == firstID)
        await feature.shutdownAndWait()
    }

    @Test func clipboardControllerHibernatesHeavyHistoryHydratesOnDemandAndRejectsTampering() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traylet-mem-hibernate-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = ClipboardArchive(directory: dir)
        let source = FakeClipboardSource()
        let controller = ClipboardController(source: source, writer: FakeClipboardWriter(), archive: archive)
        await controller.enable()

        let bigTextA = "fav-" + String(repeating: "A", count: 2_500_000)
        let bigTextB = "hist-" + String(repeating: "B", count: 2_500_000)
        source.value = .init(generation: 1, items: [.text(bigTextA)], application: "test.app")
        await controller.refresh()
        let favID = try #require(controller.entries.first?.id)
        await controller.toggleFavorite(favID)

        source.value = .init(generation: 2, items: [.text(bigTextB)], application: "test.app")
        await controller.refresh()
        #expect(controller.entries.count == 2)

        controller.hibernateIfHeavy(thresholdBytes: 1_024 * 1_024)
        #expect(controller.isHibernated)
        #expect(controller.entries.count == 2 && controller.entries.allSatisfy { $0.items.isEmpty })

        // Idle refresh stays hibernated when nothing changed on the pasteboard.
        await controller.refresh()
        #expect(controller.isHibernated)
        #expect(controller.entries.count == 2 && controller.entries.allSatisfy { $0.items.isEmpty })

        // A new copy automatically hydrates, inserts, and preserves favorites at the front.
        source.value = .init(generation: 3, items: [.text("new-wake-entry")], application: "test.app")
        await controller.refresh()
        #expect(!controller.isHibernated)
        #expect(controller.entries.count == 3)
        #expect(controller.entries.first?.favorite == true)
        #expect(controller.entries.contains { $0.plainText == "new-wake-entry" })

        controller.hibernateIfHeavy(thresholdBytes: 1_024 * 1_024)
        #expect(controller.isHibernated)
        await controller.hydrateIfNeeded()
        #expect(!controller.isHibernated)
        #expect(controller.entries.count == 3)
        #expect(controller.entries.first?.favorite == true)

        // Digest-only validation cache in ClipboardArchive still rejects tampered items.
        let validItems: [ClipboardContent] = [.text("original-body")]
        let validEntry = ClipboardEntry(
            id: UUID(),
            digest: ClipboardPolicy.digest(validItems),
            items: validItems,
            capturedAt: Date(),
            favorite: false,
            application: "test.app"
        )
        try await archive.replace([validEntry], revision: 100)
        let tamperedEntry = ClipboardEntry(
            id: validEntry.id,
            digest: validEntry.digest,
            items: [.text("tampered-body")],
            capturedAt: validEntry.capturedAt,
            favorite: false,
            application: "test.app"
        )
        await #expect(throws: ClipboardArchive.Failure.self) {
            try await archive.replace([tamperedEntry], revision: 101)
        }

        await controller.shutdown()
    }

    private func locateTrayletExecutable() throws -> URL {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            repoRoot.appendingPathComponent(".build/out/Products/Debug/Traylet"),
            repoRoot.appendingPathComponent(".build/out/Products/Release/Traylet"),
            repoRoot.appendingPathComponent(".build/debug/Traylet"),
            repoRoot.appendingPathComponent(".build/release/Traylet")
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return found
        }
        throw NSError(domain: "MemoryOptimizationTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Traylet executable not found under .build"])
    }

    private func makeTextFixture(text: String) throws -> (RasterImage, CGImage) {
        let width = 640
        let height = 160
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        (text as NSString).draw(
            at: NSPoint(x: 24, y: 52),
            withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 42, weight: .bold),
                .foregroundColor: NSColor.black
            ]
        )
        image.unlockFocus()
        let cgImage = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return (try RasterImage(pngData: data as Data), cgImage)
    }
}

private struct FakeVision: TranslationRecognizing {
    let text: String
    func recognize(_ image: RasterImage) async throws -> String { text }
}

private struct FakeAI: OCRAIRecognizing {
    let text: String
    func recognize(_ request: OCRAIRequest) async throws -> String { text }
}

@MainActor private final class NoopTextWriter: TextOutputWriting {
    func copyText(_ text: String) -> CopyOutcome { .copied }
}

@MainActor private final class NoopSpeech: TranslationSpeaking {
    var onFinish: (@MainActor @Sendable () -> Void)?
    func speak(_ text: String, language: String) throws {}
    func stop() {}
}

private struct DisabledLiveText: LiveTextAnalyzing {
    var isSupported: Bool { false }
    @MainActor func analyze(cgImage: CGImage?, nsImage: NSImage?) async throws -> LiveTextAnalysis? { nil }
}

private struct FakeAvailability: TranslationResourceChecking {
    func status(text: String, source: String, target: String) async throws -> TranslationResourceState { .installed }
}

@MainActor private final class FakeClipboardSource: ClipboardSource {
    var value: ClipboardSnapshot?
    var generation: Int { value?.generation ?? 0 }
    func read(expectedGeneration: Int, excluding: Set<String>) -> ClipboardSnapshot? {
        guard let value, value.generation == expectedGeneration else { return nil }
        return value
    }
}

@MainActor private final class FakeClipboardWriter: ClipboardWriting {
    func write(_ items: [ClipboardContent], marker: String) -> ClipboardWriteResult { .copied(generation: 1) }
}

@MainActor private final class NoopShortcutDriver: ShortcutRegistering {
    var onInvoke: ((Action) -> Void)?
    func prepare(_ bindings: [ShortcutAssignment]) throws -> any ShortcutUpdate {
        NoopShortcutUpdate()
    }
    func stop() {}
}

@MainActor private final class NoopShortcutUpdate: ShortcutUpdate {
    func commit() {}
    func cancel() {}
}
