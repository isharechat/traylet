import AppKit
import Combine
import Foundation
import TrayletCore

struct ScrollCaptureResult: @unchecked Sendable {
    let pixels: CGImage
    let backingScaleFactor: CGFloat
    let screenFrame: CGRect
}

/// Coordinates the full interactive scrolling capture flow:
/// transparent region selection -> mode/permission validation -> live capture HUD -> editor handoff.
@MainActor final class ScrollCaptureCoordinator: ObservableObject {
    @Published private(set) var isBusy = false

    private let driverFactory: @MainActor () -> any ScrollCaptureDriving
    private let checkScreenPermission: @MainActor () -> Bool
    private let checkAccessibilityPermission: @MainActor () -> Bool
    private let requestAccessibilityPermission: @MainActor () -> Void
    private let overlay = ScrollSelectionOverlay()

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
    private var completion: ((Result<ScrollCaptureResult, any Error>) -> Void)?
    private var startTask: Task<Void, Never>?

    init(
        driverFactory: @escaping @MainActor () -> any ScrollCaptureDriving = { NativeScrollCaptureDriver() },
        checkScreenPermission: @escaping @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() },
        checkAccessibilityPermission: @escaping @MainActor () -> Bool = { AccessibilitySelectedText.isTrusted },
        requestAccessibilityPermission: @escaping @MainActor () -> Void = { AccessibilitySelectedText.requestTrust() }
    ) {
        self.driverFactory = driverFactory
        self.checkScreenPermission = checkScreenPermission
        self.checkAccessibilityPermission = checkAccessibilityPermission
        self.requestAccessibilityPermission = requestAccessibilityPermission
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

        let initialChoice: ScrollModeChoice = checkAccessibilityPermission() ? .autoDown : .manual

        overlay.onStartCapture = { [weak self] globalAppKit, choice in
            self?.startCapturing(selectionAppKit: globalAppKit, choice: choice)
        }
        overlay.onFinishCapture = { [weak self] in
            self?.session?.finish()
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

        overlay.present(on: screen, initialChoice: initialChoice)
        return true
    }

    func cancel() {
        startTask?.cancel()
        startTask = nil
        if let session, session.state.isBusy {
            session.cancel()
        } else {
            finishWith(.failure(FeatureIssue.cancelled))
        }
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

        let stamp = ScrollTargetStamp(
            targetID: UUID(),
            geometryRevision: geometryRevision,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            logicalFrame: selectionAppKit,
            displayID: targetDisplayID,
            backingScaleFactor: targetScale
        )

        var stitchConfig = ScrollStitchConfiguration()
        stitchConfig.direction = choice.direction
        stitchConfig.minimumOverlapRows = max(24, min(64, pixelHeight / 6))

        var request = ScrollCaptureRequest(target: stamp, mode: choice.captureMode, stitching: stitchConfig)
        request.intervalNanoseconds = choice.captureMode == .manual ? 55_000_000 : 140_000_000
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
        session.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                let s = state.progress.stitching
                self.overlay.updateProgress(
                    width: s.width > 0 ? s.width : pixelWidth,
                    height: s.height > 0 ? s.height : pixelHeight,
                    frames: state.progress.capturedFrames,
                    waitingForLazyLoad: choice.captureMode == .auto && state.progress.consecutiveDuplicates >= 2,
                    manualMismatchWarning: session.manualMismatchWarning,
                    thumbnail: session.previewThumbnail
                )
            }
            .store(in: &observations)

        session.$previewThumbnail
            .receive(on: DispatchQueue.main)
            .sink { [weak self] thumb in
                guard let self, let thumb else { return }
                let s = session.state.progress.stitching
                self.overlay.updateProgress(
                    width: s.width > 0 ? s.width : pixelWidth,
                    height: s.height > 0 ? s.height : pixelHeight,
                    frames: session.state.progress.capturedFrames,
                    waitingForLazyLoad: choice.captureMode == .auto && session.state.progress.consecutiveDuplicates >= 2,
                    manualMismatchWarning: session.manualMismatchWarning,
                    thumbnail: thumb
                )
            }
            .store(in: &observations)

        overlay.enterCapturingMode(forGlobalSelection: selectionAppKit)
        installMonitors(mode: choice.captureMode)

        // Reactivate the target window before the first scroll event so it accepts scroll wheels cleanly.
        if let previousApp, previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp.activate()
        }

        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 130_000_000)
            guard let self, !Task.isCancelled, self.isBusy, self.session === session else { return }
            do {
                _ = try session.start(request) { [weak self] outcome in
                    self?.handleOutcome(outcome)
                }
            } catch {
                self.finishWith(.failure(error))
            }
        }
    }

    private func installMonitors(mode: ScrollCaptureMode) {
        removeMonitors()
        let mask: NSEvent.EventTypeMask = mode == .auto ? [.keyDown, .leftMouseDown, .rightMouseDown] : [.keyDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            (self?.handleEvent(event, isGlobal: false) ?? false) ? nil : event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                _ = self?.handleEvent(event, isGlobal: true)
            }
        }
    }

    private func handleEvent(_ event: NSEvent, isGlobal: Bool) -> Bool {
        guard isBusy else { return false }
        if event.type == .keyDown {
            if event.keyCode == 53 { // Esc
                session?.cancel()
                return true
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                session?.finish()
                return true
            }
            return false
        }
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            let screenPoint = NSEvent.mouseLocation
            if overlay.hudContains(screenPoint: screenPoint) {
                return false
            }
            session?.finish()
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
                screenFrame: targetScreenFrame
            )))
            return
        }
        let issue: FeatureIssue
        switch outcome.reason {
        case .cancelled:
            issue = .cancelled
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
        startTask?.cancel()
        startTask = nil
        removeMonitors()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        observations.removeAll()
        session = nil
        overlay.close()
        isBusy = false
        let callback = completion
        completion = nil
        previousApp = nil
        callback?(result)
    }
}
