import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit

public enum PDFExportError: Error, LocalizedError, Sendable {
    case emptyDocument
    case cancelled
    case contextCreationFailed
    case unreadablePageAsset(UUID)
    case corruptedOutput

    public var errorDescription: String? {
        switch self {
        case .emptyDocument: return "There are no pages to export yet."
        case .cancelled: return "Export was cancelled."
        case .contextCreationFailed: return "Could not create the PDF file."
        case .unreadablePageAsset: return "One of the scanned page images could not be read."
        case .corruptedOutput: return "The exported PDF did not pass validation."
        }
    }
}

public struct PDFExportResult: Equatable, Sendable {
    public var fileURL: URL
    public var pageCount: Int
    public var fileSizeBytes: Int64
    public var includedSearchableTextPages: Int
    public var skippedStaleOCRPages: Int
    public var isEncrypted: Bool

    public init(
        fileURL: URL,
        pageCount: Int,
        fileSizeBytes: Int64,
        includedSearchableTextPages: Int,
        skippedStaleOCRPages: Int,
        isEncrypted: Bool
    ) {
        self.fileURL = fileURL
        self.pageCount = pageCount
        self.fileSizeBytes = fileSizeBytes
        self.includedSearchableTextPages = includedSearchableTextPages
        self.skippedStaleOCRPages = skippedStaleOCRPages
        self.isEncrypted = isEncrypted
    }
}

/// Memory-bounded, streaming, file-backed searchable PDF exporter.
/// - Renders ONE page at a time inside `autoreleasepool` directly to disk via `CGContext`.
/// - Embeds invisible searchable Core Text using `.invisible` PDF text mode + exact Vision→PDF geometry.
/// - STRICTLY skips OCR whose `processingRevision` does not match `page.edits.processingRevision`
///   so cropped-out private text can NEVER leak into the exported PDF!
/// - Preserves original vector/text PDF pages when imported unedited.
/// - Places 2-sided ID/Medicare cards cleanly on one printable Letter/A4 page without upscaling.
public enum SearchablePDFEngine {

    public static func exportPDF(
        document: ScanDocument,
        repository: DocumentRepository,
        destinationURL: URL,
        options: PDFExportOptions = PDFExportOptions(),
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PDFExportResult {
        // Acquire a coherent immutable export lease so concurrent retakes/deletes cannot corrupt this export (P0.2)!
        let lease = try await repository.acquireExportLease(for: document.id)
        return try await exportLeasedPDF(
            lease: lease,
            repository: repository,
            destinationURL: destinationURL,
            options: options,
            onProgress: onProgress
        )
    }

    public static func exportLeasedPDF(
        lease: ExportLease,
        repository: DocumentRepository,
        destinationURL: URL,
        options: PDFExportOptions = PDFExportOptions(),
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PDFExportResult {
        guard !lease.pages.isEmpty else {
            await repository.releaseExportLease(lease.leaseID)
            throw PDFExportError.emptyDocument
        }

        let fm = FileManager.default
        let destDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let tempURL = destDir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempURL) }

        var auxInfo: [CFString: Any] = [
            kCGPDFContextCreator: "Paperkeep (100% On-Device)",
            kCGPDFContextTitle: lease.documentTitle,
        ]
        var isEncrypted = false
        if let pwd = options.userPassword, !pwd.isEmpty {
            auxInfo[kCGPDFContextUserPassword] = pwd
            auxInfo[kCGPDFContextOwnerPassword] = UUID().uuidString + pwd
            auxInfo[kCGPDFContextEncryptionKeyLength] = 128
            isEncrypted = true
        }

        let defaultMediaBox = CGRect(
            x: 0,
            y: 0,
            width: options.paperSize.pointsSize?.width ?? 612.0,
            height: options.paperSize.pointsSize?.height ?? 792.0
        )

        var box = defaultMediaBox
        guard let pdfContext = CGContext(tempURL as CFURL, mediaBox: &box, auxInfo as CFDictionary) else {
            await repository.releaseExportLease(lease.leaseID)
            throw PDFExportError.contextCreationFailed
        }

        var outputPageCount = 0
        var searchablePages = 0
        var skippedStalePages = 0

        do {
            if lease.documentKind == .cardDualSided && options.combineDualSidedCardOnOneSheet && lease.pages.count <= 2 {
                let frontSnap = lease.pages[0]
                let backSnap = lease.pages.count == 2 ? lease.pages[1] : nil
                let frontOCR = (options.includeSearchableText && frontSnap.ocrURL != nil)
                    ? await repository.loadOCRRecord(from: frontSnap.ocrURL!) : nil
                let backOCR = (options.includeSearchableText && backSnap?.ocrURL != nil)
                    ? await repository.loadOCRRecord(from: backSnap!.ocrURL!) : nil

                let sheetBox = CGRect(
                    x: 0,
                    y: 0,
                    width: options.paperSize.pointsSize?.width ?? 612.0,
                    height: options.paperSize.pointsSize?.height ?? 792.0
                )
                let stats = try renderDualSidedCardSheet(
                    context: pdfContext,
                    sheetBox: sheetBox,
                    frontPage: frontSnap.page,
                    frontURL: frontSnap.assetURL,
                    frontOCR: frontOCR,
                    backPage: backSnap?.page,
                    backURL: backSnap?.assetURL,
                    backOCR: backOCR,
                    options: options
                )
                outputPageCount = 1
                searchablePages += stats.searchable ? 1 : 0
                skippedStalePages += stats.skippedStale
                onProgress?(lease.pages.count, lease.pages.count)
            } else {
                let total = lease.pages.count
                for (idx, snap) in lease.pages.enumerated() {
                    if Task.isCancelled {
                        pdfContext.closePDF()
                        await repository.releaseExportLease(lease.leaseID)
                        throw PDFExportError.cancelled
                    }
                    let ocr = (options.includeSearchableText && snap.ocrURL != nil)
                        ? await repository.loadOCRRecord(from: snap.ocrURL!) : nil

                    let pageStats = try renderSinglePage(
                        context: pdfContext,
                        page: snap.page,
                        assetURL: snap.assetURL,
                        ocr: ocr,
                        options: options
                    )
                    outputPageCount += 1
                    if pageStats.searchable { searchablePages += 1 }
                    skippedStalePages += pageStats.skippedStale
                    onProgress?(idx + 1, total)
                }
            }
            pdfContext.closePDF()
        } catch {
            await repository.releaseExportLease(lease.leaseID)
            throw error
        }
        await repository.releaseExportLease(lease.leaseID)

        // Validate output PDF before atomic publish (so corrupt exports never overwrite good files!).
        guard let checkDoc = PDFDocument(url: tempURL) else {
            throw PDFExportError.corruptedOutput
        }
        if isEncrypted {
            guard checkDoc.isLocked else { throw PDFExportError.corruptedOutput }
            if let pwd = options.userPassword {
                guard checkDoc.unlock(withPassword: pwd), checkDoc.pageCount == outputPageCount else {
                    throw PDFExportError.corruptedOutput
                }
            }
        } else {
            guard checkDoc.pageCount == outputPageCount else {
                throw PDFExportError.corruptedOutput
            }
        }

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }

