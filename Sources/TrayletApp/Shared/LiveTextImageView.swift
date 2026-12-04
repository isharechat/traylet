import AppKit
import SwiftUI
import VisionKit

/// Reusable AppKit-backed image preview that mounts macOS VisionKit Live Text selection
/// when supported and falls back to a plain `NSImageView` otherwise.
struct LiveTextImageView: NSViewRepresentable {
    let image: NSImage
    let imageID: UUID
    let analysis: ImageAnalysis?
    var isSupported: Bool = ImageAnalyzer.isSupported

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> LiveTextContainerView {
        let container = LiveTextContainerView(isSupported: isSupported)
        applyUpdates(to: container, coordinator: context.coordinator, force: true)
        return container
    }

    func updateNSView(_ nsView: LiveTextContainerView, context: Context) {
        applyUpdates(to: nsView, coordinator: context.coordinator, force: false)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiveTextContainerView, context: Context) -> CGSize? {
        let width = (proposal.width?.isFinite == true) ? proposal.width! : image.size.width
        let height = (proposal.height?.isFinite == true) ? proposal.height! : image.size.height
        return CGSize(width: width, height: height)
    }

    func applyUpdates(to container: LiveTextContainerView, coordinator: Coordinator, force: Bool) {
        let imageChanged = force || coordinator.lastImageID != imageID
        let analysisChanged = force || coordinator.lastAnalysis !== analysis
        if imageChanged {
            container.imageView.image = image
            coordinator.lastImageID = imageID
        }
        if imageChanged || analysisChanged {
            container.overlayView?.analysis = analysis
            coordinator.lastAnalysis = analysis
        }
    }

    final class Coordinator {
        var lastImageID: UUID?
        var lastAnalysis: ImageAnalysis?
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
}
