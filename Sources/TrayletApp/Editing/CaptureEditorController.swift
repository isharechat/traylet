import AppKit
import TrayletCore
import UniformTypeIdentifiers

@MainActor final class CaptureEditorController: NSObject, NSWindowDelegate {
    private var panel: EditingPanel?
    private var canvas: EditingCanvasView?
    private let writer: any ImageOutputWriting
    private let floating: FloatingImageController
    private let presentPanel: (NSPanel, NSView) -> Void
    private let chooseSaveDestination: (NSPanel, @escaping (URL?) -> Void) -> Void
    var onTranslate: ((RasterImage) -> Void)?
    var onOCR: ((RasterImage, Bool) -> Void)?
    var onComplete: (() -> Void)?
    var isOpen: Bool { panel != nil }
    var windowLevel: NSWindow.Level? { panel?.level }
    func closeFloatingPanels() { floating.closeAll() }
    func restoreFloatingPanels() { floating.restorePanelsIfNeeded() }

    /// AppKit can order a panel out without closing it, for example when the app is hidden
    /// or deactivated. The retained canvas is no longer interactive, so release it before
    /// rejecting another capture or asking whether an edit should be discarded on quit.
    func discardHiddenSession() {
        guard let panel, !panel.isVisible else { return }
        cancel()
    }

    /// Opens an already normalized history image without replacing an active edit.
    func presentImported(image:RasterImage,decoded:CGImage,availableFrame:CGRect) -> Bool {
        guard !isOpen, decoded.width == image.width, decoded.height == image.height,
              let geometry = ImportedImagePresentation(imageSize:CGSize(width:image.width,height:image.height),availableFrame:availableFrame) else { return false }
        let session = EditingSession(image:image,decoded:decoded,canvas:geometry.canvasSize,fullScreen:true,writer:writer)
        session.viewport.fit(CGRect(origin:.zero,size:geometry.canvasSize),in:CGRect(origin:.zero,size:geometry.contentSize),canvas:geometry.canvasSize)
        let view = EditingCanvasView(session:session,selectingForTranslation:false)
        let window = makeStandardPanel(contentSize: geometry.contentSize, styleMask: [.titled, .closable], title: L("编辑图片"), availableFrame: availableFrame)
        mount(view,in:window)
        return true
    }

    /// Opens a stitched tall scrolling capture in a resizable window at 1:1 logical width, scrolled to the top.
    func presentScrolled(pixels:CGImage,backingScaleFactor:CGFloat,availableFrame:CGRect) -> Bool {
        guard !isOpen,
              let geometry = TallImagePresentation(pixelSize:CGSize(width:pixels.width,height:pixels.height),backingScaleFactor:backingScaleFactor,availableFrame:availableFrame) else { return false }
        let session = EditingSession(pixels:pixels,canvas:geometry.canvasSize,fullScreen:true,writer:writer)
        session.viewport.fitWidthTop(in:geometry.viewportFitRect,canvas:geometry.canvasSize)
        let view = EditingCanvasView(session:session,selectingForTranslation:false,scrollableTallMode:true)
        let window = makeStandardPanel(contentSize: geometry.contentSize, styleMask: [.titled, .closable, .resizable], title: L("滚动截图") + " · \(pixels.width) × \(pixels.height)", availableFrame: availableFrame)
        window.minSize = CGSize(width:320,height:260)
        mount(view,in:window)
        return true
    }

    private func makeStandardPanel(contentSize: CGSize, styleMask: NSWindow.StyleMask, title: String, availableFrame: CGRect) -> EditingPanel {
        let window = EditingPanel(contentRect: CGRect(origin: .zero, size: contentSize), styleMask: styleMask, backing: .buffered, defer: false)
        window.setFrameOrigin(CGPoint(x: availableFrame.midX - window.frame.width / 2, y: availableFrame.midY - window.frame.height / 2))
        window.title = title
        window.isReleasedWhenClosed = false; window.level = .normal
        window.isFloatingPanel = false; window.hidesOnDeactivate = false
        window.backgroundColor = .windowBackgroundColor; window.isOpaque = true; window.hasShadow = true
        window.acceptsMouseMovedEvents = true; window.delegate = self
        return window
    }

