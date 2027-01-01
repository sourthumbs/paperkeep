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

    func testQuadValidationRejectsSkewedPolygonsAndRegularizesPerpendicularRectangles() {
        // 1. Hardware AVFoundation captureDevicePoint mapping for portrait back camera (.right)
        let tl = CoordinateMath.visionPortraitToCaptureDevicePoint(NormalizedPoint(x: 0, y: 1))
        let tr = CoordinateMath.visionPortraitToCaptureDevicePoint(NormalizedPoint(x: 1, y: 1))
        let br = CoordinateMath.visionPortraitToCaptureDevicePoint(NormalizedPoint(x: 1, y: 0))
        let bl = CoordinateMath.visionPortraitToCaptureDevicePoint(NormalizedPoint(x: 0, y: 0))
        XCTAssertEqual(tl.x, 0, accuracy: 0.001); XCTAssertEqual(tl.y, 1, accuracy: 0.001)
        XCTAssertEqual(tr.x, 0, accuracy: 0.001); XCTAssertEqual(tr.y, 0, accuracy: 0.001)
        XCTAssertEqual(br.x, 1, accuracy: 0.001); XCTAssertEqual(br.y, 0, accuracy: 0.001)
        XCTAssertEqual(bl.x, 1, accuracy: 0.001); XCTAssertEqual(bl.y, 1, accuracy: 0.001)

        // 2. Wildly skewed unequal kite/trapezoid (like a bad monitor/book segmentation) MUST BE REJECTED!
        let skewedTrapezoid = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.12, y: 0.88),
            topRight: NormalizedPoint(x: 0.56, y: 0.90),
            bottomRight: NormalizedPoint(x: 0.94, y: 0.24),
            bottomLeft: NormalizedPoint(x: 0.14, y: 0.12)
        )
        XCTAssertNil(
            CoordinateMath.validateAndRegularizeQuad(skewedTrapezoid, imageAspect: 0.75),
            "Skewed unequal polygon must be rejected so it never cuts off part of a screen or book!"
        )

        // 3. Slightly noisy perpendicular rectangle MUST snap cleanly into a crisp 90-deg rectangle with outward safety margin!
        let noisyPerp = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.14, y: 0.84),
            topRight: NormalizedPoint(x: 0.87, y: 0.85),
            bottomRight: NormalizedPoint(x: 0.86, y: 0.16),
            bottomLeft: NormalizedPoint(x: 0.15, y: 0.15)
        )
        guard let clean = CoordinateMath.validateAndRegularizeQuad(noisyPerp, imageAspect: 0.75, outwardPadding: 0.015) else {
            return XCTFail("Expected clean perpendicular quad to validate")
        }
        // Opposite edges must now be virtually equal (clean symmetrical rectangle!)
        let topW = hypot((clean.topRight.x - clean.topLeft.x) * 0.75, clean.topRight.y - clean.topLeft.y)
        let botW = hypot((clean.bottomRight.x - clean.bottomLeft.x) * 0.75, clean.bottomRight.y - clean.bottomLeft.y)
        let leftH = hypot((clean.topLeft.x - clean.bottomLeft.x) * 0.75, clean.topLeft.y - clean.bottomLeft.y)
        let rightH = hypot((clean.topRight.x - clean.bottomRight.x) * 0.75, clean.topRight.y - clean.bottomRight.y)
        XCTAssertEqual(topW, botW, accuracy: 0.005)
        XCTAssertEqual(leftH, rightH, accuracy: 0.005)
        // Outward safety margin ensures it expands slightly rather than slicing into the text!
        XCTAssertGreaterThan(CoordinateMath.quadArea(clean), CoordinateMath.quadArea(noisyPerp))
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
        policy.markCaptureCommitted(quad: baseQuad, at: 1.5, isCardFront: true)
        for step in 0..<20 {
            let d = policy.process(FrameObservation(timestamp: 2.0 + Double(step) * 0.25, quad: baseQuad, confidence: 0.95, sharpnessScore: 0.9, sceneDeltaFromLastCapture: 0.05))
            XCTAssertFalse(d.shouldAutoCapture, "Must suppress duplicate capture of same card front")
            XCTAssertEqual(d.guidance, .turnCardOver)
        }
        // Unknown (nil) delta MUST NEVER trigger automatic recapture either!
        for step in 0..<20 {
            let d = policy.process(FrameObservation(timestamp: 8.0 + Double(step) * 0.25, quad: baseQuad, confidence: 0.95, sharpnessScore: 0.9, sceneDeltaFromLastCapture: nil))
            XCTAssertFalse(d.shouldAutoCapture, "M5 P0: nil sceneDelta must NEVER authorize duplicate auto-capture!")
        }
        // Brief detector flicker (0.2s) followed by same unchanged page MUST NOT re-fire!
        _ = policy.process(FrameObservation(timestamp: 14.0, quad: nil, confidence: 0.0))
        _ = policy.process(FrameObservation(timestamp: 14.2, quad: nil, confidence: 0.0))
        for step in 0..<10 {
            let d = policy.process(FrameObservation(timestamp: 14.4 + Double(step) * 0.2, quad: baseQuad, confidence: 0.95, sharpnessScore: 0.9, sceneDeltaFromLastCapture: 0.06))
            XCTAssertFalse(d.shouldAutoCapture, "Brief detector blink must NOT trigger duplicate capture of same page!")
        }
        // Sustained visual change (new page, delta=0.48) AFTER cooldown MUST re-arm and capture the new page!
        var secondCaptured = false
        for step in 0..<18 {
            let d = policy.process(FrameObservation(timestamp: 17.0 + Double(step) * 0.15, quad: baseQuad, confidence: 0.95, sharpnessScore: 0.9, sceneDeltaFromLastCapture: 0.48))
            if d.shouldAutoCapture { secondCaptured = true; break }
        }
        XCTAssertTrue(secondCaptured, "Genuinely new page with sustained visual change must re-arm and capture!")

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
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr).document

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
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr).document
        XCTAssertTrue(doc.pages[0].hasFreshOCR)

        // User crops away bottom half -> MUST immediately invalidate stale OCR AND physically remove cropped pixels!
        let topHalfCrop = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0, y: 1),
            topRight: NormalizedPoint(x: 1, y: 1),
            bottomRight: NormalizedPoint(x: 1, y: 0.5),
            bottomLeft: NormalizedPoint(x: 0, y: 0.5)
        )
        XCTAssertTrue(DocumentMutationEngine.updateCrop(in: &doc, pageID: page.id, cropQuad: topHalfCrop))
        XCTAssertFalse(doc.pages[0].hasFreshOCR)
        try await repo.saveManifest(doc)

        // P0.1: Stale in-flight OCR completing AFTER crop MUST be discarded!
        let staleResult = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr)
        XCTAssertFalse(staleResult.committed, "Stale OCR from revision 1 MUST be rejected after crop bumped revision to 2!")

        // P0.3: Physically render the cropped region -> discarded pixels ("999888") MUST NOT survive even if re-OCR'd!
        let processed = try ImageProcessingEngine.processPage(
            originalURL: repo.originalFileURL(docID: doc.id, page: doc.pages[0]),
            edits: doc.pages[0].edits
        )
        doc = try await repo.saveProcessedAssets(
            docID: doc.id,
            pageID: page.id,
            expectedRevision: doc.pages[0].edits.processingRevision,
            processedData: processed.jpegData,
            thumbnailData: processed.thumbnailData,
            pixelWidth: processed.pixelWidth,
            pixelHeight: processed.pixelHeight
        ).document
        let procURL = repo.processedFileURL(docID: doc.id, page: doc.pages[0])!
        let postCropOCR = try LocalOCREngine.recognizeText(imageURL: procURL, processingRevision: doc.pages[0].edits.processingRevision)
        XCTAssertFalse(postCropOCR.fullText.contains("999888"), "CRITICAL P0.3 LEAK: cropped-out pixels still visible in processed asset!")
        XCTAssertTrue(postCropOCR.fullText.uppercased().contains("PUBLIC"), "Kept top half must remain legible!")
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: postCropOCR).document

        let outPDF = tmpDir.appendingPathComponent("after_crop.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.includedSearchableTextPages, 1)
        let pdfText = PDFDocument(url: outPDF)?.string ?? ""
        XCTAssertFalse(pdfText.contains("999888"), "CRITICAL PRIVACY LEAK: cropped-out secret leaked into PDF text!")
        XCTAssertTrue(pdfText.uppercased().contains("PUBLIC"))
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
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr).document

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
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p1.id, record: ocr1).document
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p2.id, record: ocr2).document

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
            doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p.id, record: pageOCR).document
        }

        final class PeakTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var peak: Double
            init(_ initial: Double) { self.peak = initial }
            func record(_ v: Double) {
                lock.lock(); defer { lock.unlock() }
                if v > peak { peak = v }
            }
            var value: Double {
                lock.lock(); defer { lock.unlock() }
                return peak
            }
        }

        let fpBefore = currentPhysicalFootprintMiB()
        let tracker = PeakTracker(fpBefore)
        let outPDF = tmpDir.appendingPathComponent("contract_100p.pdf")
        let t0 = Date()
        let res = try await SearchablePDFEngine.exportPDF(
            document: doc,
            repository: repo,
            destinationURL: outPDF,
            options: PDFExportOptions(maxLongEdgePixels: 2200),
            onProgress: { _, _ in
                tracker.record(Self.samplePhysicalFootprintMiB())
            }
        )
        let elapsed = Date().timeIntervalSince(t0)
        let fpAfter = currentPhysicalFootprintMiB()
        let fpPeak = tracker.value
        let peakDeltaMiB = max(0, fpPeak - fpBefore)

        print(String(format: "[M1.1 BENCHMARK] 100-page searchable PDF: %.2fs | %.2f MiB file | phys_footprint before=%.1f peak=%.1f after=%.1f MiB (peak_delta=%.1f MiB)",
                     elapsed, Double(res.fileSizeBytes) / (1024.0 * 1024.0), fpBefore, fpPeak, fpAfter, peakDeltaMiB))

        XCTAssertEqual(res.pageCount, 100)
        XCTAssertEqual(res.includedSearchableTextPages, 100)
        XCTAssertLessThan(peakDeltaMiB, 160.0, "100-page streaming PDF peak phys_footprint delta too high (\(peakDeltaMiB) MiB)")

        guard let reopened = PDFDocument(url: outPDF) else { return XCTFail("Failed to reopen 100-page PDF") }
        XCTAssertEqual(reopened.pageCount, 100)
        XCTAssertTrue((reopened.page(at: 0)?.string ?? "").contains("PAGE 1"))
        XCTAssertTrue((reopened.page(at: 99)?.string ?? "").contains("PAGE 100"))
    }

    // MARK: - 9. M1.1 Red Team: Export Lease Concurrency (Retake & Delete Mid-Export) + Deletion Tombstone + Transparent PNG + Multilingual

    func testRedTeamExportLeaseProtectsAgainstConcurrentRetakeAndDelete() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let oldJPEG = try renderSyntheticDocumentJPEG(labels: [("ORIGINAL SNAPSHOT", CGPoint(x: 0.1, y: 0.6), 48)])
        let newJPEG = try renderSyntheticDocumentJPEG(labels: [("RETAKEN VERSION", CGPoint(x: 0.1, y: 0.6), 48)])

        var doc = try await repo.createDocument(title: "Concurrent Export Test")
        let (d1, p1) = try await repo.appendCapturedPage(to: doc.id, originalData: oldJPEG)
        doc = d1
        let ocr1 = try LocalOCREngine.recognizeText(imageURL: repo.originalFileURL(docID: doc.id, page: p1), processingRevision: 1)
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p1.id, record: ocr1).document

        // Acquire lease BEFORE user retakes & deletes page!
        let lease = try await repo.acquireExportLease(for: doc.id)
        let leaseAssetPath = lease.pages[0].assetURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: leaseAssetPath))

        // Concurrent retake + delete while export lease is active!
        _ = try await repo.retakePage(docID: doc.id, pageID: p1.id, newOriginalData: newJPEG)
        _ = try await repo.deletePage(docID: doc.id, pageID: p1.id)

        // P0.1: Stale OCR on deleted page MUST be discarded!
        let deadCommit = try await repo.saveOCRRecord(docID: doc.id, pageID: p1.id, record: ocr1)
        XCTAssertFalse(deadCommit.committed)

        // P0.2: Leased export MUST STILL SUCCEED coherently with original snapshot!
        let outPDF = tmpDir.appendingPathComponent("leased.pdf")
        let res = try await SearchablePDFEngine.exportLeasedPDF(lease: lease, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1)
        XCTAssertTrue((PDFDocument(url: outPDF)?.string ?? "").uppercased().contains("ORIGINAL"))

        // P0.4: Crash recovery MUST NOT resurrect the intentionally deleted page (tombstone check)!
        let rec = try await repo.recoverInterruptedWrites()
        XCTAssertEqual(rec.salvagedPageCount, 0)
        let reloaded = try await repo.loadDocument(id: doc.id)
        XCTAssertTrue(reloaded.pages.isEmpty, "Deleted page must NEVER be resurrected by crash recovery!")
    }

    func testRedTeamTransparentPNGOnWhiteAndMultilingualUnicodeSearch() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Render a transparent PNG (alpha = 0 background!) with accented multilingual text
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: 1200, height: 800)) // 100% transparent background!
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 52, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Café résumé naïve", attributes: [
            .font: font, .foregroundColor: CGColor(gray: 0.05, alpha: 1.0),
        ]))
        ctx.textPosition = CGPoint(x: 100, y: 400)
        CTLineDraw(line, ctx)
        let pngData = NSMutableData()
        let dest = CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)

        var doc = try await repo.createDocument(title: "Multilingual PNG")
        let (d1, p1) = try await repo.appendCapturedPage(to: doc.id, originalData: pngData as Data, fileExtension: "png")
        doc = d1
        let ocr = OCRPageRecord(
            processingRevision: 1,
            lines: [OCRLineRecord(text: "Café résumé naïve façade", box: NormalizedRect(x: 0.08, y: 0.45, width: 0.75, height: 0.08), confidence: 0.99)]
        )
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: p1.id, record: ocr).document

        let outPDF = tmpDir.appendingPathComponent("multilingual_png.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1)
        let txt = (PDFDocument(url: outPDF)?.string ?? "").precomposedStringWithCanonicalMapping
        XCTAssertTrue(txt.contains("Café") && txt.contains("résumé") && txt.contains("naïve"), "Multilingual Unicode failed roundtrip: \(txt)")
    }

    // MARK: - 10. M1.1 Red Team: EXIF Orientation 6 JPEG, Rotated PDF Import & Corrupt Asset Safety

    func testRedTeamEXIFOrientation6AlignedOCRAndPDF() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Render an upright portrait page, rotate its raw pixels 90° CCW, and tag EXIF Orientation = 6 (90° CW)
        // just like an iPhone portrait camera capture!
        let uprightJPEG = try renderSyntheticDocumentJPEG(
            width: 1000,
            height: 1400,
            labels: [
                ("EXIF HEADER TOP", CGPoint(x: 0.12, y: 0.86), 44),
                ("EXIF FOOTER BOT", CGPoint(x: 0.12, y: 0.12), 44),
            ]
        )
        guard let src = CGImageSourceCreateWithData(uprightJPEG as CFData, nil),
              let uprightCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return XCTFail("Failed to decode upright test image")
        }
        // Raw buffer is 1400x1000 rotated 90° CCW so EXIF Orientation 6 brings it back upright (1000x1400)!
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: 1400, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return XCTFail("Failed to create rotated context") }
        ctx.translateBy(x: 1400, y: 0)
        ctx.rotate(by: .pi / 2)
        ctx.draw(uprightCG, in: CGRect(x: 0, y: 0, width: 1000, height: 1400))
        guard let rawRotated = ctx.makeImage() else { return XCTFail("Failed to make rotated image") }

        let exif6Data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(exif6Data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return XCTFail("Failed to make JPEG destination")
        }
        let destProps: [CFString: Any] = [
            kCGImagePropertyOrientation: Int(6),
            kCGImageDestinationLossyCompressionQuality: 0.9,
        ]
        CGImageDestinationAddImage(dest, rawRotated, destProps as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        var doc = try await repo.createDocument(title: "EXIF 6 Orientation Check")
        let (d1, page) = try await repo.appendCapturedPage(to: doc.id, originalData: exif6Data as Data)
        doc = d1

        let origURL = repo.originalFileURL(docID: doc.id, page: page)
        let ocr = try LocalOCREngine.recognizeText(imageURL: origURL, processingRevision: page.edits.processingRevision)
        XCTAssertTrue(ocr.fullText.uppercased().contains("EXIF HEADER"), "OCR failed on EXIF-6 image: \(ocr.fullText)")
        XCTAssertTrue(ocr.fullText.uppercased().contains("EXIF FOOTER"), "OCR missed footer on EXIF-6 image: \(ocr.fullText)")
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr).document

        let outPDF = tmpDir.appendingPathComponent("exif6.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1)

        guard let pdf = PDFDocument(url: outPDF), let pdfPage = pdf.page(at: 0) else {
            return XCTFail("Failed to reopen EXIF-6 exported PDF")
        }
        let bounds = pdfPage.bounds(for: .mediaBox)
        XCTAssertGreaterThan(bounds.height, bounds.width, "EXIF-6 portrait page must export as portrait, not sideways!")
        let headerMatches = pdf.findString("HEADER", withOptions: [.caseInsensitive])
        let footerMatches = pdf.findString("FOOTER", withOptions: [.caseInsensitive])
        XCTAssertFalse(headerMatches.isEmpty)
        XCTAssertFalse(footerMatches.isEmpty)
        XCTAssertGreaterThan(headerMatches[0].bounds(for: pdfPage).midY, footerMatches[0].bounds(for: pdfPage).midY)
    }

    func testRedTeamRotatedImportedPDFVectorPassthrough() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Build a synthetic source PDF with real vector text and /Rotate = 90
        let srcPDFURL = tmpDir.appendingPathComponent("source_rotated.pdf")
        var box = CGRect(x: 0, y: 0, width: 792, height: 612)
        guard let ctx = CGContext(srcPDFURL as CFURL, mediaBox: &box, nil) else {
            return XCTFail("Could not create synthetic source PDF")
        }
        ctx.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 36, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "VECTOR IMPORT PRESERVED", attributes: [
            .font: font, .foregroundColor: CGColor(gray: 0.1, alpha: 1.0),
        ]))
        ctx.textPosition = CGPoint(x: 72, y: 300)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()

        guard let pdfDoc = PDFDocument(url: srcPDFURL), let p0 = pdfDoc.page(at: 0) else {
            return XCTFail("Failed to reopen synthetic source PDF")
        }
        p0.rotation = 90
        XCTAssertTrue(pdfDoc.write(to: srcPDFURL))
        let pdfBytes = try Data(contentsOf: srcPDFURL)

        let doc = try await repo.createDocument(title: "Imported Rotated PDF")
        let (d1, _) = try await repo.appendCapturedPage(
            to: doc.id,
            originalData: pdfBytes,
            fileExtension: "pdf",
            sourceKind: .pdfImport,
            sourcePDFPageIndex: 0
        )

        let outPDF = tmpDir.appendingPathComponent("passthrough_out.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: d1, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1)
        guard let exported = PDFDocument(url: outPDF), let ep0 = exported.page(at: 0) else {
            return XCTFail("Failed to open passthrough PDF")
        }
        XCTAssertTrue((exported.string ?? "").uppercased().contains("VECTOR IMPORT PRESERVED"))
        let eb = ep0.bounds(for: .mediaBox)
        XCTAssertGreaterThan(eb.height, eb.width, "Rotated 792x612 (/Rotate 90) page must export upright portrait!")
    }

    func testRedTeamCorruptAndTruncatedAssetsFailGracefully() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let garbage = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x00]) // truncated JPEG header
        let doc = try await repo.createDocument(title: "Corrupt Asset Check")
        let (d1, page) = try await repo.appendCapturedPage(to: doc.id, originalData: garbage)

        XCTAssertThrowsError(try LocalOCREngine.recognizeText(
            imageURL: repo.originalFileURL(docID: d1.id, page: page),
            processingRevision: 1
        ))

        let outPDF = tmpDir.appendingPathComponent("corrupt_out.pdf")
        do {
            _ = try await SearchablePDFEngine.exportPDF(document: d1, repository: repo, destinationURL: outPDF)
            XCTFail("Expected unreadablePageAsset error on corrupt bytes")
        } catch let err as PDFExportError {
            if case .unreadablePageAsset = err {
                // Expected clean typed failure!
            } else {
                XCTFail("Unexpected PDFExportError: \(err)")
            }
        }
    }

    // MARK: - 11. M5 Red Team: LumaFingerprint, Granular Photo Adjustments, Outer Dead-Border Trim & Multi-Color Vector Ink

    func testM5LumaFingerprintAdjustmentsTrimAndMultiColorInk() async throws {
        // 1. LumaFingerprint invariance under global brightness shift vs real page change
        var pageA = [Float](repeating: 0.95, count: 1024)
        for row in 4..<12 { for col in 4..<28 { pageA[row * 32 + col] = 0.15 } }
        let pageADimmer = pageA.map { max(0, $0 * 0.72) } // Torch/shadow shift on SAME page!
        var pageB = [Float](repeating: 0.95, count: 1024)
        for row in 18..<28 { for col in 2..<14 { pageB[row * 32 + col] = 0.12 } }

        let fpA = LumaFingerprint(gridSize: 32, rawLuma01: pageA)
        let fpADimmer = LumaFingerprint(gridSize: 32, rawLuma01: pageADimmer)
        let fpB = LumaFingerprint(gridSize: 32, rawLuma01: pageB)
        XCTAssertLessThan(fpA.distance(to: fpADimmer), 0.12, "Torch/brightness change on same page must stay low distance")
        XCTAssertGreaterThan(fpA.distance(to: fpB), 0.35, "Different page must produce high visual distance")

        // 2. SignatureInkSwatch hex parsing, formatting & contrast check
        let crimson = SignatureInkSwatch.parseSRGBHex("#A21D32")
        XCTAssertEqual(SignatureInkSwatch.formatSRGBHex(r: crimson.r, g: crimson.g, b: crimson.b), "#A21D32")
        XCTAssertFalse(SignatureInkSwatch.isLowContrastOnWhite("#A21D32"))
        XCTAssertTrue(SignatureInkSwatch.isLowContrastOnWhite("#FFF9B0"))

        // 3. PageAdjustments render + backward-compatible decoding + outer dead-border trim preserves text!
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jpeg = try renderSyntheticDocumentJPEG(
            width: 1200,
            height: 1600,
            labels: [
                ("TOP EDGE HEADER", CGPoint(x: 0.18, y: 0.80), 42),
                ("BOTTOM EDGE FOOTER", CGPoint(x: 0.18, y: 0.20), 42),
            ]
        )
        var doc = try await repo.createDocument(title: "M5 Adjustments & Color Ink")
        let (d1, page) = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg)
        doc = d1

        let customAdj = PageAdjustments(exposureEV: 0.45, contrast: 1.25, shadowLift: 0.35, highlightRecovery: 0.2, sharpness: 0.4, warmth: -0.15, saturation: 1.1)
        XCTAssertTrue(DocumentMutationEngine.updateAdjustments(in: &doc, pageID: page.id, adjustments: customAdj))
        XCTAssertTrue(DocumentMutationEngine.updateCrop(in: &doc, pageID: page.id, cropQuad: NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.04, y: 0.96),
            topRight: NormalizedPoint(x: 0.96, y: 0.96),
            bottomRight: NormalizedPoint(x: 0.96, y: 0.04),
            bottomLeft: NormalizedPoint(x: 0.04, y: 0.04)
        )))

        // Add multi-color vector signatures (Crimson Red + Forest Green)
        let sigRed = SignaturePlacement(
            strokes: [SignatureStroke(points: [NormalizedPoint(x: 0.1, y: 0.3), NormalizedPoint(x: 0.9, y: 0.7)])],
            placementRect: NormalizedRect(x: 0.1, y: 0.05, width: 0.35, height: 0.1),
            inkHex: "#A21D32"
        )
        let sigGreen = SignaturePlacement(
            strokes: [SignatureStroke(points: [NormalizedPoint(x: 0.1, y: 0.7), NormalizedPoint(x: 0.9, y: 0.3)])],
            placementRect: NormalizedRect(x: 0.55, y: 0.05, width: 0.35, height: 0.1),
            inkHex: "#145C38"
        )
        XCTAssertTrue(DocumentMutationEngine.addSignature(in: &doc, pageID: page.id, signature: sigRed))
        XCTAssertTrue(DocumentMutationEngine.addSignature(in: &doc, pageID: page.id, signature: sigGreen))
        try await repo.saveManifest(doc)

        let processed = try ImageProcessingEngine.processPage(
            originalURL: repo.originalFileURL(docID: doc.id, page: doc.pages[0]),
            edits: doc.pages[0].edits,
            trimDeadOuterMargin: true
        )
        // Outer dead margin should trim cleanly while keeping both TOP and BOTTOM text intact!
        XCTAssertLessThan(processed.pixelHeight, 1540)
        doc = try await repo.saveProcessedAssets(
            docID: doc.id, pageID: page.id, expectedRevision: doc.pages[0].edits.processingRevision,
            processedData: processed.jpegData, thumbnailData: processed.thumbnailData,
            pixelWidth: processed.pixelWidth, pixelHeight: processed.pixelHeight
        ).document
        let ocr = try LocalOCREngine.recognizeText(imageURL: repo.processedFileURL(docID: doc.id, page: doc.pages[0])!, processingRevision: doc.pages[0].edits.processingRevision)
        XCTAssertTrue(ocr.fullText.uppercased().contains("TOP EDGE"), "Trim must never clip top text: \(ocr.fullText)")
        XCTAssertTrue(ocr.fullText.uppercased().contains("BOTTOM EDGE"), "Trim must never clip bottom text: \(ocr.fullText)")
        doc = try await repo.saveOCRRecord(docID: doc.id, pageID: page.id, record: ocr).document

        // Fast interactive preview renders cleanly too
        let previewCG = try ImageProcessingEngine.renderAdjustmentPreview(
            originalURL: repo.originalFileURL(docID: doc.id, page: doc.pages[0]),
            edits: doc.pages[0].edits
        )
        XCTAssertGreaterThan(previewCG.width, 100)

        let outPDF = tmpDir.appendingPathComponent("m5_multicolor.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1)
    }

    // MARK: - 12. M6 Red Team: Structured Layout Reconstruction (Headings, Lists, Tables, 2-Columns, Hyphenation) & OOXML .docx Security

    func testM6StructuredLayoutHeadingsListsTablesTwoColumnsAndHyphenation() {
        // 1. Hyphenation de-wrapping vs genuine hyphenated codes
        XCTAssertEqual(DocumentLayoutEngine.joinLinesRepairingHyphenation("important docu-", "ment section"), "important document section")
        XCTAssertEqual(DocumentLayoutEngine.joinLinesRepairingHyphenation("Tested for COVID-", "19 vaccine"), "Tested for COVID- 19 vaccine")
        XCTAssertEqual(DocumentLayoutEngine.joinLinesRepairingHyphenation("Order REF-", "4281"), "Order REF- 4281")

        // 2. Single-column document with H1, paragraph with hyphen wrap, bullet + numbered lists, table with empty cell, and low-confidence warning!
        let rec = OCRPageRecord(
            processingRevision: 1,
            lines: [
                OCRLineRecord(text: "Annual Wellness Summary", box: NormalizedRect(x: 0.18, y: 0.90, width: 0.64, height: 0.048), confidence: 0.99),
                OCRLineRecord(text: "Your blood pressure and labora-", box: NormalizedRect(x: 0.08, y: 0.82, width: 0.78, height: 0.022), confidence: 0.97),
                OCRLineRecord(text: "tory results look healthy today.", box: NormalizedRect(x: 0.08, y: 0.79, width: 0.74, height: 0.022), confidence: 0.96),
                OCRLineRecord(text: "• Take Vitamin D3 daily", box: NormalizedRect(x: 0.10, y: 0.71, width: 0.55, height: 0.022), confidence: 0.95),
                OCRLineRecord(text: "1. Schedule 6-month follow-up", box: NormalizedRect(x: 0.10, y: 0.67, width: 0.60, height: 0.022), confidence: 0.94, words: [
                    OCRWordBox(text: "follow-up", box: NormalizedRect(x: 0.45, y: 0.67, width: 0.18, height: 0.022), confidence: 0.58)
                ]),
                // Aligned 3-column table with an empty middle cell in row 2
                OCRLineRecord(text: "Test", box: NormalizedRect(x: 0.08, y: 0.56, width: 0.14, height: 0.022), confidence: 0.99),
                OCRLineRecord(text: "Result", box: NormalizedRect(x: 0.42, y: 0.56, width: 0.16, height: 0.022), confidence: 0.99),
                OCRLineRecord(text: "Range", box: NormalizedRect(x: 0.72, y: 0.56, width: 0.16, height: 0.022), confidence: 0.99),
                OCRLineRecord(text: "Glucose", box: NormalizedRect(x: 0.08, y: 0.51, width: 0.16, height: 0.022), confidence: 0.98),
                OCRLineRecord(text: "92 mg/dL", box: NormalizedRect(x: 0.42, y: 0.51, width: 0.18, height: 0.022), confidence: 0.98),
                OCRLineRecord(text: "70-99", box: NormalizedRect(x: 0.72, y: 0.51, width: 0.14, height: 0.022), confidence: 0.98),
                OCRLineRecord(text: "Notes", box: NormalizedRect(x: 0.08, y: 0.46, width: 0.14, height: 0.022), confidence: 0.97),
                OCRLineRecord(text: "Normal", box: NormalizedRect(x: 0.72, y: 0.46, width: 0.15, height: 0.022), confidence: 0.97),
            ]
        )

        let structured = DocumentLayoutEngine.reconstruct(title: "Wellness Summary", pageRecords: [(UUID(), rec)])
        XCTAssertEqual(structured.pages.count, 1)
        let blocks = structured.pages[0].blocks

        // Heading 1
        if case .heading(_, let level, let txt, _, _) = blocks[0] {
            XCTAssertEqual(level, 1)
            XCTAssertEqual(txt, "Annual Wellness Summary")
        } else { XCTFail("Expected H1 heading first, got: \(blocks[0])") }

        // De-hyphenated flowing paragraph
        if case .paragraph(_, let txt, _, _) = blocks[1] {
            XCTAssertTrue(txt.contains("laboratory results"), "Expected de-hyphenated paragraph, got: \(txt)")
        } else { XCTFail("Expected paragraph second, got: \(blocks[1])") }

        // Bullet + Ordered List
        if case .listItem(_, .bullet, let txt, _) = blocks[2] {
            XCTAssertEqual(txt, "Take Vitamin D3 daily")
        } else { XCTFail("Expected bullet list item, got: \(blocks[2])") }
        if case .listItem(_, .ordered, let txt, _) = blocks[3] {
            XCTAssertEqual(txt, "Schedule 6-month follow-up")
        } else { XCTFail("Expected ordered list item, got: \(blocks[3])") }

        // Table with header row & preserved empty cell!
        if case .table(_, let rows, let hasHeader, _) = blocks[4] {
            XCTAssertTrue(hasHeader)
            XCTAssertEqual(rows.count, 3)
            XCTAssertEqual(rows[0], ["Test", "Result", "Range"])
            XCTAssertEqual(rows[1], ["Glucose", "92 mg/dL", "70-99"])
            XCTAssertEqual(rows[2], ["Notes", "", "Normal"])
        } else { XCTFail("Expected 3x3 table block, got: \(blocks[4])") }

        // Low-confidence warning recalled!
        XCTAssertEqual(structured.warnings.count, 1)
        XCTAssertEqual(structured.warnings[0].wordText, "follow-up")

        // 3. Two-column reading order (full-width banner -> left col top-to-bottom -> right col top-to-bottom!)
        let twoColRec = OCRPageRecord(
            processingRevision: 1,
            lines: [
                OCRLineRecord(text: "NEWSLETTER EDITION", box: NormalizedRect(x: 0.12, y: 0.90, width: 0.76, height: 0.045), confidence: 0.99),
                OCRLineRecord(text: "Left column first line of text", box: NormalizedRect(x: 0.06, y: 0.80, width: 0.40, height: 0.020), confidence: 0.98),
                OCRLineRecord(text: "Right column first line of text", box: NormalizedRect(x: 0.54, y: 0.80, width: 0.40, height: 0.020), confidence: 0.98),
                OCRLineRecord(text: "Left column second line here.", box: NormalizedRect(x: 0.06, y: 0.77, width: 0.40, height: 0.020), confidence: 0.98),
                OCRLineRecord(text: "Right column second line here.", box: NormalizedRect(x: 0.54, y: 0.77, width: 0.40, height: 0.020), confidence: 0.98),
                OCRLineRecord(text: "Left column third line content", box: NormalizedRect(x: 0.06, y: 0.70, width: 0.40, height: 0.020), confidence: 0.98),
                OCRLineRecord(text: "Right column third line content", box: NormalizedRect(x: 0.54, y: 0.70, width: 0.40, height: 0.020), confidence: 0.98),
                OCRLineRecord(text: "Left column fourth line ends.", box: NormalizedRect(x: 0.06, y: 0.67, width: 0.40, height: 0.020), confidence: 0.98),
                OCRLineRecord(text: "Right column fourth line ends.", box: NormalizedRect(x: 0.54, y: 0.67, width: 0.40, height: 0.020), confidence: 0.98),
            ]
        )
        let twoColDoc = DocumentLayoutEngine.reconstruct(title: "Two Column", pageRecords: [(UUID(), twoColRec)])
        let flatText = twoColDoc.plainTextSummary
        let leftPos = flatText.range(of: "Left column fourth")?.lowerBound
        let rightPos = flatText.range(of: "Right column first")?.lowerBound
        XCTAssertNotNil(leftPos)
        XCTAssertNotNil(rightPos)
        XCTAssertLessThan(leftPos!, rightPos!, "Entire left column must read BEFORE right column starts!")
    }

    func testM6WordDOCXExportXMLSecurityZIPPathGuardAndCropPrivacy() async throws {
        // 1. StoredZIPWriter rejects path traversal, absolute paths, and duplicates
        XCTAssertThrowsError(try StoredZIPWriter.buildArchiveData(entries: [
            StoredZIPWriter.Entry(path: "../evil.xml", data: Data("x".utf8))
        ]))
        XCTAssertThrowsError(try StoredZIPWriter.buildArchiveData(entries: [
            StoredZIPWriter.Entry(path: "/etc/passwd", data: Data("x".utf8))
        ]))
        XCTAssertThrowsError(try StoredZIPWriter.buildArchiveData(entries: [
            StoredZIPWriter.Entry(path: "a.xml", data: Data("1".utf8)),
            StoredZIPWriter.Entry(path: "a.xml", data: Data("2".utf8)),
        ]))

        // 2. Hostile XML characters + control chars + accented Unicode roundtrip cleanly into valid XML!
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let hostileDoc = StructuredDocument(
            title: "Café & <Contract> \"2027\"",
            pages: [
                StructuredPage(pageNumber: 1, blocks: [
                    .heading(level: 1, text: "Section 1: A & B < C", alignment: .center),
                    .paragraph(text: "Quoted \"text\" & 'apostrophes' + control\u{0007}char + résumé naïve"),
                    .listItem(kind: .bullet, text: "First bullet item"),
                    // M6.1 P0.2: Non-consecutive legal clauses MUST preserve literal "7." and "10." (NEVER renumber to 1., 2.!)
                    .listItem(kind: .ordered(marker: "7."), text: "Termination clause"),
                    .listItem(kind: .ordered(marker: "10."), text: "Governing law"),
                    // M6.1 P0.1: Medication schedule preserving empty middle cells accurately!
                    .table(rows: [
                        ["Medication", "Morning", "Noon", "Evening"],
                        ["Aspirin", "1", "", "1"],
                        ["Metformin", "", "2", ""],
                    ], hasHeaderRow: true),
                ]),
                StructuredPage(pageNumber: 2, blocks: [
                    .paragraph(text: "Second page content after page break.")
                ]),
            ]
        )

        let docxURL = tmpDir.appendingPathComponent("hostile_test.docx")
        let res = try WordDocumentExporter.exportDOCX(structuredDocument: hostileDoc, destinationURL: docxURL)
        XCTAssertEqual(res.pageCount, 2)
        XCTAssertEqual(res.blockCount, 7)
        XCTAssertGreaterThan(res.fileSizeBytes, 1500)

        // Optional independent python-docx interop hook when running CI/Red-Team interop verifier
        if let interopOut = ProcessInfo.processInfo.environment["PAPERKEEP_INTEROP_DOCX_PATH"], !interopOut.isEmpty {
            let target = URL(fileURLWithPath: interopOut)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: docxURL, to: target)
        }

        // Verify valid PKZIP magic bytes (`PK\x03\x04`), strict XML 1.0 escaping, control-char stripping & literal legal clauses!
        let rawBytes = try Data(contentsOf: docxURL)
        XCTAssertEqual(Array(rawBytes.prefix(4)), [0x50, 0x4B, 0x03, 0x04])
        let ascii = String(decoding: rawBytes, as: UTF8.self)
        XCTAssertTrue(ascii.contains("word/document.xml"))
        XCTAssertTrue(ascii.contains("word/styles.xml"))
        XCTAssertTrue(ascii.contains("word/numbering.xml"))
        XCTAssertTrue(ascii.contains("&amp;"))
        XCTAssertTrue(ascii.contains("&lt;"))
        XCTAssertTrue(ascii.contains("controlchar"), "Illegal XML 1.0 control char MUST be stripped inside XML payload!")
        XCTAssertTrue(ascii.contains("7. "), "M6.1 P0.2: Legal clause 7. must be preserved literally!")
        XCTAssertTrue(ascii.contains("10. "), "M6.1 P0.2: Legal clause 10. must be preserved literally!")
        XCTAssertEqual(WordDocumentExporter.xmlEscape("control\u{0007}char"), "controlchar")

        // 3. Privacy gate: cropped-out secret MUST NEVER appear in exported .docx!
        let jpeg = try renderSyntheticDocumentJPEG(labels: [
            ("PUBLIC SUMMARY", CGPoint(x: 0.1, y: 0.85), 48),
            ("SECRET SSN 5550099", CGPoint(x: 0.1, y: 0.20), 48),
        ])
        var scanDoc = try await repo.createDocument(title: "Privacy Word Check")
        let (d1, page) = try await repo.appendCapturedPage(to: scanDoc.id, originalData: jpeg)
        scanDoc = d1
        XCTAssertTrue(DocumentMutationEngine.updateCrop(in: &scanDoc, pageID: page.id, cropQuad: NormalizedQuad(
            topLeft: NormalizedPoint(x: 0, y: 1),
            topRight: NormalizedPoint(x: 1, y: 1),
            bottomRight: NormalizedPoint(x: 1, y: 0.52),
            bottomLeft: NormalizedPoint(x: 0, y: 0.52)
        )))
        try await repo.saveManifest(scanDoc)
        let proc = try ImageProcessingEngine.processPage(originalURL: repo.originalFileURL(docID: scanDoc.id, page: scanDoc.pages[0]), edits: scanDoc.pages[0].edits)
        _ = try await repo.saveProcessedAssets(
            docID: scanDoc.id, pageID: page.id, expectedRevision: scanDoc.pages[0].edits.processingRevision,
            processedData: proc.jpegData, thumbnailData: proc.thumbnailData,
            pixelWidth: proc.pixelWidth, pixelHeight: proc.pixelHeight
        )
        let built = try await WordDocumentExporter.buildStructuredDocument(documentID: scanDoc.id, repository: repo)
        let privDocx = tmpDir.appendingPathComponent("privacy_check.docx")
        _ = try WordDocumentExporter.exportDOCX(structuredDocument: built, destinationURL: privDocx)
        let privRaw = String(decoding: try Data(contentsOf: privDocx), as: UTF8.self).uppercased()
        XCTAssertTrue(privRaw.contains("PUBLIC"))
        XCTAssertFalse(privRaw.contains("5550099"), "CRITICAL M6 PRIVACY LEAK: cropped-out text leaked into .docx!")
    }

    // MARK: - 13. M7 Red Team: Atomic Organization Catalog, Subtree Depth/Cycle Guards, Stable Tags & Signature Geometry

    func testM7OrganizationCatalogHierarchyDepthSubtreeCyclesAtomicDeleteAndCorruptionRecovery() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let doc1 = try await repo.createDocument(title: "Hospital Bill")
        let doc2 = try await repo.createDocument(title: "Lab Results")

        var catalog = OrganizationCatalog.empty
        let medical = try OrganizationEngine.createFolder(name: "Medical", in: &catalog)
        let visits = try OrganizationEngine.createFolder(name: "2027 Visits", parentID: medical.id, in: &catalog)
        let labs = try OrganizationEngine.createFolder(name: "Bloodwork", parentID: visits.id, in: &catalog)
        let taxes = try OrganizationEngine.createFolder(name: "Taxes", in: &catalog)
        let taxes2027 = try OrganizationEngine.createFolder(name: "2027", parentID: taxes.id, in: &catalog)

        XCTAssertEqual(OrganizationEngine.depth(of: medical.id, in: catalog), 1)
        XCTAssertEqual(OrganizationEngine.depth(of: visits.id, in: catalog), 2)
        XCTAssertEqual(OrganizationEngine.depth(of: labs.id, in: catalog), 3)
        XCTAssertEqual(OrganizationEngine.subtreeHeight(of: medical.id, in: catalog), 3)
        XCTAssertEqual(OrganizationEngine.subtreeHeight(of: visits.id, in: catalog), 2)

        // Depth 4 creation MUST fail!
        XCTAssertThrowsError(try OrganizationEngine.createFolder(name: "Too Deep", parentID: labs.id, in: &catalog)) { err in
            XCTAssertEqual(err as? OrganizationError, .maxFolderDepthExceeded(maxDepth: 3))
        }

        // Astra P0 #6: Moving subtree of height 2 (`visits -> labs`) under depth-2 `taxes2027` would yield depth 4 -> MUST fail!
        XCTAssertThrowsError(try OrganizationEngine.moveFolder(id: visits.id, toParentID: taxes2027.id, in: &catalog)) { err in
            XCTAssertEqual(err as? OrganizationError, .maxFolderDepthExceeded(maxDepth: 3))
        }
        // Moving subtree of height 3 (`medical -> visits -> labs`) under depth-1 `taxes` would yield depth 4 -> MUST fail!
        XCTAssertThrowsError(try OrganizationEngine.moveFolder(id: medical.id, toParentID: taxes.id, in: &catalog)) { err in
            XCTAssertEqual(err as? OrganizationError, .maxFolderDepthExceeded(maxDepth: 3))
        }
        // Moving height-2 `visits` under depth-1 `taxes` yields depth 3 -> ALLOWED!
        try OrganizationEngine.moveFolder(id: visits.id, toParentID: taxes.id, in: &catalog)
        XCTAssertEqual(OrganizationEngine.depth(of: labs.id, in: catalog), 3)
        // Move it back under `medical`
        try OrganizationEngine.moveFolder(id: visits.id, toParentID: medical.id, in: &catalog)

        // Self-parenting & descendant cycles MUST fail!
        XCTAssertThrowsError(try OrganizationEngine.moveFolder(id: medical.id, toParentID: medical.id, in: &catalog)) { err in
            XCTAssertEqual(err as? OrganizationError, .selfParentingNotAllowed)
        }
        XCTAssertThrowsError(try OrganizationEngine.moveFolder(id: medical.id, toParentID: labs.id, in: &catalog)) { err in
            XCTAssertEqual(err as? OrganizationError, .descendantCycleNotAllowed)
        }

        // Assign documents & test atomic folder delete (NEVER deletes documents, reparents children + docs!)
        try OrganizationEngine.assignDocument(doc1.id, toFolder: visits.id, in: &catalog)
        try OrganizationEngine.assignDocument(doc2.id, toFolder: labs.id, in: &catalog)

        try OrganizationEngine.deleteFolder(id: visits.id, in: &catalog)
        XCTAssertNil(catalog.foldersByID[visits.id])
        XCTAssertEqual(catalog.foldersByID[labs.id]?.parentID, medical.id, "Child folder must reparent to grandparent")
        XCTAssertEqual(catalog.documentFolderAssignments[doc1.id], medical.id, "Docs in deleted folder must reparent to parent")
        XCTAssertEqual(catalog.documentFolderAssignments[doc2.id], labs.id)

        // Delete top-level `medical` -> doc1 becomes unfiled (nil), labs becomes top-level!
        try OrganizationEngine.deleteFolder(id: medical.id, in: &catalog)
        XCTAssertNil(catalog.foldersByID[labs.id]?.parentID)
        XCTAssertNil(catalog.documentFolderAssignments[doc1.id])

        // Stable tag identities + whitespace/case dedup + accented preservation + atomic merge on rename
        let t1 = try OrganizationEngine.createOrFindTag(name: "Medical", in: &catalog)
        let t2 = try OrganizationEngine.createOrFindTag(name: "  medical  ", in: &catalog)
        XCTAssertEqual(t1.id, t2.id)
        XCTAssertEqual(t1.displayName, "Medical")

        let tCafe = try OrganizationEngine.createOrFindTag(name: "Café", in: &catalog)
        let tPlain = try OrganizationEngine.createOrFindTag(name: "Cafe", in: &catalog)
        XCTAssertNotEqual(tCafe.id, tPlain.id, "Distinct accented words must not silently collapse")

        let tDoctor = try OrganizationEngine.createOrFindTag(name: "Doctor", in: &catalog)
        try OrganizationEngine.toggleTag(t1.id, forDocument: doc1.id, in: &catalog)
        try OrganizationEngine.toggleTag(tDoctor.id, forDocument: doc2.id, in: &catalog)
        // Rename "Doctor" -> "medical" merges into t1 cleanly!
        let merged = try OrganizationEngine.renameTag(id: tDoctor.id, newName: "medical", in: &catalog)
        XCTAssertEqual(merged.id, t1.id)
        XCTAssertNil(catalog.tagsByID[tDoctor.id])
        XCTAssertEqual(OrganizationEngine.tags(forDocument: doc2.id, in: catalog).map(\.id), [t1.id])

        // Atomic persistence + corrupted organization.json recovery NEVER hides documents!
        try await repo.saveOrganizationCatalog(catalog)
        let reloaded = await repo.loadOrganizationCatalog()
        XCTAssertEqual(reloaded.foldersByID.count, catalog.foldersByID.count)
        XCTAssertEqual(reloaded.tagsByID.count, catalog.tagsByID.count)

        // Corrupt organization.json on disk -> auto-recovers from lastgood backup!
        try Data("{not valid json!!!".utf8).write(to: repo.organizationURL)
        let recoveredFromMirror = await repo.loadOrganizationCatalogWithStatus()
        XCTAssertEqual(recoveredFromMirror.status, .recoveredFromBackup)
        XCTAssertEqual(recoveredFromMirror.catalog.foldersByID.count, catalog.foldersByID.count)

        // Corrupt BOTH primary and lastgood backup -> quarantines and keeps ALL scans discoverable!
        try Data("{still broken!!!".utf8).write(to: repo.organizationURL)
        try? FileManager.default.removeItem(at: repo.organizationBackupURL)
        let quarantined = await repo.loadOrganizationCatalogWithStatus()
        XCTAssertEqual(quarantined.status, .quarantinedCorrupt)
        XCTAssertTrue(quarantined.catalog.foldersByID.isEmpty)
        let allScans = try await repo.listDocuments(includeTrashed: false)
        XCTAssertEqual(allScans.count, 2, "Damaged organization.json must NEVER hide active documents!")

        // Cyclic imported graph reconciles safely without infinite loop
        let fA = UUID(), fB = UUID()
        var cyclic = OrganizationCatalog.empty
        cyclic.foldersByID[fA] = FolderRecord(id: fA, name: "Cycle A", parentID: fB)
        cyclic.foldersByID[fB] = FolderRecord(id: fB, name: "Cycle B", parentID: fA)
        let healed = OrganizationEngine.reconciled(cyclic)
        XCTAssertLessThanOrEqual(OrganizationEngine.depth(of: fA, in: healed), OrganizationCatalog.maxFolderDepth)
        XCTAssertLessThanOrEqual(OrganizationEngine.depth(of: fB, in: healed), OrganizationCatalog.maxFolderDepth)
    }

    func testM7InteractiveSignaturePlacementGeometryClampingScalingAndPDFParity() async throws {
        // 1. Exact drag translation inside a letterboxed aspect-fit page frame `F`
        let container = CGRect(x: 0, y: 0, width: 400, height: 800)
        let pageFrame = CoordinateMath.aspectFitRect(imageSize: CGSize(width: 850, height: 1100), in: container)
        let start = NormalizedRect(x: 0.30, y: 0.20, width: 0.36, height: 0.12)

        // Move right by 10% of pageFrame.width and UP by 10% of pageFrame.height (negative dy in SwiftUI top-left!)
        let moved = CoordinateMath.translatedSignatureRect(
            from: start,
            deltaDisplay: CGSize(width: pageFrame.width * 0.10, height: -pageFrame.height * 0.10),
            pageFrame: pageFrame
        )
        XCTAssertEqual(moved.x, 0.40, accuracy: 0.0005)
        XCTAssertEqual(moved.y, 0.30, accuracy: 0.0005)
        XCTAssertEqual(moved.width, start.width, accuracy: 0.0005)
        XCTAssertEqual(moved.height, start.height, accuracy: 0.0005)

        // Drag far past all 4 corners -> ALWAYS clamped completely inside [0, 1 - w] x [0, 1 - h]!
        let topRightClamp = CoordinateMath.translatedSignatureRect(
            from: start,
            deltaDisplay: CGSize(width: 5000, height: -5000),
            pageFrame: pageFrame
        )
        XCTAssertEqual(topRightClamp.x, 1.0 - start.width, accuracy: 0.0005)
        XCTAssertEqual(topRightClamp.y, 1.0 - start.height, accuracy: 0.0005)

        let bottomLeftClamp = CoordinateMath.translatedSignatureRect(
            from: start,
            deltaDisplay: CGSize(width: -5000, height: 5000),
            pageFrame: pageFrame
        )
        XCTAssertEqual(bottomLeftClamp.x, 0.0, accuracy: 0.0005)
        XCTAssertEqual(bottomLeftClamp.y, 0.0, accuracy: 0.0005)

        // 2. Uniform pinch scaling preserves exact physical aspect ratio even when hitting page boundary!
        let originalRatio = start.width / start.height
        let hugeScaled = CoordinateMath.scaledSignatureRect(from: start, scaleFactor: 12.0)
        XCTAssertLessThanOrEqual(hugeScaled.width, 1.0001)
        XCTAssertLessThanOrEqual(hugeScaled.height, 1.0001)
        XCTAssertEqual(hugeScaled.width / hugeScaled.height, originalRatio, accuracy: 0.001, "Scaling must NEVER distort handwriting aspect ratio!")

        // Non-finite NaN / Infinity inputs are safely rejected
        let nanScaled = CoordinateMath.scaledSignatureRect(from: start, scaleFactor: .nan)
        XCTAssertEqual(nanScaled, start)
        let zeroFrameDrag = CoordinateMath.translatedSignatureRect(from: start, deltaDisplay: CGSize(width: 100, height: 100), pageFrame: .zero)
        XCTAssertEqual(zeroFrameDrag, start)

        // 3. Tight stroke normalization eliminates wasted whitespace around drawn handwriting
        let rawStrokes = [SignatureStroke(points: [
            NormalizedPoint(x: 0.35, y: 0.45),
            NormalizedPoint(x: 0.65, y: 0.55),
        ])]
        let tightened = CoordinateMath.tightlyNormalizedSignature(strokes: rawStrokes, canvasAspect: 320.0 / 230.0)
        let xs = tightened.strokes.flatMap(\.points).map(\.x)
        XCTAssertLessThan(xs.min() ?? 1.0, 0.12)
        XCTAssertGreaterThan(xs.max() ?? 0.0, 0.88)

        // 4. End-to-end mutation + PDF export parity check
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let jpeg = try renderSyntheticDocumentJPEG(labels: [("SIGN HERE", CGPoint(x: 0.1, y: 0.85), 40)])
        var doc = try await repo.createDocument(title: "Moved Signature Contract")
        let (d1, page) = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg)
        doc = d1
        let sig = SignaturePlacement(strokes: tightened.strokes, placementRect: start, inkHex: "#1646A0")
        XCTAssertTrue(DocumentMutationEngine.addSignature(in: &doc, pageID: page.id, signature: sig))
        XCTAssertTrue(DocumentMutationEngine.updateSignature(in: &doc, pageID: page.id, signatureID: sig.id, placementRect: topRightClamp))
        XCTAssertEqual(doc.pages[0].edits.signatures[0].placementRect, topRightClamp)
        try await repo.saveManifest(doc)

        let outPDF = tmpDir.appendingPathComponent("m7_moved_sig.pdf")
        let res = try await SearchablePDFEngine.exportPDF(document: doc, repository: repo, destinationURL: outPDF)
        XCTAssertEqual(res.pageCount, 1)

        // Verify preview rect vs PDF rect geometric equivalence (same normalized proportions!)
        let pdfImageRect = CGRect(x: 10, y: 10, width: 592, height: 772)
        let pdfBox = CoordinateMath.visionToPDF(box: topRightClamp, imageRect: pdfImageRect)
        let uiBox = CoordinateMath.visionToTopLeft(box: topRightClamp, containerRect: pageFrame)
        XCTAssertEqual((pdfBox.minX - pdfImageRect.minX) / pdfImageRect.width, (uiBox.minX - pageFrame.minX) / pageFrame.width, accuracy: 0.0005)
        XCTAssertEqual(pdfBox.width / pdfImageRect.width, uiBox.width / pageFrame.width, accuracy: 0.0005)
        XCTAssertEqual(pdfBox.height / pdfImageRect.height, uiBox.height / pageFrame.height, accuracy: 0.0005)
    }

    func testM71RedTeamTallReceiptScopedFolderUndoStaleSignatureRevisionAndFutureSchema() async throws {
        // 1. P0.1: Tall pharmacy receipt (80x300mm -> aspect 0.267) MUST survive quad regularization!
        let tallReceiptQuad = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.34, y: 0.96),
            topRight: NormalizedPoint(x: 0.66, y: 0.96),
            bottomRight: NormalizedPoint(x: 0.66, y: 0.04),
            bottomLeft: NormalizedPoint(x: 0.34, y: 0.04)
        )
        let validatedReceipt = CoordinateMath.validateAndRegularizeQuad(tallReceiptQuad, imageAspect: 0.75)
        XCTAssertNotNil(validatedReceipt, "P0.1: Legitimate tall pharmacy receipt must NOT be rejected!")

        // Wide blank horizontal bottom strip (aspect > 2.85) MUST still be rejected!
        let blankStrip = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.01, y: 0.22),
            topRight: NormalizedPoint(x: 0.99, y: 0.22),
            bottomRight: NormalizedPoint(x: 0.99, y: 0.01),
            bottomLeft: NormalizedPoint(x: 0.01, y: 0.01)
        )
        XCTAssertNil(CoordinateMath.validateAndRegularizeQuad(blankStrip, imageAspect: 0.75))

        // 2. P1.3: Single-point dot signature stays visible & non-degenerate!
        let singleDot = [SignatureStroke(points: [NormalizedPoint(x: 0.5, y: 0.5)])]
        let normDot = CoordinateMath.tightlyNormalizedSignature(strokes: singleDot)
        XCTAssertEqual(normDot.strokes.count, 1)
        XCTAssertEqual(normDot.strokes[0].points.count, 2)

        // 3. P0.2: Scoped Folder Undo MUST preserve newly created assignments, explicit moves, and Trash actions!
        let docA = UUID(), docB = UUID(), docC = UUID()
        var cat = OrganizationCatalog.empty
        let medical = try OrganizationEngine.createFolder(name: "Medical", in: &cat)
        let bills = try OrganizationEngine.createFolder(name: "Bills", in: &cat)
        try OrganizationEngine.assignDocument(docA, toFolder: medical.id, in: &cat)
        try OrganizationEngine.assignDocument(docB, toFolder: medical.id, in: &cat)

        let undoRec = try OrganizationEngine.deleteFolderWithUndo(id: medical.id, in: &cat)
        // Subsequent edits AFTER folder delete: create docC in Bills, trash docB (excluded from activeDocumentIDs!)
        try OrganizationEngine.assignDocument(docC, toFolder: bills.id, in: &cat)
        let activeAfterTrash: Set<UUID> = [docA, docC]
        OrganizationEngine.undoFolderDeletion(undoRec, activeDocumentIDs: activeAfterTrash, in: &cat)

        XCTAssertEqual(cat.documentFolderAssignments[docA], medical.id, "Active docA returns to restored Medical folder")
        XCTAssertEqual(cat.documentFolderAssignments[docC], bills.id, "P0.2: Newer docC assignment in Bills MUST be preserved!")
        XCTAssertNil(cat.documentFolderAssignments[docB], "P0.2: Trashed docB MUST NOT be re-assigned by folder Undo!")

        // 4. P0.3: Stale processingRevision rejects signature commit cleanly!
        var scanDoc = ScanDocument(title: "Contract", pages: [ScannedPage()])
        let pageID = scanDoc.pages[0].id
        let sig = SignaturePlacement(
            strokes: normDot.strokes,
            placementRect: NormalizedRect(x: 0.2, y: 0.2, width: 0.3, height: 0.1)
        )
        XCTAssertTrue(DocumentMutationEngine.addSignature(in: &scanDoc, pageID: pageID, signature: sig, expectedProcessingRevision: 1))
        XCTAssertTrue(DocumentMutationEngine.rotatePageClockwise(in: &scanDoc, pageID: pageID)) // bumps rev -> 2!
        XCTAssertFalse(
            DocumentMutationEngine.updateSignature(
                in: &scanDoc, pageID: pageID, signatureID: sig.id,
                placementRect: NormalizedRect(x: 0.5, y: 0.5, width: 0.3, height: 0.1),
                expectedProcessingRevision: 1
            ),
            "P0.3: Stale processingRevision must reject signature mutation!"
        )

        // 5. P0.5: Unsupported future schemaVersion on disk MUST NOT be overwritten!
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let futureCat = OrganizationCatalog(schemaVersion: 99, revision: 5)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(futureCat).write(to: repo.organizationURL)
        let loaded = await repo.loadOrganizationCatalogWithStatus()
        XCTAssertEqual(loaded.status, .unsupportedFutureSchema(99))
        do {
            try await repo.saveOrganizationCatalog(OrganizationCatalog.empty)
            XCTFail("P0.5: Must refuse to overwrite future schemaVersion catalog!")
        } catch {
            // Expected protective error!
        }
    }

    // MARK: - 14. M8 Red Team: Zero-Server Encrypted Backup Container & Phone-to-Phone Merge Restore

    func testM8EncryptedBackupContainerSecurityTamperTruncationWrongPasswordAndNoPlaintextLeak() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pk-m8-crypto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Create a multi-chunk payload (~2.3 MiB across 3 chunks with 1 MiB chunkSize!) containing sensitive secrets
        let srcURL = tmpDir.appendingPathComponent("plain.bin")
        var payload = Data("Confidential Medical Record | Cardiology | Medicare | SSN-4242\n".utf8)
        let repeating = Data(repeating: 0x41, count: 1_024 * 1_024)
        payload.append(repeating)
        payload.append(repeating)
        payload.append(Data("END-OF-SENSITIVE-PAYLOAD-9999".utf8))
        try payload.write(to: srcURL)

        let encURL = tmpDir.appendingPathComponent("vault.paperkeep")
        try PaperkeepBackupContainer.sealFile(
            from: srcURL,
            to: encURL,
            password: "CorrectHorseBattery99!",
            kdfIterations: 100_000,
            chunkSize: 1_048_576
        )

        // 1. ZERO plaintext metadata or content leaks anywhere in the encrypted .paperkeep file!
        let rawArchive = try Data(contentsOf: encURL)
        let rawASCII = String(decoding: rawArchive, as: UTF8.self)
        XCTAssertFalse(rawASCII.contains("Confidential"), "Encrypted archive must NEVER leak plaintext!")
        XCTAssertFalse(rawASCII.contains("Cardiology"))
        XCTAssertFalse(rawASCII.contains("SSN-4242"))
        XCTAssertFalse(rawASCII.contains("END-OF-SENSITIVE"))

        // 2. Correct password roundtrips bit-for-bit across all 3 chunks!
        let outURL = tmpDir.appendingPathComponent("opened.bin")
        let header = try PaperkeepBackupContainer.openFile(from: encURL, to: outURL, password: "CorrectHorseBattery99!")
        XCTAssertTrue(header.isEncrypted)
        XCTAssertEqual(try Data(contentsOf: outURL), payload)

        // 3. Wrong password MUST fail immediately and produce ZERO output!
        let badPwdOut = tmpDir.appendingPathComponent("badpwd.bin")
        XCTAssertThrowsError(try PaperkeepBackupContainer.openFile(from: encURL, to: badPwdOut, password: "WrongPassword123!")) { err in
            XCTAssertEqual(err as? BackupContainerError, .incorrectPasswordOrTampered)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: badPwdOut.path))

        // 4. Missing password on encrypted file -> .passwordRequired
        XCTAssertThrowsError(try PaperkeepBackupContainer.openFile(from: encURL, to: badPwdOut, password: nil)) { err in
            XCTAssertEqual(err as? BackupContainerError, .passwordRequired)
        }

        // 5. Bit-flip in outer header (authenticated as AAD!) -> rejected!
        var headerFlipped = rawArchive
        headerFlipped[60] ^= 0x01 // flip bit in reserved header byte!
        let headerFlipURL = tmpDir.appendingPathComponent("hdr_flip.paperkeep")
        try headerFlipped.write(to: headerFlipURL)
        XCTAssertThrowsError(try PaperkeepBackupContainer.openFile(from: headerFlipURL, to: badPwdOut, password: "CorrectHorseBattery99!"))

        // 6. Bit-flip in middle ciphertext chunk -> rejected!
        var bodyFlipped = rawArchive
        bodyFlipped[rawArchive.count / 2] ^= 0x80
        let bodyFlipURL = tmpDir.appendingPathComponent("body_flip.paperkeep")
        try bodyFlipped.write(to: bodyFlipURL)
        XCTAssertThrowsError(try PaperkeepBackupContainer.openFile(from: bodyFlipURL, to: badPwdOut, password: "CorrectHorseBattery99!"))

        // 7. Truncation (removing final chunk so isFinal==1 is missing!) -> rejected!
        let truncatedURL = tmpDir.appendingPathComponent("trunc.paperkeep")
        try rawArchive.prefix(rawArchive.count - 1024).write(to: truncatedURL)
        XCTAssertThrowsError(try PaperkeepBackupContainer.openFile(from: truncatedURL, to: badPwdOut, password: "CorrectHorseBattery99!"))

        // 8. Trailing unauthenticated byte appended after final chunk -> rejected!
        var withTrailing = rawArchive
        withTrailing.append(0xFF)
        let trailingURL = tmpDir.appendingPathComponent("trailing.paperkeep")
        try withTrailing.write(to: trailingURL)
        XCTAssertThrowsError(try PaperkeepBackupContainer.openFile(from: trailingURL, to: badPwdOut, password: "CorrectHorseBattery99!"))

        // 9. Unsupported future format version -> clean typed error!
        var futureVer = rawArchive
        futureVer[4] = 99
        futureVer[5] = 0
        let futureURL = tmpDir.appendingPathComponent("future.paperkeep")
        try futureVer.write(to: futureURL)
        XCTAssertThrowsError(try PaperkeepBackupContainer.inspectHeader(at: futureURL)) { err in
            XCTAssertEqual(err as? BackupContainerError, .unsupportedFormatVersion(99))
        }

        // 10. Unencrypted checksummed mode roundtrips & detects bit flips!
        let plainArchURL = tmpDir.appendingPathComponent("plain.paperkeep")
        try PaperkeepBackupContainer.sealFile(from: srcURL, to: plainArchURL, password: nil)
        let plainOut = tmpDir.appendingPathComponent("plain_opened.bin")
        let plainHdr = try PaperkeepBackupContainer.openFile(from: plainArchURL, to: plainOut, password: nil)
        XCTAssertFalse(plainHdr.isEncrypted)
        XCTAssertEqual(try Data(contentsOf: plainOut), payload)
        var corruptPlain = try Data(contentsOf: plainArchURL)
        corruptPlain[120] ^= 0x04
        let corruptPlainURL = tmpDir.appendingPathComponent("corrupt_plain.paperkeep")
        try corruptPlain.write(to: corruptPlainURL)
        XCTAssertThrowsError(try PaperkeepBackupContainer.openFile(from: corruptPlainURL, to: badPwdOut, password: nil))
    }

    func testM8VaultBackupFullPhoneTransferMergeConflictsIdempotencyTrashAndCrashStaging() async throws {
        let (phoneA, dirA) = try makeTempRepo()
        let (phoneB, dirB) = try makeTempRepo()
        let (phoneC, dirC) = try makeTempRepo()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: dirC)
        }

        // --- Populate Phone A: nested folders, tags, edited/signed photo + OCR, and a trashed scan ---
        let jpeg1 = try renderSyntheticDocumentJPEG(labels: [("CARDIOLOGY REPORT 2027", CGPoint(x: 0.12, y: 0.80), 46)])
        let jpeg2 = try renderSyntheticDocumentJPEG(labels: [("AUTO INSURANCE POLICY", CGPoint(x: 0.12, y: 0.80), 46)])
        let jpegTrashed = try renderSyntheticDocumentJPEG(labels: [("OLD JUNK MAIL", CGPoint(x: 0.12, y: 0.80), 46)])

        var doc1 = try await phoneA.createDocument(title: "Cardiology Visit")
        let (d1a, p1) = try await phoneA.appendCapturedPage(to: doc1.id, originalData: jpeg1)
        doc1 = d1a
        XCTAssertTrue(DocumentMutationEngine.updateAdjustments(in: &doc1, pageID: p1.id, adjustments: PageAdjustments(exposureEV: 0.3, contrast: 1.2)))
        let sig = SignaturePlacement(
            strokes: [SignatureStroke(points: [NormalizedPoint(x: 0.1, y: 0.2), NormalizedPoint(x: 0.9, y: 0.8)])],
            placementRect: NormalizedRect(x: 0.4, y: 0.1, width: 0.35, height: 0.12),
            inkHex: "#A21D32"
        )
        XCTAssertTrue(DocumentMutationEngine.addSignature(in: &doc1, pageID: p1.id, signature: sig))
        try await phoneA.saveManifest(doc1)
        let ocr1 = OCRPageRecord(
            processingRevision: doc1.pages[0].edits.processingRevision,
            lines: [OCRLineRecord(text: "CARDIOLOGY REPORT 2027", box: NormalizedRect(x: 0.1, y: 0.8, width: 0.6, height: 0.05), confidence: 0.99)]
        )
        doc1 = try await phoneA.saveOCRRecord(docID: doc1.id, pageID: p1.id, record: ocr1).document

        let doc2 = try await phoneA.createDocument(title: "Auto Insurance")
        _ = try await phoneA.appendCapturedPage(to: doc2.id, originalData: jpeg2)

        let docTrashed = try await phoneA.createDocument(title: "Deleted Junk")
        _ = try await phoneA.appendCapturedPage(to: docTrashed.id, originalData: jpegTrashed)
        _ = try await phoneA.moveDocumentToTrash(id: docTrashed.id)

        // Nested folders & tags on Phone A
        let doc1ID = doc1.id
        let (_, folderIDs): (OrganizationCatalog, (UUID, UUID)) = try await phoneA.mutateOrganizationCatalog { cat in
            let med = try OrganizationEngine.createFolder(name: "Medical", in: &cat)
            let cardio = try OrganizationEngine.createFolder(name: "Cardiology", parentID: med.id, in: &cat)
            try OrganizationEngine.assignDocument(doc1ID, toFolder: cardio.id, in: &cat)
            let urgent = try OrganizationEngine.createOrFindTag(name: "Urgent", in: &cat)
            try OrganizationEngine.toggleTag(urgent.id, forDocument: doc1ID, in: &cat)
            return (med.id, cardio.id)
        }
        let (fMedicalID, fCardioID) = folderIDs

        // Export encrypted backup from Phone A!
        let backupURL = dirA.appendingPathComponent(VaultBackupEngine.defaultBackupFilename())
        XCTAssertTrue(backupURL.lastPathComponent.hasPrefix("Paperkeep Backup "))
        XCTAssertTrue(backupURL.lastPathComponent.hasSuffix(".paperkeep"))

        let exportSummary = try await VaultBackupEngine.createBackup(
            repository: phoneA,
            destinationURL: backupURL,
            password: "TransferPass2027!",
            kdfIterations: 100_000
        )
        XCTAssertEqual(exportSummary.documentCount, 2)
        XCTAssertEqual(exportSummary.excludedTrashCount, 1)
        XCTAssertEqual(exportSummary.folderCount, 2)
        XCTAssertEqual(exportSummary.tagCount, 1)
        XCTAssertTrue(exportSummary.isEncrypted)

        // --- Populate Phone B with preexisting scans + a CONFLICTING edit of doc1 + doc2 in Trash! ---
        let docExistingB = try await phoneB.createDocument(title: "Existing Phone B Lease")
        _ = try await phoneB.appendCapturedPage(to: docExistingB.id, originalData: jpeg2)

        // Conflicting version of doc1 (same UUID, different title!) on Phone B
        var conflictingDoc1 = doc1
        conflictingDoc1.title = "Cardiology Visit — Edited on Phone B"
        try await phoneB.publishRestoredDocument(
            manifest: conflictingDoc1,
            pageSources: [(p1.id, p1.originalFilename, phoneA.originalFileURL(docID: doc1.id, page: p1), nil, nil)]
        )

        // doc2 previously deleted into Trash on Phone B!
        var trashedDoc2OnB = try await phoneA.loadDocument(id: doc2.id)
        trashedDoc2OnB.trashedAt = Date()
        try await phoneB.publishRestoredDocument(
            manifest: trashedDoc2OnB,
            pageSources: [(trashedDoc2OnB.pages[0].id, trashedDoc2OnB.pages[0].originalFilename, phoneA.originalFileURL(docID: doc2.id, page: trashedDoc2OnB.pages[0]), nil, nil)]
        )
        _ = try await phoneB.mutateOrganizationCatalog { cat in
            _ = try OrganizationEngine.createOrFindTag(name: "urgent", in: &cat) // lowercase duplicate tag!
        }

        // Restore Phone A's backup onto Phone B (Round 1)
        let planB1 = try await VaultBackupEngine.stageAndPlanRestore(
            archiveURL: backupURL,
            password: "TransferPass2027!",
            repository: phoneB
        )
        XCTAssertEqual(planB1.willAddCount, 0)
        XCTAssertEqual(planB1.conflictCopiesCount, 1, "Conflicting UUID with different content must keep BOTH!")
        XCTAssertEqual(planB1.previouslyTrashedCount, 1, "Previously trashed doc must be respected!")

        let outcomeB1 = try await VaultBackupEngine.commitRestorePlan(planB1, repository: phoneB)
        XCTAssertEqual(outcomeB1.conflictCopiesAddedCount, 1)
        XCTAssertEqual(outcomeB1.skippedTrashedCount, 1)
        let activeDocsB = try await phoneB.listDocuments(includeTrashed: false)
        XCTAssertEqual(activeDocsB.count, 3, "Phone B keeps its lease + its edited doc1 + Phone A's restored copy!")
        let orgB = await phoneB.loadOrganizationCatalog()
        XCTAssertNotNil(orgB.foldersByID[fMedicalID])
        XCTAssertNotNil(orgB.foldersByID[fCardioID])
        XCTAssertEqual(orgB.tagsByID.count, 1, "Case-insensitive 'urgent' and 'Urgent' must unify cleanly!")

        // Idempotency check (Round 2): restoring the EXACT SAME backup again creates ZERO new conflict copies!
        let planB2 = try await VaultBackupEngine.stageAndPlanRestore(
            archiveURL: backupURL,
            password: "TransferPass2027!",
            repository: phoneB
        )
        XCTAssertEqual(planB2.willAddCount, 0)
        XCTAssertEqual(planB2.conflictCopiesCount, 0, "Repeated restore MUST be 100% idempotent!")
        XCTAssertEqual(planB2.alreadyHereCount, 1)
        VaultBackupEngine.cancelRestorePlan(planB2)

        // --- Fresh Empty Phone C restores Phone A's backup cleanly & exports searchable PDF ---
        let planC = try await VaultBackupEngine.stageAndPlanRestore(
            archiveURL: backupURL,
            password: "TransferPass2027!",
            repository: phoneC
        )
        XCTAssertEqual(planC.willAddCount, 2)
        let outcomeC = try await VaultBackupEngine.commitRestorePlan(planC, repository: phoneC)
        XCTAssertEqual(outcomeC.addedCount, 2)
        let restoredDoc1 = try await phoneC.loadDocument(id: doc1.id)
        XCTAssertEqual(restoredDoc1.pages[0].edits.signatures.first?.inkHex, "#A21D32")
        XCTAssertEqual(restoredDoc1.pages[0].edits.adjustments.exposureEV, 0.3, accuracy: 0.001)
        let pdfOutC = dirC.appendingPathComponent("restored.pdf")
        let pdfResC = try await SearchablePDFEngine.exportPDF(document: restoredDoc1, repository: phoneC, destinationURL: pdfOutC)
        XCTAssertEqual(pdfResC.pageCount, 1)
        XCTAssertTrue((PDFDocument(url: pdfOutC)?.string ?? "").uppercased().contains("CARDIOLOGY"))

        // --- Crash recovery: orphaned RestoreStaging directory is purged & NEVER salvaged as a scan! ---
        let fakeCrashStaging = await phoneC.restoreStagingURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fakeCrashStaging, withIntermediateDirectories: true)
        try Data("partial-bytes".utf8).write(to: fakeCrashStaging.appendingPathComponent("original_r1.jpg"))
        let recovery = try await phoneC.recoverInterruptedWrites()
        XCTAssertGreaterThanOrEqual(recovery.removedTempFiles, 1)
        XCTAssertEqual(recovery.salvagedPageCount, 0, "Incomplete restore staging must NEVER be salvaged as camera scans!")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fakeCrashStaging.path))
    }

    func testM81RedTeamAllP0BackupRestoreInvariants() async throws {
        let (phoneA, dirA) = try makeTempRepo()
        let (phoneB, dirB) = try makeTempRepo()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        // 1. P0.4: Cropped scan backed up & restored -> IMMEDIATE PDF export (processedFilename == nil!) MUST NOT reveal cropped secret!
        let cropJPEG = try renderSyntheticDocumentJPEG(labels: [
            ("PUBLIC SUMMARY TOP", CGPoint(x: 0.12, y: 0.85), 48),
            ("SECRET SSN 9998877", CGPoint(x: 0.12, y: 0.18), 48),
        ])
        var croppedDoc = try await phoneA.createDocument(title: "Cropped Privacy Test")
        let (d1, p1) = try await phoneA.appendCapturedPage(to: croppedDoc.id, originalData: cropJPEG)
        croppedDoc = d1
        XCTAssertTrue(DocumentMutationEngine.updateCrop(in: &croppedDoc, pageID: p1.id, cropQuad: NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.0, y: 1.0),
            topRight: NormalizedPoint(x: 1.0, y: 1.0),
            bottomRight: NormalizedPoint(x: 1.0, y: 0.52),
            bottomLeft: NormalizedPoint(x: 0.0, y: 0.52)
        )))
        try await phoneA.saveManifest(croppedDoc)

        // Tag `T` named "Medical" on Phone A (for P0.7 locally renamed tag test!)
        let docAID = croppedDoc.id
        let (_, sharedTagID): (OrganizationCatalog, UUID) = try await phoneA.mutateOrganizationCatalog { cat in
            let t = try OrganizationEngine.createOrFindTag(name: "Medical", in: &cat)
            try OrganizationEngine.toggleTag(t.id, forDocument: docAID, in: &cat)
            return t.id
        }

        // P1.10: Seal backup with NFC Unicode password ("café-2027!"), restore with NFD ("cafe\u{0301}-2027!")!
        let backupURL = dirA.appendingPathComponent("unicode_backup.paperkeep")
        _ = try await VaultBackupEngine.createBackup(
            repository: phoneA,
            destinationURL: backupURL,
            password: "caf\u{00E9}-2027!",
            kdfIterations: 100_000
        )

        // On Phone B: locally rename tag `sharedTagID` from "Medical" -> "Insurance"!
        _ = try await phoneB.mutateOrganizationCatalog { cat in
            cat.tagsByID[sharedTagID] = TagRecord(id: sharedTagID, displayName: "Insurance")
            cat.revision += 1
        }

        // Restore onto Phone B using NFD decomposed Unicode password!
        let plan1 = try await VaultBackupEngine.stageAndPlanRestore(
            archiveURL: backupURL,
            password: "cafe\u{0301}-2027!",
            repository: phoneB
        )
        let outcome1 = try await VaultBackupEngine.commitRestorePlan(plan1, repository: phoneB)
        XCTAssertEqual(outcome1.addedCount, 1)

        // Verify P0.7: Phone B's local tag `sharedTagID` MUST STILL be "Insurance", AND restored doc got "Medical" under a fresh UUID!
        let orgB = await phoneB.loadOrganizationCatalog()
        XCTAssertEqual(orgB.tagsByID[sharedTagID]?.displayName, "Insurance", "P0.7: Restore must NEVER overwrite a locally renamed tag!")
        let restoredTags = OrganizationEngine.tags(forDocument: croppedDoc.id, in: orgB)
        XCTAssertEqual(restoredTags.map(\.displayName), ["Medical"])
        XCTAssertNotEqual(restoredTags.first?.id, sharedTagID)

        // Verify P0.4: Restored doc has processedFilename == nil, yet IMMEDIATE PDF export renders cropped image without secret!
        let restoredDoc = try await phoneB.loadDocument(id: croppedDoc.id)
        XCTAssertNil(restoredDoc.pages[0].processedFilename)
        let immediatePDF = dirB.appendingPathComponent("immediate_post_restore.pdf")
        let pdfRes = try await SearchablePDFEngine.exportPDF(document: restoredDoc, repository: phoneB, destinationURL: immediatePDF)
        XCTAssertEqual(pdfRes.pageCount, 1)
        // Render PDF page 0 back to a bitmap & run Vision OCR to prove the secret pixels are physically ABSENT!
        let pdfDoc = try XCTUnwrap(PDFDocument(url: immediatePDF))
        let pdfPage = try XCTUnwrap(pdfDoc.page(at: 0))
        let pageBounds = pdfPage.bounds(for: .mediaBox)
        let scale: CGFloat = 2.0
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: Int(pageBounds.width * scale),
            height: Int(pageBounds.height * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [1, 1, 1, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: pageBounds.width * scale, height: pageBounds.height * scale))
        ctx.scaleBy(x: scale, y: scale)
        pdfPage.draw(with: .mediaBox, to: ctx)
        let rasterized = try XCTUnwrap(ctx.makeImage())
        let renderedOCR = try LocalOCREngine.recognizeText(cgImage: rasterized, processingRevision: 1)
        let renderedUpper = renderedOCR.fullText.uppercased()
        XCTAssertTrue(renderedUpper.contains("PUBLIC"), "Cropped top region must appear in immediate post-restore PDF!")
        XCTAssertFalse(renderedUpper.contains("9998877"), "P0.4 PRIVACY BLOCKER: Cropped-out secret reappeared in immediate post-restore PDF!")

        // 2. P0.1: Edit primary doc -> restore creates conflict copy C -> EDIT conflict copy C -> restore AGAIN -> C MUST NOT BE OVERWRITTEN!
        var editedPrimary = try await phoneB.loadDocument(id: croppedDoc.id)
        editedPrimary.title = "Primary Edited Locally"
        try await phoneB.saveManifest(editedPrimary)

        let planConflict1 = try await VaultBackupEngine.stageAndPlanRestore(archiveURL: backupURL, password: "caf\u{00E9}-2027!", repository: phoneB)
        let outConflict1 = try await VaultBackupEngine.commitRestorePlan(planConflict1, repository: phoneB)
        XCTAssertEqual(outConflict1.conflictCopiesAddedCount, 1)
        let conflictCopyID = try XCTUnwrap(outConflict1.restoredDocumentIDs.first)

        // Now user edits the deterministic conflict copy C!
        var editedConflictCopy = try await phoneB.loadDocument(id: conflictCopyID)
        editedConflictCopy.title = "User Carefully Edited Conflict Copy"
        try await phoneB.saveManifest(editedConflictCopy)

        // Restore backup AGAIN -> MUST allocate a brand-new UUID and PRESERVE editedConflictCopy untouched!
        let planConflict2 = try await VaultBackupEngine.stageAndPlanRestore(archiveURL: backupURL, password: "caf\u{00E9}-2027!", repository: phoneB)
        let outConflict2 = try await VaultBackupEngine.commitRestorePlan(planConflict2, repository: phoneB)
        XCTAssertEqual(outConflict2.conflictCopiesAddedCount, 1)
        let secondCopyID = try XCTUnwrap(outConflict2.restoredDocumentIDs.first)
        XCTAssertNotEqual(secondCopyID, conflictCopyID, "P0.1: Must NEVER overwrite an edited deterministic conflict copy!")
        let preservedConflictTitle = try await phoneB.loadDocument(id: conflictCopyID).title
        XCTAssertEqual(preservedConflictTitle, "User Carefully Edited Conflict Copy")

        // 3. P0.3: Crash between document publication and org merge -> startup recovery replays org merge automatically!
        let orphanFolderID = UUID()
        let orphanDoc = try await phoneB.createDocument(title: "Mid-Crash Restored Doc")
        let crashStagingDir = await phoneB.restoreStagingURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let crashPayloadDir = crashStagingDir.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: crashPayloadDir, withIntermediateDirectories: true)
        var pendingOrg = OrganizationCatalog.empty
        pendingOrg.foldersByID[orphanFolderID] = FolderRecord(id: orphanFolderID, name: "Recovered After Crash")
        pendingOrg.documentFolderAssignments[orphanDoc.id] = orphanFolderID
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(pendingOrg).write(to: crashPayloadDir.appendingPathComponent("organization.json"))
        let pendingJournal = VaultRestoreJournal(
            restoreID: UUID(),
            backupID: UUID(),
            startedAt: Date(),
            phase: .mergingOrganization,
            committedSourceToDestMap: [orphanDoc.id: orphanDoc.id]
        )
        try enc.encode(pendingJournal).write(to: crashStagingDir.appendingPathComponent("restore_journal.json"))

        _ = try await phoneB.recoverInterruptedWrites()
        let orgAfterCrashRecovery = await phoneB.loadOrganizationCatalog()
        XCTAssertEqual(orgAfterCrashRecovery.foldersByID[orphanFolderID]?.name, "Recovered After Crash", "P0.3: Startup recovery must finish interrupted org merge!")
        XCTAssertEqual(orgAfterCrashRecovery.documentFolderAssignments[orphanDoc.id], orphanFolderID)

        // 4. P0.5: Unreadable/corrupt document manifest MUST cause backup to fail loudly (never silently omit scans!)
        try Data("{broken manifest".utf8).write(to: phoneA.manifestURL(for: croppedDoc.id))
        do {
            _ = try await VaultBackupEngine.createBackup(
                repository: phoneA,
                destinationURL: dirA.appendingPathComponent("should_fail.paperkeep"),
                password: "Pass1234!",
                kdfIterations: 100_000
            )
            XCTFail("P0.5: Backup must fail loudly when any document manifest is corrupted!")
        } catch {
            // Expected protective error!
        }

        // 5. P0.3 (Round 11): Crash AFTER directory move BEFORE post-move journal update -> write-ahead `intendedSourceToDestMap` recovers!
        let intentFolderID = UUID()
        let intentDoc = try await phoneB.createDocument(title: "Published Just Before Crash")
        let intentStaging = await phoneB.restoreStagingURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let intentPayload = intentStaging.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: intentPayload, withIntermediateDirectories: true)
        var intentOrg = OrganizationCatalog.empty
        intentOrg.foldersByID[intentFolderID] = FolderRecord(id: intentFolderID, name: "Write-Ahead Folder")
        intentOrg.documentFolderAssignments[intentDoc.id] = intentFolderID
        try enc.encode(intentOrg).write(to: intentPayload.appendingPathComponent("organization.json"))
        let writeAheadJournal = VaultRestoreJournal(
            restoreID: UUID(),
            backupID: UUID(),
            startedAt: Date(),
            phase: .publishingDocuments,
            intendedSourceToDestMap: [intentDoc.id: intentDoc.id],
            committedSourceToDestMap: [:] // Simulates crash BEFORE committed map updated!
        )
        try enc.encode(writeAheadJournal).write(to: intentStaging.appendingPathComponent("restore_journal.json"))

        _ = try await phoneB.recoverInterruptedWrites()
        let orgAfterIntent = await phoneB.loadOrganizationCatalog()
        XCTAssertEqual(orgAfterIntent.foldersByID[intentFolderID]?.name, "Write-Ahead Folder")
        XCTAssertEqual(orgAfterIntent.documentFolderAssignments[intentDoc.id], intentFolderID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intentStaging.path))

        // 6. P0.3 (Round 11): Catalog persistence failure during recovery MUST RETAIN journal & staging for next retry!
        let retryStaging = await phoneB.restoreStagingURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let retryPayload = retryStaging.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: retryPayload, withIntermediateDirectories: true)
        try enc.encode(intentOrg).write(to: retryPayload.appendingPathComponent("organization.json"))
        try enc.encode(writeAheadJournal).write(to: retryStaging.appendingPathComponent("restore_journal.json"))
        // Put future schema catalog in place so mutateOrganizationCatalog throws!
        try enc.encode(OrganizationCatalog(schemaVersion: 99, revision: 1)).write(to: phoneB.organizationURL)
        _ = try await phoneB.recoverInterruptedWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: retryStaging.path), "P0.3: Failed catalog write MUST retain staging journal!")

        // 7. P0.5 (Round 11 + 12): Missing primary organization.json recovers valid mirror, AND fails closed on corrupt or future-schema mirror!
        let (phoneD, dirD) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: dirD) }
        _ = try await phoneD.mutateOrganizationCatalog { cat in
            _ = try OrganizationEngine.createFolder(name: "Mirror Survivor", in: &cat)
        }
        try FileManager.default.removeItem(at: phoneD.organizationURL)
        let mirrorCheck = await phoneD.loadOrganizationCatalogWithStatus()
        XCTAssertEqual(mirrorCheck.status, .recoveredFromBackup)
        XCTAssertEqual(mirrorCheck.catalog.foldersByID.values.first?.name, "Mirror Survivor")

        // Missing primary + corrupt mirror MUST return `.quarantinedCorrupt` and block backup on BOTH 1st AND 2nd attempt!
        try FileManager.default.removeItem(at: phoneD.organizationURL)
        try Data("{corrupt mirror".utf8).write(to: phoneD.organizationBackupURL)
        for attempt in 1...2 {
            do {
                _ = try await VaultBackupEngine.createBackup(
                    repository: phoneD,
                    destinationURL: dirD.appendingPathComponent("corrupt_mirror_\(attempt).paperkeep"),
                    password: "Pass1234!",
                    kdfIterations: 100_000
                )
                XCTFail("P0.5: Missing primary + corrupt mirror must block backup on attempt \(attempt)!")
            } catch {
                // Expected persistent fail-closed block!
            }
        }

        // Missing primary + future-schema mirror MUST return `.unsupportedFutureSchema(99)` and block backup!
        try? FileManager.default.removeItem(at: phoneD.organizationURL)
        try enc.encode(OrganizationCatalog(schemaVersion: 99, revision: 1)).write(to: phoneD.organizationBackupURL)
        let futureMirror = await phoneD.loadOrganizationCatalogWithStatus()
        XCTAssertEqual(futureMirror.status, .unsupportedFutureSchema(99))
        do {
            _ = try await VaultBackupEngine.createBackup(
                repository: phoneD,
                destinationURL: dirD.appendingPathComponent("future_mirror.paperkeep"),
                password: "Pass1234!",
                kdfIterations: 100_000
            )
            XCTFail("P0.5: Missing primary + future-schema mirror must block backup!")
        } catch {
            // Expected fail-closed block!
        }
    }

    // MARK: - 15. M9 Red Team: Bulk Trash, Scoped Undo, Empty Trash, Overlapping Leases, Stale OCR & Crash-Safe Full Reset

    func testM9BulkTrashScopedUndoEmptyTrashOverlappingLeasesStaleOCRAndCrashReset() async throws {
        let (repo, tmpDir) = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jpeg = try renderSyntheticDocumentJPEG(labels: [("MEDICAL BILL 2027", CGPoint(x: 0.12, y: 0.80), 46)])

        // 1. Create 5 active docs + 1 doc already trashed 10 days ago
        var activeIDs: [UUID] = []
        for i in 1...5 {
            let d = try await repo.createDocument(title: "Scan \(i)")
            _ = try await repo.appendCapturedPage(to: d.id, originalData: jpeg)
            activeIDs.append(d.id)
        }
        let oldTrashedDoc = try await repo.createDocument(title: "Old Trash")
        let tenDaysAgo = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 10 * 86_400)
        _ = try await repo.moveDocumentToTrash(id: oldTrashedDoc.id, now: tenDaysAgo)

        // Batch move all 6 IDs -> only the 5 active docs move; oldTrashedDoc keeps its 10-day-old deadline!
        let batchNow = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let batchRes = try await repo.moveDocumentsToTrash(ids: activeIDs + [oldTrashedDoc.id], now: batchNow)
        XCTAssertEqual(batchRes.affectedDocumentIDs.count, 5)
        XCTAssertEqual(batchRes.skippedDocumentIDs, [oldTrashedDoc.id])
        let oldReloaded = try await repo.loadDocument(id: oldTrashedDoc.id)
        XCTAssertEqual(oldReloaded.trashedAt?.timeIntervalSince1970 ?? 0, tenDaysAgo.timeIntervalSince1970, accuracy: 1.0, "Existing Trash deadline must NEVER restart!")

        // 2. Transaction-ID Scoped Batch Undo (M9.1 P1.1): restore doc[0], re-trash it WITHIN THE SAME SECOND, then Undo original batch -> doc[0] stays trashed!
        let undoRec = try XCTUnwrap(batchRes.undoRecord)
        _ = try await repo.restoreDocumentFromTrash(id: activeIDs[0], now: batchNow)
        _ = try await repo.moveDocumentToTrash(id: activeIDs[0], now: batchNow)
        let undoneIDs = try await repo.undoTrashBatch(undoRec)
        XCTAssertEqual(Set(undoneIDs), Set(activeIDs[1...4]))
        let retrashCheck = try await repo.loadDocument(id: activeIDs[0])
        XCTAssertTrue(retrashCheck.isTrashed, "Re-trashed document in the SAME second must NOT be resurrected by older batch Undo!")

        // 3. Empty Trash revalidates `isTrashed` right before deletion (concurrently restored doc MUST survive!)
        let emptyRes = try await repo.permanentlyDeleteTrashedDocuments(ids: [activeIDs[0], oldTrashedDoc.id, activeIDs[1]])
        XCTAssertEqual(Set(emptyRes.deletedDocumentIDs), Set([activeIDs[0], oldTrashedDoc.id]))
        XCTAssertEqual(emptyRes.skippedNotTrashedIDs, [activeIDs[1]], "Active scan must NEVER be deleted by Empty Trash!")
        let remainingActiveCount = try await repo.listDocuments(includeTrashed: false).count
        XCTAssertEqual(remainingActiveCount, 4)

        // 4. M9.1 P0.1: Active lease BLOCKS permanent document deletion (never blind-defers!) -> restore -> lease release -> restored scan SURVIVES!
        let leasedDocID = activeIDs[1]
        _ = try await repo.moveDocumentToTrash(id: leasedDocID)
        let lease1 = try await repo.acquireExportLease(for: leasedDocID)
        let lease2 = try await repo.acquireExportLease(for: leasedDocID)
        let blockedBatch = try await repo.permanentlyDeleteTrashedDocuments(ids: [leasedDocID])
        XCTAssertEqual(blockedBatch.blockedDocumentIDs, [leasedDocID])
        XCTAssertTrue(blockedBatch.deletedDocumentIDs.isEmpty)
        // User restores the scan BEFORE leases release!
        _ = try await repo.restoreDocumentFromTrash(id: leasedDocID)
        await repo.releaseExportLease(lease2.leaseID)
        await repo.releaseExportLease(lease1.leaseID)
        let survivedDoc = try await repo.loadDocument(id: leasedDocID)
        XCTAssertFalse(survivedDoc.isTrashed, "P0.1: Restored scan MUST survive subsequent lease releases!")
        // Now delete it cleanly when no lease is active to keep counts consistent below
        try await repo.permanentlyDeleteDocument(id: leasedDocID)

        // 5. Stale OCR metadata commit NEVER resurrects deleted scan & NEVER clears `trashedAt`!
        let staleTarget = try await repo.loadDocument(id: activeIDs[2])
        _ = try await repo.moveDocumentToTrash(id: staleTarget.id)
        let committedTrashed = try await repo.commitOCRMetadataIfCurrent(
            docID: staleTarget.id,
            pageID: staleTarget.pages[0].id,
            expectedProcessingRevision: staleTarget.pages[0].edits.processingRevision,
            receiptInfo: ExtractedReceiptInfo(merchant: "Pharmacy", totalAmount: "$19.99"),
            contactInfo: nil,
            suggestedKind: .receipt,
            suggestedAutoTitle: nil
        )
        XCTAssertTrue(committedTrashed)
        let stillTrashed = try await repo.loadDocument(id: staleTarget.id)
        XCTAssertTrue(stillTrashed.isTrashed, "Delayed OCR metadata commit must NEVER overwrite trashedAt!")

        try await repo.permanentlyDeleteDocument(id: staleTarget.id)
        let resurrected = try await repo.commitOCRMetadataIfCurrent(
            docID: staleTarget.id,
            pageID: staleTarget.pages[0].id,
            expectedProcessingRevision: staleTarget.pages[0].edits.processingRevision,
            receiptInfo: ExtractedReceiptInfo(merchant: "Ghost", totalAmount: "$1.00"),
            contactInfo: nil,
            suggestedKind: .receipt,
            suggestedAutoTitle: nil
        )
        XCTAssertFalse(resurrected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.manifestURL(for: staleTarget.id).path))

        // 6. Full Reset blocks while active lease exists, inspects damaged data honestly, wipes completely, and rejects stale generation!
        _ = try await repo.mutateOrganizationCatalog { cat in
            _ = try OrganizationEngine.createFolder(name: "Taxes", in: &cat)
            _ = try OrganizationEngine.createOrFindTag(name: "2027", in: &cat)
        }
        // Add an unreadable corrupt doc directory to verify reset handles damaged vaults cleanly
        let corruptDir = repo.documentDirectory(for: UUID())
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{corrupt".utf8).write(to: corruptDir.appendingPathComponent("manifest.json"))

        let inv = await repo.inspectResetInventory()
        XCTAssertEqual(inv.activeDocumentCount, 2)
        XCTAssertEqual(inv.folderCount, 1)
        XCTAssertEqual(inv.tagCount, 1)
        XCTAssertEqual(inv.unreadableItemCount, 1)

        let blockingLease = try await repo.acquireExportLease(for: activeIDs[3])
        do {
            _ = try await repo.resetAllLocalData()
            XCTFail("Full reset MUST block while an export lease is active!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err {
                // Expected!
            } else {
                XCTFail("Unexpected RepositoryError: \(err)")
            }
        }
        await repo.releaseExportLease(blockingLease.leaseID)

        let oldGen = await repo.libraryGeneration
        let newGen = try await repo.resetAllLocalData(expectedGeneration: oldGen)
        XCTAssertNotEqual(oldGen, newGen)
        let afterResetDocs = try await repo.listDocuments(includeTrashed: true)
        XCTAssertTrue(afterResetDocs.isEmpty)
        let afterResetInv = await repo.inspectResetInventory()
        XCTAssertEqual(afterResetInv, ResetInventory(activeDocumentCount: 0, trashedDocumentCount: 0, folderCount: 0, tagCount: 0, unreadableItemCount: 0))

        // Stale async OCR commit carrying pre-reset generation MUST be rejected!
        do {
            _ = try await repo.saveOCRRecord(
                docID: activeIDs[3],
                pageID: UUID(),
                record: OCRPageRecord(processingRevision: 1, lines: []),
                expectedGeneration: oldGen
            )
            XCTFail("Stale pre-reset generation must be rejected!")
        } catch let err as RepositoryError {
            XCTAssertEqual(err, .staleLibraryGeneration)
        }

        // 7. M9.1 P0.2: Stale marker in `.finalizingAppCleanup` alongside BRAND-NEW post-reset scans MUST NEVER delete the new scans!
        let postResetDoc = try await repo.createDocument(title: "Brand New Post-Reset Scan")
        _ = try await repo.appendCapturedPage(to: postResetDoc.id, originalData: jpeg)
        let staleMarker = ResetPendingMarker(
            resetID: UUID(),
            oldGeneration: oldGen,
            pendingVaultPath: "/tmp/nonexistent-old-vault-\(UUID().uuidString)",
            phase: .finalizingAppCleanup
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(staleMarker).write(to: repo.resetMarkerURL)
        let staleMarkerRec = try await repo.recoverInterruptedWrites()
        XCTAssertTrue(staleMarkerRec.completedPendingReset)
        let survivedNewDocs = try await repo.listDocuments(includeTrashed: false)
        XCTAssertEqual(survivedNewDocs.map(\.id), [postResetDoc.id], "P0.2: Stale marker in finalizingAppCleanup must NEVER delete post-reset library!")

        // 8. M9.1 P0.2: Crash in `.oldVaultMoved` removes moved pending vault cleanly & leaves clean empty library!
        let vaultRootURL = await repo.rootURL
        let pendingDir = vaultRootURL.deletingLastPathComponent().appendingPathComponent(".fake-resetting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.moveItem(at: vaultRootURL, to: pendingDir)
        let movedMarker = ResetPendingMarker(
            resetID: UUID(),
            oldGeneration: newGen,
            pendingVaultPath: pendingDir.path,
            phase: .oldVaultMoved
        )
        try enc.encode(movedMarker).write(to: repo.resetMarkerURL)

        let crashRec = try await repo.recoverInterruptedWrites()
        XCTAssertTrue(crashRec.completedPendingReset)
        XCTAssertEqual(crashRec.salvagedPageCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.resetMarkerURL.path))
        let docsAfterCrashReset = try await repo.listDocuments(includeTrashed: true)
        XCTAssertTrue(docsAfterCrashReset.isEmpty)

        // 9. M9.1 P0.4: Stale pre-reset `updateExistingDocument` fails with `.staleLibraryGeneration` and NEVER resurrects old doc!
        do {
            try await repo.updateExistingDocument(postResetDoc, expectedGeneration: oldGen)
            XCTFail("P0.4: Stale pre-reset updateExistingDocument must fail!")
        } catch let err as RepositoryError {
            XCTAssertEqual(err, .staleLibraryGeneration)
        }

        // Immediately creating a fresh scan after reset works cleanly!
        let freshAfterReset = try await repo.createDocument(title: "Brand New Scan")
        let (freshSaved, _) = try await repo.appendCapturedPage(to: freshAfterReset.id, originalData: jpeg)
        let pdfOut = tmpDir.appendingPathComponent("post_reset.pdf")
        let pdfRes = try await SearchablePDFEngine.exportPDF(document: freshSaved, repository: repo, destinationURL: pdfOut)
        XCTAssertEqual(pdfRes.pageCount, 1)
    }

    // MARK: - 17. M9.2 Red Team Gate: Persistent Vault Identity, Frozen Trash Tx, and Strict Batch Journal

    func testAuthorizedResetFailureBlocksNewWrites() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("PaperkeepM92AuthFail-\(UUID().uuidString)")
        let vaultDir = tmpDir.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let repo = try DocumentRepository(rootURL: vaultDir)
        let doc = try await repo.createDocument(title: "Before Failed Reset")
        let jpeg = try renderSyntheticDocumentJPEG(labels: [("Vault V1", CGPoint(x: 0.12, y: 0.80), 46)])
        _ = try await repo.appendCapturedPage(to: doc.id, originalData: jpeg)
        let v1Gen = await repo.libraryGeneration

        // Inject failure right after `.authorized` marker is persisted and BEFORE moving rootURL
        await repo.setDebugFailBeforeResetMoveOnce(true)
        do {
            _ = try await repo.resetAllLocalData()
            XCTFail("Expected simulated move failure during authorized reset!")
        } catch let err as RepositoryError {
            if case .ioFailure = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }

        let needsRecovery = await repo.pendingResetRecoveryRequired
        XCTAssertTrue(needsRecovery, "P0.2: Repository must remain locked in recovery-required state after incomplete reset!")

        // Attempting ANY new scan or catalog write into the doomed vault MUST be blocked!
        do {
            _ = try await repo.createDocument(title: "Sneaky New Scan")
            XCTFail("P0.2: New scan must be blocked while authorized reset is pending!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }
        do {
            _ = try await repo.mutateOrganizationCatalog { cat in
                _ = try OrganizationEngine.createFolder(name: "Sneaky Folder", in: &cat)
            }
            XCTFail("P0.2: Organization write must be blocked while authorized reset is pending!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }

        // Even after relaunch (fresh DocumentRepository instance), writes stay blocked until recovery runs!
        let rebooted = try DocumentRepository(rootURL: vaultDir)
        let rebootedNeedsRecovery = await rebooted.pendingResetRecoveryRequired
        XCTAssertTrue(rebootedNeedsRecovery)
        do {
            _ = try await rebooted.createDocument(title: "Pre-Recovery Write")
            XCTFail("P0.2: Rebooted repo must block writes until pending authorized reset completes!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }

        // Startup recovery completes the authorized reset cleanly and mints a NEW persistent vault identity!
        let report = try await rebooted.recoverInterruptedWrites()
        XCTAssertTrue(report.completedPendingReset)
        let v2Gen = await rebooted.libraryGeneration
        XCTAssertNotEqual(v1Gen, v2Gen)
        let remaining = try await rebooted.listDocuments(includeTrashed: true)
        XCTAssertTrue(remaining.isEmpty)

        // New scans now succeed cleanly in the freshly reset vault!
        let fresh = try await rebooted.createDocument(title: "Post-Recovery Scan")
        XCTAssertEqual(fresh.title, "Post-Recovery Scan")
    }

    func testAuthorizedMarkerCannotDeleteDifferentVaultIdentity() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("PaperkeepM92DiffVault-\(UUID().uuidString)")
        let vaultDir = tmpDir.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let repo = try DocumentRepository(rootURL: vaultDir)
        let doc = try await repo.createDocument(title: "Belongs To Newer Vault")
        let keepJPEG = try renderSyntheticDocumentJPEG(labels: [("Keep Me", CGPoint(x: 0.12, y: 0.80), 46)])
        _ = try await repo.appendCapturedPage(to: doc.id, originalData: keepJPEG)
        let realVaultID = await repo.libraryGeneration

        // Plant a stale `.authorized` reset marker referencing a DIFFERENT old vault identity!
        let staleOtherVaultID = UUID()
        XCTAssertNotEqual(staleOtherVaultID, realVaultID)
        let mismatchedMarker = ResetPendingMarker(
            resetID: UUID(),
            oldGeneration: staleOtherVaultID,
            pendingVaultPath: tmpDir.appendingPathComponent(".old-pending-\(UUID().uuidString)").path,
            phase: .authorized
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(mismatchedMarker).write(to: repo.resetMarkerURL)

        // Reopen and run startup recovery -> MUST NOT delete or move the newer vault!
        let rebooted = try DocumentRepository(rootURL: vaultDir)
        let report = try await rebooted.recoverInterruptedWrites()
        XCTAssertFalse(report.completedPendingReset, "P0.2: Mismatched authorized marker must NOT execute reset on a different vault!")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rebooted.resetMarkerURL.path))
        let survived = try await rebooted.listDocuments(includeTrashed: false)
        XCTAssertEqual(survived.map(\.id), [doc.id], "P0.2: Scans in the newer vault MUST survive a mismatched authorized marker!")
        let survivedGen = await rebooted.libraryGeneration
        XCTAssertEqual(survivedGen, realVaultID)
    }

    func testEmptyTrashAndLegacyTargetsRejectRestoredAndRetrashedTransactions() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("PaperkeepM92FrozenTx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let repo = try DocumentRepository(rootURL: tmpDir)
        let docA = try await repo.createDocument(title: "Scan A")
        let docB = try await repo.createDocument(title: "Legacy Scan B")

        // 1. Trash A under T1 -> freeze confirmation target T1 -> restore A -> re-trash A under T2!
        let trashedA_T1 = try await repo.moveDocumentToTrash(id: docA.id)
        let frozenT1 = FrozenTrashTarget(document: trashedA_T1)
        XCTAssertNotNil(frozenT1.expectedTrashTransactionID)

        _ = try await repo.restoreDocumentFromTrash(id: docA.id)
        let trashedA_T2 = try await repo.moveDocumentToTrash(id: docA.id)
        XCTAssertNotEqual(trashedA_T1.trashTransactionID, trashedA_T2.trashTransactionID)

        // Executing the older T1 confirmation MUST skip A!
        let staleRes = try await repo.permanentlyDeleteTrashedDocuments(targets: [frozenT1])
        XCTAssertTrue(staleRes.deletedDocumentIDs.isEmpty)
        XCTAssertEqual(staleRes.skippedStaleTransactionIDs, [docA.id])
        let stillExistsA = try await repo.loadDocument(id: docA.id)
        XCTAssertTrue(stillExistsA.isTrashed, "P0.5: Restored-and-retrashed scan must NOT be deleted by an older confirmation!")

        // 2. Legacy pre-M9 trashed doc (trashTransactionID == nil) restored and re-trashed under M9 is also protected!
        var legacyDoc = try await repo.loadDocument(id: docB.id)
        legacyDoc.trashedAt = Date().addingTimeInterval(-3600)
        legacyDoc.trashTransactionID = nil
        try await repo.saveManifest(legacyDoc)
        let frozenLegacy = FrozenTrashTarget(document: legacyDoc)

        _ = try await repo.restoreDocumentFromTrash(id: docB.id)
        _ = try await repo.moveDocumentToTrash(id: docB.id)

        let legacyRes = try await repo.permanentlyDeleteTrashedDocuments(targets: [frozenLegacy])
        XCTAssertTrue(legacyRes.deletedDocumentIDs.isEmpty)
        XCTAssertEqual(legacyRes.skippedStaleTransactionIDs, [docB.id])
        let stillExistsB = try await repo.loadDocument(id: docB.id)
        XCTAssertTrue(stillExistsB.isTrashed)
    }

    func testFailedJournalRewriteThenManualRestoreSurvivesRestart() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("PaperkeepM92Journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let repo = try DocumentRepository(rootURL: tmpDir)
        let docA = try await repo.createDocument(title: "Scan A")
        let docB = try await repo.createDocument(title: "Scan B")
        let docC = try await repo.createDocument(title: "Scan C")

        // 1. Partial batch [A, B]: A succeeds, B fails manifest write, AND narrowing journal rewrite fails!
        await repo.setDebugFailBatchTrashManifestDocIDOnce(docB.id)
        await repo.setDebugFailBatchTrashJournalRewriteOnce(true)
        let batchRes = try await repo.moveDocumentsToTrash(ids: [docA.id, docB.id])
        XCTAssertEqual(batchRes.affectedDocumentIDs, [docA.id])
        XCTAssertEqual(batchRes.failedDocumentIDs, [docB.id])
        XCTAssertTrue(batchRes.journalPersistenceFailed, "P0.6: Journal rewrite failure must be reported, not swallowed!")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.batchTrashJournalURL.path), "Original journal must stay intact on disk!")

        // 2. New batch CANNOT overwrite unresolved pending journal!
        do {
            _ = try await repo.moveDocumentsToTrash(ids: [docC.id])
            XCTFail("P0.6: A new batch must NOT overwrite an unresolved pending journal!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }
        let docCStillActive = try await repo.loadDocument(id: docC.id)
        XCTAssertFalse(docCStillActive.isTrashed)

        // 3. Manual restoration MUST throw (not falsely acknowledge!) if journal exclusion persistence fails!
        await repo.setDebugFailBatchTrashJournalWriteOnce(true)
        do {
            _ = try await repo.restoreDocumentFromTrash(id: docA.id)
            XCTFail("P0.6: Manual restore must fail when persisting journal exclusion fails!")
        } catch let err as RepositoryError {
            if case .ioFailure = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }
        let docAStillTrashedAfterFailedRestore = try await repo.loadDocument(id: docA.id)
        XCTAssertTrue(docAStillTrashedAfterFailedRestore.isTrashed)

        // 4. Once storage succeeds again, manual restore excludes A from journal & restores A!
        let restoredA = try await repo.restoreDocumentFromTrash(id: docA.id)
        XCTAssertFalse(restoredA.isTrashed)
        XCTAssertEqual(restoredA.trashLifecycleRevision, 2)

        // 5. Simulate restart + recovery: A SURVIVES as active, B finishes trashing, C remains active, journal clears!
        let rebooted = try DocumentRepository(rootURL: tmpDir)
        _ = try await rebooted.recoverInterruptedWrites()

        let finalA = try await rebooted.loadDocument(id: docA.id)
        let finalB = try await rebooted.loadDocument(id: docB.id)
        let finalC = try await rebooted.loadDocument(id: docC.id)
        XCTAssertFalse(finalA.isTrashed, "P0.6: Manually restored Scan A MUST survive restart without being re-trashed!")
        XCTAssertTrue(finalB.isTrashed, "Unresolved Scan B should finish trashing during recovery.")
        XCTAssertFalse(finalC.isTrashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rebooted.batchTrashJournalURL.path))

        // 6. M9.3 P1: Actor-isolated `applyAutoCropIfCurrent` preserves live Trash state & lifecycle revision!
        let jpeg = try renderSyntheticDocumentJPEG(labels: ["AutoCrop Trash Safety"].map { ($0, CGPoint(x: 0.12, y: 0.8), 40) })
        let (docWithPage, page) = try await rebooted.appendCapturedPage(to: docC.id, originalData: jpeg)
        let trashedC = try await rebooted.moveDocumentToTrash(id: docWithPage.id)
        let gen = await rebooted.libraryGeneration
        let quad = NormalizedQuad(
            topLeft: NormalizedPoint(x: 0.1, y: 0.9),
            topRight: NormalizedPoint(x: 0.9, y: 0.9),
            bottomRight: NormalizedPoint(x: 0.9, y: 0.1),
            bottomLeft: NormalizedPoint(x: 0.1, y: 0.1)
        )
        let applied = try await rebooted.applyAutoCropIfCurrent(
            docID: docWithPage.id,
            pageID: page.id,
            expectedRevision: page.edits.processingRevision,
            expectedGeneration: gen,
            cropQuad: quad
        )
        XCTAssertEqual(applied?.applied, true)
        let reloadedC = try await rebooted.loadDocument(id: docWithPage.id)
        XCTAssertTrue(reloadedC.isTrashed, "M9.3 P1: Auto-crop commit must preserve live trashedAt!")
        XCTAssertEqual(reloadedC.trashTransactionID, trashedC.trashTransactionID)
        XCTAssertEqual(reloadedC.trashLifecycleRevision, trashedC.trashLifecycleRevision)
    }

    private func currentPhysicalFootprintMiB() -> Double {
        Self.samplePhysicalFootprintMiB()
    }

    private static func samplePhysicalFootprintMiB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}