        let attrs = try fm.attributesOfItem(atPath: destinationURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return PDFExportResult(
            fileURL: destinationURL,
            pageCount: outputPageCount,
            fileSizeBytes: size,
            includedSearchableTextPages: searchablePages,
            skippedStaleOCRPages: skippedStalePages,
            isEncrypted: isEncrypted
        )
    }

    // MARK: - Single-Page Streaming Renderer (strictly synchronous inside autoreleasepool!)

    private static func renderSinglePage(
        context: CGContext,
        page: ScannedPage,
        assetURL: URL,
        ocr: OCRPageRecord?,
        options: PDFExportOptions
    ) throws -> (searchable: Bool, skippedStale: Int) {
        try autoreleasepool {
            // Preserve vector/text imported PDF page cleanly when unedited — honoring /Rotate & nonzero box origins!
            if page.sourceKind == .pdfImport,
               let srcIdx = page.sourcePDFPageIndex,
               page.processedFilename == nil,
               page.edits.rotationDegrees == 0,
               page.edits.cropQuad == .fullFrame,
               let srcPDF = CGPDFDocument(assetURL as CFURL),
               let pdfPage = srcPDF.page(at: srcIdx + 1) {
                let rawBox = pdfPage.getBoxRect(.cropBox)
                let rotAngle = abs(pdfPage.rotationAngle) % 360
                let swapped = (rotAngle == 90 || rotAngle == 270)
                let rawW = max(1.0, min(rawBox.width, 4000.0))
                let rawH = max(1.0, min(rawBox.height, 4000.0))
                let uprightBox = CGRect(x: 0, y: 0, width: swapped ? rawH : rawW, height: swapped ? rawW : rawH)
                context.beginPDFPage([kCGPDFContextMediaBox as String: NSValueFromCGRect(uprightBox)] as CFDictionary)
                context.saveGState()
                let xform = pdfPage.getDrawingTransform(.cropBox, rect: uprightBox, rotate: 0, preserveAspectRatio: true)
                context.concatenate(xform)
                context.drawPDFPage(pdfPage)
                context.restoreGState()
                drawSignatures(page.edits.signatures, in: uprightBox, context: context)
                context.endPDFPage()
                return (true, 0)
            }

            guard let cgImage = loadExportReadyCGImage(
                page: page,
                assetURL: assetURL,
                maxLongEdge: options.maxLongEdgePixels,
                quality: options.jpegQuality
            ) else {
                throw PDFExportError.unreadablePageAsset(page.id)
            }

            let imgW = CGFloat(cgImage.width)
            let imgH = CGFloat(cgImage.height)
            let mediaBox: CGRect
            let destRect: CGRect
            if let fixed = options.paperSize.pointsSize {
                // Orient paper to match landscape vs portrait image cleanly!
                let isLandscape = imgW > imgH
                let pw = isLandscape ? max(fixed.width, fixed.height) : min(fixed.width, fixed.height)
                let ph = isLandscape ? min(fixed.width, fixed.height) : max(fixed.width, fixed.height)
                mediaBox = CGRect(x: 0, y: 0, width: pw, height: ph)
                destRect = CoordinateMath.aspectFitRect(imageSize: CGSize(width: imgW, height: imgH), in: mediaBox, margin: 10.0)
            } else {
                // Fit-to-page at ~144-300pt proportional scale
                let scale = 612.0 / max(imgW, 1.0)
                mediaBox = CGRect(x: 0, y: 0, width: imgW * scale, height: imgH * scale)
                destRect = mediaBox
            }

            context.beginPDFPage([kCGPDFContextMediaBox as String: NSValueFromCGRect(mediaBox)] as CFDictionary)
            context.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
            context.fill(mediaBox)
            context.interpolationQuality = .high
            context.draw(cgImage, in: destRect)

            var drewSearchable = false
            var skippedStale = 0
            if options.includeSearchableText, let ocrRecord = ocr {
                if page.hasFreshOCR && ocrRecord.processingRevision == page.edits.processingRevision {
                    drawInvisibleOCR(ocrRecord, in: destRect, context: context)
                    drewSearchable = !ocrRecord.lines.isEmpty
                } else {
                    // NEVER embed stale OCR from an earlier crop/rotation!
                    skippedStale = 1
                }
            }

            drawSignatures(page.edits.signatures, in: destRect, context: context)
            context.endPDFPage()
            return (drewSearchable, skippedStale)
        }
    }

