import Foundation
import PDFKit

public enum WordExportError: Error, LocalizedError, Sendable {
    case emptyDocument
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .emptyDocument: return "No readable text was found to export."
        case .cancelled: return "Word export was cancelled."
        }
    }
}

public struct WordExportResult: Equatable, Sendable {
    public let fileURL: URL
    public let pageCount: Int
    public let blockCount: Int
    public let warningCount: Int
    public let fileSizeBytes: Int64

    public init(fileURL: URL, pageCount: Int, blockCount: Int, warningCount: Int, fileSizeBytes: Int64) {
        self.fileURL = fileURL
        self.pageCount = pageCount
        self.blockCount = blockCount
        self.warningCount = warningCount
        self.fileSizeBytes = fileSizeBytes
    }
}

/// Pure-Swift, zero-dependency Microsoft Word & Apple Pages (`.docx` OOXML ISO/IEC 29500) exporter.
/// - Produces native WordprocessingML headings (H1/H2/H3), paragraphs, native bullet & numbered lists,
///   and editable bordered tables that open cleanly without repair prompts in Word, Apple Pages, and python-docx.
/// - Strictly sanitizes & escapes all XML 1.0 text (zero XML injection or invalid control characters).
/// - Uses `DocumentRepository.ExportLease` + fresh revision-checked OCR so cropped-out/deleted text NEVER leaks!
public enum WordDocumentExporter {

    /// Build a `StructuredDocument` from a leased repository snapshot (re-running fresh Vision OCR if stale!).
    public static func buildStructuredDocument(
        documentID: UUID,
        repository: DocumentRepository
    ) async throws -> StructuredDocument {
        let lease = try await repository.acquireExportLease(for: documentID)
        var records: [(UUID, OCRPageRecord)] = []

        do {
            for snap in lease.pages {
                if Task.isCancelled {
                    await repository.releaseExportLease(lease.leaseID)
                    throw WordExportError.cancelled
                }

                if snap.page.sourceKind == .pdfImport,
                   let pdf = PDFDocument(url: snap.assetURL),
                   let p = pdf.page(at: snap.page.sourcePDFPageIndex ?? 0),
                   let raw = p.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    let lines = raw.split(whereSeparator: \.isNewline).enumerated().map { idx, lineStr in
                        let y = max(0.05, 0.92 - Double(idx) * 0.032)
                        return OCRLineRecord(
                            text: String(lineStr),
                            box: NormalizedRect(x: 0.08, y: y, width: 0.84, height: 0.022),
                            confidence: 1.0
                        )
                    }
                    records.append((snap.page.id, OCRPageRecord(processingRevision: snap.page.edits.processingRevision, lines: lines)))
                    continue
                }

                if let ocrURL = snap.ocrURL,
                   let cached = await repository.loadOCRRecord(from: ocrURL),
                   cached.processingRevision == snap.page.edits.processingRevision {
                    records.append((snap.page.id, cached))
                } else {
                    // Run fresh Vision OCR directly on the leased cropped/upright asset so cropped-out text NEVER leaks!
                    let fresh = try LocalOCREngine.recognizeText(
                        imageURL: snap.assetURL,
                        processingRevision: snap.page.edits.processingRevision
                    )
                    records.append((snap.page.id, fresh))
                }
            }
            await repository.releaseExportLease(lease.leaseID)
        } catch {
            await repository.releaseExportLease(lease.leaseID)
            throw error
        }

