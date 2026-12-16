import AppKit
import Carbon
import Combine
import Foundation
import TrayletCore

@MainActor protocol EscapeHotKeyRegistering: AnyObject {
    func install(onEscape: @escaping @MainActor () -> Void)
    func remove()
}

@MainActor final class CarbonEscapeHotKey: EscapeHotKeyRegistering {
    private static let signature: OSType = 0x54525343
    private static let hotKeyID: UInt32 = 1

    nonisolated(unsafe) private var handler: EventHandlerRef?
    nonisolated(unsafe) private var hotKeyRef: EventHotKeyRef?
    private var onEscape: (@MainActor () -> Void)?

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handler { RemoveEventHandler(handler) }
    }

    func install(onEscape: @escaping @MainActor () -> Void) {
        remove()
        self.onEscape = onEscape

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, pointer in
            guard let event, let pointer else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &key
            )
            guard status == noErr,
                  key.signature == CarbonEscapeHotKey.signature,
                  key.id == CarbonEscapeHotKey.hotKeyID else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated {
                Unmanaged<CarbonEscapeHotKey>.fromOpaque(pointer).takeUnretainedValue().onEscape?()
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)

        guard handlerStatus == noErr else {
            self.onEscape = nil
            return
        }

        var reference: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            EventHotKeyID(signature: Self.signature, id: Self.hotKeyID),
            GetApplicationEventTarget(),
            0,
            &reference
        )
        if registerStatus == noErr, let reference {
            hotKeyRef = reference
        } else {
            if let handler {
                RemoveEventHandler(handler)
                self.handler = nil
            }
            self.onEscape = nil
        }
    }

    func remove() {
        onEscape = nil
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }
}

enum ScrollFinishAction: Equatable, Sendable {
    case edit
    case copy
}

struct ScrollCaptureResult: @unchecked Sendable {
    let pixels: CGImage
    let backingScaleFactor: CGFloat
    let screenFrame: CGRect
    let finishAction: ScrollFinishAction
}

/// Coordinates the full interactive scrolling capture flow:
/// transparent region selection -> mode/permission validation -> live capture HUD -> editor handoff.
@MainActor final class ScrollCaptureCoordinator: ObservableObject {
    @Published private(set) var isBusy = false

    private let driverFactory: @MainActor () -> any ScrollCaptureDriving
    private let checkScreenPermission: @MainActor () -> Bool
    private let checkAccessibilityPermission: @MainActor () -> Bool
    private let requestAccessibilityPermission: @MainActor () -> Void
    private let userDefaults: UserDefaults
    private let escapeHotKey: any EscapeHotKeyRegistering
    private let resolveTargetWindow: @MainActor (CGRect, CGFloat) -> ScrollTargetWindow?
    private let overlay = ScrollSelectionOverlay()

    var overlayForTesting: ScrollSelectionOverlay { overlay }
    var isForegroundFallbackActiveForTesting: Bool { foregroundFallbackActive }
    var stopsOnMouseClickForTesting: Bool { activeCaptureStopOnMouseClick }

    private static let lastChoiceDefaultsKey = "traylet.scrollCapture.lastChoice"

    private var session: ScrollCaptureSession?
    private var observations: Set<AnyCancellable> = []
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var previousApp: NSRunningApplication?
    private var targetScreenFrame: CGRect = .zero
    private var targetDisplayID: CGDirectDisplayID = 0
    private var targetScale: CGFloat = 2
    private var geometryRevision: UInt64 = 1
    private var pendingFinishAction: ScrollFinishAction = .edit
    private var foregroundFallbackActive = false
    private var activeCaptureStopOnMouseClick = false
    private var activeCaptureGlobalFinishKeys = false
    private var completion: ((Result<ScrollCaptureResult, any Error>) -> Void)?

