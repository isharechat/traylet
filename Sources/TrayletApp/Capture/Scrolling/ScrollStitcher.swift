import CoreGraphics
import Foundation

/// Vertical scrolling screenshot stitcher supporting bidirectional stitching, explicit fixed bands,
/// dynamic sticky header/footer stripping, horizontal scrollbar masking, and minimum-error seam cuts.
struct ScrollStitcher: Sendable {
    let configuration: ScrollStitchConfiguration
    private(set) var progress = ScrollStitchProgress()

    private struct RowFingerprint: Equatable, Sendable {
        let meanLuma: Int
        let gradient: Int
        let hash64: UInt64
        let isBlank: Bool
    }

    private struct Segment: Sendable {
        let rowCount: Int
        var rgba: Data
    }

    private var frameWidth = 0
    private var frameHeight = 0
    private var rowBytes = 0
    private var activeXStart = 0
    private var activeXEnd = 0

    private var firstFrame: ScrollPixelBuffer?
    private var lastFrame: ScrollPixelBuffer?
    private var lastFingerprints: [RowFingerprint] = []

    /// Accumulated middle body segments in top-to-bottom visual order.
    /// For `.down`, new slices append at the end; for `.up`, new slices insert at index 0.
    private var bodySegments: [Segment] = []
    private var bodyRows = 0

    /// Sticky/fixed band buffers retained at most once at the extreme boundary.
    private var leadingStickyHeader: Data?
    private var leadingStickyHeaderRows = 0
    private var trailingStickyFooter: Data?
    private var trailingStickyFooterRows = 0

    private var detectedStickyTop = 0
    private var detectedStickyBottom = 0

    init(configuration: ScrollStitchConfiguration) throws {
        guard configuration.minimumOverlapRows > 0,
              configuration.fixedHeaderRows >= 0,
              configuration.fixedFooterRows >= 0,
              configuration.maximumOutputHeight.map({ $0 > 0 }) ?? true,
              configuration.maximumOutputPixels.map({ $0 > 0 }) ?? true,
              configuration.maximumWorkingBytes.map({ $0 > 0 }) ?? true else {
            throw ScrollStitchFailure.invalidConfiguration
        }
        self.configuration = configuration
    }

    mutating func append(_ frame: ScrollPixelBuffer) throws -> ScrollAppendResult {
        if firstFrame == nil {
            return try acceptFirstFrame(frame)
        }
        guard frame.width == frameWidth, frame.height == frameHeight else {
            throw ScrollStitchFailure.dimensionsChanged
        }

        try verifyExplicitFixedBands(frame)

        let currFingerprints = computeFingerprints(for: frame)
        let activeX = activeXStart..<activeXEnd

        if let lastFrame, isFrameDuplicate(previous: lastFrame, current: frame, activeX: activeX) {
            return .duplicate
        }

        let (topExclusion, bottomExclusion) = resolveBandExclusions(
            current: frame,
            currentFingerprints: currFingerprints,
            activeX: activeX
        )
        let activeHeight = frameHeight - topExclusion - bottomExclusion
        guard activeHeight > configuration.minimumOverlapRows else {
            throw ScrollStitchFailure.invalidConfiguration
        }

        guard let lastFrame else { throw ScrollStitchFailure.invalidFrame }

        let searchResult = try findOverlap(
            previous: lastFrame,
            prevFingerprints: lastFingerprints,
            current: frame,
            currFingerprints: currFingerprints,
            topExclusion: topExclusion,
            bottomExclusion: bottomExclusion,
            activeX: activeX
        )

        switch searchResult {
        case .matched(let overlap, let seamRowInOverlap, _):
            let newRows = activeHeight - overlap
            guard newRows > 0 else { return .duplicate }

            // Restore or update sticky bands before mutating body segments.
            syncStickyBands(current: frame, topExclusion: topExclusion, bottomExclusion: bottomExclusion)
            try checkBudgetsForAdding(newRows: newRows)

            switch configuration.direction {
            case .down:
                appendDownSlice(
                    from: frame,
                    topExclusion: topExclusion,
                    bottomExclusion: bottomExclusion,
                    overlap: overlap,
                    seamRowInOverlap: seamRowInOverlap
                )
            case .up:
                prependUpSlice(
                    from: frame,
                    topExclusion: topExclusion,
                    bottomExclusion: bottomExclusion,
                    overlap: overlap,
                    seamRowInOverlap: seamRowInOverlap
                )
            }

            self.lastFrame = frame
            self.lastFingerprints = currFingerprints
            progress.acceptedFrames += 1
            progress.detectedHeaderRows = topExclusion
            progress.detectedFooterRows = bottomExclusion
            updateProgressMetrics()
            return .accepted(newRows: newRows, overlapRows: overlap)

        case .transientRubberBand:
            return .duplicate

        case .noMatch:
            throw ScrollStitchFailure.noOverlap
        }
    }

