import Foundation

/// Deterministic geometric document layout & reading-order reconstructor.
/// Converts raw Apple Vision `OCRPageRecord` observations into clean, Word/Pages-ready semantic blocks:
/// - Multi-column reading order (full-width header -> left column -> right column -> full-width footer)
/// - Editable multi-column table grids (preserving empty cells & header rows)
/// - Typographic heading hierarchy (H1 / H2 / H3 from relative line height & spacing)
/// - Native bullet & numbered lists
/// - Smart paragraph joining & line-break hyphenation repair (preserving genuine hyphenated IDs/compounds!)
/// - Honest low-confidence word warnings (< 0.72 confidence)
public enum DocumentLayoutEngine {

    public static let lowConfidenceThreshold: Double = 0.72

    public static func reconstruct(
        title: String,
        pageRecords: [(pageID: UUID, record: OCRPageRecord)],
        createdAt: Date = Date()
    ) -> StructuredDocument {
        var structuredPages: [StructuredPage] = []
        var allWarnings: [RecognitionWarning] = []

        for (idx, item) in pageRecords.enumerated() {
            let pageNum = idx + 1
            let (blocks, warnings) = reconstructSinglePage(
                pageNumber: pageNum,
                record: item.record
            )
            structuredPages.append(StructuredPage(id: item.pageID, pageNumber: pageNum, blocks: blocks))
            allWarnings.append(contentsOf: warnings)
        }

        return StructuredDocument(
            title: title,
            createdAt: createdAt,
            pages: structuredPages,
            warnings: allWarnings
        )
    }

    public static func reconstructSinglePage(
        pageNumber: Int,
        record: OCRPageRecord
    ) -> (blocks: [DocumentBlock], warnings: [RecognitionWarning]) {
        let validLines = record.lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.box.isValid
        }
        guard !validLines.isEmpty else { return ([], []) }

        // 1. Collect honest low-confidence warnings (never invent words!)
        var warnings: [RecognitionWarning] = []
        for line in validLines {
            if !line.words.isEmpty {
                for w in line.words where w.confidence < lowConfidenceThreshold {
                    warnings.append(RecognitionWarning(
                        pageNumber: pageNumber,
                        wordText: w.text,
                        lineExcerpt: line.text,
                        confidence: w.confidence,
                        box: w.box
                    ))
                }
            } else if line.confidence < lowConfidenceThreshold {
                warnings.append(RecognitionWarning(
                    pageNumber: pageNumber,
                    wordText: line.text,
                    lineExcerpt: line.text,
                    confidence: line.confidence,
                    box: line.box
                ))
            }
        }

        // 2. Estimate median body line height
        let heights = validLines.map(\.box.height).sorted()
        let medianH = max(0.008, heights[heights.count / 2])

        // 3. Group observations into visual horizontal rows first (for table & multi-column analysis)
        let visualRows = clusterIntoVisualRows(validLines, medianH: medianH)

        // 4. Detect 2-column layout vs single-column + tables cleanly
        if let twoColSegments = detectTwoColumnLayout(rows: visualRows) {
            var blocks: [DocumentBlock] = []
            for seg in twoColSegments {
                switch seg {
                case .fullWidth(let rows):
                    blocks.append(contentsOf: reconstructRegion(rows: rows, medianH: medianH, regionMinX: 0.0, regionMaxX: 1.0))
                case .twoColumns(let leftLines, let rightLines):
                    let leftRows = clusterIntoVisualRows(leftLines, medianH: medianH)
                    let rightRows = clusterIntoVisualRows(rightLines, medianH: medianH)
                    blocks.append(contentsOf: reconstructRegion(rows: leftRows, medianH: medianH, regionMinX: 0.0, regionMaxX: 0.5))
                    blocks.append(contentsOf: reconstructRegion(rows: rightRows, medianH: medianH, regionMinX: 0.5, regionMaxX: 1.0))
                }
            }
            return (blocks, warnings)
        }

