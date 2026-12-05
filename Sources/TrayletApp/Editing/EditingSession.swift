import AppKit
import Combine
import TrayletCore

@MainActor final class EditingSession: ObservableObject {
    private var encodedImage: RasterImage?
    let imageSize: CGSize
    var image: RasterImage {
        if let encodedImage { return encodedImage }
        if let sourceImage, let encoded = try? EditingRenderer.encode(sourceImage) {
            encodedImage = encoded; return encoded
        }
        return encodedImage!
    }
    @Published var document: EditingDocument
    private var viewportStorage = EditingViewport()
    var onViewportChange: (() -> Void)?
    var viewport: EditingViewport {
        get { viewportStorage }
        set {
            guard newValue != viewportStorage else { return }
            let oldPct = Int((viewportStorage.scale * 100).rounded())
            let newPct = Int((newValue.scale * 100).rounded())
            if oldPct != newPct { objectWillChange.send() }
            viewportStorage = newValue
            onViewportChange?()
        }
    }
    @Published var tool: EditingTool? {
        didSet {
            if tool != oldValue { finishStyleEditing(); document.selectMark(nil); styleGeneration &+= 1 }
        }
    }
    @Published var isEditingText = false
    @Published var style = EditingStyle()
    struct StyleContext: Equatable {
        fileprivate let target: UUID?
        fileprivate let tool: EditingTool?
        fileprivate let revision: UInt64
        fileprivate let generation: UInt64
    }
    struct StyleEditToken: Equatable { fileprivate let id: UUID }
    private struct StyleEdit {
        var token: StyleEditToken
        var context: StyleContext
        var originalDefault: EditingStyle
        var objectToken: EditingDocument.ObjectEditToken?
    }
    private var styleGeneration: UInt64 = 0
    private var styleEdit: StyleEdit?
    var styleControlID: String {
        (tool?.rawValue ?? "none") + ":" + (document.selectedMark?.tool == tool ? document.selectedMarkID?.uuidString ?? "default" : "default")
    }
    var effectiveStyle: EditingStyle {
        if let selected = document.selectedMark, selected.tool == tool { return selected.style }
        return style
    }
    func captureStyleContext() -> StyleContext {
        StyleContext(target:document.selectedMark?.tool == tool ? document.selectedMarkID : nil,
                     tool:tool,revision:document.objectContextRevision,generation:styleGeneration)
    }
    private func matches(_ context:StyleContext) -> Bool { context == captureStyleContext() }
    func selectObject(_ id:UUID?) {
        finishStyleEditing(); document.selectMark(id); styleGeneration &+= 1
    }
    @discardableResult func setEffectiveStyle(_ value:EditingStyle,context:StyleContext) -> Bool {
        guard let token = beginStyleEditing(context:context) else { return false }
        let changed = updateStyle(value,token:token); finishStyleEditing(token); return changed
    }
    func beginStyleEditing(context:StyleContext) -> StyleEditToken? {
        guard matches(context), !isEditingText, !document.isMovingObject else { return nil }
        finishStyleEditing()
        let currentContext = captureStyleContext()
        let token = StyleEditToken(id:UUID())
        var objectToken: EditingDocument.ObjectEditToken?
        if context.target != nil {
            objectToken = document.beginObjectEdit(.style)
            guard objectToken != nil else { return nil }
        }
        styleEdit = StyleEdit(token:token,context:currentContext,originalDefault:style,objectToken:objectToken)
        return token
    }
    @discardableResult func updateStyle(_ value:EditingStyle,token:StyleEditToken) -> Bool {
        guard let edit = styleEdit, edit.token == token else { return false }
        if let objectToken = edit.objectToken {
            guard document.isObjectEditActive(objectToken) else { return false }
            return document.styleObject(objectToken,style:value)
        }
        guard matches(edit.context) else { return false }
        var next = value
        next.fontSize = value.fontSize.isFinite ? max(8,min(96,value.fontSize)) : style.fontSize
        next.width = value.width.isFinite ? max(1,min(20,value.width)) : style.width
        guard next != style else { return false }; style = next; return true
    }
    func finishStyleEditing(_ token:StyleEditToken? = nil) {
        guard let edit = styleEdit, token == nil || edit.token == token else { return }
        styleEdit = nil
        if let objectToken = edit.objectToken { _ = document.commitObjectEdit(objectToken) }
        styleGeneration &+= 1
    }
    func isStyleEditing(_ token:StyleEditToken) -> Bool {
        guard let edit = styleEdit, edit.token == token else { return false }
        if let objectToken = edit.objectToken { return document.isObjectEditActive(objectToken) }
        return matches(edit.context)
    }
    func cancelStyleEditing(_ token:StyleEditToken? = nil) {
        guard let edit = styleEdit, token == nil || edit.token == token else { return }
        styleEdit = nil
        if let objectToken = edit.objectToken {
            if document.isObjectEditActive(objectToken) { document.cancelObjectEdit() }
        } else if styleGeneration == edit.context.generation { style = edit.originalDefault }
        styleGeneration &+= 1
    }
    func invalidateStyleEditing() { cancelStyleEditing(); styleGeneration &+= 1 }
    func didEndTextEditing() {
        if !isEditingText, messageSource == "请先完成文字输入。" { messageSource = "" }
    }
    func didEndObjectMove() {
        if !document.isMovingObject, messageSource == "请先完成标注移动。" { messageSource = "" }
    }
    /// Output finishes accepted style changes, but never exports an unfinished object move.
    @discardableResult func prepareOutput() -> Bool {
        guard !isEditingText else { message = "请先完成文字输入。"; return false }
        guard !document.isMovingObject else { message = "请先完成标注移动。"; return false }
        didEndObjectMove(); finishStyleEditing(); return true
    }
    @Published private var messageSource = ""
    var message: String {
        get { L(messageSource) }
        set { messageSource = newValue }
    }
    private let writer: any ImageOutputWriting
    private let decoded: CGImage?
    private(set) lazy var sourceImage: CGImage? = decoded ?? encodedImage.flatMap { EditingRenderer.decode($0) }

