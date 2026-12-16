import AppKit
import SwiftUI
import VisionKit

/// Reusable AppKit-backed image preview that mounts macOS VisionKit Live Text selection
/// inside an `NSScrollView` when supported, bypassing SwiftUI `ScrollView` hit-test interception.
struct LiveTextImageView: NSViewRepresentable {
    let image: NSImage
    let imageID: UUID
    let analysis: ImageAnalysis?
    var naturalSize: CGSize? = nil
    var magnification: CGFloat = 1.0
    var minMagnification: CGFloat = 0.25
    var maxMagnification: CGFloat = 4.0
    var isSupported: Bool = ImageAnalyzer.isSupported
    var onViewportSizeChange: ((CGSize) -> Void)? = nil
    var onMagnificationChange: ((CGFloat) -> Void)? = nil

    private var resolvedNaturalSize: CGSize {
        let raw = naturalSize ?? image.size
        return CGSize(width: max(1, raw.width), height: max(1, raw.height))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> LiveTextScrollView {
        let container = LiveTextContainerView(isSupported: isSupported)
        let scrollView = LiveTextScrollView(container: container)
        scrollView.onViewportSizeChange = onViewportSizeChange
        context.coordinator.observeMagnification(on: scrollView)
        applyUpdates(to: container, scrollView: scrollView, coordinator: context.coordinator, force: true)
        return scrollView
    }

    func updateNSView(_ nsView: LiveTextScrollView, context: Context) {
        applyUpdates(to: nsView.container, scrollView: nsView, coordinator: context.coordinator, force: false)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiveTextScrollView, context: Context) -> CGSize? {
        let fallback = resolvedNaturalSize
        let width = (proposal.width?.isFinite == true) ? proposal.width! : fallback.width
        let height = (proposal.height?.isFinite == true) ? proposal.height! : fallback.height
        return CGSize(width: width, height: height)
    }

    static func dismantleNSView(_ nsView: LiveTextScrollView, coordinator: Coordinator) {
        nsView.container.overlayView?.analysis = nil
        nsView.container.overlayView?.trackingImageView = nil
        nsView.container.imageView.image = nil
        nsView.documentView = nil
        nsView.onViewportSizeChange = nil
        coordinator.lastAnalysis = nil
        coordinator.onMagnificationChange = nil
        coordinator.invalidateObservers()
    }

    func applyUpdates(
        to container: LiveTextContainerView,
        scrollView: LiveTextScrollView? = nil,
        coordinator: Coordinator,
        force: Bool
    ) {
        let imageChanged = force || coordinator.lastImageID != imageID
        let analysisChanged = force || coordinator.lastAnalysis !== analysis
        let targetSize = resolvedNaturalSize
        let sizeChanged = force || coordinator.lastNaturalSize != targetSize

        if imageChanged {
            container.imageView.image = image
            coordinator.lastImageID = imageID
        }
        if imageChanged || sizeChanged {
            container.frame = NSRect(origin: .zero, size: targetSize)
            container.layoutSubtreeIfNeeded()
            container.overlayView?.setContentsRectNeedsUpdate()
            coordinator.lastNaturalSize = targetSize
        }
        if imageChanged || analysisChanged {
            container.overlayView?.analysis = analysis
            coordinator.lastAnalysis = analysis
        }

        if let scrollView {
            scrollView.minMagnification = minMagnification
            scrollView.maxMagnification = maxMagnification
            scrollView.onViewportSizeChange = onViewportSizeChange
            coordinator.onMagnificationChange = onMagnificationChange

            let targetScale = min(maxMagnification, max(minMagnification, magnification))
            if !coordinator.isLiveMagnifying && (imageChanged || abs(scrollView.magnification - targetScale) > 0.001) {
                let clipBounds = scrollView.contentView.bounds
                if imageChanged || clipBounds.width <= 0 || clipBounds.height <= 0 {
                    scrollView.magnification = targetScale
                } else {
                    let center = CGPoint(x: clipBounds.midX, y: clipBounds.midY)
                    scrollView.setMagnification(targetScale, centeredAt: center)
                }
            }
        }
    }

    @MainActor final class Coordinator {
        var lastImageID: UUID?
        var lastAnalysis: ImageAnalysis?
        var lastNaturalSize: CGSize = .zero
        var isLiveMagnifying = false
        var onMagnificationChange: ((CGFloat) -> Void)?
        nonisolated(unsafe) private var startObserver: NSObjectProtocol?
        nonisolated(unsafe) private var endObserver: NSObjectProtocol?

        deinit {
            invalidateObservers()
        }

        nonisolated func invalidateObservers() {
            if let startObserver {
                NotificationCenter.default.removeObserver(startObserver)
                self.startObserver = nil
            }
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
                self.endObserver = nil
            }
        }

        func observeMagnification(on scrollView: NSScrollView) {
            startObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveMagnifyNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.isLiveMagnifying = true }
            }
            endObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveMagnifyNotification,
                object: scrollView,
                queue: .main
            ) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    guard let self, let scrollView else { return }
                    self.isLiveMagnifying = false
                    self.onMagnificationChange?(scrollView.magnification)
                }
            }
        }
    }
}