    func image() throws -> ScrollPixelBuffer? {
        guard firstFrame != nil else { return nil }
        let totalRows = totalOutputRows
        guard totalRows > 0, frameWidth <= (Int.max / 4) / totalRows else {
            throw ScrollStitchFailure.outputLimit
        }
        if let maxH = configuration.maximumOutputHeight, totalRows > maxH {
            throw ScrollStitchFailure.outputLimit
        }
        if let maxP = configuration.maximumOutputPixels, Int64(frameWidth) * Int64(totalRows) > Int64(maxP) {
            throw ScrollStitchFailure.outputLimit
        }
        let outputBytes = totalRows * rowBytes
        if let maxBytes = configuration.maximumWorkingBytes,
           estimatedBytes(includingAssemblyBytes: outputBytes) > maxBytes {
            throw ScrollStitchFailure.memoryLimit
        }

        var assembled = Data(capacity: outputBytes)
        if let leadingStickyHeader, leadingStickyHeaderRows > 0 {
            assembled.append(leadingStickyHeader)
        }
        for segment in bodySegments {
            assembled.append(segment.rgba)
        }
        if let trailingStickyFooter, trailingStickyFooterRows > 0 {
            assembled.append(trailingStickyFooter)
        }
        return try ScrollPixelBuffer(width: frameWidth, height: totalRows, rgba: assembled)
    }

    /// Streams stored segments directly into a readable preview thumbnail without allocating the full stitched image.
    /// For very tall captures, preserves full preview width and renders the active stitched end so content stays legible.
    func makePreviewThumbnail(maxWidth: Int = 240, maxHeight: Int = 600) -> CGImage? {
        let totalRows = totalOutputRows
        guard frameWidth > 0, totalRows > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        let widthScale = min(1.0, Double(maxWidth) / Double(frameWidth))
        let fullScaledHeight = Double(totalRows) * widthScale
        let thumbW = max(1, Int((Double(frameWidth) * widthScale).rounded()))
        let thumbH = max(1, min(maxHeight, Int(fullScaledHeight.rounded())))

        // Show at least the latest visible portion if the full stitched height exceeds `maxHeight`.
        let visibleSourceRows: Int
        let sourceStartRow: Int
        if fullScaledHeight <= Double(maxHeight) {
            visibleSourceRows = totalRows
            sourceStartRow = 0
        } else {
            visibleSourceRows = max(1, Int((Double(maxHeight) / widthScale).rounded()))
            sourceStartRow = configuration.direction == .up ? 0 : max(0, totalRows - visibleSourceRows)
        }
        let sourceEndRow = min(totalRows, sourceStartRow + visibleSourceRows)
        let displayedRows = max(1, sourceEndRow - sourceStartRow)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: thumbW,
            height: thumbH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium

        var segmentsToDraw: [(rows: Int, data: Data)] = []
        if let leadingStickyHeader, leadingStickyHeaderRows > 0 {
            segmentsToDraw.append((leadingStickyHeaderRows, leadingStickyHeader))
        }
        for seg in bodySegments {
            segmentsToDraw.append((seg.rowCount, seg.rgba))
        }
        if let trailingStickyFooter, trailingStickyFooterRows > 0 {
            segmentsToDraw.append((trailingStickyFooterRows, trailingStickyFooter))
        }

        var segStartRow = 0
        for segment in segmentsToDraw {
            let segEndRow = segStartRow + segment.rows
            let overlapStart = max(segStartRow, sourceStartRow)
            let overlapEnd = min(segEndRow, sourceEndRow)
            if overlapEnd > overlapStart {
                let sliceStart = overlapStart - segStartRow
                let sliceCount = overlapEnd - overlapStart
                let sliceData = (sliceStart == 0 && sliceCount == segment.rows)
                    ? segment.data
                    : segment.data.subdata(in: (sliceStart * rowBytes)..<((sliceStart + sliceCount) * rowBytes))
                if let provider = CGDataProvider(data: sliceData as CFData),
                   let cgSlice = CGImage(
                       width: frameWidth,
                       height: sliceCount,
                       bitsPerComponent: 8,
                       bitsPerPixel: 32,
                       bytesPerRow: rowBytes,
                       space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider,
                       decode: nil,
                       shouldInterpolate: true,
                       intent: .defaultIntent
                   ) {
                    let relStart = overlapStart - sourceStartRow
                    let topY = Double(thumbH) * (1.0 - Double(relStart) / Double(displayedRows))
                    let bottomY = Double(thumbH) * (1.0 - Double(relStart + sliceCount) / Double(displayedRows))
                    let drawRect = CGRect(x: 0, y: bottomY, width: Double(thumbW), height: max(0.5, topY - bottomY))
                    context.draw(cgSlice, in: drawRect)
                }
            }
            segStartRow = segEndRow
        }
        return context.makeImage()
    }