    private static func renderDualSidedCardSheet(
        context: CGContext,
        sheetBox: CGRect,
        frontPage: ScannedPage,
        frontURL: URL,
        frontOCR: OCRPageRecord?,
        backPage: ScannedPage?,
        backURL: URL?,
        backOCR: OCRPageRecord?,
        options: PDFExportOptions
    ) throws -> (searchable: Bool, skippedStale: Int) {
        try autoreleasepool {
            guard let frontImg = loadExportReadyCGImage(
                page: frontPage,
                assetURL: frontURL,
                maxLongEdge: 2200,
                quality: options.jpegQuality
            ) else {
                throw PDFExportError.unreadablePageAsset(frontPage.id)
            }
            let backImg: CGImage? = (backPage != nil && backURL != nil)
                ? loadExportReadyCGImage(page: backPage!, assetURL: backURL!, maxLongEdge: 2200, quality: options.jpegQuality)
                : nil

            let rects = CoordinateMath.dualSidedCardRects(
                frontSize: CGSize(width: frontImg.width, height: frontImg.height),
                backSize: backImg.map { CGSize(width: $0.width, height: $0.height) },
                pageBounds: sheetBox
            )

            context.beginPDFPage([kCGPDFContextMediaBox as String: NSValueFromCGRect(sheetBox)] as CFDictionary)
            context.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
            context.fill(sheetBox)
            context.interpolationQuality = .high

            context.draw(frontImg, in: rects.front)
            var drew = false
            var skipped = 0
            if options.includeSearchableText, let fOCR = frontOCR {
                if frontPage.hasFreshOCR && fOCR.processingRevision == frontPage.edits.processingRevision {
                    drawInvisibleOCR(fOCR, in: rects.front, context: context)
                    drew = drew || !fOCR.lines.isEmpty
                } else {
                    skipped += 1
                }
            }
            drawSignatures(frontPage.edits.signatures, in: rects.front, context: context)

            if let bk = backImg, let bkRect = rects.back, let bkPage = backPage {
                context.draw(bk, in: bkRect)
                if options.includeSearchableText, let bOCR = backOCR {
                    if bkPage.hasFreshOCR && bOCR.processingRevision == bkPage.edits.processingRevision {
                        drawInvisibleOCR(bOCR, in: bkRect, context: context)
                        drew = drew || !bOCR.lines.isEmpty
                    } else {
                        skipped += 1
                    }
                }
                drawSignatures(bkPage.edits.signatures, in: bkRect, context: context)
            }

            context.endPDFPage()
            return (drew, skipped)
        }
    }

    // MARK: - Mandatory Export-Readiness Privacy Gate (M8.1 P0.4)

