import AppKit
import Testing
@testable import TrayletApp

@MainActor struct MenuTests {
    @Test func menuHasOnlyCurrentActionsWithNativeImagesAndAssignedShortcuts() {
        let menu = MenuFactory.make(bindings: ShortcutAssignment.defaults)
        let actions = menu.items.filter { !$0.isSeparatorItem }
        #expect(actions.map(\.title) == ["区域截图", "屏幕截图", "滚动截图", "输入翻译", "截图翻译", "OCR 识别", "剪贴板", "设置", "退出"])
        #expect(actions.allSatisfy { $0.image != nil })
        #expect(actions[0].keyEquivalent == "a" && actions[0].keyEquivalentModifierMask == [.control, .option, .shift])
        #expect(actions[1].keyEquivalent == "s" && actions[1].keyEquivalentModifierMask == [.control, .option, .shift])
        #expect(actions[2].keyEquivalent == "l" && actions[2].keyEquivalentModifierMask == [.control, .option, .shift])
        #expect(actions[3].keyEquivalent == "t" && actions[3].keyEquivalentModifierMask == [.control, .option, .shift])
        #expect(actions[4].keyEquivalent == "r" && actions[4].keyEquivalentModifierMask == [.control, .option, .shift])
        #expect(actions[5].keyEquivalent == "o" && actions[5].keyEquivalentModifierMask == [.control, .option, .shift])
        #expect(actions[6].keyEquivalent == "v" && actions[6].keyEquivalentModifierMask == [.control, .option, .shift])
        #expect(actions[7].keyEquivalent == "," && actions[8].keyEquivalent == "q")
        #expect(menu.items.filter(\.isSeparatorItem).count == 4)
        let sepIndices = menu.items.enumerated().compactMap { $0.element.isSeparatorItem ? $0.offset : nil }
        #expect(sepIndices == [3, 6, 8, 10])
        let englishTitles = MenuFactory.make(bindings: ShortcutAssignment.defaults, english: true).items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(englishTitles == ["Region Capture", "Screen Capture", "Scrolling Capture", "Translate Text", "Translate Screenshot", "OCR Recognition", "Clipboard", "Settings", "Quit"])
    }
}
