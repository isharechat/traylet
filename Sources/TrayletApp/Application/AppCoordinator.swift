import AppKit
import SwiftUI
import Combine
import TrayletCore

@MainActor final class AppCoordinator: NSObject {
    let preferences: PreferencesStore
    let shortcuts: ShortcutManager
    let translation: TranslationController
    let selectionTranslation: SelectionTranslationCoordinator
    let ocr: OCRController
    let clipboard: ClipboardFeature
    let editor: CaptureEditorController
    let capture: CaptureSession
    let scrollCapture: ScrollCaptureCoordinator
    let settings: SettingsController
    let updater: UpdateController
    let clipboardEditing: ClipboardEditorBridge
    let clipboardTranslation: ClipboardTranslationBridge
    let permissionStatus: PermissionStatus
    let regularWindows: RegularWindowSession
    private let presentRegularWindow: @MainActor (NSWindow) -> Void
    private var permissionRecovery: PermissionRecovery!
    private var statusItem: NSStatusItem?
    private var welcome: NSWindow?
    private var recoveryWindow: NSWindow?
    private var progress: NSPanel?
    private var observations: Set<AnyCancellable> = []
    private var previousApp: NSRunningApplication?
    private weak var previousWindow: NSWindow?
    private var terminating = false
    private var confirmingTermination = false
    private var authorizationTimer: Timer?
    private var requestedAccessibility = false
    var selectedText: any SelectedTextReading
    var shutdownTimeoutNanoseconds: UInt64 = 5_000_000_000
    var finishTermination: @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    var confirmQuitWithOpenEditor: (@MainActor () -> Bool)?
    private var welcomeBacking: GlassWindowBacking?
    private var recoveryBacking: GlassWindowBacking?
    private var screenRecordingGranted = false