    // MARK: - First Frame & Fixed Band Validation

    private mutating func acceptFirstFrame(_ frame: ScrollPixelBuffer) throws -> ScrollAppendResult {
        let fixedSum = configuration.fixedHeaderRows + configuration.fixedFooterRows
        guard fixedSum < frame.height - configuration.minimumOverlapRows else {
            throw ScrollStitchFailure.invalidConfiguration
        }
        if let maxH = configuration.maximumOutputHeight, frame.height > maxH {
            throw ScrollStitchFailure.invalidConfiguration
        }
        if let maxP = configuration.maximumOutputPixels, Int64(frame.width) * Int64(frame.height) > Int64(maxP) {
            throw ScrollStitchFailure.invalidConfiguration
        }
        if let maxBytes = configuration.maximumWorkingBytes, frame.rgba.count > maxBytes {
            throw ScrollStitchFailure.memoryLimit
        }

        frameWidth = frame.width
        frameHeight = frame.height
        rowBytes = frame.rowBytes
        if configuration.ignoreHorizontalMargins && frame.width >= 64 {
            let leftMargin = min(16, frame.width / 20)
            let rightMargin = min(28, max(16, frame.width / 16))
            if frame.width - leftMargin - rightMargin >= 24 {
                activeXStart = leftMargin
                activeXEnd = frame.width - rightMargin
            } else {
                activeXStart = 0
                activeXEnd = frame.width
            }
        } else {
            activeXStart = 0
            activeXEnd = frame.width
        }

        firstFrame = frame
        lastFrame = frame
        lastFingerprints = computeFingerprints(for: frame)

        let topRows = configuration.fixedHeaderRows
        let bottomRows = configuration.fixedFooterRows
        let middleRows = frame.height - topRows - bottomRows

        if topRows > 0 {
            leadingStickyHeader = sliceData(frame, rows: 0..<topRows)
            leadingStickyHeaderRows = topRows
        }
        if middleRows > 0 {
            bodySegments = [Segment(rowCount: middleRows, rgba: sliceData(frame, rows: topRows..<(frame.height - bottomRows)))]
            bodyRows = middleRows
        }
        if bottomRows > 0 {
            trailingStickyFooter = sliceData(frame, rows: (frame.height - bottomRows)..<frame.height)
            trailingStickyFooterRows = bottomRows
        }

        progress = ScrollStitchProgress(
            acceptedFrames: 1,
            width: frameWidth,
            height: totalOutputRows,
            estimatedWorkingBytes: estimatedBytes(includingAssemblyBytes: 0),
            detectedHeaderRows: topRows,
            detectedFooterRows: bottomRows
        )
        return .accepted(newRows: frame.height, overlapRows: 0)
    }

    private func verifyExplicitFixedBands(_ frame: ScrollPixelBuffer) throws {
        guard let firstFrame else { return }
        if configuration.fixedHeaderRows > 0 {
            let count = configuration.fixedHeaderRows * rowBytes
            if frame.rgba.prefix(count) != firstFrame.rgba.prefix(count) {
                throw ScrollStitchFailure.fixedBandsChanged
            }
        }
        if configuration.fixedFooterRows > 0 {
            let count = configuration.fixedFooterRows * rowBytes
            if frame.rgba.suffix(count) != firstFrame.rgba.suffix(count) {
                throw ScrollStitchFailure.fixedBandsChanged
            }
        }
    }

    // MARK: - Sticky Band Detection

    private mutating func resolveBandExclusions(
        current: ScrollPixelBuffer,
        currentFingerprints: [RowFingerprint],
        activeX: Range<Int>
    ) -> (top: Int, bottom: Int) {
        if configuration.fixedHeaderRows > 0 || configuration.fixedFooterRows > 0 || !configuration.detectStickyBands {
            return (configuration.fixedHeaderRows, configuration.fixedFooterRows)
        }
        guard let lastFrame else { return (0, 0) }
        let maxSticky = max(0, min(frameHeight / 3, frameHeight - configuration.minimumOverlapRows - 8))
        guard maxSticky >= 4 else { return (0, 0) }

        var topMatched = 0
        var topHasTexture = false
        for y in 0..<maxSticky {
            if rowMAE(previous: lastFrame, prevRow: y, current: current, currRow: y, activeX: activeX) <= 1.2 {
                topMatched = y + 1
                if !currentFingerprints[y].isBlank { topHasTexture = true }
            } else {
                break
            }
        }
        let candidateTop = (topMatched >= 4 && topHasTexture && topMatched < maxSticky) ? topMatched : 0

        var bottomMatched = 0
        var bottomHasTexture = false
        let bottomLimit = frameHeight - candidateTop - configuration.minimumOverlapRows - 4
        if bottomLimit >= 4 {
            let maxBottom = min(maxSticky, bottomLimit)
            for offset in 0..<maxBottom {
                let y = frameHeight - 1 - offset
                if rowMAE(previous: lastFrame, prevRow: y, current: current, currRow: y, activeX: activeX) <= 1.2 {
                    bottomMatched = offset + 1
                    if !currentFingerprints[y].isBlank { bottomHasTexture = true }
                } else {
                    break
                }
            }
        }
        let candidateBottom = (bottomMatched >= 4 && bottomHasTexture && bottomMatched < maxSticky) ? bottomMatched : 0

        detectedStickyTop = candidateTop
        detectedStickyBottom = candidateBottom
        return (detectedStickyTop, detectedStickyBottom)
    }

