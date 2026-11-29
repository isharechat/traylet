import CoreGraphics

/// Display-only mapping. Canvas points and exported image pixels never depend on this value.
struct EditingViewport: Equatable {
    private(set) var scale: CGFloat = 1
    private(set) var offset = CGPoint.zero

    func viewPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + offset.x, y: point.y * scale + offset.y)
    }
    func canvasPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - offset.x) / scale, y: (point.y - offset.y) / scale)
    }
    func viewRect(_ rect: CGRect) -> CGRect {
        CGRect(origin: viewPoint(rect.origin), size: CGSize(width: rect.width * scale, height: rect.height * scale))
    }
    mutating func reset() { self = Self() }

    mutating func fit(_ selection: CGRect, in available: CGRect, canvas: CGSize, minimumScale: CGFloat = 0.25) {
        guard selection.width > 0, selection.height > 0, available.width > 0, available.height > 0,
              [selection.minX, selection.minY, selection.width, selection.height,
               available.minX, available.minY, available.width, available.height, minimumScale].allSatisfy(\.isFinite) else { return }
        scale = max(minimumScale, min(8, min(available.width / selection.width, available.height / selection.height)))
        offset = CGPoint(x: available.midX - selection.midX * scale, y: available.midY - selection.midY * scale)
    }

    /// Fits canvas width (capped at 100%) inside `available` and aligns the top edge for tall image scrolling.
    mutating func fitWidthTop(in available: CGRect, canvas: CGSize, minimumScale: CGFloat = 0.05) {
        guard available.width > 0, available.height > 0, canvas.width > 0, canvas.height > 0,
              [available.minX, available.minY, available.width, available.height, canvas.width, canvas.height].allSatisfy(\.isFinite) else { return }
        scale = max(minimumScale, min(1, available.width / canvas.width))
        let scaledW = canvas.width * scale
        let scaledH = canvas.height * scale
        let x = available.midX - scaledW / 2
        let y = scaledH <= available.height ? available.midY - scaledH / 2 : available.minY
        offset = CGPoint(x: x, y: y)
    }

    /// Zooms smoothly around `anchor` (in view coordinates) while keeping the canvas reachable within `bounds`.
    mutating func zoom(by factor: CGFloat, around anchor: CGPoint, in bounds: CGRect, canvas: CGSize, minimumScale: CGFloat = 0.05, maximumScale: CGFloat = 8) {
        guard factor.isFinite, factor > 0, anchor.x.isFinite, anchor.y.isFinite,
              bounds.width > 0, bounds.height > 0, canvas.width > 0, canvas.height > 0 else { return }
        let nextScale = max(minimumScale, min(maximumScale, scale * factor))
        guard abs(nextScale - scale) > 0.0001 else { return }
        let canvasAnchor = canvasPoint(anchor)
        scale = nextScale
        offset = CGPoint(x: anchor.x - canvasAnchor.x * scale, y: anchor.y - canvasAnchor.y * scale)
        clampOffset(in: bounds, canvas: canvas)
    }

    /// Leave at least 64pt of the image visible on each axis, even after a very large drag.
    mutating func pan(by delta: CGSize, in bounds: CGRect, canvas: CGSize) {
        guard [delta.width, delta.height, bounds.width, bounds.height, canvas.width, canvas.height].allSatisfy(\.isFinite),
              bounds.width > 0, bounds.height > 0, canvas.width > 0, canvas.height > 0 else { return }
        offset.x += delta.width
        offset.y += delta.height
        clampOffset(in: bounds, canvas: canvas)
    }

    private mutating func clampOffset(in bounds: CGRect, canvas: CGSize) {
        let width = canvas.width * scale, height = canvas.height * scale
        let visibleX = min(64, min(width, bounds.width)), visibleY = min(64, min(height, bounds.height))
        offset.x = max(bounds.minX + visibleX - width, min(bounds.maxX - visibleX, offset.x))
        offset.y = max(bounds.minY + visibleY - height, min(bounds.maxY - visibleY, offset.y))
    }
}