        let blocks = reconstructRegion(rows: visualRows, medianH: medianH, regionMinX: 0.0, regionMaxX: 1.0)
        return (blocks, warnings)
    }

    // MARK: - Visual Row Clustering (Top-to-Bottom in Vision bottom-left coords)

    private struct VisualRow {
        var items: [OCRLineRecord] // sorted left-to-right by box.x
        var midY: Double
        var maxHeight: Double
        var minX: Double
        var maxX: Double

        var combinedText: String {
            items.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        }

        var averageConfidence: Double {
            guard !items.isEmpty else { return 1.0 }
            return items.map(\.confidence).reduce(0, +) / Double(items.count)
        }
    }

    private static func clusterIntoVisualRows(_ lines: [OCRLineRecord], medianH: Double) -> [VisualRow] {
        // Higher `y` is higher on the page in Vision bottom-left coordinates!
        let sorted = lines.sorted { ($0.box.y + $0.box.height * 0.5) > ($1.box.y + $1.box.height * 0.5) }
        var groups: [[OCRLineRecord]] = []
        let yTol = max(0.008, medianH * 0.55)

        for line in sorted {
            let lineMidY = line.box.y + line.box.height * 0.5
            if var last = groups.last {
                let refMidY = last.map { $0.box.y + $0.box.height * 0.5 }.reduce(0, +) / Double(last.count)
                if abs(lineMidY - refMidY) <= yTol {
                    last.append(line)
                    groups[groups.count - 1] = last
                    continue
                }
            }
            groups.append([line])
        }

        return groups.map { group in
            let ordered = group.sorted { $0.box.x < $1.box.x }
            let midY = ordered.map { $0.box.y + $0.box.height * 0.5 }.reduce(0, +) / Double(ordered.count)
            let maxH = ordered.map(\.box.height).max() ?? medianH
            let minX = ordered.map(\.box.x).min() ?? 0
            let maxX = ordered.map { $0.box.x + $0.box.width }.max() ?? 1
            return VisualRow(items: ordered, midY: midY, maxHeight: maxH, minX: minX, maxX: maxX)
        }
    }

    // MARK: - Two-Column Detection (Full-Width Headings + Left Column -> Right Column!)

    private enum ColumnSegment {
        case fullWidth([VisualRow])
        case twoColumns(left: [OCRLineRecord], right: [OCRLineRecord])
    }

    private static func detectTwoColumnLayout(rows: [VisualRow]) -> [ColumnSegment]? {
        // Identify rows that cleanly split across a vertical center gutter (~0.45...0.55)
        // AND look like prose columns (not short key/value table rows!).
        var splitRowCount = 0
        var longColProseLines = 0
        for row in rows {
            if row.items.count == 2 {
                let left = row.items[0]
                let right = row.items[1]
                let leftEnd = left.box.x + left.box.width
                let gap = right.box.x - leftEnd
                if leftEnd <= 0.50 && right.box.x >= 0.48 && gap >= 0.035 {
                    splitRowCount += 1
                    if left.text.count >= 18 && right.text.count >= 18 {
                        longColProseLines += 1
                    }
                }
            }
        }
        // Only activate 2-column prose reading order when there are >= 4 long prose column pairs (keeps tables as tables!)
        guard splitRowCount >= 4 && longColProseLines >= 4 else { return nil }

        var segments: [ColumnSegment] = []
        var pendingFull: [VisualRow] = []
        var pendingLeft: [OCRLineRecord] = []
        var pendingRight: [OCRLineRecord] = []

        func flushFull() {
            if !pendingFull.isEmpty {
                segments.append(.fullWidth(pendingFull))
                pendingFull.removeAll()
            }
        }
        func flushCols() {
            if !pendingLeft.isEmpty || !pendingRight.isEmpty {
                segments.append(.twoColumns(left: pendingLeft, right: pendingRight))
                pendingLeft.removeAll()
                pendingRight.removeAll()
            }
        }

        for row in rows {
            let isFullWidthSpan = row.items.count == 1 && (row.maxX - row.minX) >= 0.54
            if isFullWidthSpan {
                flushCols()
                pendingFull.append(row)
            } else {
                flushFull()
                for item in row.items {
                    let mid = item.box.x + item.box.width * 0.5
                    if mid < 0.50 {
                        pendingLeft.append(item)
                    } else {
                        pendingRight.append(item)
                    }
                }
            }
        }
        flushCols()
        flushFull()
        return segments
    }

    // MARK: - Single-Region Reconstruction (Tables, Headings, Lists, Paragraphs)

    private static func reconstructRegion(
        rows: [VisualRow],
        medianH: Double,
        regionMinX: Double,
        regionMaxX: Double
    ) -> [DocumentBlock] {
        guard !rows.isEmpty else { return [] }
        let regionWidth = max(0.2, regionMaxX - regionMinX)
        let regionMidX = (regionMinX + regionMaxX) * 0.5

        // Compute dominant left margin of body lines
        let singleLefts = rows.filter { $0.items.count == 1 }.map(\.minX).sorted()
        let bodyLeftMargin = singleLefts.isEmpty ? regionMinX : singleLefts[min(singleLefts.count / 4, singleLefts.count - 1)]

        var blocks: [DocumentBlock] = []
        var i = 0

        while i < rows.count {
            // 1. Check for a multi-row aligned Table block!
            if let (tableBlock, nextIdx) = tryExtractTable(rows: rows, startIndex: i) {
                blocks.append(tableBlock)
                i = nextIdx
                continue
            }

            let row = rows[i]
            let text = row.combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { i += 1; continue }

            // 2. Check for List Item (bullet or numbered)
            if let (listKind, stripped) = parseListPrefix(text) {
                var itemText = stripped
                var confs = [row.averageConfidence]
                var j = i + 1
                // Join continuation lines indented slightly under the list item
                while j < rows.count {
                    let nextRow = rows[j]
                    if isTableLikeRow(nextRow) { break }
                    let nextText = nextRow.combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if parseListPrefix(nextText) != nil { break }
                    let vGap = rowBottomToNextTopGap(upper: rows[j - 1], lower: nextRow)
                    if vGap <= medianH * 1.35 && nextRow.maxHeight <= medianH * 1.2 && nextRow.minX >= row.minX - 0.01 {
                        itemText = joinLinesRepairingHyphenation(itemText, nextText)
                        confs.append(nextRow.averageConfidence)
                        j += 1
                    } else {
                        break
                    }
                }
                let avgC = confs.reduce(0, +) / Double(confs.count)
                blocks.append(.listItem(kind: listKind, text: itemText, confidence: avgC))
                i = j
                continue
            }

            // 3. Check for Heading (H1 / H2 / H3)
            if let headingLevel = classifyHeadingLevel(
                row: row,
                text: text,
                medianH: medianH,
                previousRow: i > 0 ? rows[i - 1] : nil,
                nextRow: (i + 1 < rows.count) ? rows[i + 1] : nil
            ) {
                let align = inferAlignment(row: row, regionMidX: regionMidX, regionWidth: regionWidth, bodyLeftMargin: bodyLeftMargin)
                blocks.append(.heading(level: headingLevel, text: text, alignment: align, confidence: row.averageConfidence))
                i += 1
                continue
            }

            // 4. Reconstruct flowing Paragraph (joining wrapped lines & repairing soft hyphenation!)
            var paraText = text
            var confs = [row.averageConfidence]
            let firstAlign = inferAlignment(row: row, regionMidX: regionMidX, regionWidth: regionWidth, bodyLeftMargin: bodyLeftMargin)
            var j = i + 1
            while j < rows.count {
                let prev = rows[j - 1]
                let cur = rows[j]
                if isTableLikeRow(cur) { break }
                let curText = cur.combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
                if curText.isEmpty || parseListPrefix(curText) != nil { break }
                if classifyHeadingLevel(row: cur, text: curText, medianH: medianH, previousRow: prev, nextRow: (j + 1 < rows.count) ? rows[j + 1] : nil) != nil {
                    break
                }
                let vGap = rowBottomToNextTopGap(upper: prev, lower: cur)
                let startsWithIndent = (cur.minX - bodyLeftMargin) > 0.045 && firstAlign == .left
                let prevEndedShort = (prev.maxX - prev.minX) < regionWidth * 0.62 && endsWithTerminalPunctuation(prev.combinedText)
                if vGap > medianH * 1.45 || startsWithIndent || prevEndedShort {
                    break
                }
                paraText = joinLinesRepairingHyphenation(paraText, curText)
                confs.append(cur.averageConfidence)
                j += 1
            }
            let avgC = confs.reduce(0, +) / Double(confs.count)
            blocks.append(.paragraph(text: paraText, alignment: firstAlign, confidence: avgC))
            i = j
        }

        return blocks
    }

    // MARK: - Table Detection & Column Alignment

    private static func isTableLikeRow(_ row: VisualRow) -> Bool {
        guard row.items.count >= 2 else { return false }
        // At least one clear horizontal gap >= 0.045 between adjacent cells on the same line
        for k in 0..<(row.items.count - 1) {
            let gap = row.items[k + 1].box.x - (row.items[k].box.x + row.items[k].box.width)
            if gap >= 0.045 { return true }
        }
        return false
    }

    private static func tryExtractTable(rows: [VisualRow], startIndex: Int) -> (DocumentBlock, Int)? {
        guard isTableLikeRow(rows[startIndex]) else { return nil }
        var end = startIndex
        while end < rows.count && isTableLikeRow(rows[end]) {
            end += 1
        }
        let tableRows = Array(rows[startIndex..<end])
        guard tableRows.count >= 2 else { return nil }

        // Cluster cell left-x positions across all table rows with tolerance STRICTLY tighter than min gap (0.04 < 0.045)
        // so two narrow adjacent columns (e.g. Morning / Noon / Evening medication schedule) NEVER collapse together!
        let allCells = tableRows.flatMap(\.items)
        let sortedXs = allCells.map(\.box.x).sorted()
        var colAnchors: [Double] = []
        for x in sortedXs {
            if let last = colAnchors.last, abs(x - last) <= 0.04 {
                continue
            }
            colAnchors.append(x)
        }
        let maxRowItems = tableRows.map(\.items.count).max() ?? 2
        let colCount = min(max(max(2, maxRowItems), colAnchors.count), 8)
        var anchors = Array(colAnchors.prefix(colCount))
        while anchors.count < colCount {
            anchors.append(Double(anchors.count) / Double(colCount))
        }
        anchors.sort()

        var grid: [[String]] = []
        var confSum = 0.0
        var confCount = 0
        for row in tableRows {
            var cells = Array(repeating: "", count: colCount)
            var minAllowedCol = 0
            for (itemIdx, item) in row.items.enumerated() {
                let remainingItems = row.items.count - 1 - itemIdx
                let maxAllowedCol = max(minAllowedCol, colCount - 1 - remainingItems)
                // Assign to nearest anchor while strictly preserving monotonic left-to-right column separation (P0.1)!
                var bestCol = minAllowedCol
                var bestDist = Double.greatestFiniteMagnitude
                for cIdx in minAllowedCol...maxAllowedCol {
                    let d = abs(item.box.x - anchors[cIdx])
                    if d < bestDist {
                        bestDist = d
                        bestCol = cIdx
                    }
                }
                let txt = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                cells[bestCol] = txt
                minAllowedCol = min(colCount - 1, bestCol + 1)
                confSum += item.confidence
                confCount += 1
            }
            grid.append(cells)
        }

        // Heuristic header row: row 0 has no digits/currency while later rows contain numbers/prices
        let firstRowHasDigits = grid[0].joined().rangeOfCharacter(from: .decimalDigits) != nil
        let laterHasDigits = grid.dropFirst().flatMap { $0 }.joined().rangeOfCharacter(from: .decimalDigits) != nil
        let hasHeader = !firstRowHasDigits && laterHasDigits
        let avgC = confCount > 0 ? (confSum / Double(confCount)) : 1.0

        return (.table(rows: grid, hasHeaderRow: hasHeader, confidence: avgC), end)
    }

    // MARK: - Heading, List, Hyphenation & Alignment Helpers

    private static func classifyHeadingLevel(
        row: VisualRow,
        text: String,
        medianH: Double,
        previousRow: VisualRow?,
        nextRow: VisualRow?
    ) -> Int? {
        guard text.count <= 115, !text.hasSuffix(","), !text.hasSuffix(";") else { return nil }
        let ratio = row.maxHeight / medianH
        if ratio >= 1.48 { return 1 }
        if ratio >= 1.24 { return 2 }

        // ALL-CAPS short standalone section heading with vertical breathing room
        let letters = text.filter(\.isLetter)
        let isAllCaps = letters.count >= 4 && letters.allSatisfy(\.isUppercase) && text.count <= 64
        let hasSpaceBefore = previousRow.map { rowBottomToNextTopGap(upper: $0, lower: row) >= medianH * 1.1 } ?? true
        let hasSpaceAfter = nextRow.map { rowBottomToNextTopGap(upper: row, lower: $0) >= medianH * 0.85 } ?? false
        if isAllCaps && (hasSpaceBefore || hasSpaceAfter) && !text.contains("$") {
            return ratio >= 1.12 ? 2 : 3
        }
        return nil
    }

    private static func parseListPrefix(_ text: String) -> (ListItemKind, String)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for bullet in ["• ", "- ", "* ", "– ", "— ", "▪ ", "◦ "] {
            if trimmed.hasPrefix(bullet) {
                let rest = String(trimmed.dropFirst(bullet.count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { return (.bullet, rest) }
            }
        }
        // Numbered / legal clause list items: "1. Foo", "7. Termination", "2.1 Payment", "(a) Eligibility"
        let pattern = #"^(\(?\d{1,3}(?:\.\d{1,3})*[.)]|\(?[a-zA-Z][.)])\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let rMarker = Range(m.range(at: 1), in: trimmed),
           let rBody = Range(m.range(at: 2), in: trimmed) {
            return (.ordered(marker: String(trimmed[rMarker])), String(trimmed[rBody]))
        }
        return nil
    }

    /// Join wrapped lines while repairing soft end-of-line word hyphenation (`docu-` + `ment` -> `document`),
    /// while preserving genuine hyphenated compounds & codes (`COVID-19`, `A-12`, `self-serve`).
    public static func joinLinesRepairingHyphenation(_ upper: String, _ lower: String) -> String {
        let u = upper.trimmingCharacters(in: .whitespaces)
        let l = lower.trimmingCharacters(in: .whitespaces)
        guard !u.isEmpty else { return l }
        guard !l.isEmpty else { return u }

        if u.hasSuffix("-"), !u.hasSuffix("--"), let firstLower = l.first, firstLower.isLowercase {
            let withoutHyphen = String(u.dropLast())
            // Only de-hyphenate when preceding token is lowercase letters (never codes like "COVID-" or "REF-")
            let lastToken = withoutHyphen.split(separator: " ").last.map(String.init) ?? ""
            if lastToken.count >= 2 && lastToken.allSatisfy(\.isLetter) && lastToken.last?.isLowercase == true {
                return withoutHyphen + l
            }
        }
        return u + " " + l
    }

    private static func rowBottomToNextTopGap(upper: VisualRow, lower: VisualRow) -> Double {
        let upperBottom = upper.midY - upper.maxHeight * 0.5
        let lowerTop = lower.midY + lower.maxHeight * 0.5
        return max(0.0, upperBottom - lowerTop)
    }

    private static func endsWithTerminalPunctuation(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.hasSuffix(".") || t.hasSuffix("!") || t.hasSuffix("?") || t.hasSuffix(":")
    }

    private static func inferAlignment(
        row: VisualRow,
        regionMidX: Double,
        regionWidth: Double,
        bodyLeftMargin: Double
    ) -> BlockAlignment {
        let w = row.maxX - row.minX
        let mid = (row.minX + row.maxX) * 0.5
        if w < regionWidth * 0.76 && abs(mid - regionMidX) <= 0.06 && (row.minX - bodyLeftMargin) > 0.08 {
            return .center
        }
        if w < regionWidth * 0.45 && row.minX > (bodyLeftMargin + regionWidth * 0.45) {
            return .right
        }
        return .left
    }
}
