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
    private var leadingStickyHeader: Segment?
    private var trailingStickyFooter: Segment?

    private var orderedSegments: [Segment] {
        var result: [Segment] = []
        result.reserveCapacity(bodySegments.count + 2)
        if let leadingStickyHeader, leadingStickyHeader.rowCount > 0 { result.append(leadingStickyHeader) }
        result.append(contentsOf: bodySegments)
        if let trailingStickyFooter, trailingStickyFooter.rowCount > 0 { result.append(trailingStickyFooter) }
        return result
    }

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

        if let lastFrame, isFrameDuplicate(previous: lastFrame, current: frame) {
            return .duplicate
        }

        let currFingerprints = computeFingerprints(for: frame)

        let (topExclusion, bottomExclusion) = resolveBandExclusions(
            current: frame,
            currentFingerprints: currFingerprints
        )
        let activeHeight = frameHeight - topExclusion - bottomExclusion
        guard activeHeight > configuration.minimumOverlapRows else {
            throw ScrollStitchFailure.invalidConfiguration
        }

        guard let lastFrame else { throw ScrollStitchFailure.invalidFrame }
        let xRange = resolveEffectiveXRange(
            previous: lastFrame,
            current: frame,
            topExclusion: topExclusion,
            bottomExclusion: bottomExclusion
        )

        let searchResult = try findOverlap(
            previous: lastFrame,
            prevFingerprints: lastFingerprints,
            current: frame,
            currFingerprints: currFingerprints,
            topExclusion: topExclusion,
            bottomExclusion: bottomExclusion,
            xRange: xRange
        )

        switch searchResult {
        case .matched(let overlap, let seamRowInOverlap):
            let newRows = activeHeight - overlap
            guard newRows > 0 else { return .duplicate }

            // Restore or update sticky bands before mutating body segments.
            syncStickyBands(current: frame, topExclusion: topExclusion, bottomExclusion: bottomExclusion)
            try checkBudgets(projectedHeight: totalOutputRows + newRows, extraRows: newRows)

            applySlice(
                from: frame,
                topExclusion: topExclusion,
                bottomExclusion: bottomExclusion,
                overlap: overlap,
                seamRowInOverlap: seamRowInOverlap
            )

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
        try checkBudgets(projectedHeight: totalRows, extraRows: totalRows)
        let outputBytes = totalRows * rowBytes

        var assembled = Data(capacity: outputBytes)
        for segment in orderedSegments {
            assembled.append(segment.rgba)
        }
        return try ScrollPixelBuffer(width: frameWidth, height: totalRows, rgba: assembled)
    }

    /// Streams stored segments directly into a readable preview thumbnail without allocating the full stitched image.
    /// For very tall captures, preserves full preview width and renders the active stitched end so content stays legible.
    func makePreviewThumbnail(maxWidth: Int = 160, maxHeight: Int = 204) -> CGImage? {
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

        var segStartRow = 0
        for segment in orderedSegments {
            let segEndRow = segStartRow + segment.rowCount
            if segEndRow > sourceStartRow && segStartRow < sourceEndRow {
                if let cgSlice = ScrollPixelBuffer.makeCGImage(rgba: segment.rgba, width: frameWidth, height: segment.rowCount, colorSpace: colorSpace) {
                    let relStart = segStartRow - sourceStartRow
                    let topY = Double(thumbH) * (1.0 - Double(relStart) / Double(displayedRows))
                    let bottomY = Double(thumbH) * (1.0 - Double(relStart + segment.rowCount) / Double(displayedRows))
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
            leadingStickyHeader = Segment(rowCount: topRows, rgba: sliceData(frame, rows: 0..<topRows))
        }
        if middleRows > 0 {
            bodySegments = [Segment(rowCount: middleRows, rgba: sliceData(frame, rows: topRows..<(frame.height - bottomRows)))]
            bodyRows = middleRows
        }
        if bottomRows > 0 {
            trailingStickyFooter = Segment(rowCount: bottomRows, rgba: sliceData(frame, rows: (frame.height - bottomRows)..<frame.height))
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

    private func resolveBandExclusions(
        current: ScrollPixelBuffer,
        currentFingerprints: [RowFingerprint]
    ) -> (top: Int, bottom: Int) {
        if configuration.fixedHeaderRows > 0 || configuration.fixedFooterRows > 0 || !configuration.detectStickyBands {
            return (configuration.fixedHeaderRows, configuration.fixedFooterRows)
        }
        guard let lastFrame else { return (0, 0) }
        let maxSticky = max(0, min(frameHeight / 3, frameHeight - configuration.minimumOverlapRows - 8))
        guard maxSticky >= 4 else { return (0, 0) }

        func stickyBandRows(limit: Int, rowAt: (Int) -> Int) -> Int {
            guard limit >= 4 else { return 0 }
            var matched = 0
            var hasTexture = false
            for idx in 0..<min(maxSticky, limit) {
                let y = rowAt(idx)
                guard rowMAE(previous: lastFrame, prevRow: y, current: current, currRow: y) <= 1.2 else { break }
                matched = idx + 1
                if !currentFingerprints[y].isBlank { hasTexture = true }
            }
            return (matched >= 4 && hasTexture && matched < maxSticky) ? matched : 0
        }

        let candidateTop = stickyBandRows(limit: maxSticky) { $0 }
        let bottomLimit = frameHeight - candidateTop - configuration.minimumOverlapRows - 4
        let candidateBottom = stickyBandRows(limit: bottomLimit) { frameHeight - 1 - $0 }
        return (candidateTop, candidateBottom)
    }

    private mutating func syncStickyBands(current: ScrollPixelBuffer, topExclusion: Int, bottomExclusion: Int) {
        let isDown = configuration.direction == .down
        guard isDown ? configuration.fixedFooterRows == 0 : configuration.fixedHeaderRows == 0 else { return }
        let exclusion = isDown ? bottomExclusion : topExclusion
        let rows = isDown ? (frameHeight - exclusion)..<frameHeight : 0..<exclusion
        var band = isDown ? trailingStickyFooter : leadingStickyHeader
        let currentRows = band?.rowCount ?? 0

        if exclusion > currentRows {
            let delta = exclusion - currentRows
            if bodyRows > delta {
                trimBodyRows(delta, fromLeading: !isDown)
                band = Segment(rowCount: exclusion, rgba: sliceData(current, rows: rows))
            }
        } else if exclusion == 0, let restored = band {
            if isDown { bodySegments.append(restored) } else { bodySegments.insert(restored, at: 0) }
            bodyRows += restored.rowCount
            band = nil
        } else if exclusion > 0 {
            band = Segment(rowCount: exclusion, rgba: sliceData(current, rows: rows))
        }

        if isDown { trailingStickyFooter = band } else { leadingStickyHeader = band }
    }

    private func resolveEffectiveXRange(
        previous: ScrollPixelBuffer,
        current: ScrollPixelBuffer,
        topExclusion: Int,
        bottomExclusion: Int
    ) -> Range<Int> {
        let base = activeXStart..<activeXEnd
        guard configuration.ignoreHorizontalMargins, frameWidth >= 64 else { return base }
        let startY = topExclusion + 2
        let endY = max(startY + 1, frameHeight - bottomExclusion - 2)
        guard startY < frameHeight, endY > startY else { return base }

        let rowStep = max(1, (endY - startY) / 16)
        var sampleRows: [Int] = []
        sampleRows.reserveCapacity(16)
        var y = startY
        while y < endY && sampleRows.count < 16 {
            sampleRows.append(y)
            y += rowStep
        }
        guard !sampleRows.isEmpty else { return base }

        let minRemaining = max(24, (frameWidth * 2) / 5)
        let maxSideTrim = (frameWidth * 35) / 100
        var left = activeXStart
        var right = activeXEnd
        guard right - left > minRemaining else { return base }

        previous.rgba.withUnsafeBytes { prevRaw in
            current.rgba.withUnsafeBytes { currRaw in
                guard let pBase = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let cBase = currRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

                func isStaticCol(_ x: Int) -> Bool {
                    var diffSum = 0
                    for row in sampleRows {
                        let idx = row * rowBytes + x * 4
                        diffSum += abs(Int(pBase[idx]) - Int(cBase[idx]))
                        diffSum += abs(Int(pBase[idx + 1]) - Int(cBase[idx + 1]))
                        diffSum += abs(Int(pBase[idx + 2]) - Int(cBase[idx + 2]))
                    }
                    return Double(diffSum) / Double(sampleRows.count * 3) <= 1.6
                }

                while (left - activeXStart) + 4 <= maxSideTrim && (right - left - 4) >= minRemaining {
                    if isStaticCol(left) {
                        left += 4
                    } else {
                        break
                    }
                }
                while (activeXEnd - right) + 4 <= maxSideTrim && (right - left - 4) >= minRemaining {
                    if isStaticCol(right - 1) {
                        right -= 4
                    } else {
                        break
                    }
                }
            }
        }
        return left..<right
    }

    // MARK: - Overlap Search

    private enum OverlapSearchResult {
        case matched(overlap: Int, seamRowInOverlap: Int)
        case transientRubberBand
        case noMatch
    }

    private func overlapStarts(topExclusion: Int, activeHeight: Int, overlap: Int) -> (prev: Int, curr: Int) {
        let shifted = topExclusion + (activeHeight - overlap)
        return configuration.direction == .down ? (shifted, topExclusion) : (topExclusion, shifted)
    }

    private func findOverlap(
        previous: ScrollPixelBuffer,
        prevFingerprints: [RowFingerprint],
        current: ScrollPixelBuffer,
        currFingerprints: [RowFingerprint],
        topExclusion: Int,
        bottomExclusion: Int,
        xRange: Range<Int>
    ) throws -> OverlapSearchResult {
        let activeHeight = frameHeight - topExclusion - bottomExclusion
        let minOverlap = configuration.minimumOverlapRows
        let maxOverlap = activeHeight - 1
        guard minOverlap <= maxOverlap else { return .noMatch }

        let useFullScan = activeHeight <= 180 || frameWidth <= 48

        var candidatesToVerify = Set<Int>()
        if useFullScan {
            for overlap in minOverlap...maxOverlap { candidatesToVerify.insert(overlap) }
        } else {
            var candidateScores: [(overlap: Int, score: Double)] = []
            candidateScores.reserveCapacity(maxOverlap - minOverlap + 1)
            for overlap in minOverlap...maxOverlap {
                let score = fingerprintDistance(
                    prevFingerprints: prevFingerprints,
                    currFingerprints: currFingerprints,
                    topExclusion: topExclusion,
                    activeHeight: activeHeight,
                    overlap: overlap
                )
                candidateScores.append((overlap, score))
            }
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
                xRange: xRange
            )
            let textured = overlapHasTexture(
                fingerprints: currFingerprints,
                topExclusion: topExclusion,
                activeHeight: activeHeight,
                overlap: overlap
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
                   xRange: xRange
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
            xRange: xRange
        )
        return .matched(overlap: best.overlap, seamRowInOverlap: seamRow)
    }

    private func fingerprintDistance(
        prevFingerprints: [RowFingerprint],
        currFingerprints: [RowFingerprint],
        topExclusion: Int,
        activeHeight: Int,
        overlap: Int
    ) -> Double {
        let (prevStart, currStart) = overlapStarts(topExclusion: topExclusion, activeHeight: activeHeight, overlap: overlap)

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
        xRange: Range<Int>
    ) -> Double {
        let (prevStart, currStart) = overlapStarts(topExclusion: topExclusion, activeHeight: activeHeight, overlap: overlap)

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
            totalMAE += rowMAE(previous: previous, prevRow: prevStart + r, current: current, currRow: currStart + r, xRange: xRange)
        }
        return totalMAE / Double(rowsToSample.count)
    }

    private func overlapHasTexture(
        fingerprints: [RowFingerprint],
        topExclusion: Int,
        activeHeight: Int,
        overlap: Int
    ) -> Bool {
        let start = overlapStarts(topExclusion: topExclusion, activeHeight: activeHeight, overlap: overlap).curr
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
        xRange: Range<Int>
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
                sum += rowMAE(previous: previous, prevRow: prevStart + r, current: current, currRow: currStart + r, xRange: xRange)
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
        xRange: Range<Int>
    ) -> Int {
        let isDown = configuration.direction == .down
        let defaultRow = isDown ? overlap : 0
        guard overlap >= 6 else { return defaultRow }
        let (prevStart, currStart) = overlapStarts(topExclusion: topExclusion, activeHeight: activeHeight, overlap: overlap)
        let boundaryOffset = isDown ? overlap - 1 : 0
        let boundaryError = rowMAE(previous: previous, prevRow: prevStart + boundaryOffset, current: current, currRow: currStart + boundaryOffset, xRange: xRange)
        if boundaryError <= 0.3 { return defaultRow }

        let searchRange = isDown ? (overlap / 3)..<overlap : 1..<(max(1, (overlap * 2) / 3) + 1)
        var bestRow = defaultRow
        var bestErr = boundaryError
        for r in searchRange {
            let err = rowMAE(previous: previous, prevRow: prevStart + r, current: current, currRow: currStart + r, xRange: xRange)
            if err < bestErr {
                bestErr = err
                bestRow = r
            }
        }
        return bestRow
    }

    // MARK: - Segment Mutation

    private mutating func applySlice(
        from frame: ScrollPixelBuffer,
        topExclusion: Int,
        bottomExclusion: Int,
        overlap: Int,
        seamRowInOverlap: Int
    ) {
        let isDown = configuration.direction == .down
        let activeEndRow = frameHeight - bottomExclusion
        let trimRows = isDown ? (overlap - seamRowInOverlap) : seamRowInOverlap
        if trimRows > 0 {
            trimBodyRows(trimRows, fromLeading: !isDown)
        }
        let sliceStart = isDown ? (topExclusion + seamRowInOverlap) : topExclusion
        let sliceEnd = isDown ? activeEndRow : (activeEndRow - overlap + seamRowInOverlap)
        let addedCount = sliceEnd - sliceStart
        if addedCount > 0 {
            let segment = Segment(rowCount: addedCount, rgba: sliceData(frame, rows: sliceStart..<sliceEnd))
            if isDown { bodySegments.append(segment) } else { bodySegments.insert(segment, at: 0) }
            bodyRows += addedCount
        }
    }

    private mutating func trimBodyRows(_ count: Int, fromLeading: Bool) {
        var remaining = count
        while remaining > 0, !bodySegments.isEmpty {
            var seg = fromLeading ? bodySegments.removeFirst() : bodySegments.removeLast()
            if seg.rowCount <= remaining {
                remaining -= seg.rowCount
                bodyRows -= seg.rowCount
            } else {
                let keepRows = seg.rowCount - remaining
                seg.rgba = fromLeading ? seg.rgba.suffix(keepRows * rowBytes) : seg.rgba.prefix(keepRows * rowBytes)
                let kept = Segment(rowCount: keepRows, rgba: seg.rgba)
                if fromLeading { bodySegments.insert(kept, at: 0) } else { bodySegments.append(kept) }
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
        var bucketSums = [Int](repeating: 0, count: 8)
        var bucketCounts = [Int](repeating: 0, count: 8)

        buffer.rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            bucketSums.withUnsafeMutableBufferPointer { sums in
                bucketCounts.withUnsafeMutableBufferPointer { counts in
                    for y in 0..<buffer.height {
                        let rowOffset = y * rowBytes
                        var lumaSum = 0
                        var gradSum = 0
                        var sampleCount = 0
                        var prevR = 0, prevG = 0, prevB = 0
                        var minR = 255, maxR = 0, minG = 255, maxG = 0, minB = 255, maxB = 0
                        for idx in 0..<8 { sums[idx] = 0; counts[idx] = 0 }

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
                            sums[bucket] += luma
                            counts[bucket] += 1
                            sampleCount += 1
                            x += xStep
                        }

                        let mean = sampleCount > 0 ? lumaSum / sampleCount : 0
                        let avgGrad = sampleCount > 1 ? gradSum / (sampleCount - 1) : 0
                        let rgbSpan = max(maxR - minR, max(maxG - minG, maxB - minB))
                        var hash: UInt64 = 0
                        for idx in 0..<8 {
                            let bMean = counts[idx] > 0 ? sums[idx] / counts[idx] : mean
                            let quantized = UInt64(clamping: bMean >> 3) & 0x1F
                            hash |= quantized << UInt64(idx * 5)
                            if bMean >= mean {
                                hash |= UInt64(1) << UInt64(40 + idx)
                            }
                        }
                        let isBlank = avgGrad < 2 && rgbSpan < 8
                        result.append(RowFingerprint(meanLuma: mean, gradient: avgGrad, hash64: hash, isBlank: isBlank))
                    }
                }
            }
        }
        return result
    }

    private func isFrameDuplicate(previous: ScrollPixelBuffer, current: ScrollPixelBuffer) -> Bool {
        let sameStorage = previous.rgba.withUnsafeBytes { p in
            current.rgba.withUnsafeBytes { c in
                p.baseAddress != nil && p.baseAddress == c.baseAddress && p.count == c.count
            }
        }
        if sameStorage { return true }
        let stepY = max(1, frameHeight / 48)
        var total = 0.0
        var count = 0
        var maxRowError = 0.0
        var y = 0
        while y < frameHeight {
            let err = rowMAE(previous: previous, prevRow: y, current: current, currRow: y)
            total += err
            if err > maxRowError { maxRowError = err }
            count += 1
            y += stepY
        }
        guard count > 0 else { return false }
        let avg = total / Double(count)
        return avg <= 0.6 && maxRowError <= 4.0
    }

    private func rowMAE(previous: ScrollPixelBuffer, prevRow: Int, current: ScrollPixelBuffer, currRow: Int, xRange: Range<Int>? = nil) -> Double {
        let range = xRange ?? (activeXStart..<activeXEnd)
        let startX = range.lowerBound
        let endX = range.upperBound
        let span = endX - startX
        guard span > 0 else { return 255.0 }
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
        (leadingStickyHeader?.rowCount ?? 0) + bodyRows + (trailingStickyFooter?.rowCount ?? 0)
    }

    private func estimatedBytes(includingAssemblyBytes assemblyBytes: Int) -> Int {
        let storedSegmentBytes = bodySegments.reduce(0) { $0 + $1.rgba.count }
        let stickyBytes = (leadingStickyHeader?.rgba.count ?? 0) + (trailingStickyFooter?.rgba.count ?? 0)
        let referenceBytes = progress.acceptedFrames > 1 ? (lastFrame?.rgba.count ?? 0) : 0
        return storedSegmentBytes + stickyBytes + referenceBytes + assemblyBytes
    }

    private func checkBudgets(projectedHeight: Int, extraRows: Int) throws {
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
           estimatedBytes(includingAssemblyBytes: extraRows * rowBytes) > maxBytes {
            throw ScrollStitchFailure.memoryLimit
        }
    }

    private mutating func updateProgressMetrics() {
        progress.width = frameWidth
        progress.height = totalOutputRows
        progress.estimatedWorkingBytes = estimatedBytes(includingAssemblyBytes: 0)
    }
}