    private mutating func syncStickyBands(current: ScrollPixelBuffer, topExclusion: Int, bottomExclusion: Int) {
        if configuration.direction == .down && configuration.fixedFooterRows == 0 {
            if bottomExclusion > trailingStickyFooterRows {
                let delta = bottomExclusion - trailingStickyFooterRows
                if bodyRows > delta {
                    trimTrailingBodyRows(delta)
                    trailingStickyFooter = sliceData(current, rows: (frameHeight - bottomExclusion)..<frameHeight)
                    trailingStickyFooterRows = bottomExclusion
                }
            } else if bottomExclusion == 0 && trailingStickyFooterRows > 0, let restored = trailingStickyFooter {
                bodySegments.append(Segment(rowCount: trailingStickyFooterRows, rgba: restored))
                bodyRows += trailingStickyFooterRows
                trailingStickyFooter = nil
                trailingStickyFooterRows = 0
            } else if bottomExclusion > 0 {
                trailingStickyFooter = sliceData(current, rows: (frameHeight - bottomExclusion)..<frameHeight)
                trailingStickyFooterRows = bottomExclusion
            }
        } else if configuration.direction == .up && configuration.fixedHeaderRows == 0 {
            if topExclusion > leadingStickyHeaderRows {
                let delta = topExclusion - leadingStickyHeaderRows
                if bodyRows > delta {
                    trimLeadingBodyRows(delta)
                    leadingStickyHeader = sliceData(current, rows: 0..<topExclusion)
                    leadingStickyHeaderRows = topExclusion
                }
            } else if topExclusion == 0 && leadingStickyHeaderRows > 0, let restored = leadingStickyHeader {
                bodySegments.insert(Segment(rowCount: leadingStickyHeaderRows, rgba: restored), at: 0)
                bodyRows += leadingStickyHeaderRows
                leadingStickyHeader = nil
                leadingStickyHeaderRows = 0
            } else if topExclusion > 0 {
                leadingStickyHeader = sliceData(current, rows: 0..<topExclusion)
                leadingStickyHeaderRows = topExclusion
            }
        }
    }

    // MARK: - Overlap Search

    private enum OverlapSearchResult {
        case matched(overlap: Int, seamRowInOverlap: Int, mae: Double)
        case transientRubberBand
        case noMatch
    }

