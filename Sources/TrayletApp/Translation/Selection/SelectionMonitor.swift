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
    var onAction: ((SelectionGestureAction) -> Void)?
    var isPointInsideOwnOverlay: ((CGPoint) -> Bool)?

    private var recognizer = SelectionGestureRecognizer()
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var triggerMode: SelectionTriggerMode = .icon
    private(set) var isRunning = false

    func update(enabled: Bool, triggerMode: SelectionTriggerMode) {
        self.triggerMode = triggerMode
        let shouldRun = enabled && triggerMode != .shortcutOnly && AccessibilitySelectedText.isTrusted
        if shouldRun && !isRunning {
            start()
        } else if !shouldRun && isRunning {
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
        isRunning = false
    }

    private func start() {
        guard !isRunning else { return }

        let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel, .rightMouseDown]
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] event in
            let type = event.type
            let point = NSEvent.mouseLocation
            let clickCount = event.clickCount
            let optionHeld = event.modifierFlags.contains(.option)
            Task { @MainActor [weak self] in
                self?.processEvent(type: type, point: point, clickCount: clickCount, optionHeld: optionHeld)
            }
        }
        guard mouseMonitor != nil else { return }
        isRunning = true

        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            let point = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.processEvent(type: .keyDown, point: point, clickCount: 0, optionHeld: false)
            }
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recognizer.reset()
                self?.onAction?(.dismissPendingIcon)
            }
        }
    }

    private func processEvent(type: NSEvent.EventType, point: CGPoint, clickCount: Int, optionHeld: Bool) {
        guard isRunning else { return }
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