@MainActor final class LiveTextScrollView: NSScrollView {
    let container: LiveTextContainerView
    var onViewportSizeChange: ((CGSize) -> Void)?
    private var lastViewportSize: CGSize = .zero

    init(container: LiveTextContainerView) {
        self.container = container
        super.init(frame: .zero)
        let clipView = CenteringClipView()
        clipView.drawsBackground = false
        clipView.unregisterDraggedTypes()
        contentView = clipView

        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = 0.25
        maxMagnification = 4.0
        unregisterDraggedTypes()

        container.translatesAutoresizingMaskIntoConstraints = true
        documentView = container
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size != lastViewportSize, size.width > 0, size.height > 0 else { return }
        lastViewportSize = size
        let callback = onViewportSizeChange
        DispatchQueue.main.async {
            MainActor.assumeIsolated { callback?(size) }
        }
    }
}

private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentFrame = documentView?.frame else { return rect }
        if documentFrame.width < rect.width {
            rect.origin.x = (documentFrame.width - rect.width) / 2
        }
        if documentFrame.height < rect.height {
            rect.origin.y = (documentFrame.height - rect.height) / 2
        }
        return rect
    }
}

@MainActor final class LiveTextContainerView: NSView {
    let imageView: NSImageView
    let overlayView: ImageAnalysisOverlayView?
    private var lastLayoutSize: CGSize = .zero

    init(isSupported: Bool) {
        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.isEditable = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        // NSImageView registers image/file drag types even when non-editable; clear them so SwiftUI .onDrop receives drops.
        imageView.unregisterDraggedTypes()
        self.imageView = imageView

        let overlay: ImageAnalysisOverlayView?
        if isSupported {
            let analysisOverlay = ImageAnalysisOverlayView()
            analysisOverlay.translatesAutoresizingMaskIntoConstraints = false
            analysisOverlay.trackingImageView = imageView
            analysisOverlay.preferredInteractionTypes = [.textSelection, .dataDetectors]
            analysisOverlay.isSupplementaryInterfaceHidden = true
            analysisOverlay.unregisterDraggedTypes()
            overlay = analysisOverlay
        } else {
            overlay = nil
        }
        self.overlayView = overlay

        super.init(frame: .zero)
        wantsLayer = true
        unregisterDraggedTypes()
        addSubview(imageView)

        var constraints = [
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ]

        if let overlay {
            addSubview(overlay)
            constraints.append(contentsOf: [
                overlay.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
                overlay.topAnchor.constraint(equalTo: imageView.topAnchor),
                overlay.bottomAnchor.constraint(equalTo: imageView.bottomAnchor)
            ])
        }

        NSLayoutConstraint.activate(constraints)
        updateBorderAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        guard bounds.size != lastLayoutSize else { return }
        lastLayoutSize = bounds.size
        overlayView?.setContentsRectNeedsUpdate()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderAppearance()
    }

    private func updateBorderAppearance() {
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
    }
}