    private func findOverlap(
        previous: ScrollPixelBuffer,
        prevFingerprints: [RowFingerprint],
        current: ScrollPixelBuffer,
        currFingerprints: [RowFingerprint],
        topExclusion: Int,
        bottomExclusion: Int,
        activeX: Range<Int>
    ) throws -> OverlapSearchResult {
        let activeHeight = frameHeight - topExclusion - bottomExclusion
        let minOverlap = configuration.minimumOverlapRows
        let maxOverlap = activeHeight - 1
        guard minOverlap <= maxOverlap else { return .noMatch }

        let useFullScan = activeHeight <= 180 || frameWidth <= 48

        var candidateScores: [(overlap: Int, score: Double)] = []
        candidateScores.reserveCapacity(maxOverlap - minOverlap + 1)

        for overlap in minOverlap...maxOverlap {
            let score = fingerprintDistance(
                prevFingerprints: prevFingerprints,
                currFingerprints: currFingerprints,
                topExclusion: topExclusion,
                activeHeight: activeHeight,
                overlap: overlap,
                direction: configuration.direction
            )
            candidateScores.append((overlap, score))
        }

        var candidatesToVerify = Set<Int>()
        if useFullScan {
            for overlap in minOverlap...maxOverlap { candidatesToVerify.insert(overlap) }
        } else {
            let sorted = candidateScores.sorted { $0.score < $1.score }
            let topCount = min(16, sorted.count)
            for item in sorted.prefix(topCount) {
                for delta in -2...2 {
                    let k = item.overlap + delta
                    if k >= minOverlap && k <= maxOverlap {
                        candidatesToVerify.insert(k)
                    }
                }
            }
        }

        struct CandidateMatch {
            let overlap: Int
            let mae: Double
            let hasTexture: Bool
        }

        var verified: [CandidateMatch] = []
        verified.reserveCapacity(candidatesToVerify.count)

        for overlap in candidatesToVerify {
            let mae = overlapMAE(
                previous: previous,
                prevFingerprints: prevFingerprints,
                current: current,
                currFingerprints: currFingerprints,
                topExclusion: topExclusion,
                activeHeight: activeHeight,
                overlap: overlap,
                activeX: activeX
            )
            let textured = overlapHasTexture(
                fingerprints: currFingerprints,
                topExclusion: topExclusion,
                activeHeight: activeHeight,
                overlap: overlap,
                direction: configuration.direction
            )
            verified.append(CandidateMatch(overlap: overlap, mae: mae, hasTexture: textured))
        }

        let matchThreshold = frameWidth <= 32 ? 2.5 : 6.0
        let validMatches = verified.filter { $0.mae <= matchThreshold }

        // Textured matches take strict priority over blank-only overlap matches so large whitespace margins never trigger false ambiguities.
        let anyTexturedValid = validMatches.contains { $0.hasTexture }
        let pool = anyTexturedValid ? validMatches.filter { $0.hasTexture } : validMatches

        let sortedPool = pool.sorted { lhs, rhs in
            if abs(lhs.mae - rhs.mae) < 0.0001 {
                return lhs.overlap > rhs.overlap
            }
            return lhs.mae < rhs.mae
        }

        guard let best = sortedPool.first else {
            if configuration.fixedHeaderRows == 0 && configuration.fixedFooterRows == 0,
               isRubberBandBounce(
                   previous: previous,
                   current: current,
                   topExclusion: topExclusion,
                   activeHeight: activeHeight,
                   activeX: activeX
               ) {
                return .transientRubberBand
            }
            return .noMatch
        }

        // Ambiguity check: reject strictly periodic / repeating patterns or wholly featureless frames.
        let distantMatches = sortedPool.filter { abs($0.overlap - best.overlap) > 4 }
        if let second = distantMatches.first {
            let ambiguityGap = max(0.8, best.mae * 0.35)
            let isNearlyIdentical = second.mae <= best.mae + ambiguityGap && second.mae <= 3.5
            if isNearlyIdentical && (!best.hasTexture || second.mae <= 1.2) {
                throw ScrollStitchFailure.ambiguousOverlap
            }
        }

        let seamRow = chooseSeamRow(
            previous: previous,
            current: current,
            topExclusion: topExclusion,
            activeHeight: activeHeight,
            overlap: best.overlap,
            activeX: activeX
        )
        return .matched(overlap: best.overlap, seamRowInOverlap: seamRow, mae: best.mae)
    }

    private func fingerprintDistance(
        prevFingerprints: [RowFingerprint],
        currFingerprints: [RowFingerprint],
        topExclusion: Int,
        activeHeight: Int,
        overlap: Int,
        direction: ScrollDirection
    ) -> Double {
        let prevStart: Int
        let currStart: Int
        switch direction {
        case .down:
            prevStart = topExclusion + (activeHeight - overlap)
            currStart = topExclusion
        case .up:
            prevStart = topExclusion
            currStart = topExclusion + (activeHeight - overlap)
        }

        let step = max(1, overlap / 28)
        var total = 0.0
        var count = 0
        var texturedCount = 0

        var r = 0
        while r < overlap {
            let p = prevFingerprints[prevStart + r]
            let c = currFingerprints[currStart + r]
            let lumaDiff = Double(abs(p.meanLuma - c.meanLuma))
            let gradDiff = Double(abs(p.gradient - c.gradient)) * 0.25
            let hashDiff = Double((p.hash64 ^ c.hash64).nonzeroBitCount) * 2.5
            let weight = (!p.isBlank || !c.isBlank) ? 2.0 : 0.4
            if !p.isBlank || !c.isBlank { texturedCount += 1 }
            total += (lumaDiff + gradDiff + hashDiff) * weight
            count += 1
            r += step
        }

        guard count > 0 else { return .greatestFiniteMagnitude }
        let blankPenalty = texturedCount == 0 ? 12.0 : 0.0
        return (total / Double(count)) + blankPenalty
    }