    init(writer: any ImageOutputWriting = SystemClipboardWriter(),
         floating: FloatingImageController = FloatingImageController(),
         chooseSaveDestination: @escaping (NSPanel, @escaping (URL?) -> Void) -> Void = { panel, completion in
        let picker = NSSavePanel()
        picker.allowedContentTypes = [.png]
        picker.nameFieldStringValue = L("Traylet.png")
        picker.beginSheetModal(for:panel) { result in completion(result == .OK ? picker.url : nil) }
    }, presentPanel: @escaping (NSPanel, NSView) -> Void = { window, view in
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps:true)
    }) {
        self.writer = writer; self.floating = floating
        self.presentPanel = presentPanel; self.chooseSaveDestination = chooseSaveDestination
        super.init()
    }

    /// `decoded` is the capture's own pixels for `image`, which saves decoding the PNG again.
    func present(image:RasterImage,decoded:CGImage? = nil,screen:NSScreen,initiallyFullScreen:Bool,selectingForTranslation:Bool = false,selectingForOCR:Bool = false) {
        present(image:image,decoded:decoded,screenFrame:screen.frame,initiallyFullScreen:initiallyFullScreen,selectingForTranslation:selectingForTranslation,selectingForOCR:selectingForOCR)
    }

    func present(pixels:CGImage,screen:NSScreen,initiallyFullScreen:Bool,selectingForTranslation:Bool = false,selectingForOCR:Bool = false) {
        present(pixels:pixels,screenFrame:screen.frame,initiallyFullScreen:initiallyFullScreen,selectingForTranslation:selectingForTranslation,selectingForOCR:selectingForOCR)
    }

    func present(pixels:CGImage,screenFrame:CGRect,initiallyFullScreen:Bool,selectingForTranslation:Bool = false,selectingForOCR:Bool = false) {
        cancel()
        let session = EditingSession(pixels:pixels,canvas:screenFrame.size,fullScreen:initiallyFullScreen,writer:writer)
        presentSession(session,screenFrame:screenFrame,selectingForTranslation:selectingForTranslation,selectingForOCR:selectingForOCR)
    }

    func present(image:RasterImage,decoded:CGImage? = nil,screenFrame:CGRect,initiallyFullScreen:Bool,selectingForTranslation:Bool = false,selectingForOCR:Bool = false) {
        cancel()
        let session = EditingSession(image:image,decoded:decoded,canvas:screenFrame.size,fullScreen:initiallyFullScreen,writer:writer)
        presentSession(session,screenFrame:screenFrame,selectingForTranslation:selectingForTranslation,selectingForOCR:selectingForOCR)
    }

    private func presentSession(_ session:EditingSession,screenFrame:CGRect,selectingForTranslation:Bool,selectingForOCR:Bool = false) {
        let view = EditingCanvasView(session:session,selectingForTranslation:selectingForTranslation,selectingForOCR:selectingForOCR)
        let window = EditingPanel(contentRect:screenFrame,styleMask:.borderless,backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.backgroundColor = .windowBackgroundColor
        window.isOpaque = true; window.hasShadow = false
        window.acceptsMouseMovedEvents = true
        mount(view,in:window)
    }

    private func mount(_ view:EditingCanvasView,in window:EditingPanel) {
        window.contentView = view
        view.onCancel = { [weak self,weak view] in
            guard let self,let view,self.canvas === view else { return }; self.cancel()
        }
        view.onSave = { [weak self,weak view] in
            guard let self,let view,self.canvas === view else { return }; self.save()
        }
        view.onTranslate = { [weak self,weak view] in
            guard let self, let view, self.canvas === view else { return }
            guard view.finishText(), view.session.prepareOutput() else { return }
            // Translation takes focus itself; restoring the previous app here would steal it back and hide the new window.
            do { let result = try view.session.composite(); self.cancel(restoreFocus:false); self.onTranslate?(result) }
            catch { view.session.message = "无法合成截图；请重新框选。" }
        }
        view.onOCR = { [weak self,weak view] in
            guard let self, let view, self.canvas === view else { return }
            guard view.finishText(), view.session.prepareOutput() else { return }
            do {
                let result = try view.session.composite()
                let keepEditorOpen = !view.selectingForOCR
                if !keepEditorOpen { self.cancel(restoreFocus:false) }
                self.onOCR?(result, keepEditorOpen)
            } catch { view.session.message = "无法合成截图；请重新框选。" }
        }
        view.onFloat = { [weak self,weak view] in
            guard let self, let view, self.canvas === view else { return }
            self.float()
        }
        panel = window; canvas = view
        presentPanel(window,view)
    }

    func windowWillClose(_ notification:Notification) {
        guard let closing = notification.object as? NSWindow, panel === closing else { return }
        canvas?.colorPanel.close()
        canvas?.releaseResources()
        closing.contentView = nil
        panel = nil; canvas = nil
        EditingTextLayout.clearCache()
        EditingRenderer.clearCache()
        MemoryReclaimer.reclaimDeferred()
        onComplete?()
    }

    func cancel(restoreFocus:Bool = true) {
        guard let old = panel else { return }
        canvas?.colorPanel.close()
        canvas?.releaseResources()
        panel = nil; canvas = nil
        old.delegate = nil
        old.orderOut(nil); old.contentView = nil; old.close()
        EditingTextLayout.clearCache()
        EditingRenderer.clearCache()
        MemoryReclaimer.reclaimDeferred()
        if restoreFocus { onComplete?() }
    }

    private func save() {
        guard let panel,let canvas else { return }
        guard canvas.finishText(), canvas.session.prepareOutput() else { return }
        chooseSaveDestination(panel) { [weak self,weak canvas] url in
            guard let self,let canvas,self.canvas === canvas, let url else { return }
            if canvas.session.save(to:url) { self.cancel() }
        }
    }

    private func float() {
        guard let canvas, let panel else { return }
        guard canvas.finishText(), canvas.session.prepareOutput() else { return }
        guard let selection = canvas.session.document.selection, let cgImage = canvas.session.compositeImage() else {
            canvas.session.message = "无法合成截图；请重新框选。"
            return
        }
        let targetScreen = panel.screen ?? NSScreen.main
        let frame = Self.floatRect(
            selection: selection,
            contentRect: panel.contentRect(forFrameRect: panel.frame),
            viewport: canvas.session.viewport,
            screenFrame: targetScreen?.frame,
            visibleFrame: targetScreen?.visibleFrame,
            windowFrame: panel.frame,
            scrollableTallMode: canvas.scrollableTallMode
        )
        // Close the `.screenSaver` editor and restore previous app focus before presenting the sticker
        // so the deactivation transition cannot demote or hide the new floating panel.
        cancel()
        floating.present(cgImage: cgImage, initialFrame: frame)
    }

    /// Maps the canvas selection back onto the screen so the floating window lands exactly where
    /// the capture region was, at its on-screen size (fitted cleanly within the screen for tall captures).
    static func floatRect(
        selection: CGRect,
        contentRect: CGRect,
        viewport: EditingViewport,
        screenFrame: CGRect?,
        visibleFrame: CGRect?,
        windowFrame: CGRect,
        scrollableTallMode: Bool
    ) -> CGRect {
        if scrollableTallMode {
            let screenVisible = visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
            let maxW = max(120, screenVisible.width * 0.8)
            let maxH = max(120, screenVisible.height * 0.85)
            let ratio = min(1, min(maxW / max(1, selection.width), maxH / max(1, selection.height)))
            let size = FloatingImageZoom.clampedSize(CGSize(width: selection.width * ratio, height: selection.height * ratio))
            return CGRect(
                x: max(screenVisible.minX + 16, min(screenVisible.maxX - size.width - 16, windowFrame.midX - size.width / 2)),
                y: max(screenVisible.minY + 16, min(screenVisible.maxY - size.height - 16, windowFrame.midY - size.height / 2)),
                width: size.width,
                height: size.height
            )
        }
        // `NSWindow.contentRect(forFrameRect:)` is already in global screen coordinates.
        let viewRect = viewport.viewRect(selection)
        let size = FloatingImageZoom.clampedSize(viewRect.size)
        var origin = CGPoint(x: contentRect.minX + viewRect.minX, y: contentRect.maxY - viewRect.maxY)
        if let bounds = screenFrame, bounds.width > 0, bounds.height > 0 {
            origin.x = size.width <= bounds.width ? max(bounds.minX, min(bounds.maxX - size.width, origin.x)) : bounds.minX
            origin.y = size.height <= bounds.height ? max(bounds.minY, min(bounds.maxY - size.height, origin.y)) : bounds.minY
        }
        return CGRect(origin: origin, size: size)
    }
}

private final class EditingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