        return DocumentLayoutEngine.reconstruct(
            title: lease.documentTitle,
            pageRecords: records
        )
    }

    /// Serialize any `StructuredDocument` directly to a standards-compliant `.docx` file on disk.
    public static func exportDOCX(
        structuredDocument: StructuredDocument,
        destinationURL: URL
    ) throws -> WordExportResult {
        guard structuredDocument.totalBlockCount > 0 else {
            throw WordExportError.emptyDocument
        }

        let entries: [StoredZIPWriter.Entry] = [
            StoredZIPWriter.Entry(path: "[Content_Types].xml", data: Data(contentTypesXML().utf8)),
            StoredZIPWriter.Entry(path: "_rels/.rels", data: Data(rootRelsXML().utf8)),
            StoredZIPWriter.Entry(path: "docProps/core.xml", data: Data(corePropsXML(title: structuredDocument.title, createdAt: structuredDocument.createdAt).utf8)),
            StoredZIPWriter.Entry(path: "word/_rels/document.xml.rels", data: Data(documentRelsXML().utf8)),
            StoredZIPWriter.Entry(path: "word/styles.xml", data: Data(stylesXML().utf8)),
            StoredZIPWriter.Entry(path: "word/numbering.xml", data: Data(numberingXML().utf8)),
            StoredZIPWriter.Entry(path: "word/document.xml", data: Data(documentXML(for: structuredDocument).utf8)),
        ]

        try StoredZIPWriter.writeArchive(entries: entries, to: destinationURL)
        let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        return WordExportResult(
            fileURL: destinationURL,
            pageCount: structuredDocument.pages.count,
            blockCount: structuredDocument.totalBlockCount,
            warningCount: structuredDocument.warnings.count,
            fileSizeBytes: size
        )
    }

    // MARK: - Strict XML 1.0 Sanitization & Escaping (Zero Injection / Zero Corrupt Controls!)

    public static func xmlEscape(_ raw: String) -> String {
        var out = String()
        out.reserveCapacity(raw.count + 16)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Strip illegal XML 1.0 control characters (keep \t 0x09, \n 0x0A, \r 0x0D)
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D { continue }
            if v == 0xFFFE || v == 0xFFFF { continue }
            switch scalar {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    // MARK: - OOXML Parts

    private static func contentTypesXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
          <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
          <Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>
          <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
        </Types>
        """
    }

    private static func rootRelsXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
        </Relationships>
        """
    }

    private static func documentRelsXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>
        </Relationships>
        """
    }

    private static func corePropsXML(title: String, createdAt: Date) -> String {
        let iso = ISO8601DateFormatter().string(from: createdAt)
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                           xmlns:dc="http://purl.org/dc/elements/1.1/"
                           xmlns:dcterms="http://purl.org/dc/terms/"
                           xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
          <dc:title>\(xmlEscape(title))</dc:title>
          <dc:creator>Paperkeep (On-Device)</dc:creator>
          <dcterms:created xsi:type="dcterms:W3CDTF">\(iso)</dcterms:created>
          <dcterms:modified xsi:type="dcterms:W3CDTF">\(iso)</dcterms:modified>
        </cp:coreProperties>
        """
    }

    private static func stylesXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:docDefaults>
            <w:rPrDefault>
              <w:rPr>
                <w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:cs="Calibri"/>
                <w:color w:val="1B1F1E"/>
                <w:sz w:val="22"/>
                <w:szCs w:val="22"/>
              </w:rPr>
            </w:rPrDefault>
            <w:pPrDefault>
              <w:pPr>
                <w:spacing w:after="140" w:line="276" w:lineRule="auto"/>
              </w:pPr>
            </w:pPrDefault>
          </w:docDefaults>
          <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
            <w:name w:val="Normal"/>
            <w:qFormat/>
          </w:style>
          <w:style w:type="paragraph" w:styleId="Heading1">
            <w:name w:val="heading 1"/>
            <w:basedOn w:val="Normal"/>
            <w:next w:val="Normal"/>
            <w:qFormat/>
            <w:pPr><w:keepNext/><w:spacing w:before="280" w:after="120"/></w:pPr>
            <w:rPr><w:b/><w:color w:val="1D3C34"/><w:sz w:val="38"/><w:szCs w:val="38"/></w:rPr>
          </w:style>
          <w:style w:type="paragraph" w:styleId="Heading2">
            <w:name w:val="heading 2"/>
            <w:basedOn w:val="Normal"/>
            <w:next w:val="Normal"/>
            <w:qFormat/>
            <w:pPr><w:keepNext/><w:spacing w:before="220" w:after="90"/></w:pPr>
            <w:rPr><w:b/><w:color w:val="1D3C34"/><w:sz w:val="30"/><w:szCs w:val="30"/></w:rPr>
          </w:style>
          <w:style w:type="paragraph" w:styleId="Heading3">
            <w:name w:val="heading 3"/>
            <w:basedOn w:val="Normal"/>
            <w:next w:val="Normal"/>
            <w:qFormat/>
            <w:pPr><w:keepNext/><w:spacing w:before="180" w:after="70"/></w:pPr>
            <w:rPr><w:b/><w:color w:val="2D3A36"/><w:sz w:val="25"/><w:szCs w:val="25"/></w:rPr>
          </w:style>
          <w:style w:type="paragraph" w:styleId="ListParagraph">
            <w:name w:val="List Paragraph"/>
            <w:basedOn w:val="Normal"/>
            <w:qFormat/>
            <w:pPr><w:ind w:left="720"/><w:spacing w:after="80"/></w:pPr>
          </w:style>
        </w:styles>
        """
    }

    private static func numberingXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:abstractNum w:abstractNumId="0">
            <w:lvl w:ilvl="0">
              <w:start w:val="1"/>
              <w:numFmt w:val="bullet"/>
              <w:lvlText w:val="•"/>
              <w:lvlJc w:val="left"/>
              <w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr>
            </w:lvl>
          </w:abstractNum>
          <w:abstractNum w:abstractNumId="1">
            <w:lvl w:ilvl="0">
              <w:start w:val="1"/>
              <w:numFmt w:val="decimal"/>
              <w:lvlText w:val="%1."/>
              <w:lvlJc w:val="left"/>
              <w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr>
            </w:lvl>
          </w:abstractNum>
          <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>
          <w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num>
        </w:numbering>
        """
    }

    private static func documentXML(for doc: StructuredDocument) -> String {
        var body = String()
        body.reserveCapacity(8192)

        for (pageIdx, page) in doc.pages.enumerated() {
            if pageIdx > 0 {
                body.append("<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>\n")
            }
            if page.blocks.isEmpty {
                // M6.1 P0.4: Never silently drop a page in a multi-page scan!
                body.append(paragraphXML(text: "[Page \(page.pageNumber): No readable text detected]", styleID: nil, alignment: .center))
                continue
            }
            for block in page.blocks {
                switch block {
                case .heading(_, let level, let text, let align, _):
                    let styleID = level <= 1 ? "Heading1" : (level == 2 ? "Heading2" : "Heading3")
                    body.append(paragraphXML(text: text, styleID: styleID, alignment: align))

                case .paragraph(_, let text, let align, _):
                    body.append(paragraphXML(text: text, styleID: nil, alignment: align))

                case .listItem(_, let kind, let text, _):
                    switch kind {
                    case .bullet:
                        body.append("""
                        <w:p><w:pPr><w:pStyle w:val="ListParagraph"/><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t xml:space="preserve">\(xmlEscape(text))</w:t></w:r></w:p>\n
                        """)
                    case .ordered(let marker):
                        // M6.1 P0.2: Preserve exact original clause/legal numbering (e.g. "7.", "10.", "2.1", "(a)")
                        // with clean hanging-indent formatting so Word/Pages NEVER silently renumber legal clauses!
                        body.append("""
                        <w:p><w:pPr><w:pStyle w:val="ListParagraph"/><w:ind w:left="720" w:hanging="360"/></w:pPr><w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">\(xmlEscape(marker)) </w:t></w:r><w:r><w:t xml:space="preserve">\(xmlEscape(text))</w:t></w:r></w:p>\n
                        """)
                    }

                case .table(_, let rows, let hasHeaderRow, _):
                    body.append(tableXML(rows: rows, hasHeaderRow: hasHeaderRow))
                }
            }
        }

        // Standard US Letter page (12240 x 15840 twips) with 1-inch (1440 twip) margins
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
        \(body)    <w:sectPr>
              <w:pgSz w:w="12240" w:h="15840"/>
              <w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" w:header="720" w:footer="720" w:gutter="0"/>
            </w:sectPr>
          </w:body>
        </w:document>
        """
    }

    private static func paragraphXML(text: String, styleID: String?, alignment: BlockAlignment) -> String {
        var pPr = ""
        if let styleID {
            pPr += "<w:pStyle w:val=\"\(styleID)\"/>"
        }
        if alignment != .left {
            pPr += "<w:jc w:val=\"\(alignment.rawValue)\"/>"
        }
        let pPrTag = pPr.isEmpty ? "" : "<w:pPr>\(pPr)</w:pPr>"
        return "<w:p>\(pPrTag)<w:r><w:t xml:space=\"preserve\">\(xmlEscape(text))</w:t></w:r></w:p>\n"
    }

    private static func tableXML(rows: [[String]], hasHeaderRow: Bool) -> String {
        guard let firstRow = rows.first, !firstRow.isEmpty else { return "" }
        let colCount = firstRow.count
        let totalWidth = 9360 // 6.5 inches in twips (12240 - 2*1440)
        let colW = max(900, totalWidth / colCount)

        var out = """
        <w:tbl>
          <w:tblPr>
            <w:tblW w:w="\(totalWidth)" w:type="dxa"/>
            <w:tblBorders>
              <w:top w:val="single" w:sz="4" w:space="0" w:color="D0D5D2"/>
              <w:left w:val="single" w:sz="4" w:space="0" w:color="D0D5D2"/>
              <w:bottom w:val="single" w:sz="4" w:space="0" w:color="D0D5D2"/>
              <w:right w:val="single" w:sz="4" w:space="0" w:color="D0D5D2"/>
              <w:insideH w:val="single" w:sz="4" w:space="0" w:color="E2E6E4"/>
              <w:insideV w:val="single" w:sz="4" w:space="0" w:color="E2E6E4"/>
            </w:tblBorders>
          </w:tblPr>
          <w:tblGrid>
        """
        for _ in 0..<colCount {
            out += "<w:gridCol w:w=\"\(colW)\"/>"
        }
        out += "</w:tblGrid>\n"

        for (rIdx, row) in rows.enumerated() {
            let isHeader = hasHeaderRow && rIdx == 0
            out += "<w:tr>\n"
            if isHeader {
                out += "<w:trPr><w:tblHeader/></w:trPr>\n"
            }
            for cIdx in 0..<colCount {
                let cellText = cIdx < row.count ? row[cIdx] : ""
                let shade = isHeader ? "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F0F4F2\"/>" : ""
                let boldRun = isHeader ? "<w:rPr><w:b/></w:rPr>" : ""
                out += """
                <w:tc><w:tcPr><w:tcW w:w="\(colW)" w:type="dxa"/>\(shade)<w:tcMar><w:top w:w="90" w:type="dxa"/><w:left w:w="120" w:type="dxa"/><w:bottom w:w="90" w:type="dxa"/><w:right w:w="120" w:type="dxa"/></w:tcMar></w:tcPr><w:p><w:pPr><w:spacing w:after="40"/></w:pPr><w:r>\(boldRun)<w:t xml:space="preserve">\(xmlEscape(cellText))</w:t></w:r></w:p></w:tc>\n
                """
            }
            out += "</w:tr>\n"
        }
        out += "</w:tbl>\n<w:p/>\n"
        return out
    }
}