    private func overlapMAE(
        previous: ScrollPixelBuffer,
        prevFingerprints: [RowFingerprint],
        current: ScrollPixelBuffer,
        currFingerprints: [RowFingerprint],
        topExclusion: Int,
        activeHeight: Int,
        overlap: Int,
        activeX: Range<Int>
    ) -> Double {
        let prevStart: Int
        let currStart: Int
        switch configuration.direction {
        case .down:
            prevStart = topExclusion + (activeHeight - overlap)
            currStart = topExclusion
        case .up:
            prevStart = topExclusion
            currStart = topExclusion + (activeHeight - overlap)
        }

        var rowsToSample: [Int] = []
        if overlap <= 96 {
            rowsToSample = Array(0..<overlap)
        } else {
            var textured: [Int] = []
            for r in 0..<overlap where !prevFingerprints[prevStart + r].isBlank || !currFingerprints[currStart + r].isBlank {
                textured.append(r)
            }
            if textured.count >= 12 {
                let strideVal = max(1, textured.count / 48)
                for idx in Swift.stride(from: 0, to: textured.count, by: strideVal) {
                    rowsToSample.append(textured[idx])
                }
            } else {
                let strideVal = max(1, overlap / 64)
                for r in Swift.stride(from: 0, to: overlap, by: strideVal) {
                    rowsToSample.append(r)
                }
            }
        }

        guard !rowsToSample.isEmpty else { return .greatestFiniteMagnitude }
        var totalMAE = 0.0
        for r in rowsToSample {
            totalMAE += rowMAE(
                previous: previous,
                prevRow: prevStart + r,
                current: current,
                currRow: currStart + r,
                activeX: activeX
            )
        }
        return totalMAE / Double(rowsToSample.count)
    }

    private func overlapHasTexture(
        fingerprints: [RowFingerprint],
        topExclusion: Int,
        activeHeight: Int,
        overlap: Int,
        direction: ScrollDirection
    ) -> Bool {
        let start = direction == .down ? topExclusion : topExclusion + (activeHeight - overlap)
        var nonBlank = 0
        for r in 0..<overlap {
            if !fingerprints[start + r].isBlank {
                nonBlank += 1
                if nonBlank >= 2 { return true }
            }
        }
        return false
    }

    private func isRubberBandBounce(
        previous: ScrollPixelBuffer,
        current: ScrollPixelBuffer,
        topExclusion: Int,
        activeHeight: Int,
        activeX: Range<Int>
    ) -> Bool {
        let maxShift = min(24, max(0, activeHeight - configuration.minimumOverlapRows - 1))
        guard maxShift >= 1 else { return false }
        for shift in 1...maxShift {
            let overlap = activeHeight - shift
            let prevStart = configuration.direction == .down ? topExclusion : topExclusion + shift
            let currStart = configuration.direction == .down ? topExclusion + shift : topExclusion
            var sum = 0.0
            let step = max(1, overlap / 24)
            var count = 0
            for r in Swift.stride(from: 0, to: overlap, by: step) {
                sum += rowMAE(previous: previous, prevRow: prevStart + r, current: current, currRow: currStart + r, activeX: activeX)
                count += 1
            }
            if count > 0, (sum / Double(count)) <= 3.0 {
                return true
            }
        }
        return false
    }

    private func chooseSeamRow(
        previous: ScrollPixelBuffer,
        current: ScrollPixelBuffer,
        topExclusion: Int,
        activeHeight: Int,
        overlap: Int,
        activeX: Range<Int>
    ) -> Int {
        switch configuration.direction {
        case .down:
            let prevStart = topExclusion + (activeHeight - overlap)
            let currStart = topExclusion
            guard overlap >= 6 else { return overlap }
            let boundaryError = rowMAE(
                previous: previous,
                prevRow: prevStart + overlap - 1,
                current: current,
                currRow: currStart + overlap - 1,
                activeX: activeX
            )
            if boundaryError <= 0.3 { return overlap }

            let searchStart = overlap / 3
            var bestRow = overlap
            var bestErr = boundaryError
            for r in searchStart..<overlap {
                let err = rowMAE(previous: previous, prevRow: prevStart + r, current: current, currRow: currStart + r, activeX: activeX)
                if err < bestErr {
                    bestErr = err
                    bestRow = r
                }
            }
            return bestRow
        case .up:
            let prevStart = topExclusion
            let currStart = topExclusion + (activeHeight - overlap)
            guard overlap >= 6 else { return 0 }
            let boundaryError = rowMAE(
                previous: previous,
                prevRow: prevStart,
                current: current,
                currRow: currStart,
                activeX: activeX
            )
            if boundaryError <= 0.3 { return 0 }

            let searchEnd = (overlap * 2) / 3
            var bestRow = 0
            var bestErr = boundaryError
            for r in 1...max(1, searchEnd) {
                let err = rowMAE(previous: previous, prevRow: prevStart + r, current: current, currRow: currStart + r, activeX: activeX)
                if err < bestErr {
                    bestErr = err
                    bestRow = r
                }
            }
            return bestRow
        }
    }

    // MARK: - Segment Mutation

    private mutating func appendDownSlice(
        from frame: ScrollPixelBuffer,
        topExclusion: Int,
        bottomExclusion: Int,
        overlap: Int,
        seamRowInOverlap: Int
    ) {
        let activeEndRow = frameHeight - bottomExclusion
        let currNewStart = topExclusion + seamRowInOverlap
        let rowsToTrimFromBodyTail = overlap - seamRowInOverlap
        if rowsToTrimFromBodyTail > 0 {
            trimTrailingBodyRows(rowsToTrimFromBodyTail)
        }
        let addedCount = activeEndRow - currNewStart
        if addedCount > 0 {
            let slice = sliceData(frame, rows: currNewStart..<activeEndRow)
            bodySegments.append(Segment(rowCount: addedCount, rgba: slice))
            bodyRows += addedCount
        }
    }