    init(
        driverFactory: @escaping @MainActor () -> any ScrollCaptureDriving = { NativeScrollCaptureDriver() },
        checkScreenPermission: @escaping @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() },
        checkAccessibilityPermission: @escaping @MainActor () -> Bool = { AccessibilitySelectedText.isTrusted },
        requestAccessibilityPermission: @escaping @MainActor () -> Void = { AccessibilitySelectedText.requestTrust() },
        userDefaults: UserDefaults = .standard,
        escapeHotKey: any EscapeHotKeyRegistering = CarbonEscapeHotKey(),
        resolveTargetWindow: @escaping @MainActor (CGRect, CGFloat) -> ScrollTargetWindow? = { selection, primaryHeight in
            ScrollWindowDetector.targetWindow(forSelectionAppKit: selection, primaryScreenHeight: primaryHeight)
        }
    ) {
        self.driverFactory = driverFactory
        self.checkScreenPermission = checkScreenPermission
        self.checkAccessibilityPermission = checkAccessibilityPermission
        self.requestAccessibilityPermission = requestAccessibilityPermission
        self.userDefaults = userDefaults
        self.escapeHotKey = escapeHotKey
        self.resolveTargetWindow = resolveTargetWindow
    }

    func preferredInitialChoice() -> ScrollModeChoice {
        guard checkAccessibilityPermission() else { return .manual }
        if let raw = userDefaults.string(forKey: Self.lastChoiceDefaultsKey),
           let saved = ScrollModeChoice(rawValue: raw) {
            return saved
        }
        return .autoDown
    }

    @discardableResult
    func begin(
        on screen: NSScreen,
        previousApp: NSRunningApplication?,
        completion: @escaping (Result<ScrollCaptureResult, any Error>) -> Void
    ) -> Bool {
        guard !isBusy else { return false }
        guard checkScreenPermission() else {
            completion(.failure(FeatureIssue.permission("请先在系统设置允许 Traylet 录制屏幕，再重试。")))
            return false
        }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            completion(.failure(FeatureIssue.unavailable("没有可用的屏幕。")))
            return false
        }

        isBusy = true
        self.previousApp = previousApp
        self.targetScreenFrame = screen.frame
        self.targetDisplayID = displayID
        self.targetScale = screen.backingScaleFactor
        self.completion = completion
        self.geometryRevision &+= 1
        self.pendingFinishAction = .edit
        self.foregroundFallbackActive = false
        self.activeCaptureStopOnMouseClick = false
        self.activeCaptureGlobalFinishKeys = false

        let initialChoice = preferredInitialChoice()

        overlay.onStartCapture = { [weak self] globalAppKit, choice in
            self?.startCapturing(selectionAppKit: globalAppKit, choice: choice)
        }
        overlay.onFinishCapture = { [weak self] action in
            self?.finish(action: action)
        }
        overlay.onCancel = { [weak self] in
            self?.cancel()
        }
        overlay.onRequestAccessibility = { [weak self] in
            self?.requestAccessibilityPermission()
        }

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.overlay.refreshAccessibilityState() }
        }

        escapeHotKey.install { [weak self] in
            self?.cancel()
        }
        installSelectionMonitors()
        overlay.present(on: screen, initialChoice: initialChoice)
        return true
    }

    func cancel() {
        guard isBusy else { return }
        if let session, session.state.isBusy {
            session.cancel()
        }
        finishWith(.failure(FeatureIssue.cancelled))
    }

    func finish(action: ScrollFinishAction = .edit) {
        guard isBusy else { return }
        pendingFinishAction = action
        session?.finish()
    }

    private func startCapturing(selectionAppKit: CGRect, choice: ScrollModeChoice) {
        if choice.captureMode == .auto && !checkAccessibilityPermission() {
            requestAccessibilityPermission()
            overlay.showNote(L("需开启辅助功能权限，或切换为手动滚动"))
            return
        }

        let pixelWidth = Int((selectionAppKit.width * targetScale).rounded())
        let pixelHeight = Int((selectionAppKit.height * targetScale).rounded())
        guard pixelWidth >= 64, pixelHeight >= 64, pixelWidth <= (Int.max / 4) / pixelHeight else {
            overlay.showNote(L("请框选更大的滚动区域（至少 64×64 pt）。"))
            return
        }

        userDefaults.set(choice.rawValue, forKey: Self.lastChoiceDefaultsKey)
        overlay.model.choice = choice
        pendingFinishAction = .edit

        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? targetScreenFrame.height
        let targetWindow = resolveTargetWindow(selectionAppKit, primaryHeight)
        let startsForegroundHID = choice.captureMode == .auto && targetWindow == nil
        let activateTargetNow = choice.captureMode == .manual || startsForegroundHID
        foregroundFallbackActive = startsForegroundHID

        let stamp = ScrollTargetStamp(
            targetID: UUID(),
            geometryRevision: geometryRevision,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            logicalFrame: selectionAppKit,
            displayID: targetDisplayID,
            backingScaleFactor: targetScale,
            targetWindow: targetWindow
        )

        var stitchConfig = ScrollStitchConfiguration()
        stitchConfig.direction = choice.direction
        stitchConfig.minimumOverlapRows = max(24, min(64, pixelHeight / 6))

        var request = ScrollCaptureRequest(target: stamp, mode: choice.captureMode, stitching: stitchConfig)
        request.intervalNanoseconds = choice.captureMode == .manual ? 55_000_000 : 75_000_000
        if choice.captureMode == .auto {
            // Extend pause & idle tolerance so lazy-loaded content can finish rendering before stopping.
            request.duplicateLimit = 8
            request.autoDuplicatePauseNanoseconds = 400_000_000
            request.autoIdleTimeoutNanoseconds = 4_000_000_000
        }

        let driver = driverFactory()
        let session = ScrollCaptureSession(driver: driver)
        self.session = session

        observations.removeAll()
        Publishers.CombineLatest3(session.$state, session.$previewThumbnail, session.$deliveryMode)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak session] state, thumbnail, deliveryMode in
                guard let self, let session, self.session === session else { return }
                let s = state.progress.stitching
                self.overlay.updateProgress(
                    width: s.width > 0 ? s.width : pixelWidth,
                    height: s.height > 0 ? s.height : pixelHeight,
                    frames: state.progress.capturedFrames,
                    waitingForLazyLoad: choice.captureMode == .auto && state.progress.consecutiveDuplicates >= 2,
                    manualMismatchWarning: session.manualMismatchWarning,
                    deliveryMode: deliveryMode,
                    thumbnail: thumbnail
                )
                if choice.captureMode == .auto, deliveryMode == .foregroundHID, !self.foregroundFallbackActive {
                    self.foregroundFallbackActive = true
                    self.installCaptureMonitors(stopOnMouseClick: true, globalFinishKeys: true)
                    self.activateTargetApplication(targetPID: targetWindow?.ownerPID)
                }
            }
            .store(in: &observations)

        overlay.enterCapturingMode(forGlobalSelection: selectionAppKit)
        installCaptureMonitors(stopOnMouseClick: startsForegroundHID, globalFinishKeys: activateTargetNow)

        // Only force-activate the target app for manual scrolling or foreground HID fallback.
        if activateTargetNow {
            activateTargetApplication(targetPID: targetWindow?.ownerPID)
        }

        do {
            _ = try session.start(request) { [weak self, weak session] outcome in
                guard let self, let session, self.session === session else { return }
                self.handleOutcome(outcome)
            }
        } catch {
            self.finishWith(.failure(error))
        }
    }

    private func activateTargetApplication(targetPID: pid_t?) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let targetPID, targetPID != ownPID, let app = NSRunningApplication(processIdentifier: targetPID) {
            app.activate()
            return
        }
        if let previousApp, previousApp.processIdentifier != ownPID {
            previousApp.activate()
        }
    }

    private func installSelectionMonitors() {
        removeMonitors()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isBusy, self.session == nil else { return event }
            if event.keyCode == 53 {
                self.cancel()
                return nil
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isBusy, self.session == nil, event.keyCode == 53 else { return }
                self.cancel()
            }
        }
    }

    private func installCaptureMonitors(stopOnMouseClick: Bool, globalFinishKeys: Bool) {
        removeMonitors()
        activeCaptureStopOnMouseClick = stopOnMouseClick
        activeCaptureGlobalFinishKeys = globalFinishKeys
        let mask: NSEvent.EventTypeMask = stopOnMouseClick ? [.keyDown, .leftMouseDown, .rightMouseDown] : [.keyDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            (self?.handleCaptureEvent(event, isGlobal: false) ?? false) ? nil : event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                _ = self?.handleCaptureEvent(event, isGlobal: true)
            }
        }
    }

    private func handleCaptureEvent(_ event: NSEvent, isGlobal: Bool) -> Bool {
        guard isBusy else { return false }
        if event.type == .keyDown {
            if event.keyCode == 53 { // Esc
                cancel()
                return true
            }
            guard !isGlobal || activeCaptureGlobalFinishKeys else {
                return false
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                finish(action: .edit)
                return true
            }
            if event.keyCode == 49, event.modifierFlags.intersection([.command, .control, .option]).isEmpty { // Space
                finish(action: .edit)
                return true
            }
            if event.keyCode == 8, event.modifierFlags.contains(.command) { // ⌘C
                finish(action: .copy)
                return true
            }
            return false
        }
        if activeCaptureStopOnMouseClick, event.type == .leftMouseDown || event.type == .rightMouseDown {
            let screenPoint = NSEvent.mouseLocation
            if overlay.hudContains(screenPoint: screenPoint) {
                return false
            }
            finish(action: .edit)
            return false
        }
        return false
    }

    private func removeMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
    }

    private func handleOutcome(_ outcome: ScrollCaptureOutcome) {
        if outcome.reason == .cancelled {
            finishWith(.failure(FeatureIssue.cancelled))
            return
        }
        if let buffer = outcome.image, let cgImage = buffer.makeCGImage() {
            finishWith(.success(ScrollCaptureResult(
                pixels: cgImage,
                backingScaleFactor: targetScale,
                screenFrame: targetScreenFrame,
                finishAction: pendingFinishAction
            )))
            return
        }
        let issue: FeatureIssue
        switch outcome.reason {
        case .targetChanged:
            issue = .unavailable("目标窗口或屏幕缩放已变化，请重新截图。")
        case .stitchFailed(let failure):
            switch failure {
            case .noOverlap:
                issue = .unavailable("未能匹配连续画面，请适当放慢滚动或改用手动滚动。")
            case .ambiguousOverlap:
                issue = .unavailable("页面重复纹理过多导致拼接歧义，请调整选区后重试。")
            case .outputLimit, .memoryLimit:
                issue = .unavailable("长图超出安全尺寸或内存上限，请缩小选区后重试。")
            case .dimensionsChanged:
                issue = .unavailable("采集期间窗口尺寸发生变化，请重试。")
            default:
                issue = .unavailable("滚动拼接失败，请重试。")
            }
        default:
            issue = .unavailable("未采集到有效的滚动画面，请检查权限或重试。")
        }
        finishWith(.failure(issue))
    }

    private func finishWith(_ result: Result<ScrollCaptureResult, any Error>) {
        guard isBusy else { return }
        escapeHotKey.remove()
        removeMonitors()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        observations.removeAll()
        session = nil
        overlay.close()
        overlay.onStartCapture = nil
        overlay.onFinishCapture = nil
        overlay.onCancel = nil
        overlay.onRequestAccessibility = nil
        MemoryReclaimer.reclaimDeferred()
        isBusy = false
        foregroundFallbackActive = false
        activeCaptureStopOnMouseClick = false
        activeCaptureGlobalFinishKeys = false
        let callback = completion
        completion = nil
        previousApp = nil
        callback?(result)
    }
}
