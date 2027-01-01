import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import XCTest
@testable import PaperkeepCore

final class PaperkeepCoreTests: XCTestCase {

    // MARK: - Synthetic High-Contrast Document Renderer (No Real PII!)

    private func renderSyntheticDocumentJPEG(
        width: Int = 1400,
        height: Int = 1800,
        labels: [(String, CGPoint, CGFloat)]
    ) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "Test", code: 1)
        }
        ctx.setFillColor(CGColor(gray: 0.98, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        for (text, normPos, size) in labels {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(gray: 0.05, alpha: 1.0),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: normPos.x * CGFloat(width), y: normPos.y * CGFloat(height))
            CTLineDraw(line, ctx)
        }

        guard let img = ctx.makeImage() else { throw NSError(domain: "Test", code: 2) }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Test", code: 3)
        }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "Test", code: 4) }
        return data as Data
    }

    private func makeTempRepo() throws -> (DocumentRepository, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paperkeep-test-\(UUID().uuidString)", isDirectory: true)
        let repo = try DocumentRepository(rootURL: dir)
        return (repo, dir)
    }

    // MARK: - 1. Coordinate Math & Layout Invariants

    func testVisionToPDFAndTopLeftCoordinateMath() {
        let box = NormalizedRect(x: 0.1, y: 0.8, width: 0.3, height: 0.1) // Near top-left in Vision!
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 800)

        let pdfRect = CoordinateMath.visionToPDF(box: box, imageRect: bounds)
        XCTAssertEqual(pdfRect.origin.x, 60, accuracy: 0.01)
        XCTAssertEqual(pdfRect.origin.y, 640, accuracy: 0.01) // bottom-left origin -> near top!
        XCTAssertEqual(pdfRect.width, 180, accuracy: 0.01)
        XCTAssertEqual(pdfRect.height, 80, accuracy: 0.01)

        let uiRect = CoordinateMath.visionToTopLeft(box: box, containerRect: bounds)
        XCTAssertEqual(uiRect.origin.x, 60, accuracy: 0.01)
        // Top-left y = (1 - 0.8 - 0.1) * 800 = 80 (CRITICAL `- box.height`!)
        XCTAssertEqual(uiRect.origin.y, 80, accuracy: 0.01)
        XCTAssertEqual(uiRect.height, 80, accuracy: 0.01)

        // Dual-sided card rects must not overlap and must stay realistically sized (never stretched to full page width!)
        let letter = CGRect(x: 0, y: 0, width: 612, height: 792)
        let cards = CoordinateMath.dualSidedCardRects(frontSize: CGSize(width: 1600, height: 1000), backSize: CGSize(width: 1600, height: 1000), pageBounds: letter)
        XCTAssertNotNil(cards.back)
        XCTAssertLessThanOrEqual(cards.front.width, 315.0)
        XCTAssertFalse(cards.front.intersects(cards.back!))
        XCTAssertGreaterThan(cards.front.minY, cards.back!.maxY)
    }

    // MARK: - 2. Elderly-First Capture Policy (Tremor Tolerance, Escape & Duplicate Prevention)

    func testCapturePolicyTremorToleranceManualEscapeAndDuplicateBlock() {
        var policy = CaptureStabilityPolicy()
        let baseQuad = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.15, y: 0.85),
            topRight: NormalizedPoint(x: 0.85, y: 0.85),
            bottomRight: NormalizedPoint(x: 0.85, y: 0.15),
            bottomLeft: NormalizedPoint(x: 0.15, y: 0.15)
        )

        // Mild tremor (±0.008 jitter) over 0.9s should STILL smoothly auto-capture!
        var fired = false
        for step in 0..<10 {
            let jitter = (step % 2 == 0) ? 0.006 : -0.006
            let q = NormalizedQuad(
                topLeft: NormalizedPoint(x: baseQuad.topLeft.x + jitter, y: baseQuad.topLeft.y),
                topRight: NormalizedPoint(x: baseQuad.topRight.x + jitter, y: baseQuad.topRight.y),
                bottomRight: NormalizedPoint(x: baseQuad.bottomRight.x + jitter, y: baseQuad.bottomRight.y),
                bottomLeft: NormalizedPoint(x: baseQuad.bottomLeft.x + jitter, y: baseQuad.bottomLeft.y)
            )
            let d = policy.process(FrameObservation(timestamp: Double(step) * 0.12, quad: q, confidence: 0.92, sharpnessScore: 0.85))
            if d.shouldAutoCapture { fired = true; break }
        }
        XCTAssertTrue(fired, "Mild elderly hand tremor must not prevent auto-capture")

        // After committing a card front, leaving the card in place MUST NOT duplicate-capture!
        policy.markCaptureCommitted(quad: baseQuad, isCardFront: true)
        for step in 0..<10 {
            let d = policy.process(FrameObservation(timestamp: 2.0 + Double(step) * 0.15, quad: baseQuad, confidence: 0.95, sharpnessScore: 0.9, sceneDeltaFromLastCapture: 0.05))
            XCTAssertFalse(d.shouldAutoCapture, "Must suppress duplicate capture of same card front")
            XCTAssertEqual(d.guidance, .turnCardOver)
        }

        // Heavy prolonged shake (>6s) must calmly offer the manual shutter button (never trap user!)
        policy.reset()
        var offeredManual = false
        for step in 0..<45 {
            let bigShake = (step % 2 == 0) ? 0.12 : -0.12
            let q = NormalizedQuad(
                topLeft: NormalizedPoint(x: 0.2 + bigShake, y: 0.8),
                topRight: NormalizedPoint(x: 0.8 + bigShake, y: 0.8),
                bottomRight: NormalizedPoint(x: 0.8 + bigShake, y: 0.2),
                bottomLeft: NormalizedPoint(x: 0.2 + bigShake, y: 0.2)
            )
            let d = policy.process(FrameObservation(timestamp: Double(step) * 0.2, quad: q, confidence: 0.9))
            if d.guidance == .tapButtonToCapture { offeredManual = true; break }
        }
        XCTAssertTrue(offeredManual, "Must offer manual capture hint when hands cannot steady")
    }

    func testCardAspectRatioAutoDetection() {
        let medicareCard = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.15, y: 0.68),
            topRight: NormalizedPoint(x: 0.85, y: 0.68),
            bottomRight: NormalizedPoint(x: 0.85, y: 0.24),
            bottomLeft: NormalizedPoint(x: 0.15, y: 0.24)
        )
        XCTAssertTrue(CaptureStabilityPolicy.quadLooksLikeCard(medicareCard))

        let fullLetter = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.1, y: 0.92),
            topRight: NormalizedPoint(x: 0.9, y: 0.92),
            bottomRight: NormalizedPoint(x: 0.9, y: 0.08),
            bottomLeft: NormalizedPoint(x: 0.1, y: 0.08)
        )
        XCTAssertFalse(CaptureStabilityPolicy.quadLooksLikeCard(fullLetter))
    }

    // MARK: - 3. Real Apple Vision OCR + 4-Corner Searchable PDF Alignment Test

    func testRealVisionOCRAndFourCornerSearchablePDFAlignment() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jpeg = try renderSyntheticDocumentJPEG(labels: [
            ("TOPLEFT ALPHA", CGPoint(x: 0.08, y: 0.88), 44),
            ("TOPRIGHT BETA", CGPoint(x: 0.62, y: 0.88), 44),
            ("CENTER SUMMARY", CGPoint(x: 0.30, y: 0.50), 48),
            ("BOTTOMLEFT GAMMA", CGPoint(x: 0.08, y: 0.10), 44),
            ("BOTTOMRIGHT DELTA", CGPoint(x: 0.55, y: 0.10), 44),
        ])

        var doc = try await repo.createDocument(title: "Four Corner OCR Check")
        let (updatedDoc, page) = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg, pixelWidth: 1400, pixelHeight: 1800)
        doc = updatedDoc

        let origURL = repo.originalFileURL(docID: doc.id, page: page)
        let ocr = try LocalOCREngine.recognizeText(imageURL: origURL, processingRevision: page.edits.processingRevision)
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr)

        let outPDF = tmpDir.appendingPathComponent("four_corners.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1)
        XCTAssertEqual(res.includedSearchableTextPages, 1)
        XCTAssertEqual(res.skippedStaleOCRPages, 0)

        guard let pdf = PDFDocument(url: outPDF), let pdfPage = pdf.page(at: 0) else {
            return XCTFail("Failed to reopen exported PDF")
        }
        let extracted = (pdf.string ?? "").uppercased()
        XCTAssertTrue(extracted.contains("TOPLEFT"), "Missing TOPLEFT in PDF text: \(extracted)")
        XCTAssertTrue(extracted.contains("TOPRIGHT"), "Missing TOPRIGHT in PDF text: \(extracted)")
        XCTAssertTrue(extracted.contains("CENTER"), "Missing CENTER in PDF text: \(extracted)")
        XCTAssertTrue(extracted.contains("BOTTOMLEFT"), "Missing BOTTOMLEFT in PDF text: \(extracted)")
        XCTAssertTrue(extracted.contains("BOTTOMRIGHT"), "Missing BOTTOMRIGHT in PDF text: \(extracted)")

        // Verify TRUE 2D geometry (catches Y-axis double-flip bugs!)
        let bounds = pdfPage.bounds(for: .mediaBox)
        let topLeftMatches = pdf.findString("TOPLEFT", withOptions: [.caseInsensitive])
        let botRightMatches = pdf.findString("BOTTOMRIGHT", withOptions: [.caseInsensitive])
        XCTAssertFalse(topLeftMatches.isEmpty)
        XCTAssertFalse(botRightMatches.isEmpty)
        let tlBox = topLeftMatches[0].bounds(for: pdfPage)
        let brBox = botRightMatches[0].bounds(for: pdfPage)
        XCTAssertGreaterThan(tlBox.midY, bounds.midY, "TOPLEFT must sit in upper half of PDF page")
        XCTAssertLessThan(tlBox.midX, bounds.midX, "TOPLEFT must sit in left half of PDF page")
        XCTAssertLessThan(brBox.midY, bounds.midY, "BOTTOMRIGHT must sit in lower half of PDF page")
        XCTAssertGreaterThan(brBox.midX, bounds.midX, "BOTTOMRIGHT must sit in right half of PDF page")
    }

    // MARK: - 4. M1 Red Team: Crop-Away OCR Privacy Leak Prevention

    func testRedTeamCropInvalidatesStaleOCRSoSecretCannotLeakIntoPDF() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jpeg = try renderSyntheticDocumentJPEG(labels: [
            ("PUBLIC HEADER", CGPoint(x: 0.1, y: 0.85), 48),
            ("PRIVATE ACCOUNT 999888", CGPoint(x: 0.1, y: 0.20), 48),
        ])
        var doc = try await repo.createDocument(title: "Redaction Leak Test")
        let (d1, page) = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg)
        doc = d1
        let ocr = try LocalOCREngine.recognizeText(imageURL: repo.originalFileURL(docID: doc.id, page: page), processingRevision: page.edits.processingRevision)
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr)
        XCTAssertTrue(doc.pages[0].hasFreshOCR)

        // User crops away bottom half -> MUST immediately invalidate stale OCR!
        let topHalfCrop = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0, y: 1),
            topRight: NormalizedPoint(x: 1, y: 1),
            bottomRight: NormalizedPoint(x: 1, y: 0.5),
            bottomLeft: NormalizedPoint(x: 0, y: 0.5)
        )
        XCTAssertTrue(DocumentMutationEngine.updateCrop(in: &doc, pageID: page.id, cropQuad: topHalfCrop))
        XCTAssertFalse(doc.pages[0].hasFreshOCR)
        try await repo.saveManifest(doc)

        // Exporting before re-OCR must SKIP stale OCR so "999888" NEVER leaks into PDF text!
        let outPDF = tmpDir.appendingPathComponent("after_crop.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.skippedStaleOCRPages, 1)
        let pdfText = PDFDocument(url: outPDF)?.string ?? ""
        XCTAssertFalse(pdfText.contains("999888"), "CRITICAL PRIVACY LEAK: stale OCR leaked after crop!")
    }

    // MARK: - 5. M1 Red Team: Crash Recovery, Orphan Salvage & 30-Day Trash Archive

    func testRedTeamCrashRecoveryAndTrashArchive() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jpeg = try renderSyntheticDocumentJPEG(labels: [("PAGE ONE", CGPoint(x: 0.2, y: 0.5), 48)])
        let doc = try await repo.createDocument(title: "Interrupted Contract")
        _ = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg)

        // Simulate crash: orphaned page written to disk BEFORE manifest updated + leftover .tmp file!
        let orphanPageID = UUID()
        let orphanDir = repo.pageDirectory(docID: doc.id, pageID: orphanPageID)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try jpeg.write(to: orphanDir.appendingPathComponent("original.jpg"))
        try Data("partial".utf8).write(to: repo.documentDirectory(for: doc.id).appendingPathComponent(".manifest.json.dead.tmp"))

        // Create two trashed docs: one 10 days old (keep), one 35 days old (auto-purge)
        let recentTrash = try await repo.createDocument(title: "Recent Trash")
        _ = try await repo.moveDocumentToTrash(id: recentTrash.id, now: Date().addingTimeInterval(-10 * 86_400))
        let oldTrash = try await repo.createDocument(title: "Expired Trash")
        _ = try await repo.moveDocumentToTrash(id: oldTrash.id, now: Date().addingTimeInterval(-35 * 86_400))

        let report = try await repo.recoverInterruptedWrites()
        XCTAssertEqual(report.salvagedPageCount, 1)
        XCTAssertEqual(report.removedTempFiles, 1)
        XCTAssertEqual(report.purgedExpiredTrashCount, 1)

        let recoveredDoc = try await repo.loadDocument(id: doc.id)
        XCTAssertEqual(recoveredDoc.pages.count, 2, "Orphaned committed page must be salvaged on restart")

        let active = try await repo.listDocuments(includeTrashed: false)
        XCTAssertEqual(active.count, 1)
        let trashed = try await repo.listDocuments(onlyTrashed: true)
        XCTAssertEqual(trashed.count, 1)
        XCTAssertEqual(trashed[0].id, recentTrash.id)

        // Restore from Trash Archive
        _ = try await repo.restoreDocumentFromTrash(id: recentTrash.id)
        let activeAfterRestore = try await repo.listDocuments(includeTrashed: false)
        XCTAssertEqual(activeAfterRestore.count, 2)
    }

    // MARK: - 6. M1 Red Team: AES-256 Password-Protected PDF Verification

    func testRedTeamPasswordProtectedPDFEncryption() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jpeg = try renderSyntheticDocumentJPEG(labels: [("CONFIDENTIAL LAB REPORT", CGPoint(x: 0.1, y: 0.7), 44)])
        var doc = try await repo.createDocument(title: "Locked Lab Report")
        let (d1, page) = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg)
        doc = d1
        let ocr = try LocalOCREngine.recognizeText(imageURL: repo.originalFileURL(docID: doc.id, page: page), processingRevision: page.edits.processingRevision)
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr)

        let outPDF = tmpDir.appendingPathComponent("locked.pdf")
        let res = try await SearchablePDFEngine.exportPDF(
            document: doc,
            repository: repo,
            destinationURL: outPDF,
            options: PDFExportOptions(userPassword: "Paperkeep#2027")
        )
        XCTAssertTrue(res.isEncrypted)

        guard let locked = PDFDocument(url: outPDF) else { return XCTFail("Could not open locked PDF") }
        XCTAssertTrue(locked.isLocked)
        XCTAssertFalse(locked.unlock(withPassword: "WrongPassword"))
        XCTAssertTrue(locked.unlock(withPassword: "Paperkeep#2027"))
        XCTAssertTrue((locked.string ?? "").uppercased().contains("CONFIDENTIAL"))

        // Empirically audit the raw PDF encryption trailer (Apple CGPDFContext emits /Encrypt /V 2 /R 3 /Length 128).
        let rawBytes = try Data(contentsOf: outPDF)
        let ascii = String(decoding: rawBytes, as: UTF8.self)
        XCTAssertTrue(ascii.contains("/Encrypt"), "Missing /Encrypt dictionary in password-protected PDF")
        XCTAssertFalse(ascii.contains("CONFIDENTIAL"), "Plaintext OCR must NOT appear unencrypted in raw PDF bytes!")
    }

    // MARK: - 7. M1 Red Team: Dual-Sided Card One-Sheet + Handwritten Signature + Smart Receipt/Contact

    func testDualSidedCardSheetAndSignatureAndSmartMetadata() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let front = try renderSyntheticDocumentJPEG(width: 1200, height: 760, labels: [("MEDICARE FRONT", CGPoint(x: 0.1, y: 0.5), 48)])
        let back = try renderSyntheticDocumentJPEG(width: 1200, height: 760, labels: [("MEDICARE BACK", CGPoint(x: 0.1, y: 0.5), 48)])

        var doc = try await repo.createDocument(title: "Insurance Card", kind: .cardDualSided)
        let (d1, p1) = try await repo.appendCapturedPage(to: doc.id, originalData: front)
        doc = d1
        let (d2, p2) = try await repo.appendCapturedPage(to: doc.id, originalData: back, isCardBackSide: true)
        doc = d2

        let ocr1 = try LocalOCREngine.recognizeText(imageURL: repo.originalFileURL(docID: doc.id, page: p1), processingRevision: p1.edits.processingRevision)
        let ocr2 = try LocalOCREngine.recognizeText(imageURL: repo.originalFileURL(docID: doc.id, page: p2), processingRevision: p2.edits.processingRevision)
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p1.id, record: ocr1)
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p2.id, record: ocr2)

        // Add handwritten signature placement
        let sig = SignaturePlacement(
            strokes: [SignatureStroke(points: [NormalizedPoint(x: 0.05, y: 0.5), NormalizedPoint(x: 0.95, y: 0.6)])],
            placementRect: NormalizedRect(x: 0.5, y: 0.1, width: 0.35, height: 0.12)
        )
        XCTAssertTrue(DocumentMutationEngine.addSignature(in: &doc, pageID: p1.id, signature: sig))

        let outPDF = tmpDir.appendingPathComponent("card_sheet.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1, "2-sided card must combine cleanly onto ONE printable sheet")
        let txt = (PDFDocument(url: outPDF)?.string ?? "").uppercased()
        XCTAssertTrue(txt.contains("FRONT") && txt.contains("BACK"))

        // Receipt & Contact extractors
        let rec = DocumentMutationEngine.extractReceiptInfo(from: "HEB GROCERY #42\n01/01/2027\nSUBTOTAL 39.10\nTAX 3.08\nTOTAL $42.18\nVISA")
        XCTAssertEqual(rec?.merchant, "HEB GROCERY #42")
        XCTAssertEqual(rec?.totalAmount, "$42.18")
        XCTAssertEqual(rec?.dateText, "01/01/2027")

        let card = DocumentMutationEngine.extractContactInfo(from: "Dr. Elena Morales\nBoerne Family Clinic\n(830) 555-0194\nelena@boerneclinic.example")
        XCTAssertEqual(card?.fullName, "Dr. Elena Morales")
        XCTAssertEqual(card?.phone, "(830) 555-0194")
        XCTAssertEqual(card?.email, "elena@boerneclinic.example")
    }

    // MARK: - 8. M1 Red Team: 100-Page Streaming PDF Memory Safety Benchmark!

    func testRedTeam100PageStreamingPDFBoundedMemory() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var doc = try await repo.createDocument(title: "100 Page Contract Stress")

        let sampleOCR = OCRPageRecord(
            processingRevision: 1,
            lines: [
                OCRLineRecord(
                    text: "CONTRACT CLAUSE PAGE",
                    box: NormalizedRect(x: 0.15, y: 0.85, width: 0.6, height: 0.04),
                    confidence: 0.99
                )
            ]
        )

        // Generate 10 distinct high-res JPEG variations (~80-120 KiB each, unique pixels) rotated across 100 pages
        // so CoreGraphics cannot trivially deduplicate all 100 pages into 1 XObject!
        var pageJPEGs: [Data] = []
        for variant in 0..<10 {
            let jpeg = try renderSyntheticDocumentJPEG(
                width: 1600,
                height: 2200,
                labels: [
                    ("CONTRACT SECTION \(variant)", CGPoint(x: 0.12, y: 0.88), 54),
                    ("UNIQUE CLAUSE \(variant * 97 + 13)", CGPoint(x: 0.12, y: 0.50), 46),
                    ("FOOTER REF \(variant)", CGPoint(x: 0.12, y: 0.12), 40),
                ]
            )
            pageJPEGs.append(jpeg)
        }

        for i in 1...100 {
            let jpeg = pageJPEGs[(i - 1) % pageJPEGs.count]
            let (d, p) = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg, pixelWidth: 1600, pixelHeight: 2200)
            doc = d
            var pageOCR = sampleOCR
            pageOCR.lines[0].text = "CONTRACT CLAUSE PAGE \(i)"
            doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p.id, record: pageOCR)
        }

        let rssBefore = currentResidentMemoryMiB()
        let outPDF = tmpDir.appendingPathComponent("contract_100p.pdf")
        let t0 = Date()
        let res = try await SearchablePDFEngine.exportPDF(
            document: doc,
            repository: repo,
            destinationURL: outPDF,
            options: PDFExportOptions(maxLongEdgePixels: 2200)
        )
        let elapsed = Date().timeIntervalSince(t0)
        let rssAfter = currentResidentMemoryMiB()
        let deltaMiB = rssAfter - rssBefore

        print(String(format: "[M1 BENCHMARK] 100-page searchable PDF: %.2fs | %.2f MiB file | RSS before=%.1f MiB after=%.1f MiB delta=%.1f MiB",
                     elapsed, Double(res.fileSizeBytes) / (1024.0 * 1024.0), rssBefore, rssAfter, deltaMiB))

        XCTAssertEqual(res.pageCount, 100)
        XCTAssertEqual(res.includedSearchableTextPages, 100)
        // Bounded working memory: 100 pages of 1600x2200 uncompressed would be ~1,400 MiB! Streaming must stay dramatically lower!
        XCTAssertLessThan(deltaMiB, 220.0, "100-page streaming PDF accumulated too much RAM (delta \(deltaMiB) MiB)")

        guard let reopened = PDFDocument(url: outPDF) else { return XCTFail("Failed to reopen 100-page PDF") }
        XCTAssertEqual(reopened.pageCount, 100)
        XCTAssertTrue((reopened.page(at: 0)?.string ?? "").contains("PAGE 1"))
        XCTAssertTrue((reopened.page(at: 99)?.string ?? "").contains("PAGE 100"))
    }

    private func currentResidentMemoryMiB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }
}