    private mutating func prependUpSlice(
        from frame: ScrollPixelBuffer,
        topExclusion: Int,
        bottomExclusion: Int,
        overlap: Int,
        seamRowInOverlap: Int
    ) {
        let activeHeight = frameHeight - topExclusion - bottomExclusion
        let newRows = activeHeight - overlap
        let currEndRow = topExclusion + newRows + seamRowInOverlap
        if seamRowInOverlap > 0 {
            trimLeadingBodyRows(seamRowInOverlap)
        }
        let addedCount = currEndRow - topExclusion
        if addedCount > 0 {
            let slice = sliceData(frame, rows: topExclusion..<currEndRow)
            bodySegments.insert(Segment(rowCount: addedCount, rgba: slice), at: 0)
            bodyRows += addedCount
        }
    }

    private mutating func trimTrailingBodyRows(_ count: Int) {
        var remaining = count
        while remaining > 0, var last = bodySegments.popLast() {
            if last.rowCount <= remaining {
                remaining -= last.rowCount
                bodyRows -= last.rowCount
            } else {
                let keepRows = last.rowCount - remaining
                last.rgba = last.rgba.prefix(keepRows * rowBytes)
                bodySegments.append(Segment(rowCount: keepRows, rgba: last.rgba))
                bodyRows -= remaining
                remaining = 0
            }
        }
    }

    private mutating func trimLeadingBodyRows(_ count: Int) {
        var remaining = count
        while remaining > 0, !bodySegments.isEmpty {
            var first = bodySegments.removeFirst()
            if first.rowCount <= remaining {
                remaining -= first.rowCount
                bodyRows -= first.rowCount
            } else {
                let keepRows = first.rowCount - remaining
                first.rgba = first.rgba.suffix(keepRows * rowBytes)
                bodySegments.insert(Segment(rowCount: keepRows, rgba: first.rgba), at: 0)
                bodyRows -= remaining
                remaining = 0
            }
        }
    }

    // MARK: - Pixel Helpers & Fingerprints

