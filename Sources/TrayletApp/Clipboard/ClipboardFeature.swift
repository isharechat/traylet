import AppKit
import SwiftUI
import Combine
import ImageIO
import UniformTypeIdentifiers

@MainActor final class ClipboardFeature: ObservableObject {
    static let windowWidth: CGFloat = 380
    static let windowHeight: CGFloat = 520
    static let minimumWidth: CGFloat = 340
    static let minimumHeight: CGFloat = 380
    static let detailWidth: CGFloat = windowWidth
    static let detailHeight: CGFloat = windowHeight
    let controller: ClipboardController
    let imageEditing: ClipboardImageEditing
    let storageDirectory: URL
    var canEditImage: (() -> Bool)?
    var onEditImage: ((ClipboardPreparedImage) -> Bool)?
    var canRecognizeImage: (() -> Bool)?
    var onRecognizeImage: ((ClipboardPreparedImage) -> Bool)?
    var canOpenOCRImage: (() -> Bool)?
    var onOpenOCRImage: ((ClipboardPreparedImage) -> Bool)?
    var canTranslateText: (() -> Bool)?
    var onTranslateText: ((String) -> Bool)?
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    struct ScreenGeometry: Equatable {
        let frame: NSRect
        let visibleFrame: NSRect
    }
    static func systemScreens() -> [ScreenGeometry] {
        NSScreen.screens.map { ScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }
    static func systemFallbackScreen() -> ScreenGeometry? {
        (NSScreen.main ?? NSScreen.screens.first).map { ScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }
    static func centeredOrigin(for size: NSSize, in visibleFrame: NSRect) -> NSPoint {
        let raw = NSPoint(
            x: visibleFrame.minX + floor((visibleFrame.width - size.width) / 2),
            y: visibleFrame.minY + floor((visibleFrame.height - size.height) / 2)
        )
        return clampedOrigin(for: raw, size: size, in: visibleFrame)
    }
    static func clampedOrigin(for origin: NSPoint, size: NSSize, in visibleFrame: NSRect) -> NSPoint {
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - size.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - size.height)
        return NSPoint(
            x: min(max(origin.x, visibleFrame.minX), maxX),
            y: min(max(origin.y, visibleFrame.minY), maxY)
        )
    }
    private var imageObservations: Set<AnyCancellable> = []
    private let presentWindow: (NSPanel) -> Void
    private let dismissWindow: (NSPanel) -> Void
    private let presentDetailWindow: (NSPanel) -> Void
    private let dismissDetailWindow: (NSPanel) -> Void
    private let screens: @MainActor () -> [ScreenGeometry]
    private let mouseLocation: @MainActor () -> NSPoint
    private let fallbackScreen: @MainActor () -> ScreenGeometry?
    private weak var searchField: NSTextField?
    private var wantsSearchFocus = false
    private var panel: NSPanel?
    private var backing: GlassWindowBacking?
    private var detailPanel: NSPanel?
    private var detailBacking: GlassWindowBacking?
    private var detailHosting: NSHostingView<AnyView>?
    private var observations: [NSObjectProtocol] = []
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    var hasOutsideClickMonitorsForTesting: Bool { globalClickMonitor != nil && localClickMonitor != nil }
    private var syncingPanelSize = false
    @Published private(set) var isWindowFocused = false
    private(set) var isPresented = false
    private(set) var renderedDetailID: UUID?
    private let preferences: Task<Void, Never>
    private var pendingMutations: [UUID: Task<Void, Never>] = [:]
    private var idleReleaseTask: Task<Void, Never>?
    private var savedPanelFrame: NSRect?
    var idleReleaseDelay: Duration = .seconds(10)
    private var dismissing = false
    private var shuttingDown = false
    init(directory: URL, source: (any ClipboardSource)? = nil, writer: (any ClipboardWriting)? = nil, archive: (any ClipboardArchiving)? = nil, clock: @escaping () -> Date = Date.init,
         imageEditing: ClipboardImageEditing = ClipboardImageEditing(), autoStart: Bool = false,
         presentWindow: @escaping (NSPanel) -> Void = { FloatingWindow.presentPanel($0) },
         dismissWindow: @escaping (NSPanel) -> Void = { $0.orderOut(nil) },
         presentDetailWindow: @escaping (NSPanel) -> Void = { $0.orderFront(nil) },
         dismissDetailWindow: @escaping (NSPanel) -> Void = { $0.orderOut(nil) },
         screens: @escaping @MainActor () -> [ScreenGeometry] = ClipboardFeature.systemScreens,
         mouseLocation: @escaping @MainActor () -> NSPoint = { NSEvent.mouseLocation },
         fallbackScreen: @escaping @MainActor () -> ScreenGeometry? = ClipboardFeature.systemFallbackScreen) {
        let controller = ClipboardController(source: source ?? ClipboardNativeSource(), writer: writer ?? ClipboardNativeWriter(), archive: archive ?? ClipboardArchive(directory: directory), clock: clock)
        self.controller = controller
        self.imageEditing = imageEditing
        self.storageDirectory = directory
        self.presentWindow = presentWindow; self.dismissWindow = dismissWindow
        self.presentDetailWindow = presentDetailWindow; self.dismissDetailWindow = dismissDetailWindow
        self.screens = screens; self.mouseLocation = mouseLocation; self.fallbackScreen = fallbackScreen
        preferences = Task { await controller.loadPreferences() }
        controller.$query.removeDuplicates().dropFirst().sink { [weak imageEditing] _ in imageEditing?.cancel() }.store(in: &imageObservations)
        controller.$favoritesOnly.removeDuplicates().dropFirst().sink { [weak imageEditing] _ in imageEditing?.cancel() }.store(in: &imageObservations)
        controller.$kindFilter.removeDuplicates().dropFirst().sink { [weak imageEditing] _ in imageEditing?.cancel() }.store(in: &imageObservations)
        controller.$selectedID.removeDuplicates().dropFirst().sink { [weak imageEditing] _ in imageEditing?.cancel() }.store(in: &imageObservations)
        controller.$selectedID.removeDuplicates().dropFirst().sink { [weak self] _ in
            // `@Published` fires during `willSet`, before `selectedID` is stored, so read the new selection on the next actor turn.
            Task { @MainActor [weak self] in self?.syncDetailPanel() }
        }.store(in: &imageObservations)
        controller.$entries.sink { [weak self, weak imageEditing] entries in
            imageEditing?.validate(entries: entries)
            Task { @MainActor [weak self] in
                self?.syncDetailPanel()
            }
        }.store(in: &imageObservations)
        // The application records for the whole run with no user on/off or pause; it passes autoStart to begin collecting here.
        controller.onDidBackgroundMutation = { [weak self] in
            guard let self, !self.isPresented, !self.shuttingDown else { return }
            self.scheduleIdleRelease()
        }
        if autoStart { Task { await start(poll: true) } }
    }
    /// Starts the run's recording. Recording is always on and needs no per-run confirmation; the
    /// baseline is set after the current content, so nothing already on the clipboard is backfilled.
    func start(poll: Bool = true) async {
        guard !shuttingDown else { return }
        await preferences.value
        guard !shuttingDown, !Task.isCancelled else { return }
        await controller.enable(poll: poll)
        if !shuttingDown, !isPresented {
            scheduleIdleRelease()
        }
    }
    /// Double-click / Return on a row: copy it, and close the window only when the copy really succeeded.
    func copyAndClose(_ id: UUID) {
        if let copied = controller.copyIfLoaded(id) {
            if copied { dismiss() }
            return
        }
        Task { @MainActor [weak self] in
            guard let self, await self.controller.copyLoadingBody(id) else { return }
            self.dismiss()
        }
    }
    /// Copies an entry, loading its body from disk first when it was evicted to save memory.
    func copyEntry(_ id: UUID, format: ClipboardCopyFormat = .original) {
        if controller.copyIfLoaded(id, format: format) != nil { return }
        Task { @MainActor [weak self] in _ = await self?.controller.copyLoadingBody(id, format: format) }
    }
    func copySelectedAndClose() {
        guard let entry = controller.selectedEntry else { return }
        copyAndClose(entry.id)
    }
    func dismiss() {
        guard !dismissing else { return }
        dismissing = true
        defer { dismissing = false }
        isPresented = false
        removeOutsideClickMonitors()
        imageEditing.cancel()
        detailHosting?.rootView = AnyView(EmptyView())
        renderedDetailID = nil
        hideDetailPanel()
        isWindowFocused = false
        if let panel { dismissWindow(panel) }
        controller.kindFilter = .all
        ClipboardThumbnails.clear()
        scheduleIdleRelease()
    }
    func dismissTopmost() {
        dismiss()
    }
    func canDismissOnResignKey() -> Bool {
        !(detailPanel?.isKeyWindow == true)
    }
    /// Explicit image action, separate from Return/double-click's original-format copy.
    @discardableResult func editImage(_ id: UUID, itemIndex: Int) -> Task<Void, Never>? {
        prepareAndOpenImage(id, itemIndex: itemIndex, canOpen: canEditImage, open: onEditImage)
    }
    /// Opens the history image in Translation (screenshot translation with editable OCR text).
    @discardableResult func recognizeImage(_ id: UUID, itemIndex: Int) -> Task<Void, Never>? {
        prepareAndOpenImage(id, itemIndex: itemIndex, canOpen: canRecognizeImage, open: onRecognizeImage)
    }
    /// Opens the history image directly in the standalone OCR window.
    @discardableResult func openOCRImage(_ id: UUID, itemIndex: Int) -> Task<Void, Never>? {
        prepareAndOpenImage(id, itemIndex: itemIndex, canOpen: canOpenOCRImage, open: onOpenOCRImage)
    }
    private func prepareAndOpenImage(
        _ id: UUID,
        itemIndex: Int,
        canOpen: (() -> Bool)?,
        open: ((ClipboardPreparedImage) -> Bool)?
    ) -> Task<Void, Never>? {
        guard !shuttingDown, !imageEditing.isPreparing,
              let entry = controller.filteredEntries.first(where: { $0.id == id }),
              ClipboardImageEditing.imageIndices(in: entry).contains(itemIndex) else { return nil }
        controller.selectedID = id
        guard canOpen?() == true else { imageEditing.reportUnavailable(); return nil }
        let isCurrent: () -> Bool = { [weak self] in
            guard let self, !self.shuttingDown, let current = self.controller.selectedEntry else { return false }
            return current.id == id && current.digest == entry.digest
        }
        let openResult: (ClipboardPreparedImage) -> Bool = { [weak self] result in
            guard let self, !self.shuttingDown, open?(result) == true else { return false }
            self.dismiss(); return true
        }
        guard entry.items.isEmpty else {
            return imageEditing.begin(entry: entry, itemIndex: itemIndex, isCurrent: isCurrent, open: openResult)
        }
        // Body still on disk: load it before decoding the chosen image item.
        return Task { @MainActor [weak self] in
            guard let self, let loaded = await self.controller.entryWithBody(id),
                  ClipboardImageEditing.imageIndices(in: loaded).contains(itemIndex) else { return }
            await self.imageEditing.begin(entry: loaded, itemIndex: itemIndex, isCurrent: isCurrent, open: openResult)?.value
        }
    }
    @discardableResult func translateText(_ id: UUID) -> Bool {
        guard !shuttingDown,
              let entry = controller.filteredEntries.first(where: { $0.id == id }) else { return false }
        let text = controller.display(entry).text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        controller.selectedID = id
        guard canTranslateText?() == true else { return false }
        if entry.items.isEmpty {
            // Load the saved body first so long text is not truncated to the index preview.
            Task { @MainActor [weak self] in
                guard let self, let full = await self.controller.entryWithBody(id)?.plainText,
                      !full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      self.canTranslateText?() == true, self.onTranslateText?(full) == true else { return }
                self.dismiss()
            }
            return true
        }
        guard onTranslateText?(text) == true else { return false }
        dismiss()
        return true
    }
    @discardableResult func openLink(_ id: UUID) -> Bool {
        guard !shuttingDown,
              let entry = controller.filteredEntries.first(where: { $0.id == id }),
              let url = controller.display(entry).linkURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return false }
        controller.selectedID = id
        guard openURL(url) else { return false }
        dismiss()
        return true
    }
    @discardableResult func moveFavorites(from offsets: IndexSet, to destination: Int) async -> Bool {
        var ids = controller.orderedFavoriteIDs
        guard !shuttingDown, controller.query.isEmpty, controller.kindFilter == .all, !offsets.isEmpty, offsets.allSatisfy(ids.indices.contains),
              destination >= 0, destination <= ids.count else { return false }
        ids.move(fromOffsets: offsets, toOffset: destination)
        return await controller.reorderFavorites(ids)
    }
    func runMutation(_ operation: @escaping @MainActor () async -> Void) {
        guard !shuttingDown else { return }
        let id = UUID()
        pendingMutations[id] = Task { @MainActor [weak self] in
            defer { self?.pendingMutations.removeValue(forKey: id) }
            await operation()
        }
    }
    @discardableResult func queueFavoriteMove(from offsets: IndexSet, to destination: Int) -> Task<Bool, Never> {
        // AppKit supplies offsets for this exact visible prefix, before the async action is queued.
        let expectedOrder = controller.orderedFavoriteIDs
        let id = UUID()
        let task = Task { [weak self] in
            defer { self?.pendingMutations.removeValue(forKey: id) }
            guard let self, self.controller.orderedFavoriteIDs == expectedOrder else { return false }
            return await self.moveFavorites(from: offsets, to: destination)
        }
        pendingMutations[id] = Task { _ = await task.value }
        return task
    }
    func present() {
        guard !shuttingDown else { return }
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        if controller.isHibernated {
            Task { @MainActor [weak self] in
                await self?.controller.hydrateIfNeeded()
                self?.syncDetailPanel()
            }
        }
        wantsSearchFocus = true
        let createdNewPanel = panel == nil
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.windowWidth, height: Self.windowHeight), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.title = L("剪贴板"); window.minSize = NSSize(width: Self.minimumWidth, height: Self.minimumHeight)
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            backing = GlassWindowBacking(window: window, content: GlassWindowBacking.hostingView(ClipboardFeatureView(feature: self), fullBleed: true), fullBleedTitlebar: true)
            for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
            window.isMovableByWindowBackground = true
            if let savedPanelFrame {
                window.setFrame(savedPanelFrame, display: false)
            }
            panel = window
            observations.append(FloatingWindow.hideOnResignKey(
                window,
                canHide: { [weak self] in self?.canDismissOnResignKey() ?? true }
            ) { [weak self] in self?.dismiss() })
            observe(NSApplication.didResignActiveNotification) { [weak self] in
                guard let self, !self.shuttingDown,
                      self.panel?.isVisible == true,
                      !self.hasBlockingSheetOrModal else { return }
                self.dismiss()
            }
            observe(NSWindow.willCloseNotification, object: window) { [weak self] in
                guard let self, !self.shuttingDown else { return }
                self.dismiss()
            }
            observe(NSWindow.didMoveNotification, object: window) { [weak self, weak window] in
                guard let self, let window, !self.syncingPanelSize else { return }
                if self.detailPanel?.parent === window,
                   self.detailPanel?.isVisible == true,
                   let screen = self.screen(for: window.frame, preferredWindow: window),
                   let detailFrame = self.detailPanel?.frame,
                   screen.visibleFrame.contains(detailFrame) {
                    return
                }
                self.positionDetailPanel()
            }
            observe(NSWindow.didResizeNotification, object: window) { [weak self, weak window] in
                guard let self, let window, !self.syncingPanelSize, !window.inLiveResize else { return }
                self.positionDetailPanel()
            }
            observe(NSWindow.didEndLiveResizeNotification, object: window) { [weak self] in
                guard let self, !self.syncingPanelSize else { return }
                self.positionDetailPanel()
            }
            observeFocus(of: window)
        }
        refreshTitle()
        ensureDetailPanel()
        if let panel {
            positionPanelForPresentation(panel, newlyCreated: createdNewPanel && savedPanelFrame == nil)
            isPresented = true
            panel.contentView?.layoutSubtreeIfNeeded()
            presentWindow(panel)
            isWindowFocused = true
            focusSearchIfNeeded()
            syncDetailPanel()
            installOutsideClickMonitors()
        }
    }
    var mainPanelForTesting: NSPanel? { panel }
    var isDetailPanelBuilt: Bool { detailPanel != nil }
    var detailPanelForTesting: NSPanel? { detailPanel }
    func attachSearchField(_ field: NSTextField) {
        searchField = field
        focusSearchIfNeeded()
    }
    private func focusSearchIfNeeded() {
        guard wantsSearchFocus, let panel, let searchField, searchField.window === panel else { return }
        if panel.makeFirstResponder(searchField) { wantsSearchFocus = false }
    }
    /// Builds the companion popup once with the same glass backing as the list window, without titlebar buttons.
    private func ensureDetailPanel() {
        guard detailPanel == nil, let mainPanel = panel else { return }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.detailWidth, height: Self.detailHeight), styleMask: [.titled, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = L("剪贴板详情")
        window.minSize = NSSize(width: Self.minimumWidth, height: Self.minimumHeight)
        window.becomesKeyOnlyIfNeeded = true
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let hosting = GlassWindowBacking.hostingView(AnyView(EmptyView()), fullBleed: true)
        detailBacking = GlassWindowBacking(window: window, content: hosting, fullBleedTitlebar: true)
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        hosting.layoutSubtreeIfNeeded()
        detailHosting = hosting
        detailPanel = window
        if window.frame.size != mainPanel.frame.size {
            window.setFrame(NSRect(origin: window.frame.origin, size: mainPanel.frame.size), display: false)
        }
        observeFocus(of: window)
        observe(NSWindow.didResizeNotification, object: window) { [weak self, weak window] in
            guard let self, let window, !self.syncingPanelSize, !window.inLiveResize else { return }
            self.syncListPanelSizeToDetail()
        }
        observe(NSWindow.didEndLiveResizeNotification, object: window) { [weak self] in
            guard let self, !self.syncingPanelSize else { return }
            self.syncListPanelSizeToDetail()
        }
        observe(NSWindow.willCloseNotification, object: window) { [weak self] in
            guard let self, !self.shuttingDown else { return }
            self.dismiss()
        }
        observeCompanionResignKey(of: window, requireMainVisible: true)
    }
    /// The full content lives in a companion popup instead of the list window.
    private func syncDetailPanel() {
        guard !shuttingDown else {
            renderedDetailID = nil
            hideDetailPanel()
            return
        }
        guard isPresented else {
            if controller.selectedEntry == nil { renderedDetailID = nil }
            hideDetailPanel()
            return
        }
        guard let entry = controller.selectedEntry else {
            renderedDetailID = nil
            hideDetailPanel()
            return
        }
        ensureDetailPanel()
        syncingPanelSize = true
        if renderedDetailID != entry.id {
            // Re-render synchronously for the current selection before the popup appears, so it can never show an empty or stale frame.
            detailHosting?.rootView = AnyView(ClipboardDetailView(feature: self).id(entry.id))
            renderedDetailID = entry.id
            detailHosting?.layoutSubtreeIfNeeded()
        }
        syncingPanelSize = false
        positionDetailPanel()
        if let panel, let detailPanel {
            if panel.isVisible {
                if detailPanel.parent !== panel {
                    panel.addChildWindow(detailPanel, ordered: .above)
                }
                presentDetailWindow(detailPanel)
            } else {
                if detailPanel.parent === panel {
                    panel.removeChildWindow(detailPanel)
                }
                dismissDetailWindow(detailPanel)
            }
        }
    }
    private func hideDetailPanel() {
        if let panel, let detailPanel, detailPanel.parent === panel {
            panel.removeChildWindow(detailPanel)
        }
        if let detailPanel {
            dismissDetailWindow(detailPanel)
        }
    }
    private var allPanels: [NSPanel] { [panel, detailPanel].compactMap { $0 } }
    private var hasBlockingSheetOrModal: Bool { allPanels.contains { $0.attachedSheet != nil } || NSApp.modalWindow != nil }
    private func refreshWindowFocus() {
        isWindowFocused = allPanels.contains(where: \.isKeyWindow)
    }
    private func activeScreen() -> ScreenGeometry? {
        let available = screens()
        let pointer = mouseLocation()
        return available.first(where: { NSMouseInRect(pointer, $0.frame, false) })
            ?? available.first(where: { $0.frame.contains(pointer) })
            ?? fallbackScreen()
            ?? available.first
    }
    private func screen(for rect: NSRect, preferredWindow: NSWindow? = nil) -> ScreenGeometry? {
        let available = screens()
        let center = NSPoint(x: rect.midX, y: rect.midY)
        if let containing = available.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        var bestScreen: ScreenGeometry?
        var bestArea: CGFloat = 0
        for candidate in available {
            let intersection = candidate.frame.intersection(rect)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestScreen = candidate
            }
        }
        if let bestScreen { return bestScreen }
        if let windowScreen = preferredWindow?.screen {
            return ScreenGeometry(frame: windowScreen.frame, visibleFrame: windowScreen.visibleFrame)
        }
        return fallbackScreen() ?? available.first
    }
    private func positionPanelForPresentation(_ panel: NSPanel, newlyCreated: Bool) {
        guard let target = activeScreen() else {
            if newlyCreated { panel.center() }
            return
        }
        let current = panel.frame
        let center = NSPoint(x: current.midX, y: current.midY)
        let origin: NSPoint
        if newlyCreated || !target.frame.contains(center) {
            origin = Self.centeredOrigin(for: current.size, in: target.visibleFrame)
        } else {
            origin = Self.clampedOrigin(for: current.origin, size: current.size, in: target.visibleFrame)
        }
        let targetFrame = NSRect(origin: origin, size: current.size)
        guard panel.frame != targetFrame else { return }
        if let detailPanel, detailPanel.parent === panel {
            panel.removeChildWindow(detailPanel)
        }
        syncingPanelSize = true
        defer { syncingPanelSize = false }
        panel.setFrame(targetFrame, display: false)
    }
    /// Places the detail popup to the right of the list window at the same size, falling back to the left when the right edge has no room.
    private func positionDetailPanel() {
        guard let panel, let detailPanel else { return }
        let gap: CGFloat = 8
        let mainFrame = panel.frame
        let size = mainFrame.size
        var origin = NSPoint(x: mainFrame.maxX + gap, y: mainFrame.minY)
        if let screen = screen(for: mainFrame, preferredWindow: panel) {
            let visible = screen.visibleFrame
            if mainFrame.maxX + gap + size.width > visible.maxX {
                origin.x = mainFrame.minX - gap - size.width
                if origin.x < visible.minX { origin.x = visible.minX }
            }
            origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
        }
        let targetFrame = NSRect(origin: origin, size: size)
        guard detailPanel.frame != targetFrame else { return }
        syncingPanelSize = true
        defer { syncingPanelSize = false }
        detailPanel.setFrame(targetFrame, display: false)
    }
    private func syncListPanelSizeToDetail() {
        guard let panel, let detailPanel, !shuttingDown else { return }
        let targetSize = detailPanel.frame.size
        if panel.frame.size != targetSize {
            var mainFrame = panel.frame
            let top = mainFrame.maxY
            mainFrame.size = targetSize
            mainFrame.origin.y = top - targetSize.height
            if let screen = screen(for: mainFrame, preferredWindow: panel) {
                let visible = screen.visibleFrame
                mainFrame.origin.x = min(max(mainFrame.origin.x, visible.minX), max(visible.minX, visible.maxX - mainFrame.width))
                mainFrame.origin.y = min(max(mainFrame.origin.y, visible.minY), max(visible.minY, visible.maxY - mainFrame.height))
            }
            syncingPanelSize = true
            defer { syncingPanelSize = false }
            panel.setFrame(mainFrame, display: panel.isVisible)
        }
        positionDetailPanel()
    }
    var showsDetail: Bool { controller.selectedEntry != nil }
    var storagePath: String {
        storageDirectory.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }
    func refreshTitle() {
        panel?.title = L("剪贴板")
        detailPanel?.title = L("剪贴板详情")
    }
    private func observe(_ name: Notification.Name, object: Any? = nil, perform: @escaping @MainActor () -> Void) {
        observations.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { _ in
            MainActor.assumeIsolated { perform() }
        })
    }
    private func observeFocus(of window: NSWindow) {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observe(name, object: window) { [weak self] in self?.refreshWindowFocus() }
        }
    }
    private func observeCompanionResignKey(of window: NSPanel, requireMainVisible: Bool) {
        observations.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let window, window.isVisible, !self.shuttingDown else { return }
                    if requireMainVisible, self.panel?.isVisible != true { return }
                    let keepOpen = self.allPanels.contains { $0.isKeyWindow || FloatingWindow.ownsKeyPopup(of: $0) }
                    if !keepOpen, !self.hasBlockingSheetOrModal { self.dismiss() }
                }
            }
        })
    }
    func shouldDismissForClick(at screenPoint: NSPoint, targetWindow: NSWindow?) -> Bool {
        guard !shuttingDown, !hasBlockingSheetOrModal else { return false }
        if let targetWindow {
            if allPanels.contains(where: { $0 === targetWindow }) { return false }
            if allPanels.contains(where: { targetWindow.parent === $0 || $0.childWindows?.contains(targetWindow) == true }) { return false }
            if targetWindow.level.rawValue >= NSWindow.Level.popUpMenu.rawValue { return false }
            let className = String(describing: type(of: targetWindow))
            if className.contains("Popover") || className.contains("Menu") { return false }
        }
        let hitTolerance: CGFloat = 4
        for candidate in allPanels where candidate.isVisible {
            if candidate.frame.insetBy(dx: -hitTolerance, dy: -hitTolerance).contains(screenPoint) {
                return false
            }
        }
        return true
    }
    @discardableResult
    func handleOutsideClick(at screenPoint: NSPoint, targetWindow: NSWindow? = nil, requireVisible: Bool = true) -> Bool {
        if requireVisible, !allPanels.contains(where: \.isVisible) { return false }
        guard shouldDismissForClick(at: screenPoint, targetWindow: targetWindow) else { return false }
        dismiss()
        return true
    }
    private func installOutsideClickMonitors() {
        removeOutsideClickMonitors()
        guard !shuttingDown else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleOutsideClick(at: NSEvent.mouseLocation, targetWindow: event.window)
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.handleOutsideClick(at: NSEvent.mouseLocation, targetWindow: nil)
            }
        }
    }
    private func removeOutsideClickMonitors() {
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor); self.localClickMonitor = nil }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor); self.globalClickMonitor = nil }
    }
    private func removeAllObservations() {
        for observer in observations {
            NotificationCenter.default.removeObserver(observer)
        }
        observations.removeAll()
    }
    private func scheduleIdleRelease() {
        idleReleaseTask?.cancel()
        guard !isPresented, !shuttingDown else { return }
        let delay = idleReleaseDelay
        idleReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.releaseDormantResources()
        }
    }
    func releaseDormantResources() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        guard !isPresented, !shuttingDown, !imageEditing.isPreparing else { return }
        if let panel {
            savedPanelFrame = panel.frame
        }
        removeAllObservations()
        detailBacking?.detach()
        detailBacking = nil
        detailHosting = nil
        if let detailPanel {
            if let panel, detailPanel.parent === panel {
                panel.removeChildWindow(detailPanel)
            }
            detailPanel.contentView = nil
            detailPanel.close()
            self.detailPanel = nil
        }
        backing?.detach()
        backing = nil
        searchField = nil
        if let panel {
            panel.contentView = nil
            panel.close()
            self.panel = nil
        }
        ClipboardThumbnails.clear()
        controller.releaseCaches()
        controller.hibernateIfHeavy()
        MemoryReclaimer.reclaimDeferred()
    }
    private func beginShutdown() {
        shuttingDown = true; isPresented = false
        idleReleaseTask?.cancel(); idleReleaseTask = nil
        removeOutsideClickMonitors(); removeAllObservations(); imageEditing.cancel(); controller.stop()
        hideDetailPanel()
        detailBacking?.detach(); detailBacking = nil; detailHosting = nil
        backing?.detach(); backing = nil; searchField = nil
        detailPanel?.contentView = nil; detailPanel?.close(); detailPanel = nil
        panel?.contentView = nil; panel?.close(); panel = nil
        ClipboardThumbnails.clear()
    }
    func shutdown() { beginShutdown(); Task { await awaitPendingMutations(); await controller.shutdown() } }
    func shutdownAndWait() async {
        beginShutdown()
        await awaitPendingMutations()
        await controller.shutdown()
    }
    private func awaitPendingMutations() async {
        while !pendingMutations.isEmpty {
            let tasks = Array(pendingMutations.values)
            for task in tasks { await task.value }
        }
    }
}

