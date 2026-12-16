import AppKit
import Accelerate
import ImageIO
import TrayletCore

@MainActor enum EditingRenderer {
    static func decode(_ image: RasterImage) -> CGImage? {
        CGImageSourceCreateWithData(image.pngData as CFData,nil).flatMap { CGImageSourceCreateImageAtIndex($0,0,nil) }
    }
    static func render(_ image: RasterImage, document: EditingDocument, preview: EditingMark? = nil) throws -> RasterImage {
        guard let cgImage = decode(image) else { throw FeatureIssue.invalidInput(L("请先选择截图区域。")) }
        return try encode(compose(cgImage,document:document,preview:preview))
    }
    nonisolated static func encode(_ result: CGImage) throws -> RasterImage {
        guard let data = result.pngData() else { throw FeatureIssue.unavailable("无法编码截图。") }
        return try RasterImage(pngData: data, allowUnboundedSize: true)
    }
    static func blurPath(for mark: EditingMark) -> CGPath {
        let diameter = max(8, min(60, mark.style.brushSize))
        if mark.points.count == 1, let p = mark.points.first {
            return CGPath(ellipseIn: CGRect(x: p.x - diameter / 2, y: p.y - diameter / 2, width: diameter, height: diameter), transform: nil)
        }
        let line = CGMutablePath()
        line.addLines(between: mark.points)
        return line.copy(strokingWithWidth: diameter, lineCap: .round, lineJoin: .round, miterLimit: 1)
    }
    /// Crops the selection from an already decoded screenshot and draws the marks; no PNG round trip.
    static func compose(_ cgImage: CGImage, document: EditingDocument, preview: EditingMark? = nil, precomputedBlur: CGImage? = nil) throws -> CGImage {
        try compose(cgImage,document:document,preview:preview,includeAnnotations:true,precomputedBlur:precomputedBlur)
    }
    /// A live canvas caches only the expensive blur layer, so highlight previews can remain below all foreground marks.
    static func composeBlurredSource(_ cgImage:CGImage,document:EditingDocument) throws -> CGImage {
        try compose(cgImage,document:document,preview:nil,includeAnnotations:false,precomputedBlur:nil)
    }
    private static func makeBitmapContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
    private static func withSelectionContext(
        base: CGImage,
        selection: CGRect,
        drawFlipped: (CGContext, CGRect, inout BlurScratch) throws -> Void,
        afterRestore: ((CGContext) -> Void)? = nil
    ) throws -> CGImage {
        guard let context = makeBitmapContext(width: base.width, height: base.height) else {
            throw FeatureIssue.unavailable(L("无法合成截图。"))
        }
        context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(base.height))
        context.scaleBy(x: CGFloat(base.width) / selection.width, y: -CGFloat(base.height) / selection.height)
        let bounds = CGRect(origin: .zero, size: selection.size)
        context.clip(to: bounds)
        var scratch = BlurScratch()
        defer { scratch.deallocate() }
        try drawFlipped(context, bounds, &scratch)
        context.restoreGState()
        afterRestore?(context)
        guard let result = context.makeImage() else { throw FeatureIssue.unavailable(L("无法合成截图。")) }
        return result
    }
    /// Applies newly appended blur strokes incrementally onto an already-blurred crop, avoiding O(N) recomputation.
    static func applyAdditionalBlurs(to base:CGImage,sourceSize:CGSize,document:EditingDocument,marks:[EditingMark]) throws -> CGImage {
        guard let selection = document.selection, document.canvas.width > 0, document.canvas.height > 0 else {
            throw FeatureIssue.unavailable(L("无法合成截图。"))
        }
        let scale = max(sourceSize.width / document.canvas.width, sourceSize.height / document.canvas.height)
        return try withSelectionContext(base: base, selection: selection) { context, bounds, scratch in
            for mark in marks where mark.tool == .blur { try draw(mark, in: context, bounds: bounds, scale: scale, scratch: &scratch) }
        }
    }
    private static func compose(_ cgImage:CGImage,document:EditingDocument,preview:EditingMark?,includeAnnotations:Bool,precomputedBlur:CGImage?) throws -> CGImage {
        guard let selection = document.selection, document.canvas.width > 0, document.canvas.height > 0 else {
            throw FeatureIssue.invalidInput(L("请先选择截图区域。"))
        }
        let scale = max(CGFloat(cgImage.width) / document.canvas.width, CGFloat(cgImage.height) / document.canvas.height)
        guard let pixelRect = document.pixelBounds(imageSize: CGSize(width: cgImage.width, height: cgImage.height)) else {
            throw FeatureIssue.unavailable(L("无法合成截图。"))
        }
        let marks = document.marks + (preview.map { [$0] } ?? [])
        if marks.isEmpty && precomputedBlur == nil {
            if pixelRect == CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height) {
                return cgImage
            }
            guard let cropped = cgImage.cropping(to: pixelRect) else { throw FeatureIssue.unavailable(L("无法合成截图。")) }
            return cropped
        }
        let baseImage: CGImage
        let skipBlurs: Bool
        if let precomputedBlur, precomputedBlur.width == Int(pixelRect.width), precomputedBlur.height == Int(pixelRect.height), preview?.tool != .blur {
            baseImage = precomputedBlur; skipBlurs = true
        } else {
            guard let cropped = cgImage.cropping(to: pixelRect) else { throw FeatureIssue.unavailable(L("无法合成截图。")) }
            baseImage = cropped; skipBlurs = false
        }
        return try withSelectionContext(base: baseImage, selection: selection, drawFlipped: { context, bounds, scratch in
            // Blur only ever softens the screenshot itself: blurs run first on the bare pixels, then every shape,
            // line and text is drawn on top so annotation colors are never smeared or tinted by a blur.
            if !skipBlurs {
                for mark in marks where mark.tool == .blur { try draw(mark, in: context, bounds: bounds, scale: scale, scratch: &scratch) }
            }
            if includeAnnotations {
                for mark in marks where mark.tool == .highlight { try draw(mark, in: context, bounds: bounds, scale: scale, scratch: &scratch) }
                for mark in marks where mark.tool != .blur && mark.tool != .highlight && mark.tool != .redaction { try draw(mark, in: context, bounds: bounds, scale: scale, scratch: &scratch) }
            }
        }, afterRestore: { context in
            guard includeAnnotations else { return }
            // Redaction is the final, opaque pixel operation. Neither later annotations nor blur can expose it.
            context.setShouldAntialias(false)
            context.setBlendMode(.copy)
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            for rect in redactionPixelRects(document: document, imageSize: CGSize(width: cgImage.width, height: cgImage.height), preview: preview) {
                context.fill(CGRect(x: rect.minX, y: CGFloat(baseImage.height) - rect.maxY, width: rect.width, height: rect.height))
            }
        })
    }
    /// Vector marks for live display; blur needs pixels and is handled by `compose`.
    static func drawLive(_ mark: EditingMark, in context: CGContext, bounds: CGRect) {
        guard mark.tool != .blur && mark.tool != .redaction else { return }
        var scratch = BlurScratch()
        try? draw(mark,in:context,bounds:bounds,scale:1,scratch:&scratch)
    }

    /// Use the same outward-rounded output pixels for the live overlay, including an in-progress rectangle.
    static func drawRedactionsLive(document:EditingDocument,imageSize:CGSize,preview:EditingMark?,in context:CGContext) {
        guard let selection = document.selection, let crop = document.pixelBounds(imageSize:imageSize), !crop.isEmpty else { return }
        context.saveGState(); defer { context.restoreGState() }
        context.setShouldAntialias(false)
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(red:0,green:0,blue:0,alpha:1))
        context.scaleBy(x:selection.width/crop.width,y:selection.height/crop.height)
        for rect in redactionPixelRects(document:document,imageSize:imageSize,preview:preview) { context.fill(rect) }
    }

    /// Top-left output pixel coordinates. Map against the original image scale and crop origin, never a stretched crop.
    private static func redactionPixelRects(document:EditingDocument,imageSize:CGSize,preview:EditingMark?) -> [CGRect] {
        guard let selection = document.selection, let crop = document.pixelBounds(imageSize:imageSize), !crop.isEmpty else { return [] }
        let sx = imageSize.width/document.canvas.width, sy = imageSize.height/document.canvas.height
        return (document.marks + (preview.map { [$0] } ?? [])).compactMap { mark in
            guard mark.tool == .redaction, let a = mark.points.first, let b = mark.points.last,
                  a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return nil }
            let local = CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
                .intersection(CGRect(origin:.zero,size:selection.size))
            guard !local.isEmpty else { return nil }
            let left = floor((selection.minX+local.minX)*sx)-crop.minX
            let top = floor((selection.minY+local.minY)*sy)-crop.minY
            let right = ceil((selection.minX+local.maxX)*sx)-crop.minX
            let bottom = ceil((selection.minY+local.maxY)*sy)-crop.minY
            return CGRect(x:left,y:top,width:right-left,height:bottom-top).intersection(CGRect(origin:.zero,size:crop.size))
        }
    }

    private struct KernelKey: Hashable { let radius: Int; let sigmaBits: UInt64 }
    private static var kernelCache: [KernelKey: [Float]] = [:]
    static func clearCache() { kernelCache.removeAll(keepingCapacity: false) }
    private static func gaussianKernel(sigma: CGFloat) -> [Float] {
        let radius = Int(ceil(sigma * 3))
        let key = KernelKey(radius: radius, sigmaBits: Double(sigma).bitPattern)
        if let cached = kernelCache[key] { return cached }
        var kernel = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * Double(sigma * sigma)))) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        if kernelCache.count >= 32 { kernelCache.removeAll(keepingCapacity: true) }
        kernelCache[key] = kernel
        return kernel
    }
    private struct BlurScratch {
        var pointer: UnsafeMutableRawPointer?
        var capacity = 0
        mutating func ensure(_ required: Int) -> UnsafeMutableRawPointer? {
            guard required > 0 else { return nil }
            if required > capacity {
                pointer?.deallocate()
                pointer = UnsafeMutableRawPointer.allocate(byteCount: required, alignment: 64)
                capacity = required
            }
            return pointer
        }
        mutating func deallocate() { pointer?.deallocate(); pointer = nil; capacity = 0 }
    }

    private static func draw(_ mark: EditingMark, in c: CGContext, bounds: CGRect, scale: CGFloat, scratch: inout BlurScratch) throws {
        guard let a = mark.points.first, let b = mark.points.last else { return }
        c.saveGState(); defer { c.restoreGState() }
        let color = mark.style.color.cgColor
        c.setStrokeColor(color); c.setFillColor(color)
        c.setLineWidth(max(1,min(20,mark.style.width)))
        c.setLineCap(.round); c.setLineJoin(.round)
        let box = CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
        switch mark.tool {
        case .highlight:
            c.setBlendMode(.multiply)
            c.setFillColor(mark.style.color.withAlphaComponent(0.35).cgColor)
            c.fill(box)
        case .redaction:
            break // Applied after all other tools in output pixel coordinates.
        case .rectangle, .ellipse:
            if mark.tool == .rectangle { c.addRect(box) } else { c.addEllipse(in:box) }
            c.drawPath(using:mark.style.filled ? .fillStroke : .stroke)
        case .line, .arrow:
            c.move(to:a); c.addLine(to:b)
            if mark.tool == .arrow {
                let segments = EditingObjectGeometry.arrowSegments(mark)
                if segments.count == 3 {
                    c.move(to: segments[1].0); c.addLine(to: b); c.addLine(to: segments[2].1)
                }
            }
            c.strokePath()
        case .pencil:
            if mark.points.count == 1 { c.fillEllipse(in:CGRect(x:a.x-mark.style.width/2,y:a.y-mark.style.width/2,width:mark.style.width,height:mark.style.width)) }
            else { c.addLines(between:mark.points); c.strokePath() }
        case .number:
            let badge = EditingNumberBadge.bounds(mark)
            c.setFillColor(mark.style.color.withAlphaComponent(1).cgColor); c.fillEllipse(in:badge)
            let rgb = mark.style.color.usingColorSpace(.deviceRGB) ?? .systemRed
            let luminance = 0.2126*rgb.redComponent+0.7152*rgb.greenComponent+0.0722*rgb.blueComponent
            let attributes: [NSAttributedString.Key:Any] = [.font:EditingNumberBadge.font(mark),.foregroundColor:luminance > 0.6 ? NSColor.black : NSColor.white]
            let text = String(mark.number ?? 1) as NSString, size = text.size(withAttributes:attributes)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext:c,flipped:true)
            text.draw(at:CGPoint(x:badge.midX-size.width/2,y:badge.midY-size.height/2),withAttributes:attributes)
            NSGraphicsContext.restoreGraphicsState()
        case .text:
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext:c,flipped:true)
            let textBounds = EditingTextLayout.container(mark,in:bounds)
            (mark.text as NSString).draw(with:textBounds,options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:EditingTextLayout.font(mark),.foregroundColor:mark.style.color])
            NSGraphicsContext.restoreGraphicsState()
        case .blur:
            // Blur is applied to the current composite. No original-image metadata is exported.
            let shape = blurPath(for: mark)
            // Only the brushed area changes, so only it is convolved; the kernel still reads real neighbours outside it.
            let device = c.convertToDeviceSpace(shape.boundingBoxOfPath.intersection(bounds)).integral
                .intersection(CGRect(x:0,y:0,width:c.width,height:c.height))
            guard !device.isEmpty else { return }
            guard let inputData = c.data,
                  let output = makeBitmapContext(width: Int(device.width), height: Int(device.height)),
                  let outputData = output.data else { throw FeatureIssue.unavailable(L("无法应用高斯模糊。")) }
            let sigma = max(2,min(60,mark.style.brushSize)/5)*scale
            let kernel = gaussianKernel(sigma:sigma)
            var src = vImage_Buffer(data:inputData,height:vImagePixelCount(c.height),width:vImagePixelCount(c.width),rowBytes:c.bytesPerRow)
            var dst = vImage_Buffer(data:outputData,height:vImagePixelCount(output.height),width:vImagePixelCount(output.width),rowBytes:output.bytesPerRow)
            // A bitmap context's device space is top-down, the same order as its rows.
            let roiX = vImagePixelCount(device.minX), roiY = vImagePixelCount(device.minY)
            let error = kernel.withUnsafeBufferPointer { k in
                let size = vImageSepConvolve_ARGB8888(&src,&dst,nil,roiX,roiY,k.baseAddress,UInt32(k.count),k.baseAddress,UInt32(k.count),0,nil,vImage_Flags(kvImageEdgeExtend | kvImageGetTempBufferSize))
                let temp = size > 0 ? scratch.ensure(Int(size)) : nil
                return vImageSepConvolve_ARGB8888(&src,&dst,temp,roiX,roiY,k.baseAddress,UInt32(k.count),k.baseAddress,UInt32(k.count),0,nil,vImage_Flags(kvImageEdgeExtend))
            }
            guard error == kvImageNoError, let result = output.makeImage() else { throw FeatureIssue.unavailable(L("无法应用高斯模糊。")) }
            let target = c.convertToUserSpace(device)
            c.addPath(shape); c.clip()
            c.translateBy(x:0,y:target.minY+target.maxY); c.scaleBy(x:1,y:-1)
            c.draw(result,in:target)
        }
    }
}