    static var dataRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Traylet/v2", isDirectory: true)
    }
    init(
        directory: URL = AppCoordinator.dataRoot,
        regularWindows: RegularWindowSession = RegularWindowSession(),
        presentRegularWindow: @escaping @MainActor (NSWindow) -> Void = RegularWindowSession.showStandardWindow,
        capture: CaptureSession = CaptureSession()
    ) {
        self.regularWindows = regularWindows
        self.presentRegularWindow = presentRegularWindow
        let preferences = PreferencesStore(file: directory.appendingPathComponent("preferences.json"))
        let credentialVault = LocalEncryptedCredentialVault(directory: directory)
        let configuration = TranslationConfiguration(storageURL: directory.appendingPathComponent("translation.json"),
                                                     credentialStore: LocalTranslationCredentialStore(vault: credentialVault))
        let shortcuts = ShortcutManager(preferences: preferences, driver: TransactionalShortcutDriver(), unavailable: KeyChord.unavailableReason)
        // Recording is always on for the whole run; there is no user on/off or pause. It stops only on quit.
        let clipboard = ClipboardFeature(directory: directory.appendingPathComponent("clipboard", isDirectory: true), autoStart: true)
        self.preferences = preferences; self.shortcuts = shortcuts; self.clipboard = clipboard
        let setIgnoringNextCopy: (Bool) -> Void = { clipboard.controller.setIgnoringNextCopy($0) }
        let copyCapture = ClipboardCopyCapture(setIgnoringNextCopy: setIgnoringNextCopy)
        self.selectedText = SelectedTextStrategyChain(strategies: [
            AccessibilitySelectedText(),
            AppleScriptSelectedText(),
            MenuActionSelectedText(capture: copyCapture),
            SimulatedCopySelectedText(capture: copyCapture)
        ])
        let translation = TranslationController(configuration: configuration)
        self.translation = translation
        let selectionTranslation = SelectionTranslationCoordinator(
            configuration: configuration,
            translation: translation,
            copyCapture: copyCapture
        )
        self.selectionTranslation = selectionTranslation
        let ocrConfiguration = OCRConfiguration(
            storageURL: directory.appendingPathComponent("ocr.json"),
            credentialStore: LocalOCRCredentialStore(vault: credentialVault)
        )
        let ocr = OCRController(configuration: ocrConfiguration)
        self.ocr = ocr
        let editor = CaptureEditorController(), scrollCapture = ScrollCaptureCoordinator()
        self.editor = editor; self.capture = capture; self.scrollCapture = scrollCapture
        clipboardEditing = ClipboardEditorBridge(clipboard: clipboard, editor: editor, canPresent: {
            editor.discardHiddenSession(); return !capture.isBusy && !scrollCapture.isBusy
        })
        clipboardTranslation = ClipboardTranslationBridge(clipboard: clipboard, translation: translation, ocr: ocr, canPresent: {
            editor.discardHiddenSession(); return !capture.isBusy && !scrollCapture.isBusy && !editor.isOpen
        })
        let settingsActions = SettingsActions(preferences: preferences, login: SystemLoginItem())
        let updater = UpdateController(preferences: preferences, actions: settingsActions)
        self.updater = updater
        settings = SettingsController(
            preferences: preferences,
            shortcuts: shortcuts,
            ocr: ocrConfiguration,
            translation: configuration,
            clipboard: clipboard,
            actions: settingsActions,
            updater: updater,
            regularWindows: regularWindows,
            onRequestQuitForUpdate: { NSApp.terminate(nil) },
            presentWindow: presentRegularWindow
        )
        let permissionStatus = PermissionStatus()
        self.permissionStatus = permissionStatus
        super.init()
        permissionRecovery = PermissionRecovery(
            snapshotStore: PermissionSnapshotStore(file: directory.appendingPathComponent("permissions.json")),
            status: permissionStatus,
            present: { [weak self] losses in self?.presentPermissionRecovery(losses: losses) })
        shortcuts.onInvoke = { [weak self] in self?.invoke($0) }
        regularWindows.onPolicyChange = { [weak self] _ in
            self?.editor.restoreFloatingPanels()
            self?.selectionTranslation.restoreFloatingPanels()
        }
        translation.onOpenSettings = { [weak self] pair in self?.settings.present(section: .translation, languagePackPair: pair) }
        editor.onComplete = { [weak self] in
            guard let self, !self.terminating else { return }
            if !self.clipboardEditing.complete() { self.restoreFocus() }
        }
        editor.onTranslate = { [weak self] image in
            self?.clipboardEditing.abandon()
            self?.previousApp = nil; self?.previousWindow = nil; self?.translation.present(image: image)
        }
        editor.onOCR = { [weak self] image, keepEditorOpen in
            guard let self else { return }
            if !keepEditorOpen {
                self.clipboardEditing.abandon()
                self.previousApp = nil; self.previousWindow = nil
            }
            let elevate = keepEditorOpen && (self.editor.windowLevel.map { $0 >= .modalPanel } ?? false)
            self.ocr.present(image: image, autoRecognize: true, elevatedAboveEditor: elevate)
        }
        ocr.onTranslate = { [weak self] text, image in
            guard let self else { return }
            self.dismissElevatedEditorIfNeeded()
            self.translation.present(text: text, sourceImage: image, autoSubmit: true)
        }
        ocr.onRecapture = { [weak self] in
            self?.recaptureForOCR()
        }
        ocr.onOpenSettings = { [weak self] in
            guard let self else { return }
            self.dismissElevatedEditorIfNeeded()
            self.settings.present(section: .ocr)
        }
        translation.onOpenOCR = { [weak self] image in
            self?.ocr.present(image: image, autoRecognize: image != nil)
        }
        translation.onCaptureOCR = { [weak self] in
            self?.invoke(.ocr)
        }
        translation.onOpenImageDataInOCR = { [weak self] data in
            self?.ocr.present(autoRecognize: false)
            self?.ocr.importImageData(data)
        }
        preferences.$value.sink { [weak self] value in
            AppearanceState.shared.glassEnabled = value.glassEnabled
            switch value.language {
            case .system: Localization.shared.languageCode = ""
            case .simplifiedChinese: Localization.shared.languageCode = "zh-Hans"
            case .english: Localization.shared.languageCode = "en"
            }
            switch value.appearance {
            case .system: NSApp.appearance = nil
            case .light: NSApp.appearance = NSAppearance(named: .aqua)
            case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
            }
            self?.refreshMenu(value: value)
        }.store(in: &observations)
    }

    func launch() {
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        NSApp.applicationIconImage = Brand.icon
        item.button?.image = Brand.mark()
        item.button?.image?.isTemplate = true; item.button?.toolTip = "Traylet"
        statusItem = item; refreshMenu()
        do { try shortcuts.start() }
        catch { showProblem((error as? FeatureIssue)?.localizedDescription ?? "全局快捷键未就绪，请从菜单栏打开设置。") }
        if !preferences.value.hasCompletedWelcome {
            if CGPreflightScreenCaptureAccess() { completeWelcome() }
            else { showWelcome() }
        }
        _ = permissionRecovery.runStartupCheck(hasCompletedWelcome: preferences.value.hasCompletedWelcome)
        selectionTranslation.start()
        updater.startAutomaticCheckIfNeeded()
    }
    private var english: Bool { Localization.shared.english }
    private func refreshMenu(value: UserPreferences? = nil) {
        guard let statusItem else { return }
        let current = value ?? preferences.value
        let menu = MenuFactory.make(bindings: current.shortcuts, english: english, target: self, action: #selector(menuAction(_:)))
        statusItem.menu = menu
        refreshApplicationMenu()
    }
    private func refreshApplicationMenu() {
        let bar = NSMenu()
        func addItem(to menu: NSMenu, title: String, action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil, representedObject: Any? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
            item.target = target; item.representedObject = representedObject
            menu.addItem(item)
        }

        let application = NSMenuItem(); bar.addItem(application)
        let submenu = NSMenu(title: "Traylet"); application.submenu = submenu
        addItem(to: submenu, title: L("设置"), action: #selector(menuAction(_:)), key: ",", target: self, representedObject: "settings")
        submenu.addItem(.separator())
        addItem(to: submenu, title: L("隐藏 Traylet"), action: #selector(NSApplication.hide(_:)), key: "h", target: NSApp)
        addItem(to: submenu, title: L("隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), key: "h", modifiers: [.command, .option], target: NSApp)
        addItem(to: submenu, title: L("全部显示"), action: #selector(NSApplication.unhideAllApplications(_:)), target: NSApp)
        submenu.addItem(.separator())
        addItem(to: submenu, title: L("退出 Traylet"), action: #selector(menuAction(_:)), key: "q", target: self, representedObject: "quit")

        let editing = NSMenuItem(title: L("编辑"), action: nil, keyEquivalent: ""); bar.addItem(editing)
        let edit = NSMenu(title: editing.title); editing.submenu = edit
        for (title, selector, key) in [(L("撤销"), "undo:", "z"), (L("重做"), "redo:", "Z"),
                                     (L("剪切"), "cut:", "x"), (L("复制"), "copy:", "c"),
                                     (L("粘贴"), "paste:", "v"), (L("全选"), "selectAll:", "a")] {
            addItem(to: edit, title: title, action: NSSelectorFromString(selector), key: key.lowercased(), modifiers: key == "Z" ? [.command, .shift] : [.command])
        }

        let windowItem = NSMenuItem(title: L("窗口"), action: nil, keyEquivalent: ""); bar.addItem(windowItem)
        let windowMenu = NSMenu(title: windowItem.title); windowItem.submenu = windowMenu
        addItem(to: windowMenu, title: L("关闭窗口"), action: #selector(NSWindow.performClose(_:)), key: "w")
        addItem(to: windowMenu, title: L("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), key: "m")
        windowMenu.addItem(.separator())
        addItem(to: windowMenu, title: L("前置全部窗口"), action: #selector(NSApplication.arrangeInFront(_:)), target: NSApp)

        NSApp.mainMenu = bar
        NSApp.windowsMenu = windowMenu
    }
    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if let action = Action(rawValue: id) { invoke(action) }
        else if id == "settings" { settings.present() }
        else if id == "quit" { NSApp.terminate(nil) }
    }
    func invoke(_ action: Action) {
        guard !terminating, shortcuts.recordingAction == nil, shortcuts.conflict == nil else { return }
        guard AuthorizationGate.allowsFeatures(welcomeCompleted: preferences.value.hasCompletedWelcome) else { showWelcome(); return }
        editor.discardHiddenSession()
        guard !editor.isOpen, !capture.isBusy, !scrollCapture.isBusy else { NSSound.beep(); return }
        switch action {
        case .inputTranslation:
            selectionTranslation.hideTriggerPill()
            let needsAccessibility = !selectedText.isAuthorized
            if needsAccessibility, !requestedAccessibility {
                requestedAccessibility = true
                AccessibilitySelectedText.requestTrust()
            }
            // Resolve before presenting: presenting activates Traylet, and every strategy rejects
            // reading the selection from Traylet itself.
            InputTranslationResolver.resolve(
                reader: selectedText,
                translation: translation,
                needsAccessibility: needsAccessibility,
                isTerminated: { [weak self] in self?.terminating ?? true }
            )
        case .clipboard: clipboard.present()
        case .scrollingCapture: startScrollingCapture()
        case .regionCapture, .screenCapture, .captureTranslation, .ocr: startCapture(action)
        }
    }
    private func dismissElevatedEditorIfNeeded() {
        guard let level = editor.windowLevel, level >= .modalPanel else { return }
        clipboardEditing.abandon()
        previousApp = nil; previousWindow = nil
        editor.cancel(restoreFocus: false)
    }
    private func recaptureForOCR() {
        guard !terminating, shortcuts.recordingAction == nil, shortcuts.conflict == nil else { return }
        guard AuthorizationGate.allowsFeatures(welcomeCompleted: preferences.value.hasCompletedWelcome) else { showWelcome(); return }
        editor.discardHiddenSession()
        guard !capture.isBusy, !scrollCapture.isBusy else { NSSound.beep(); return }
        if editor.isOpen {
            clipboardEditing.abandon()
            previousApp = nil; previousWindow = nil
            editor.cancel(restoreFocus: false)
        }
        ocr.close()
        invoke(.ocr)
    }
    private func activeScreenForCapture() -> NSScreen? {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main else {
            showProblem("没有可用的屏幕。"); return nil
        }
        return screen
    }
    private func recordFocusBeforeCapture() {
        previousApp = NSWorkspace.shared.frontmostApplication; previousWindow = NSApp.keyWindow
    }
    private func handleCaptureFailure(_ error: Error, fallback: String) {
        restoreFocus()
        if case FeatureIssue.cancelled = error { return }
        showProblem((error as? FeatureIssue)?.localizedDescription ?? fallback)
    }
    private func startScrollingCapture() {
        guard let screen = activeScreenForCapture() else { return }
        recordFocusBeforeCapture()
        _ = scrollCapture.begin(on: screen, previousApp: previousApp) { [weak self] result in
            guard let self, !self.terminating else { return }
            switch result {
            case .success(let payload):
                let visibleFrame = NSScreen.screens.first(where: { $0.frame == payload.screenFrame })?.visibleFrame ?? payload.screenFrame
                switch payload.finishAction {
                case .edit:
                    if !self.editor.presentScrolled(pixels: payload.pixels, backingScaleFactor: payload.backingScaleFactor, availableFrame: visibleFrame) {
                        self.restoreFocus()
                        self.showProblem("无法打开滚动截图编辑器，请重试。")
                    }
                case .copy:
                    self.restoreFocus()
                    let pixels = payload.pixels
                    let backingScale = payload.backingScaleFactor
                    Task { @MainActor [weak self] in
                        let encoded = try? await Task.detached(priority: .userInitiated) {
                            try EditingRenderer.encode(pixels)
                        }.value
                        guard let self, !self.terminating else { return }
                        if let encoded, SystemClipboardWriter().copyImage(encoded) == .copied {
                            return
                        }
                        if !self.editor.presentScrolled(pixels: pixels, backingScaleFactor: backingScale, availableFrame: visibleFrame) {
                            self.showProblem("无法完成滚动截图，请检查权限并重试。")
                        }
                    }
                }
            case .failure(let error):
                self.handleCaptureFailure(error, fallback: "无法完成滚动截图，请检查权限并重试。")
            }
        }
    }
    private func startCapture(_ action: Action) {
        guard let screen = activeScreenForCapture() else { return }
        guard let target = CaptureTarget(screen: screen) else { showProblem("没有可用的屏幕。"); return }
        recordFocusBeforeCapture()
        // Fast captures go straight to the editor; the progress panel only appears when capture is slow.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.terminating, self.capture.isBusy, self.progress == nil else { return }
            self.showCaptureProgress()
        }
        capture.start(target) { [weak self, weak screen] result in
            guard let self else { return }
            self.progress?.close(); self.progress = nil
            guard !self.terminating else { return }
            switch result {
            case .success(let capture):
                guard let screen, CaptureTarget(screen: screen) == target else {
                    self.showProblem("目标屏幕已改变，请重新截图。"); return
                }
                if let image = capture.image {
                    self.editor.present(image: image, decoded: capture.pixels, screen: screen, initiallyFullScreen: action == .screenCapture,
                        selectingForTranslation: action == .captureTranslation, selectingForOCR: action == .ocr)
                } else if let pixels = capture.pixels {
                    self.editor.present(pixels: pixels, screen: screen, initiallyFullScreen: action == .screenCapture,
                        selectingForTranslation: action == .captureTranslation, selectingForOCR: action == .ocr)
                } else {
                    self.showProblem("无法截图，请检查屏幕录制权限并重试。")
                }
            case .failure(let error):
                self.handleCaptureFailure(error, fallback: "无法截图，请检查屏幕录制权限并重试。")
            }
        }
    }
    private func showCaptureProgress() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.title = "Traylet"
        panel.contentView = NSHostingView(rootView:
            VStack(spacing: 16) {
                HStack { ProgressView().controlSize(.small); Text(L("正在准备截图…")) }
                Button(L("取消")) { [weak self] in self?.capture.cancel() }.keyboardShortcut(.cancelAction)
            }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity))
        panel.center(); progress = panel
        panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private func restoreFocus() {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier else {
            previousApp = nil; previousWindow = nil; return
        }
        if let previousWindow, previousWindow.isVisible { previousWindow.makeKeyAndOrderFront(nil) }
        else if let previousApp, previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp.activate() }
        previousApp = nil; previousWindow = nil
    }
    private static func makeUtilityWindow(title: String, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title; window.isReleasedWhenClosed = false; window.hidesOnDeactivate = false; window.level = .normal; window.center()
        return window
    }
    private static func setGlassContent(_ view: NSView, on window: NSWindow, backing: inout GlassWindowBacking?) {
        if let backing { backing.replaceContent(view) } else { backing = GlassWindowBacking(window: window, content: view) }
    }
    private func presentPermissionRecovery(losses: PermissionLoss) {
        let title = english ? "Permissions" : "权限"
        let window = recoveryWindow ?? Self.makeUtilityWindow(title: title, size: NSSize(width: 480, height: 320))
        recoveryWindow = window; window.title = title
        let hosting = NSHostingView(rootView: PermissionRecoveryView(
            status: permissionStatus,
            losses: losses,
            english: english,
            onLater: { [weak self] in self?.recoveryWindow?.close() }))
        Self.setGlassContent(hosting, on: window, backing: &recoveryBacking)
        regularWindows.present(window, kind: .permissionRecovery, onClose: { [weak self] in
            self?.handleRecoveryClosed()
        }, show: presentRegularWindow)
    }
    private func handleRecoveryClosed() {
        recoveryBacking?.detach()
        recoveryBacking = nil
        recoveryWindow?.contentView = nil
        recoveryWindow = nil
        MemoryReclaimer.reclaimDeferred()
    }
    private func requestScreenRecording() {
        permissionStatus.requestScreenRecording()
        refreshAuthorization()
    }
    func completeWelcome() {
        guard AuthorizationGate.canComplete(screenRecordingGranted: CGPreflightScreenCaptureAccess()) else { refreshAuthorization(); return }
        do {
            var value = preferences.value; value.hasCompletedWelcome = true
            try preferences.save(value)
            authorizationTimer?.invalidate(); authorizationTimer = nil; welcome?.close()
        } catch { showProblem("首次运行状态未保存，原设置保持不变。") }
    }
    private func refreshAuthorization() {
        let granted = CGPreflightScreenCaptureAccess()
        if granted, !preferences.value.hasCompletedWelcome {
            completeWelcome()
            return
        }
        guard granted != screenRecordingGranted || welcome?.contentView == nil else { return }
        screenRecordingGranted = granted
        renderWelcome()
    }
    private func renderWelcome() {
        guard let welcome else { return }
        let hosting = NSHostingView(rootView: WelcomeView(english: english, screenRecordingGranted: screenRecordingGranted,
            requestScreenRecording: { [weak self] in self?.requestScreenRecording() },
            openPermissions: { PermissionStatus.openScreenRecordingSettings() }, complete: { [weak self] in self?.completeWelcome() }))
        Self.setGlassContent(hosting, on: welcome, backing: &welcomeBacking)
    }
    private func handleWelcomeClosed() {
        authorizationTimer?.invalidate()
        authorizationTimer = nil
        welcomeBacking?.detach()
        welcomeBacking = nil
        welcome?.contentView = nil
        welcome = nil
        MemoryReclaimer.reclaimDeferred()
    }
    private func showWelcome() {
        if welcome == nil {
            welcome = Self.makeUtilityWindow(title: "Traylet", size: NSSize(width: 480, height: 260))
            screenRecordingGranted = CGPreflightScreenCaptureAccess()
            renderWelcome()
        }
        authorizationTimer?.invalidate()
        authorizationTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAuthorization() }
        }
        if let welcome {
            regularWindows.present(welcome, kind: .welcome, onClose: { [weak self] in
                self?.handleWelcomeClosed()
            }, show: presentRegularWindow)
        }
    }
    func handleReopen(hasVisibleWindows: Bool) -> Bool {
        if regularWindows.handleReopen() { return true }
        guard !hasVisibleWindows else { return false }
        if !AuthorizationGate.allowsFeatures(welcomeCompleted: preferences.value.hasCompletedWelcome) {
            showWelcome()
        } else {
            settings.present()
        }
        return true
    }
    var welcomeWindowForTesting: NSWindow? { welcome }
    var recoveryWindowForTesting: NSWindow? { recoveryWindow }
    var hasAuthorizationTimerForTesting: Bool { authorizationTimer != nil }
    func presentWelcomeForTesting() { showWelcome() }
    func presentPermissionRecoveryForTesting(losses: PermissionLoss) { presentPermissionRecovery(losses: losses) }
    private func showProblem(_ message: String) {
        guard !terminating else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "Traylet"
        alert.informativeText = L(message)
        alert.addButton(withTitle: english ? "OK" : "好")
        raiseAlertAboveEditorIfNeeded(alert)
        if message.contains("屏幕") && message.contains("权限") {
            alert.addButton(withTitle: L("请求屏幕录制权限"))
            if alert.runModal() == .alertSecondButtonReturn {
                permissionStatus.requestScreenRecording()
            }
        } else { alert.runModal() }
    }
    private func raiseAlertAboveEditorIfNeeded(_ alert: NSAlert) {
        if let level = editor.windowLevel, level >= .modalPanel {
            alert.window.level = NSWindow.Level(rawValue: level.rawValue + 1)
            alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
    }
    func requestTermination() -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        guard !confirmingTermination else { return .terminateCancel }
        editor.discardHiddenSession()
        if editor.isOpen {
            confirmingTermination = true
            defer { confirmingTermination = false }
            let confirmed: Bool
            if let confirmQuitWithOpenEditor {
                confirmed = confirmQuitWithOpenEditor()
            } else {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert(); alert.messageText = L("放弃当前截图并退出？")
                alert.informativeText = L("未保存的编辑会丢失。")
                alert.addButton(withTitle: L("取消")); alert.addButton(withTitle: L("放弃并退出"))
                raiseAlertAboveEditorIfNeeded(alert)
                confirmed = alert.runModal() == .alertSecondButtonReturn
            }
            guard confirmed else { return .terminateCancel }
        }
        terminating = true
        regularWindows.prepareForTermination()
        authorizationTimer?.invalidate(); authorizationTimer = nil
        welcomeBacking?.detach(); welcomeBacking = nil
        welcome?.contentView = nil; welcome?.close(); welcome = nil
        recoveryBacking?.detach(); recoveryBacking = nil
        recoveryWindow?.contentView = nil; recoveryWindow?.close(); recoveryWindow = nil
        progress?.close(); progress = nil
        clipboardEditing.abandon(); capture.cancel(); scrollCapture.cancel()
        editor.cancel(restoreFocus: false); editor.closeFloatingPanels()
        updater.stopAutomaticChecks()
        shortcuts.stop(); selectionTranslation.shutdown(); ocr.close(); translation.close(); settings.close()
        startTerminationShutdown()
        return .terminateLater
    }
    private func startTerminationShutdown() {
        var replied = false
        let reply: @MainActor () -> Void = { [weak self] in
            guard !replied else { return }
            replied = true
            self?.finishTermination(true)
        }
        let timeout = shutdownTimeoutNanoseconds
        let deadline = Task { @MainActor in
            try? await Task.sleep(nanoseconds: timeout)
            guard !Task.isCancelled else { return }
            reply()
        }
        Task { @MainActor [weak self] in
            await self?.clipboard.shutdownAndWait()
            deadline.cancel()
            reply()
        }
    }
}

enum AuthorizationGate {
    static func allowsFeatures(welcomeCompleted: Bool) -> Bool { welcomeCompleted }
    static func canComplete(screenRecordingGranted: Bool) -> Bool { screenRecordingGranted }
}

struct WelcomeView: View {
    let english: Bool
    var screenRecordingGranted = false
    var requestScreenRecording: () -> Void = {}
    let openPermissions: () -> Void
    let complete: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.l) {
            HStack(spacing: Design.Space.m) {
                BrandIcon(size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Traylet").font(.title2.weight(.bold))
                    Text(english ? "Capture, translate, and manage your clipboard from the menu bar." : "截图、翻译、剪贴板。轻巧常驻菜单栏。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            SettingsGroup(footer: screenRecordingGranted ? nil : (english ? "Traylet opens automatically once allowed. Reopen Traylet if the status does not update." : "授权后将自动进入 Traylet；若状态未更新，请重新打开 Traylet。")) {
                PermissionRow(
                    symbol: PermissionKind.screenRecording.symbol,
                    title: PermissionKind.screenRecording.title(english: english),
                    detail: PermissionKind.screenRecording.shortDetail(english: english),
                    granted: screenRecordingGranted
                ) {
                    EmptyView()
                }
            }
            Spacer(minLength: 0)
            HStack {
                Button(english ? "Open System Settings" : "打开系统设置", action: openPermissions)
                Spacer()
                if screenRecordingGranted {
                    Button(english ? "Get Started" : "开始使用", action: complete).buttonStyle(.borderedProminent)
                } else {
                    Button(english ? "Allow Screen Recording" : "允许屏幕录制", action: requestScreenRecording).buttonStyle(.borderedProminent)
                }
            }
        }.padding(Design.Space.xl).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