extension ClipboardKind {
    @MainActor var title: String { switch self { case .text: L("文本"); case .link: L("链接"); case .image: L("图片") } }
}

extension ClipboardKindFilter {
    @MainActor var title: String {
        switch self {
        case .all: L("全部")
        case .text: L("文本")
        case .image: L("图片")
        case .link: L("链接")
        }
    }
}

@MainActor struct ClipboardFeatureView: View {
    @ObservedObject private var feature: ClipboardFeature
    @ObservedObject private var localization = Localization.shared
    @ObservedObject private var controller: ClipboardController
    @ObservedObject private var imageEditing: ClipboardImageEditing
    @State private var confirmClear = false
    @State private var confirmDeleteFavorites = false
    @State private var confirmDelete = false
    init(feature: ClipboardFeature) { self.feature = feature; controller = feature.controller; imageEditing = feature.imageEditing }
    var body: some View {
        sidebarColumn
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .mac27SidebarSurface()
            .ignoresSafeArea(.container, edges: .top)
            .environment(\.controlActiveState, feature.isWindowFocused ? .key : .inactive)
        .onExitCommand { feature.dismissTopmost() }
        .background {
            HiddenShortcut("c", modifiers: [.command, .shift]) {
                if let entry = controller.selectedEntry { feature.copyEntry(entry.id) }
            }
        }
        .onChange(of: localization.languageCode) { _, _ in feature.refreshTitle() }
        .alert(L("删除所有收藏？"), isPresented: $confirmDeleteFavorites) {
            Button(L("取消"), role: .cancel) {}
            Button(L("删除所有收藏"), role: .destructive) { feature.runMutation { await controller.deleteAllFavorites() } }
        } message: { Text(L("将删除内存和本机保存的全部收藏内容，不修改当前系统剪贴板。")) }
        .alert(L("清空剪贴板历史？"), isPresented: $confirmClear) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) { feature.runMutation { await controller.clear() } }
        } message: { Text(L("将清空非收藏的历史；收藏保留在本机。不修改当前系统剪贴板。")) }
        .alert(L("删除这条剪贴板历史？"), isPresented: $confirmDelete) {
            Button(L("取消"), role: .cancel) { controller.cancelDeletion() }
            Button(L("删除"), role: .destructive) { feature.runMutation { await controller.confirmDeletion() } }
        } message: { Text(L("同时删除本机保存的这一项（含收藏），不修改当前系统剪贴板。")) }
    }

    private var sidebarColumn: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Mac27GlassCapsule(spacing: 6, horizontalPadding: 10, height: Design.Layout.capsuleHeight) {
                        Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary).accessibilityHidden(true)
                        ClipboardSearchField(feature: feature)
                        if !controller.query.isEmpty {
                            Button { controller.query = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain).help(L("清除搜索")).accessibilityLabel(L("清除搜索"))
                        }
                    }
                    Mac27GlassCapsule(spacing: 2, horizontalPadding: 4, height: Design.Layout.capsuleHeight) {
                        WorkspaceIconButton(
                            symbol: controller.favoritesOnly ? "star.fill" : "star",
                            label: "仅收藏",
                            tint: controller.favoritesOnly ? Color.orange : Color.primary,
                            size: 24,
                            iconSize: 12
                        ) {
                            controller.favoritesOnly.toggle()
                        }
                        Menu {
                            Toggle(L("忽略下一次复制"), isOn: Binding(get: { controller.ignoringNextCopy }, set: controller.setIgnoringNextCopy))
                                .disabled(!controller.enabled)
                            if controller.canRetryFavoritesLoading {
                                Button(L("重试加载收藏")) { Task { await controller.retryFavoritesLoading() } }
                            }
                            if let entry = controller.selectedEntry {
                                let display = controller.display(entry)
                                entryHeadMenuActions(entry, display: display)
                                if !display.text.isEmpty {
                                    Button(L("复制纯文本")) { feature.copyEntry(entry.id, format: .plainText) }
                                }
                                entryTailMenuActions(entry)
                            }
                            Divider()
                            Button(L("清空"), role: .destructive) { confirmClear = true }
                            Button(L("删除所有收藏…"), role: .destructive) { confirmDeleteFavorites = true }.disabled(!controller.hasFavorites)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12))
                                .foregroundStyle(.primary)
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(L("更多")).accessibilityLabel(L("更多"))
                    }
                    .fixedSize()
                }
                if imageEditing.isPreparing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini).accessibilityLabel(L("正在准备图片…"))
                        Text(L("正在准备图片…")).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button(L("取消")) { imageEditing.cancel() }.controlSize(.mini)
                    }
                }
                categoryBar
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            if let message = activeMessage {
                Text(message).font(.caption).foregroundStyle(.orange).lineLimit(2)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }

            Group {
                if controller.kindFilter == .image {
                    imageGrid
                } else {
                    historyList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { emptyStateOverlay }

            Divider()

            HStack {
                Text(String(format: L("%d / %d 条 · 保留 %d 天"), controller.entries.count, controller.settings.maximumCount, controller.settings.retentionDays))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
        }
    }

    private var categoryBar: some View {
        HStack(spacing: 3) {
            ForEach(ClipboardKindFilter.allCases) { filter in
                let selected = controller.kindFilter == filter
                Button {
                    controller.kindFilter = filter
                } label: {
                    Text(filter.title)
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(
                            selected ? Color(nsColor: .controlBackgroundColor) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .shadow(color: selected ? .black.opacity(0.08) : .clear, radius: 1, y: 0.5)
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
    }
    /// Every row shares the same compact 34pt single-line layout; image previews live in the companion detail popup.
    private var historyList: some View {
        let moveLocked = !controller.query.isEmpty || controller.kindFilter != .all
        return List(selection: $controller.selectedID) {
            if controller.favoritesOnly {
                favoriteRows(controller.filteredEntries, moveLocked: moveLocked)
            } else {
                ForEach(controller.filteredEntries) { entry in historyRow(entry) }
            }
        }
        .listStyle(.sidebar).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 34)
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let id = ids.first, let entry = controller.entries.first(where: { $0.id == id }) {
                entryContextMenu(entry)
            }
        } primaryAction: { ids in if let id = ids.first { feature.copyAndClose(id) } }
    }
    private var imageGrid: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                imageGridSection(controller.filteredEntries)
                    .padding(10)
            }
            .onChange(of: controller.selectedID) { _, id in
                guard let id else { return }
                withAnimation(Design.Animation.snappy) { proxy.scrollTo(id) }
            }
        }
    }
    private func imageGridSection(_ entries: [ClipboardEntry]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], spacing: 10) {
            ForEach(entries) { entry in imageGridCard(entry) }
        }
    }
    private func imageGridCard(_ entry: ClipboardEntry) -> some View {
        ClipboardImageGridCard(
            entry: entry,
            controller: controller,
            selected: controller.selectedID == entry.id,
            relativeTime: ClipboardThumbnails.relativeTime(from: entry.capturedAt),
            onSelect: { controller.selectedID = entry.id },
            onCopyAndClose: { feature.copyAndClose(entry.id) },
            onToggleFavorite: { feature.runMutation { await controller.toggleFavorite(entry.id) } },
            onCopy: { feature.copyEntry(entry.id) }
        ) {
            entryContextMenu(entry)
        }
        .id(entry.id)
    }
    @ViewBuilder private func favoriteRows(_ entries: [ClipboardEntry], moveLocked: Bool) -> some View {
        ForEach(entries) { entry in
            historyRow(entry).moveDisabled(moveLocked)
        }
        .onMove { offsets, destination in feature.queueFavoriteMove(from: offsets, to: destination) }
    }
    @ViewBuilder private func entryHeadMenuActions(_ entry: ClipboardEntry, display: ClipboardDisplay) -> some View {
        if display.kind == .text, !display.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button(L("翻译")) { feature.translateText(entry.id) }
        }
        if display.kind == .link, display.linkURL != nil {
            Button(L("在默认浏览器中打开")) { feature.openLink(entry.id) }
        }
    }
    @ViewBuilder private func entryTailMenuActions(_ entry: ClipboardEntry) -> some View {
        let indices = ClipboardImageEditing.imageIndices(in: entry)
        if !indices.isEmpty {
            imageItemActionMenu(title: "OCR 识别", help: "OCR 识别", indices: indices) { feature.openOCRImage(entry.id, itemIndex: $0) }
            imageItemActionMenu(title: "截图翻译", help: "截图翻译", indices: indices) { feature.recognizeImage(entry.id, itemIndex: $0) }
            imageItemActionMenu(title: "编辑图片", help: "编辑副本，保留历史原件", indices: indices) { feature.editImage(entry.id, itemIndex: $0) }
        }
        if entry.favorite && controller.favoritesOnly { favoriteMoveActions(entry) }
    }
    @ViewBuilder private func entryContextMenu(_ entry: ClipboardEntry) -> some View {
        let display = controller.display(entry)
        entryHeadMenuActions(entry, display: display)
        Button(L("复制")) { feature.copyEntry(entry.id) }
        Button(L("复制纯文本")) { feature.copyEntry(entry.id, format: .plainText) }.disabled(display.text.isEmpty)
        Button(L(entry.favorite ? "取消收藏" : "收藏")) { feature.runMutation { await controller.toggleFavorite(entry.id) } }
        entryTailMenuActions(entry)
        Button(L("删除"), role: .destructive) { requestDeletion(entry.id) }
    }
    @ViewBuilder private var emptyStateOverlay: some View {
        if controller.filteredEntries.isEmpty {
            VStack(spacing: 8) {
                if !controller.query.isEmpty || controller.favoritesOnly || controller.kindFilter != .all {
                    Image(systemName: "magnifyingglass").font(.system(size: 22)).foregroundStyle(.tertiary)
                    Text(L("暂无匹配历史")).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    Button(L("清除筛选")) {
                        controller.query = ""
                        controller.favoritesOnly = false
                        controller.kindFilter = .all
                    }
                    .controlSize(.small)
                } else {
                    Image(systemName: "clipboard").font(.system(size: 24)).foregroundStyle(.tertiary)
                    Text(L("剪贴板历史为空")).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }
    private func historyRow(_ entry: ClipboardEntry) -> some View {
        let display = controller.display(entry)
        let line: String
        if let textLine = display.line {
            line = textLine
        } else if let pixelSize = display.imagePixelSize {
            line = "\(L("图片")) · \(Int(pixelSize.width)) × \(Int(pixelSize.height)) px"
        } else {
            line = L("图片")
        }
        return ClipboardHistoryRow(
            entry: entry,
            display: display,
            line: line,
            onCopy: { feature.copyEntry(entry.id) },
            onToggleFavorite: { feature.runMutation { await controller.toggleFavorite(entry.id) } }
        )
        .tag(entry.id)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(display.kind.title + ", " + line)
    }
    private var activeMessage: String? {
        if let message = imageEditing.message { return L(message) }
        if let message = controller.message { return L(message) }
        return nil
    }
    private func requestDeletion(_ id: UUID) {
        controller.requestDeletion(id)
        confirmDelete = controller.pendingDeletionID != nil
    }
    @ViewBuilder private func imageItemActionMenu(
        title: String,
        help: String,
        indices: [Int],
        action: @escaping (Int) -> Void
    ) -> some View {
        if indices.count == 1, let index = indices.first {
            Button(L(title)) { action(index) }
                .disabled(imageEditing.isPreparing)
                .help(L(help))
        } else {
            Menu(L(title)) {
                ForEach(Array(indices.enumerated()), id: \.element) { offset, index in
                    Button(String(format: L("图片 %d"), offset + 1)) { action(index) }
                }
            }.disabled(imageEditing.isPreparing)
        }
    }
    @ViewBuilder private func favoriteMoveActions(_ entry: ClipboardEntry) -> some View {
        let ids = controller.orderedFavoriteIDs
        let index = ids.firstIndex(of: entry.id)
        let moveDisabled = !controller.query.isEmpty || controller.kindFilter != .all
        Button(L("收藏上移")) { moveFavorite(entry.id, offset: -1) }
            .disabled(moveDisabled || index == nil || index == 0)
        Button(L("收藏下移")) { moveFavorite(entry.id, offset: 1) }
            .disabled(moveDisabled || index == nil || index == ids.count - 1)
    }
    private func moveFavorite(_ id: UUID, offset: Int) {
        var ids = controller.orderedFavoriteIDs
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        feature.runMutation { _ = await controller.reorderFavorites(ids) }
    }
}

/// Full clipboard content inside the companion detail popup.
@MainActor struct ClipboardDetailView: View {
    @ObservedObject private var feature: ClipboardFeature
    @ObservedObject private var controller: ClipboardController
    init(feature: ClipboardFeature) { self.feature = feature; controller = feature.controller }
    var body: some View {
        Group {
            if let entry = controller.selectedEntry {
                let display = controller.display(entry)
                VStack(spacing: 0) {
                    metadataHeader(entry: entry, display: display)
                    content(entry: entry, display: display)
                    Divider()
                    actionFooter(entry: entry, display: display)
                }
                .id(entry.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Color.clear
            }
        }
        .mac27ContentSurface()
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.controlActiveState, feature.isWindowFocused ? .key : .inactive)
        .onExitCommand { feature.dismissTopmost() }
        .task(id: controller.selectedID) {
            guard let id = controller.selectedID else { return }
            _ = await controller.loadBody(for: id)
        }
    }

    private func metadataHeader(entry: ClipboardEntry, display: ClipboardDisplay) -> some View {
        let tint: Color = display.kind == .image ? .purple : (display.kind == .link ? .teal : .accentColor)
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(entry.byteCount), countStyle: .file)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: display.kind.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22, height: 22)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                Text(entry.application)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.application)
                Spacer(minLength: 8)
                StatusPill(text: display.kind.title, tint: tint)
                    .fixedSize()
            }
            HStack(spacing: 5) {
                Text(entry.capturedAt.formatted(date: .abbreviated, time: .shortened))
                Text("·")
                Text(sizeText)
                if let pixelSize = display.imagePixelSize {
                    Text("·")
                    Text("\(Int(pixelSize.width)) × \(Int(pixelSize.height)) px")
                } else if !display.text.isEmpty {
                    let lineCount = max(1, display.text.split(separator: "\n", omittingEmptySubsequences: false).count)
                    Text("·")
                    Text(String(format: L("%d 字符"), display.text.count))
                    Text("·")
                    Text(String(format: L("%d 行"), lineCount))
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mac27BarBackground()
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder private func content(entry: ClipboardEntry, display: ClipboardDisplay) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                if !entry.imageItemIndices.isEmpty { ClipboardPreviewImage(entry: entry, controller: controller) }
                if !display.text.isEmpty { ClipboardPreviewText(entryID: entry.id, text: display.text, singleLine: display.singleLine) }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func actionFooter(entry: ClipboardEntry, display: ClipboardDisplay) -> some View {
        let imageIndices = ClipboardImageEditing.imageIndices(in: entry)
        return HStack(spacing: 8) {
            Mac27GlassCapsule(spacing: 2, horizontalPadding: 4, height: 30) {
                WorkspaceIconButton(
                    symbol: entry.favorite ? "star.fill" : "star",
                    label: entry.favorite ? "取消收藏" : "收藏",
                    tint: entry.favorite ? .orange : nil,
                    size: 24,
                    iconSize: 12
                ) {
                    feature.runMutation { await controller.toggleFavorite(entry.id) }
                }
                if display.kind == .text, !display.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    WorkspaceIconButton(
                        symbol: "character.bubble",
                        label: "翻译",
                        help: "翻译",
                        size: 24,
                        iconSize: 12
                    ) {
                        feature.translateText(entry.id)
                    }
                }
                if display.kind == .link, display.linkURL != nil {
                    WorkspaceIconButton(
                        symbol: "safari",
                        label: "在默认浏览器中打开",
                        help: "在默认浏览器中打开",
                        size: 24,
                        iconSize: 12
                    ) {
                        feature.openLink(entry.id)
                    }
                }
                if !imageIndices.isEmpty {
                    ClipboardImageActionButtons(
                        feature: feature,
                        entryID: entry.id,
                        indices: imageIndices,
                        disabled: feature.imageEditing.isPreparing
                    )
                }
            }
            Spacer(minLength: 8)
            ClipboardDetailCopyButton {
                feature.copyEntry(entry.id)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }
}

private struct ClipboardDetailCopyButton: View {
    let action: () -> Void
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            action()
            resetTask?.cancel()
            withAnimation(Design.Animation.snappy) { copied = true }
            resetTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled else { return }
                withAnimation(Design.Animation.snappy) { copied = false }
            }
        } label: {
            Mac27GlassCapsule(spacing: 5, horizontalPadding: 10, height: 30) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(copied ? .green : .primary)
                Text(L("复制"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
            }
        }
        .buttonStyle(.plain)
        .help(L("复制") + " ↵")
        .accessibilityLabel(L("复制"))
        .onDisappear { resetTask?.cancel() }
    }
}

