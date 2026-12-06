import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct OCRWorkspaceView: View {
    @ObservedObject var controller: OCRController
    @ObservedObject private var localization = Localization.shared
    @State private var isDropTargeted = false
    @State private var previewViewportSize: CGSize = .zero

    private var naturalImageSize: CGSize {
        controller.logicalImageSize
    }

    private var fitScale: CGFloat {
        let base = naturalImageSize
        guard base.width > 0, base.height > 0,
              previewViewportSize.width > 32, previewViewportSize.height > 32 else { return 1.0 }
        let maxW = previewViewportSize.width - 32
        let maxH = previewViewportSize.height - 32
        return min(1.0, min(maxW / base.width, maxH / base.height))
    }

    private var currentScale: CGFloat {
        controller.zoom.effectiveScale(currentFitScale: fitScale)
    }

    var body: some View {
        GeometryReader { windowGeo in
            let totalWidth = windowGeo.size.width
            HStack(spacing: 0) {
                if controller.showsPreview {
                    previewPane
                        .frame(width: clampedPreviewWidth(totalWidth: totalWidth))
                        .mac27SidebarSurface()
                    splitDivider(totalWidth: totalWidth)
                }
                resultPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .mac27ContentSurface()
            }
            .coordinateSpace(name: "OCRWorkspaceSplit")
        }
        .ignoresSafeArea(.container, edges: .top)
        .background {
            Group {
                HiddenShortcut("c", modifiers: [.command, .shift]) {
                    if !controller.text.isEmpty && controller.phase != .recognizing { controller.copyText() }
                }
                if controller.showsPreview && controller.previewImage != nil {
                    HiddenShortcut("=", modifiers: .command) {
                        controller.zoom = controller.zoom.zoomIn(currentFitScale: fitScale)
                    }
                    HiddenShortcut("-", modifiers: .command) {
                        controller.zoom = controller.zoom.zoomOut(currentFitScale: fitScale)
                    }
                    HiddenShortcut("0", modifiers: .command) {
                        controller.zoom = .fit
                    }
                    HiddenShortcut("1", modifiers: .command) {
                        controller.zoom = .scale(1.0)
                    }
                }
            }
        }
        .onDisappear { controller.cancel() }
    }

    private func clampedPreviewWidth(totalWidth: CGFloat) -> CGFloat {
        let available = max(0, totalWidth - 1)
        let minPane = Design.Layout.ocrMinPaneWidth
        guard available > minPane * 2 else {
            return max(minPane, floor(available * controller.previewRatio))
        }
        let proposed = floor(available * controller.previewRatio)
        return min(available - minPane, max(minPane, proposed))
    }

    private func splitDivider(totalWidth: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
            Color.clear
                .frame(width: 7)
                .contentShape(Rectangle())
        }
        .frame(width: 1)
        .pointerStyle(.frameResize(position: .leading, directions: [.inward, .outward]))
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("OCRWorkspaceSplit"))
                .onChanged { value in
                    let available = max(1, totalWidth - 1)
                    let minPane = Design.Layout.ocrMinPaneWidth
                    let clampedX = available > minPane * 2
                        ? min(available - minPane, max(minPane, value.location.x))
                        : value.location.x
                    controller.previewRatio = clampedX / available
                }
        )
        .onTapGesture(count: 2) {
            withAnimation(Design.Animation.snappy) {
                controller.previewRatio = Design.Layout.ocrPreviewRatio
            }
        }
    }

    private var previewPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                zoomControlsCapsule
                sourceActionsCapsule
                WorkspaceIconButton(symbol: "sidebar.left", label: "收起原图", size: Design.Layout.capsuleHeight, iconSize: 13.5) {
                    withAnimation(Design.Animation.snappy) { controller.showsPreview = false }
                }
            }
            .padding(.leading, Design.Layout.trafficLightsClearance)
            .padding(.trailing, 10)
            .frame(height: Design.Layout.toolbarHeight)

            ZStack {
                if let nsImage = controller.previewImage {
                    LiveTextImageView(
                        image: nsImage,
                        imageID: controller.liveTextImageID,
                        analysis: controller.liveTextAnalysis?.platformAnalysis,
                        naturalSize: naturalImageSize,
                        magnification: currentScale,
                        minMagnification: ClipboardImageZoom.minScale,
                        maxMagnification: ClipboardImageZoom.maxScale,
                        onViewportSizeChange: { previewViewportSize = $0 },
                        onMagnificationChange: { controller.zoom = .scale(ClipboardImageZoom.clamped($0)) }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text(L("拖入或选择图片"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Button(L("截图识别")) { controller.recapture() }
                                .controlSize(.small)
                            Button(L("选择图片")) { controller.chooseImage() }
                                .controlSize(.small)
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(
                        RoundedRectangle(cornerRadius: Design.Radius.card)
                            .strokeBorder(
                                isDropTargeted ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.45),
                                style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [5, 4])
                            )
                            .padding(16)
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: Design.Radius.card)
                    .strokeBorder(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 2)
                    .padding(8)
                    .allowsHitTesting(false)
            )
            .onDrop(of: [.fileURL, .image, .png], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
            }
        }
    }

    private var zoomControlsCapsule: some View {
        let hasImage = controller.previewImage != nil
        let isFit = controller.zoom == .fit
        let isActual = !isFit && abs(currentScale - 1.0) < 0.01
        return Mac27GlassCapsule(spacing: 2, horizontalPadding: 4) {
            WorkspaceIconButton(
                symbol: "minus.magnifyingglass",
                label: "缩小",
                help: L("缩小") + " ⌘-",
                size: 24,
                iconSize: 11.5,
                disabled: !hasImage || currentScale <= ClipboardImageZoom.minScale + 0.001
            ) {
                controller.zoom = controller.zoom.zoomOut(currentFitScale: fitScale)
            }
            Text("\(controller.zoom.displayPercentage(currentFitScale: fitScale))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(hasImage ? .secondary : .tertiary)
                .frame(minWidth: 34)
            WorkspaceIconButton(
                symbol: "plus.magnifyingglass",
                label: "放大",
                help: L("放大") + " ⌘=",
                size: 24,
                iconSize: 11.5,
                disabled: !hasImage || currentScale >= ClipboardImageZoom.maxScale - 0.001
            ) {
                controller.zoom = controller.zoom.zoomIn(currentFitScale: fitScale)
            }
            zoomModeButton(title: "1:1", active: hasImage && isActual, disabled: !hasImage, help: L("实际大小") + " ⌘1") {
                controller.zoom = .scale(1.0)
            }
            WorkspaceIconButton(
                symbol: "arrow.up.left.and.arrow.down.right",
                label: "适应",
                help: L("适应") + " ⌘0",
                tint: hasImage && isFit ? Color.accentColor : Color.secondary,
                size: 24,
                iconSize: 11.5,
                disabled: !hasImage
            ) {
                controller.zoom = .fit
            }
        }
    }

    private var sourceActionsCapsule: some View {
        Mac27GlassCapsule(spacing: 2, horizontalPadding: 4) {
            WorkspaceIconButton(symbol: "camera.viewfinder", label: "重新截图", size: 26, iconSize: 12.5) {
                controller.recapture()
            }
            WorkspaceIconButton(symbol: "photo.badge.plus", label: "导入图片", size: 26, iconSize: 12.5) {
                controller.chooseImage()
            }
        }
    }

    private func zoomModeButton(
        title: String,
        active: Bool,
        disabled: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(active ? Color.accentColor.opacity(0.16) : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .fixedSize()
        .help(help)
    }

    private var resultPane: some View {
        VStack(spacing: 0) {
            topControlRow
            textResultBody
            Divider()
            bottomActionFooter
        }
    }

    private var topControlRow: some View {
        Mac27ToolbarBar(leadingPadding: controller.showsPreview ? 16 : Design.Layout.trafficLightsClearance) {
            if !controller.showsPreview {
                WorkspaceIconButton(symbol: "sidebar.left", label: "展开原图", size: Design.Layout.capsuleHeight, iconSize: 13.5) {
                    withAnimation(Design.Animation.snappy) { controller.showsPreview = true }
                }
            }

            Mac27SegmentedControl(
                options: OCREngineChoice.allCases,
                selection: Binding(
                    get: { controller.selectedEngine },
                    set: { controller.selectEngine($0) }
                ),
                title: { L($0.title) }
            )

            if controller.selectedEngine == .ai {
                Mac27GlassCapsule(spacing: 4, horizontalPadding: 10) {
                    Menu {
                        ForEach(OCRAIPreset.allCases) { preset in
                            Button {
                                controller.selectPreset(preset)
                            } label: {
                                if controller.selectedPreset == preset {
                                    Label(L(preset.title), systemImage: "checkmark")
                                } else {
                                    Text(L(preset.title))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(L(controller.selectedPreset.title))
                                .font(.callout)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(height: 28)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(L("识别模式"))
                }
            }

            Spacer(minLength: 4)

            Mac27GlassCapsule(spacing: 2, horizontalPadding: 4) {
                WorkspaceIconButton(
                    symbol: "arrow.clockwise",
                    label: "重新识别",
                    help: L("重新识别") + " ⌘R",
                    disabled: controller.image == nil || controller.phase == .recognizing
                ) {
                    controller.recognize()
                }
                .keyboardShortcut("r", modifiers: .command)

                WorkspaceIconButton(symbol: "gearshape", label: "设置") {
                    controller.openSettings()
                }
            }
        }
    }

    private var textResultBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L("识别结果"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if controller.phase == .recognizing {
                    ProgressView().controlSize(.mini)
                    Text(L(controller.selectedEngine == .vision ? "正在本机识别文字…" : "正在通过 AI 识别…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if !controller.text.isEmpty {
                    Text(String(format: L("%d 字符"), controller.text.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            if case .failed(let message) = controller.phase {
                InlineWarningBanner(message: message) {
                    if controller.image != nil {
                        Button(L("重试")) { controller.recognize() }.controlSize(.small)
                    }
                    if controller.selectedEngine == .ai {
                        Button(L("前往设置")) { controller.openSettings() }.controlSize(.small)
                    }
                }
            }

            if !controller.notice.isEmpty {
                Text(L(controller.notice))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            TextEditor(text: $controller.text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .accessibilityLabel(L("识别结果"))
                .padding(.horizontal, -5)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomActionFooter: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                WorkspaceIconButton(
                    symbol: controller.speaking ? "stop.fill" : "speaker.wave.2",
                    label: controller.speaking ? "停止朗读" : "朗读",
                    disabled: controller.text.isEmpty && !controller.speaking
                ) {
                    controller.toggleSpeaking()
                }
                WorkspaceIconButton(
                    symbol: "text.alignleft",
                    label: "合并换行",
                    disabled: controller.text.isEmpty
                ) {
                    controller.applyMergeLineBreaks()
                }
                WorkspaceIconButton(
                    symbol: "xmark.circle",
                    label: "清空",
                    disabled: controller.text.isEmpty && controller.phase != .recognizing
                ) {
                    controller.clear()
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if controller.phase == .recognizing {
                    WorkspaceIconButton(symbol: "stop.circle", label: "取消") {
                        controller.cancel()
                    }
                }

                let canTranslate = !controller.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && controller.phase != .recognizing
                WorkspaceIconButton(
                    symbol: "translate",
                    label: "去翻译",
                    help: "去翻译",
                    size: 30,
                    iconSize: 13.5,
                    disabled: !canTranslate
                ) {
                    controller.sendToTranslation()
                }
                .background(Color.primary.opacity(0.06), in: Circle())

                CopyIconButton(
                    label: "复制",
                    help: L("复制") + " ⌘⇧C",
                    size: 30,
                    iconSize: 13.5,
                    prominent: true,
                    disabled: controller.text.isEmpty
                ) {
                    controller.copyText()
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        ImageDrop.handle(providers, onFileURL: controller.importImage(from:), onImageData: controller.importImageData)
    }
}