    private func computeFingerprints(for buffer: ScrollPixelBuffer) -> [RowFingerprint] {
        let startX = activeXStart
        let endX = activeXEnd
        let span = max(1, endX - startX)
        let xStep = span > 320 ? 2 : 1
        var result: [RowFingerprint] = []
        result.reserveCapacity(buffer.height)

        buffer.rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<buffer.height {
                let rowOffset = y * rowBytes
                var lumaSum = 0
                var gradSum = 0
                var sampleCount = 0
                var prevR = 0, prevG = 0, prevB = 0
                var minR = 255, maxR = 0, minG = 255, maxG = 0, minB = 255, maxB = 0
                var b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6 = 0, b7 = 0
                var c0 = 0, c1 = 0, c2 = 0, c3 = 0, c4 = 0, c5 = 0, c6 = 0, c7 = 0

                var x = startX
                while x < endX {
                    let px = rowOffset + x * 4
                    let r = Int(base[px])
                    let g = Int(base[px + 1])
                    let b = Int(base[px + 2])
                    let luma = (r * 77 + g * 150 + b * 29) >> 8
                    lumaSum += luma
                    if r < minR { minR = r }; if r > maxR { maxR = r }
                    if g < minG { minG = g }; if g > maxG { maxG = g }
                    if b < minB { minB = b }; if b > maxB { maxB = b }
                    if sampleCount > 0 {
                        gradSum += max(abs(r - prevR), max(abs(g - prevG), abs(b - prevB)))
                    }
                    prevR = r; prevG = g; prevB = b
                    let bucket = min(7, ((x - startX) * 8) / span)
                    switch bucket {
                    case 0: b0 += luma; c0 += 1
                    case 1: b1 += luma; c1 += 1
                    case 2: b2 += luma; c2 += 1
                    case 3: b3 += luma; c3 += 1
                    case 4: b4 += luma; c4 += 1
                    case 5: b5 += luma; c5 += 1
                    case 6: b6 += luma; c6 += 1
                    default: b7 += luma; c7 += 1
                    }
                    sampleCount += 1
                    x += xStep
                }

                let mean = sampleCount > 0 ? lumaSum / sampleCount : 0
                let avgGrad = sampleCount > 1 ? gradSum / (sampleCount - 1) : 0
                let rgbSpan = max(maxR - minR, max(maxG - minG, maxB - minB))
                var hash: UInt64 = 0
                let bMeans = [
                    c0 > 0 ? b0 / c0 : mean, c1 > 0 ? b1 / c1 : mean,
                    c2 > 0 ? b2 / c2 : mean, c3 > 0 ? b3 / c3 : mean,
                    c4 > 0 ? b4 / c4 : mean, c5 > 0 ? b5 / c5 : mean,
                    c6 > 0 ? b6 / c6 : mean, c7 > 0 ? b7 / c7 : mean
                ]
                for idx in 0..<8 {
                    let quantized = UInt64(clamping: bMeans[idx] >> 3) & 0x1F
                    hash |= quantized << UInt64(idx * 5)
                    if bMeans[idx] >= mean {
                        hash |= UInt64(1) << UInt64(40 + idx)
                    }
                }
                let isBlank = avgGrad < 2 && rgbSpan < 8
                result.append(RowFingerprint(meanLuma: mean, gradient: avgGrad, hash64: hash, isBlank: isBlank))
            }
        }
        return result
    }

    private func isFrameDuplicate(previous: ScrollPixelBuffer, current: ScrollPixelBuffer, activeX: Range<Int>) -> Bool {
        let stepY = max(1, frameHeight / 48)
        var total = 0.0
        var count = 0
        var maxRowError = 0.0
        var y = 0
        while y < frameHeight {
            let err = rowMAE(previous: previous, prevRow: y, current: current, currRow: y, activeX: activeX)
            total += err
            if err > maxRowError { maxRowError = err }
            count += 1
            y += stepY
        }
        guard count > 0 else { return false }
        let avg = total / Double(count)
        return avg <= 0.6 && maxRowError <= 4.0
    }

    private func rowMAE(
        previous: ScrollPixelBuffer,
        prevRow: Int,
        current: ScrollPixelBuffer,
        currRow: Int,
        activeX: Range<Int>
    ) -> Double {
        let startX = activeX.lowerBound
        let endX = activeX.upperBound
        let span = endX - startX
        let xStep = span > 240 ? 2 : 1
        var diffSum = 0
        var samples = 0
        previous.rgba.withUnsafeBytes { prevRaw in
            current.rgba.withUnsafeBytes { currRaw in
                guard let pBase = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let cBase = currRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let pOff = prevRow * rowBytes
                let cOff = currRow * rowBytes
                var x = startX
                while x < endX {
                    let pIdx = pOff + x * 4
                    let cIdx = cOff + x * 4
                    diffSum += abs(Int(pBase[pIdx]) - Int(cBase[cIdx]))
                    diffSum += abs(Int(pBase[pIdx + 1]) - Int(cBase[cIdx + 1]))
                    diffSum += abs(Int(pBase[pIdx + 2]) - Int(cBase[cIdx + 2]))
                    samples += 3
                    x += xStep
                }
            }
        }
        return samples > 0 ? Double(diffSum) / Double(samples) : 255.0
    }

    private func sliceData(_ buffer: ScrollPixelBuffer, rows: Range<Int>) -> Data {
        let lower = rows.lowerBound * rowBytes
        let upper = rows.upperBound * rowBytes
        return buffer.rgba.subdata(in: lower..<upper)
    }

    // MARK: - Budgets & Progress

    private var totalOutputRows: Int {
        leadingStickyHeaderRows + bodyRows + trailingStickyFooterRows
    }

    private func estimatedBytes(includingAssemblyBytes assemblyBytes: Int) -> Int {
        let storedSegmentBytes = bodySegments.reduce(0) { $0 + $1.rgba.count }
        let stickyBytes = (leadingStickyHeader?.count ?? 0) + (trailingStickyFooter?.count ?? 0)
        let referenceBytes = progress.acceptedFrames > 1 ? (lastFrame?.rgba.count ?? 0) : 0
        return storedSegmentBytes + stickyBytes + referenceBytes + assemblyBytes
    }

    private func checkBudgetsForAdding(newRows: Int) throws {
        let projectedHeight = totalOutputRows + newRows
        guard projectedHeight > 0, frameWidth <= (Int.max / 4) / projectedHeight else {
            throw ScrollStitchFailure.outputLimit
        }
        if let maxH = configuration.maximumOutputHeight, projectedHeight > maxH {
            throw ScrollStitchFailure.outputLimit
        }
        if let maxP = configuration.maximumOutputPixels, Int64(frameWidth) * Int64(projectedHeight) > Int64(maxP) {
            throw ScrollStitchFailure.outputLimit
        }
        if let maxBytes = configuration.maximumWorkingBytes,
           estimatedBytes(includingAssemblyBytes: newRows * rowBytes) > maxBytes {
            throw ScrollStitchFailure.memoryLimit
        }
    }

    private mutating func updateProgressMetrics() {
        progress.width = frameWidth
        progress.height = totalOutputRows
        progress.estimatedWorkingBytes = estimatedBytes(includingAssemblyBytes: 0)
    }
}
