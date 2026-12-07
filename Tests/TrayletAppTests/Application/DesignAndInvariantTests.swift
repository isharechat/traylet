import AppKit
import SwiftUI
import Testing
@testable import TrayletApp

@Suite("Design & Structural Invariants") @MainActor struct DesignAndInvariantTests {
    @Test func designLayoutMetricsMatchWindowChromeContracts() {
        #expect(Design.Layout.toolbarHeight == 44)
        #expect(Design.Layout.compactTitlebarHeight == 38)
        #expect(Design.Layout.capsuleHeight == 32)
        #expect(Design.Layout.trafficLightsClearance == 78)
        #expect(Design.Layout.settingsSidebarWidth == 224)
        #expect(Design.Layout.ocrWindowSize == CGSize(width: 1040, height: 660))
        #expect(Design.Layout.ocrPreviewRatio == 0.54)
        #expect(Design.iconButton == 28)
    }

    @Test func solidSurfacePaletteSeparatesSchemesAndAppearanceStateTogglesGlass() {
        #expect(Design.SolidSurface.content(for: .light) != Design.SolidSurface.content(for: .dark))
        #expect(Design.SolidSurface.sidebar(for: .light) != Design.SolidSurface.sidebar(for: .dark))
        #expect(Design.SolidSurface.capsuleFill(for: .light) != Design.SolidSurface.capsuleFill(for: .dark))
        #expect(Design.SolidSurface.content(for: .light) != Design.SolidSurface.sidebar(for: .light))

        let state = AppearanceState.shared
        let prior = state.glassEnabled
        defer { state.glassEnabled = prior }
        state.glassEnabled = false
        #expect(!state.glassActive)
    }

    @Test func settingsSectionsRemainOrderedAcrossAllSevenPanes() {
        #expect(SettingsSection.allCases == [.general, .shortcuts, .ocr, .translation, .clipboard, .permissions, .about])
        let grouped = SettingsSectionGroup.allCases.flatMap(\.sections)
        #expect(grouped == SettingsSection.allCases)
    }

    @Test func userPreferencesDefaultsAreV2AndValid() {
        let defaults = UserPreferences()
        #expect(defaults.schemaVersion == 2)
        #expect(defaults.glassEnabled)
        #expect(ShortcutAssignment.valid(defaults.shortcuts))
    }

    @Test func userPreferencesMinimalLegacyJSONBackfillsShortcutsAndDefaults() throws {
        let minimal = Data(#"{"schemaVersion":2}"#.utf8)
        let decoded = try JSONDecoder().decode(UserPreferences.self, from: minimal)
        #expect(decoded.schemaVersion == 2)
        #expect(decoded.appearance == .system)
        #expect(decoded.language == .system)
        #expect(decoded.glassEnabled)
        #expect(decoded.autoCheckUpdates && decoded.includePreviewUpdates)
        #expect(Set(decoded.shortcuts.map(\.action)) == Set(Action.allCases))
        #expect(ShortcutAssignment.valid(decoded.shortcuts))
    }

    @Test func clipboardSettingsLegacyJSONDecodesSafelyAndNormalizesBounds() throws {
        let legacy = Data(#"{"maximumCount":5000,"retentionDays":0,"excludedApplications":["","com.example.app"]}"#.utf8)
        let decoded = try JSONDecoder().decode(ClipboardSettings.self, from: legacy)
        #expect(decoded.captureText && decoded.captureImages)
        #expect(decoded.maximumCount == 1000)
        #expect(decoded.retentionDays == 1)
        #expect(decoded.excludedApplications == ["com.example.app"])
    }

    @Test func clipboardCapturePolicyEnabledTypeMatchesAllowsContract() throws {
        let png = try EditingTests.fixture().pngData
        let imageItem = ClipboardContent(representations: ["public.png": png])
        let textItem = ClipboardContent.text("plain text")
        for text in [false, true] {
            for images in [false, true] {
                let policy = ClipboardCapturePolicy(text: text, images: images)
                #expect(policy.hasEnabledType == (text || images))
                #expect(policy.allows([textItem]) == text)
                #expect(policy.allows([imageItem]) == images)
                if !policy.hasEnabledType {
                    #expect(!policy.allows([textItem]) && !policy.allows([imageItem]))
                }
            }
        }
    }
}