    init(image:RasterImage,decoded:CGImage? = nil,canvas:CGSize,fullScreen:Bool,writer:any ImageOutputWriting) {
        self.encodedImage = image
        self.imageSize = CGSize(width:image.width,height:image.height)
        document = EditingDocument(canvas:canvas,imageSize:imageSize,fullScreen:fullScreen); self.writer = writer
        self.decoded = decoded.flatMap { $0.width == image.width && $0.height == image.height ? $0 : nil }
    }
    init(pixels:CGImage,canvas:CGSize,fullScreen:Bool,writer:any ImageOutputWriting) {
        self.encodedImage = nil
        self.imageSize = CGSize(width:pixels.width,height:pixels.height)
        document = EditingDocument(canvas:canvas,imageSize:imageSize,fullScreen:fullScreen); self.writer = writer
        self.decoded = pixels
    }
    func composite(preview:EditingMark? = nil) throws -> RasterImage {
        guard let sourceImage else { return try EditingRenderer.render(image,document:document,preview:preview) }
        return try EditingRenderer.encode(composeWithBlurCache(sourceImage,preview:preview))
    }
    /// Decoded display composite for live drawing; the PNG export path stays in `composite`.
    func compositeImage(preview:EditingMark? = nil) -> CGImage? {
        sourceImage.flatMap { try? composeWithBlurCache($0,preview:preview) }
    }
    private func composeWithBlurCache(_ sourceImage:CGImage,preview:EditingMark?) throws -> CGImage {
        let hasBlurs = document.marks.contains { $0.tool == .blur }
        if hasBlurs, preview?.tool != .blur, let precomputed = blurredSourceImage() {
            return try EditingRenderer.compose(sourceImage,document:document,preview:preview,precomputedBlur:precomputed)
        }
        return try EditingRenderer.compose(sourceImage,document:document,preview:preview)
    }
    private var blurredCache: (version:UInt64,selection:CGRect,blurs:[EditingMark],image:CGImage)?
    func blurredSourceImage() -> CGImage? {
        guard let selection = document.selection, let sourceImage else { return nil }
        if let cached = blurredCache, cached.version == document.blurSourceVersion { return cached.image }
        let blurs = document.marks.filter { $0.tool == .blur }
        if let cached = blurredCache, cached.selection == selection, !blurs.isEmpty {
            if cached.blurs == blurs {
                blurredCache = (document.blurSourceVersion,selection,blurs,cached.image)
                return cached.image
            }
            if blurs.count > cached.blurs.count, Array(blurs.prefix(cached.blurs.count)) == cached.blurs {
                let delta = Array(blurs.dropFirst(cached.blurs.count))
                if let updated = try? EditingRenderer.applyAdditionalBlurs(to:cached.image,sourceSize:imageSize,document:document,marks:delta) {
                    blurredCache = (document.blurSourceVersion,selection,blurs,updated)
                    return updated
                }
            }
        }
        guard let result = try? EditingRenderer.composeBlurredSource(sourceImage,document:document) else { return nil }
        blurredCache = (document.blurSourceVersion,selection,blurs,result); return result
    }
    @discardableResult func copy() -> Bool {
        guard prepareOutput() else { return false }
        do {
            switch writer.copyImage(try composite()) {
            case .copied: message = "已复制。"; return true
            case .changed: message = "剪贴板已变化；编辑已保留，请重试。"
            case .failed: message = "复制失败，剪贴板可能已清空；编辑已保留。"
            }
        } catch { message = "无法合成截图；编辑已保留。" }
        return false
    }
    @discardableResult func save(to url:URL?) -> Bool {
        guard let url, prepareOutput() else { return false }
        do { try composite().pngData.write(to:url,options:.atomic); message = "已保存。"; return true }
        catch { message = "保存失败；编辑已保留，请选择其他位置重试。"; return false }
    }
}