    /// Ensures a restored or newly edited page whose processed derivative hasn't been cached yet
    /// NEVER falls back to drawing the uncropped original photo (preventing cropped-out private text leaks!).
    private static func loadExportReadyCGImage(
        page: ScannedPage,
        assetURL: URL,
        maxLongEdge: Int,
        quality: Double
    ) -> CGImage? {
        let needsOnTheFlyRender =
            page.sourceKind != .pdfImport &&
            page.processedFilename == nil &&
            (page.edits.cropQuad != .fullFrame ||
             page.edits.rotationDegrees != 0 ||
             page.edits.enhancement != .colorOriginal ||
             !page.edits.adjustments.isNeutral)

        if needsOnTheFlyRender {
            guard let rendered = try? ImageProcessingEngine.processPage(
                originalURL: assetURL,
                edits: page.edits,
                maxLongEdge: maxLongEdge,
                jpegQuality: quality
            ),
            let provider = CGDataProvider(data: rendered.jpegData as CFData),
            let cg = CGImage(
                jpegDataProviderSource: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ) else {
                return nil
            }
            return cg
        }

        return LocalOCREngine.makePDFStreamableJPEGImage(
            url: assetURL,
            maxLongEdge: maxLongEdge,
            quality: quality
        )
    }

    // MARK: - Core Text Invisible Searchable Text Layer

    /// Draws invisible searchable text using true PDF `.invisible` text drawing mode (Tr = 3)
    /// scaled cleanly to fit each recognized word/line bounding box in bottom-left PDF coordinates.
    private static func drawInvisibleOCR(_ record: OCRPageRecord, in imageRect: CGRect, context: CGContext) {
        context.saveGState()
        context.setTextDrawingMode(.invisible)

        for line in record.lines {
            let units: [(String, NormalizedRect)]
            if !line.words.isEmpty {
                // Append trailing space to words except last so PDF copy-paste preserves word separation!
                units = line.words.enumerated().map { idx, w in
                    (idx < line.words.count - 1 ? w.text + " " : w.text, w.box)
                }
            } else {
                units = [(line.text, line.box)]
            }

            for (text, normBox) in units {
                guard !text.isEmpty, normBox.isValid else { continue }
                let pdfRect = CoordinateMath.visionToPDF(box: normBox, imageRect: imageRect)
                guard pdfRect.width > 0.5, pdfRect.height > 0.5 else { continue }

                let fontSize = max(4.0, pdfRect.height * 0.88)
                let baseFont = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
                let cfStr = text as CFString
                let font = CTFontCreateForString(baseFont, cfStr, CFRange(location: 0, length: CFStringGetLength(cfStr)))
                let attrs: [NSAttributedString.Key: Any] = [.font: font]
                let attrStr = NSAttributedString(string: text, attributes: attrs)
                let ctLine = CTLineCreateWithAttributedString(attrStr)
                let typographicWidth = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
                let xScale = typographicWidth > 0.5 ? (pdfRect.width / typographicWidth) : 1.0
                let descent = CTFontGetDescent(font)

                context.saveGState()
                context.textMatrix = CGAffineTransform(scaleX: xScale, y: 1.0)
                context.textPosition = CGPoint(x: pdfRect.origin.x, y: pdfRect.origin.y + descent * 0.5)
                CTLineDraw(ctLine, context)
                context.restoreGState()
            }
        }
        context.restoreGState()
    }

    private static func drawSignatures(_ signatures: [SignaturePlacement], in imageRect: CGRect, context: CGContext) {
        guard !signatures.isEmpty else { return }
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        for sig in signatures {
            let box = CoordinateMath.visionToPDF(box: sig.placementRect, imageRect: imageRect)
            guard box.width > 2, box.height > 2 else { continue }
            let rgb = SignatureInkSwatch.parseSRGBHex(sig.inkHex)
            if let strokeCG = CGColor(colorSpace: srgb, components: [CGFloat(rgb.r), CGFloat(rgb.g), CGFloat(rgb.b), 1.0]) {
                context.setStrokeColor(strokeCG)
            } else {
                context.setStrokeColor(CGColor(red: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: 1.0))
            }
            context.setLineWidth(max(1.4, min(3.2, box.height * 0.045)))
            for stroke in sig.strokes where stroke.points.count >= 2 {
                let first = stroke.points[0]
                context.move(to: CGPoint(x: box.origin.x + first.x * box.width, y: box.origin.y + first.y * box.height))
                for pt in stroke.points.dropFirst() {
                    context.addLine(to: CGPoint(x: box.origin.x + pt.x * box.width, y: box.origin.y + pt.y * box.height))
                }
                context.strokePath()
            }
        }
        context.restoreGState()
    }

    private static func NSValueFromCGRect(_ rect: CGRect) -> CFData {
        var r = rect
        return CFDataCreate(nil, withUnsafeBytes(of: &r) { $0.bindMemory(to: UInt8.self).baseAddress }, MemoryLayout<CGRect>.size)
    }
}
