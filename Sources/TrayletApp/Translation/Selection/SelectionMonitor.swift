import AppKit

enum SelectionGestureAction: Equatable, Sendable {
    case evaluateIcon(mouseLocation: CGPoint)
    case evaluateDirectPopover(mouseLocation: CGPoint)
    case dismissPendingIcon
}

struct SelectionGestureRecognizer: Sendable {
    static let minimumDragDistance: CGFloat = 8

    private var mouseDownPoint: CGPoint?
    private var draggedEnough = false
    var hasActiveGesture: Bool { mouseDownPoint != nil }

    mutating func handleMouseDown(at point: CGPoint) {
        mouseDownPoint = point
        draggedEnough = false
    }

    mutating func handleMouseDragged(to point: CGPoint) {
        guard let start = mouseDownPoint, !draggedEnough else { return }
        let distance = hypot(point.x - start.x, point.y - start.y)
        if distance >= Self.minimumDragDistance {
            draggedEnough = true
        }
    }

    mutating func handleMouseUp(
        at point: CGPoint,
        clickCount: Int,
        optionHeld: Bool,
        triggerMode: SelectionTriggerMode
    ) -> SelectionGestureAction? {
        let wasDrag = draggedEnough || (mouseDownPoint.map { hypot(point.x - $0.x, point.y - $0.y) >= Self.minimumDragDistance } ?? false)
        mouseDownPoint = nil
        draggedEnough = false

        guard triggerMode != .shortcutOnly else { return nil }
        let isWordOrLineClick = clickCount >= 2
        guard wasDrag || isWordOrLineClick else {
            return .dismissPendingIcon
        }

        switch triggerMode {
        case .icon:
            return .evaluateIcon(mouseLocation: point)
        case .modifierKey:
            return optionHeld ? .evaluateDirectPopover(mouseLocation: point) : nil
        case .shortcutOnly:
            return nil
        }
    }

    mutating func reset() {
        mouseDownPoint = nil
        draggedEnough = false
    }
}

@MainActor final class GlobalSelectionMonitor {
    struct EventSnapshot: Equatable, Sendable {
        let type: NSEvent.EventType
        let clickCount: Int
        let optionHeld: Bool
    }

    nonisolated static func extractEventSnapshot(_ event: NSEvent) -> EventSnapshot {
        let type = event.type
        if type == .leftMouseUp {
            return EventSnapshot(type: type, clickCount: event.clickCount, optionHeld: event.modifierFlags.contains(.option))
        }
        return EventSnapshot(type: type, clickCount: 0, optionHeld: false)
    }

    var onAction: ((SelectionGestureAction) -> Void)?
    var isPointInsideOwnOverlay: ((CGPoint) -> Bool)?
    var hasPendingPresentation: (() -> Bool)?

    private var recognizer = SelectionGestureRecognizer()
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var triggerMode: SelectionTriggerMode = .icon
    private var activeMonitorMode: SelectionTriggerMode?
    private(set) var isRunning = false

    func update(enabled: Bool, triggerMode: SelectionTriggerMode) {
        self.triggerMode = triggerMode
        let shouldRun = enabled && triggerMode != .shortcutOnly && AccessibilitySelectedText.isTrusted
        if shouldRun {
            if !isRunning || activeMonitorMode != triggerMode {
                if isRunning { stop() }
                start()
            }
        } else if isRunning {
            stop()
        }
    }

    func stop() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        recognizer.reset()
        activeMonitorMode = nil
        isRunning = false
    }

    private func start() {
        guard !isRunning, triggerMode != .shortcutOnly else { return }

        let mode = triggerMode
        let mouseMask: NSEvent.EventTypeMask = mode == .icon
            ? [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel, .rightMouseDown]
            : [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] event in
            let snapshot = Self.extractEventSnapshot(event)
            let point = NSEvent.mouseLocation
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.processEvent(type: snapshot.type, point: point, clickCount: snapshot.clickCount, optionHeld: snapshot.optionHeld)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.processEvent(type: snapshot.type, point: point, clickCount: snapshot.clickCount, optionHeld: snapshot.optionHeld)
                }
            }
        }
        guard mouseMonitor != nil else { return }
        activeMonitorMode = mode
        isRunning = true

        if mode == .icon {
            keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
                let point = NSEvent.mouseLocation
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.processEvent(type: .keyDown, point: point, clickCount: 0, optionHeld: false)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.processEvent(type: .keyDown, point: point, clickCount: 0, optionHeld: false)
                    }
                }
            }
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recognizer.reset()
                self?.onAction?(.dismissPendingIcon)
            }
        }
    }

    private func processEvent(type: NSEvent.EventType, point: CGPoint, clickCount: Int, optionHeld: Bool) {
        guard isRunning else { return }
        if type == .leftMouseDragged && !recognizer.hasActiveGesture {
            return
        }
        if (type == .scrollWheel || type == .keyDown || type == .rightMouseDown)
            && !recognizer.hasActiveGesture
            && hasPendingPresentation?() != true {
            return
        }
        if isPointInsideOwnOverlay?(point) == true {
            return
        }

        switch type {
        case .leftMouseDown:
            recognizer.handleMouseDown(at: point)
            onAction?(.dismissPendingIcon)
        case .leftMouseDragged:
            recognizer.handleMouseDragged(to: point)
        case .leftMouseUp:
            if let action = recognizer.handleMouseUp(at: point, clickCount: clickCount, optionHeld: optionHeld, triggerMode: triggerMode) {
                onAction?(action)
            }
        case .scrollWheel, .keyDown, .rightMouseDown:
            recognizer.reset()
            onAction?(.dismissPendingIcon)
        default:
            break
        }
    }
}
