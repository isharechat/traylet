import AppKit

/// Fixed window geometry. Image coordinates retain their aspect; narrow images use a letterboxed viewport.
@MainActor struct ImportedImagePresentation {
    let canvasSize: CGSize
    let contentSize: CGSize

    init?(imageSize:CGSize,availableFrame:CGRect) {
        guard [imageSize.width,imageSize.height,availableFrame.minX,availableFrame.minY,availableFrame.width,availableFrame.height].allSatisfy(\.isFinite),
              imageSize.width > 0, imageSize.height > 0 else { return nil }
        let chrome = NSWindow.frameRect(forContentRect:CGRect(x:0,y:0,width:180,height:160),styleMask:[.titled,.closable]).height - 160
        guard availableFrame.width >= 180, availableFrame.height >= 160 + chrome else { return nil }
        let marginX = min(16,max(0,(availableFrame.width-180)/2))
        let marginY = min(16,max(0,(availableFrame.height-160-chrome)/2))
        let maximum = CGSize(width:min(1100,availableFrame.width-2*marginX),height:min(760,availableFrame.height-2*marginY-chrome))
        let ratio = min(1,min(maximum.width/imageSize.width,maximum.height/imageSize.height))
        canvasSize = CGSize(width:imageSize.width*ratio,height:imageSize.height*ratio)
        contentSize = CGSize(width:max(180,canvasSize.width),height:max(160,canvasSize.height))
    }
}

/// Window geometry for long scrolling captures: preserves 1:1 logical point dimensions on the canvas
/// so annotation stroke/font sizes match standard captures, while opening a comfortable scrollable window.
@MainActor struct TallImagePresentation {
    let canvasSize: CGSize
    let contentSize: CGSize
    let viewportFitRect: CGRect

    init?(pixelSize: CGSize, backingScaleFactor: CGFloat, availableFrame: CGRect) {
        let scale = backingScaleFactor > 0 && backingScaleFactor.isFinite ? backingScaleFactor : 1
        guard [pixelSize.width, pixelSize.height, availableFrame.minX, availableFrame.minY, availableFrame.width, availableFrame.height].allSatisfy(\.isFinite),
              pixelSize.width > 0, pixelSize.height > 0 else { return nil }
        let chrome = NSWindow.frameRect(forContentRect: CGRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled, .closable, .resizable]).height - 240
        guard availableFrame.width >= 260, availableFrame.height >= 240 + chrome else { return nil }

        let logicalWidth = pixelSize.width / scale
        let logicalHeight = pixelSize.height / scale
        canvasSize = CGSize(width: logicalWidth, height: logicalHeight)

        let marginX = min(24, max(0, (availableFrame.width - 260) / 2))
        let marginY = min(24, max(0, (availableFrame.height - 240 - chrome) / 2))
        let maxW = max(260, min(1240, availableFrame.width - 2 * marginX))
        let maxH = max(240, availableFrame.height - 2 * marginY - chrome)

        let desiredW = min(maxW, max(540, logicalWidth + 80))
        let desiredH = min(maxH, max(480, min(860, logicalHeight + 120)))
        contentSize = CGSize(width: desiredW, height: desiredH)

        let padX: CGFloat = 20
        let topPad: CGFloat = 16
        let bottomReserve: CGFloat = 74 // Room for the floating 40pt toolbar at the bottom.
        viewportFitRect = CGRect(
            x: padX,
            y: topPad,
            width: max(1, desiredW - padX * 2),
            height: max(1, desiredH - topPad - bottomReserve)
        )
    }
}