@MainActor struct ClipboardFeatureSettingsView: View {
    let feature: ClipboardFeature
    @ObservedObject private var localization = Localization.shared
    @ObservedObject private var controller: ClipboardController
    @State private var exclusions = ""
    @State private var confirmClearRegularHistory = false
    init(feature: ClipboardFeature) { self.feature = feature; controller = feature.controller }
    private var totalStoredBytes: Int64 {
        controller.entries.reduce(0) { $0 + Int64($1.byteCount) }
    }
    private func displayName(for bundleID: String) -> String {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
           let bundle = Bundle(url: appURL) {
            if let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !display.isEmpty {
                return display
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
                return name
            }
        }
        return bundleID
    }
    var body: some View {
        Form {
            Section(L("历史保留")) {
                LabeledContent(L("最大数量")) {
                    ClipboardLimitField("最大数量", unit: "条", value: setting(\.maximumCount), range: 1...1000)
                }
                LabeledContent(L("保留期限")) {
                    ClipboardLimitField("保留期限", unit: "天", value: setting(\.retentionDays), range: 1...30)
                }
            }
            Section {
                Toggle(L("文字与富文本"), isOn: setting(\.captureText))
                Toggle(L("图片"), isOn: setting(\.captureImages))
            } header: {
                Text(L("记录类型"))
            } footer: {
                if !controller.settings.capturePolicy.hasEnabledType {
                    Text(L("未选择类型，不记录新内容。"))
                }
            }
            .help(L("混合复制须全部允许，保留原格式。富文本可含内嵌内容，图片可附带文字。"))
            Section(L("本机保存")) {
                LabeledContent(L("保存路径")) {
                    HStack(spacing: 8) {
                        Text(feature.storagePath).font(.caption.monospaced()).textSelection(.enabled)
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Button(L("在访达中显示")) {
                            NSWorkspace.shared.activateFileViewerSelecting([feature.storageDirectory])
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                HStack(spacing: 8) {
                    let sizeString = ByteCountFormatter.string(fromByteCount: totalStoredBytes, countStyle: .file)
                    Text(String(format: L("%d 条 · %@"), controller.entries.count, sizeString))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button(L("清理普通历史")) {
                        confirmClearRegularHistory = true
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(controller.entries.allSatisfy(\.favorite))
                }
                if let message = controller.message {
                    Text(L(message)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section(L("排除应用")) {
                let excluded = controller.settings.excludedApplications.sorted()
                if !excluded.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(excluded, id: \.self) { bundleID in
                            let appName = displayName(for: bundleID)
                            HStack(spacing: 4) {
                                Text(appName)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button {
                                    update { $0.excludedApplications.remove(bundleID) }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(L("移除"))
                                .accessibilityLabel(L("移除") + " " + appName)
                            }
                            .help(bundleID)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                        }
                    }
                    .padding(.vertical, 2)
                }
                HStack(spacing: 6) {
                    Button(L("选择应用…")) { chooseExcludedApplication() }
                        .fixedSize()
                    TextField(L("排除应用"), text: $exclusions, prompt: Text(L("Bundle ID"))).labelsHidden()
                        .onSubmit { addExclusions() }
                    Button { addExclusions() } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(exclusions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help(L("添加"))
                    .accessibilityLabel(L("添加"))
                }
            }
        }
        .formStyle(.grouped)
        .task { await controller.hydrateIfNeeded() }
        .alert(L("清理普通历史？"), isPresented: $confirmClearRegularHistory) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清理"), role: .destructive) { feature.runMutation { await controller.clear() } }
        } message: { Text(L("将清空非收藏的历史；收藏保留在本机。不修改当前系统剪贴板。")) }
    }
    private func setting<Value>(_ key: WritableKeyPath<ClipboardSettings, Value>) -> Binding<Value> {
        Binding(get: { controller.settings[keyPath: key] }, set: { value in update { $0[keyPath: key] = value } })
    }
    private func addExclusions() {
        let items = exclusions.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !items.isEmpty else { return }
        exclusions = ""
        update { $0.excludedApplications.formUnion(items) }
    }
    private func chooseExcludedApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        let bundleIDs = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        guard !bundleIDs.isEmpty else { return }
        update { $0.excludedApplications.formUnion(bundleIDs) }
    }
    private func update(_ change: @escaping (inout ClipboardSettings) -> Void) {
        feature.runMutation { var value = controller.settings; change(&value); await controller.updateSettings(value) }
    }
}

/// Bounds SwiftUI Text layout cost on multi-megabyte entries while Copy still preserves the full original body.
private struct ClipboardPreviewText: View {
    nonisolated static let maximumPreviewCharacters = 32_000
    let entryID: UUID
    let text: String
    let singleLine: Bool
    @State private var rendered = ""
    @State private var truncated = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if singleLine {
                ScrollView(.horizontal) {
                    Text(rendered)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Text(rendered)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if truncated {
                Text(L("仅预览前 32,000 字符；复制时保留完整内容。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: entryID) {
            let source = text
            if source.utf8.count <= Self.maximumPreviewCharacters {
                rendered = source; truncated = false
            } else {
                let result: (String, Bool) = await Task.detached(priority: .userInitiated) {
                    if let cutoff = source.index(source.startIndex, offsetBy: Self.maximumPreviewCharacters, limitedBy: source.endIndex),
                       cutoff < source.endIndex {
                        return (String(source[..<cutoff]), true)
                    }
                    return (source, false)
                }.value
                guard !Task.isCancelled else { return }
                rendered = result.0; truncated = result.1
            }
        }
    }
}

/// Leading mark of a history row: a horizontal thumbnail for images, the kind symbol for everything else.
private struct ClipboardHistoryRow: View {
    let entry: ClipboardEntry
    let display: ClipboardDisplay
    let line: String
    let onCopy: () -> Void
    let onToggleFavorite: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            ClipboardRowLeading(kind: display.kind)
            Text(line)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if hovering {
                ClipboardEntryHoverActions(
                    favorite: entry.favorite,
                    favoriteOffTint: .secondary,
                    onToggleFavorite: onToggleFavorite,
                    onCopy: onCopy
                )
            } else {
                HStack(spacing: 4) {
                    if entry.favorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.yellow)
                            .accessibilityLabel(L("已收藏"))
                    }
                    Text(ClipboardThumbnails.relativeTime(from: entry.capturedAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
        .frame(height: 34)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Uniform leading icon badge for all entry kinds; image content is previewed in the companion detail popup.
private struct ClipboardRowLeading: View {
    let kind: ClipboardKind
    var body: some View {
        let tint: Color = kind == .image ? .purple : (kind == .link ? .teal : .accentColor)
        Image(systemName: kind.symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 22, height: 22)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
            .help(kind.title)
            .accessibilityHidden(true)
    }
}

/// The preview decodes a screen-sized thumbnail off the main thread instead of the full image on every render.
private struct ClipboardPreviewImage: View {
    let entry: ClipboardEntry
    let controller: ClipboardController
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image {
                // Shrink-only: keep the image at its natural point size when it fits the column,
                // and scale it down only when it is wider than the available space.
                ViewThatFits(in: .horizontal) {
                    Image(nsImage: image)
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                }
            } else {
                Color.primary.opacity(0.05).aspectRatio(4 / 3, contentMode: .fit).frame(maxWidth: 260)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Design.Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Design.Radius.control).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5))
        .task(id: entry.id) {
            image = nil
            var data = entry.imageData
            if data == nil { data = await controller.loadBody(for: entry.id)?.lazy.compactMap(\.imageData).first }
            guard let data else { return }
            image = await ClipboardThumbnails.image(data, key: entry.digest, maxPixels: 1200)
        }
    }
}

enum ClipboardThumbnails {
    private final class Cache: @unchecked Sendable {
        let storage: NSCache<NSString, NSImage>
        init() {
            let cache = NSCache<NSString, NSImage>()
            cache.countLimit = 64
            cache.totalCostLimit = 16 * 1_024 * 1_024
            storage = cache
        }
    }
    private static let cache = Cache()
    nonisolated static func clear() {
        cache.storage.removeAllObjects()
    }
    nonisolated static func image(_ data: Data, key: String? = nil, maxPixels: Int) async -> NSImage? {
        let cacheKey = key.map { "\($0):\(maxPixels)" as NSString }
        if let cacheKey, let hit = cache.storage.object(forKey: cacheKey) { return hit }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        let rendered = NSImage(cgImage: image, size: NSSize(width: max(1, image.width / 2), height: max(1, image.height / 2)))
        if let cacheKey {
            let cost = image.bytesPerRow * image.height
            cache.storage.setObject(rendered, forKey: cacheKey, cost: cost)
        }
        return rendered
    }
    @MainActor static func relativeTime(from date: Date, now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 60 { return L("刚刚") }
        let minutes = elapsed / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return date.formatted(.dateTime.month(.defaultDigits).day(.defaultDigits))
    }
}
