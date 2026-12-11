import AppKit

enum SelectionPopoverGeometry {
    static func iconOrigin(
        anchorRect: CGRect?,
        mousePoint: CGPoint,
        iconSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let gap: CGFloat = 8
        let rawOrigin: CGPoint
        if let anchorRect, anchorRect.width > 0 || anchorRect.height > 0 {
            let belowY = anchorRect.minY - iconSize.height - gap
            let aboveY = anchorRect.maxY + gap
            let prefersBelow = belowY >= visibleFrame.minY
            rawOrigin = CGPoint(
                x: anchorRect.maxX - iconSize.width * 0.4,
                y: prefersBelow ? belowY : aboveY
            )
        } else {
            let belowY = mousePoint.y - iconSize.height - 14
            let aboveY = mousePoint.y + 14
            rawOrigin = CGPoint(
                x: mousePoint.x + 10,
                y: belowY >= visibleFrame.minY ? belowY : aboveY
            )
        }
        return clampOrigin(rawOrigin, size: iconSize, visibleFrame: visibleFrame)
    }

    static func popoverOrigin(
        anchorRect: CGRect?,
        mousePoint: CGPoint,
        popoverSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let gap: CGFloat = 10
        let rawOrigin: CGPoint
        if let anchorRect, anchorRect.width > 0 || anchorRect.height > 0 {
            let belowY = anchorRect.minY - popoverSize.height - gap
            let aboveY = anchorRect.maxY + gap
            let y: CGFloat
            if belowY >= visibleFrame.minY {
                y = belowY
            } else if aboveY + popoverSize.height <= visibleFrame.maxY {
                y = aboveY
            } else {
                y = belowY
            }
            rawOrigin = CGPoint(
                x: anchorRect.midX - popoverSize.width / 2,
                y: y
            )
        } else {
            let belowY = mousePoint.y - popoverSize.height - 16
            let aboveY = mousePoint.y + 16
            rawOrigin = CGPoint(
                x: mousePoint.x - popoverSize.width / 2,
                y: belowY >= visibleFrame.minY ? belowY : aboveY
            )
        }
        return clampOrigin(rawOrigin, size: popoverSize, visibleFrame: visibleFrame)
    }

    static func clampOrigin(_ origin: CGPoint, size: CGSize, visibleFrame: CGRect) -> CGPoint {
        let margin: CGFloat = 8
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - size.width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - size.height - margin)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    static func targetScreenVisibleFrame(anchorRect: CGRect?, mousePoint: CGPoint) -> CGRect {
        let point = anchorRect.map { CGPoint(x: $0.midX, y: $0.midY) } ?? mousePoint
        let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) })
            ?? NSScreen.screens.first(where: { NSMouseInRect(mousePoint, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    }
}
