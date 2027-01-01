import CoreGraphics
import CoreText
import Foundation
import PDFKit
import PaperkeepCore
import UIKit
import XCTest
@testable import Paperkeep

final class PaperkeepAppTests: XCTestCase {

    @MainActor
    private func makeTempStore() throws -> (PaperkeepStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperkeep-app-test-\(UUID().uuidString)", isDirectory: true)
        let store = try PaperkeepStore(rootURL: dir)
        return (store, dir)
    }

    private func renderTestReceiptJPEG() -> Data {
        let size = CGSize(width: 1200, height: 1600)
        let renderer = UIGraphicsImageRenderer(size: size)
        let img = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 48, weight: .bold),
                .foregroundColor: UIColor.black,
            ]
            NSString(string: "HILL COUNTRY PHARMACY").draw(at: CGPoint(x: 90, y: 120), withAttributes: attrs)
            NSString(string: "01/01/2027").draw(at: CGPoint(x: 90, y: 210), withAttributes: attrs)
            NSString(string: "TOTAL $34.90").draw(at: CGPoint(x: 90, y: 420), withAttributes: attrs)
        }
        return img.jpegData(compressionQuality: 0.9)!
    }

    private func writeSyntheticPDF(at url: URL, pages: [String], password: String? = nil) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        var aux: [CFString: Any] = [:]
        if let password {
            aux[kCGPDFContextUserPassword] = password
            aux[kCGPDFContextOwnerPassword] = "owner-\(password)"
            aux[kCGPDFContextEncryptionKeyLength] = 128
        }
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, aux as CFDictionary) else {
            throw NSError(domain: "TestPDF", code: 1)
        }
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 32, nil)
        for text in pages {
            ctx.beginPDFPage(nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: CGColor(gray: 0.1, alpha: 1.0),
            ]))
            ctx.textPosition = CGPoint(x: 72, y: 650)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    // MARK: - 1. M2 Store End-to-End Capture, Background Processing, Undo & Trash Safety

    @MainActor
    func testStoreCaptureBackgroundOCRUndoAndTrashSafety() async throws {
        let (store, tmpDir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Default elderly safety invariant: swipe-to-delete MUST be OFF by default!
        UserDefaults.standard.removeObject(forKey: "paperkeep.pref.swipeToDelete")
        let freshStore = try PaperkeepStore(rootURL: tmpDir)
        XCTAssertFalse(freshStore.swipeToDeleteEnabled, "Swipe-to-delete must be OFF by default for elderly safety!")

        await store.bootstrap()
        let doc = try await store.createDocument()
        let receiptBytes = renderTestReceiptJPEG()
        let (_, page) = try await store.appendCapturedPage(to: doc.id, jpegData: receiptBytes)

        // Wait up to 8s for bounded background processing + Vision OCR to settle
        let deadline = Date().addingTimeInterval(8.0)
        while store.processingPageIDs.contains(page.id) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }

        let updatedDoc = try XCTUnwrap(store.document(id: doc.id))
        XCTAssertEqual(updatedDoc.pages.count, 1)
        XCTAssertNotNil(updatedDoc.pages[0].processedFilename)
        XCTAssertNotNil(updatedDoc.pages[0].thumbnailFilename)

        // Rotate + Undo restores exact prior state!
        await store.rotatePage(docID: doc.id, pageID: page.id, clockwise: true)
        XCTAssertEqual(store.document(id: doc.id)?.pages[0].edits.rotationDegrees, 90)
        XCTAssertTrue(store.canUndo(docID: doc.id))
        await store.undo(docID: doc.id)
        XCTAssertEqual(store.document(id: doc.id)?.pages[0].edits.rotationDegrees, 0)

        // Move to 30-day Trash & Restore
        await store.moveToTrash(docID: doc.id)
        XCTAssertTrue(store.documents.isEmpty)
        XCTAssertEqual(store.trashedDocuments.count, 1)
        await store.restoreFromTrash(docID: doc.id)
        XCTAssertEqual(store.documents.count, 1)

        // Export searchable PDF through store
        let exported = try await store.exportSearchablePDF(docID: doc.id)
        XCTAssertEqual(exported.pageCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.fileURL.path))
    }

    // MARK: - 2. M2 Red Team: DocumentImporter Vector PDF, Locked PDF & Corrupt Asset Handling

    @MainActor
    func testRedTeamDocumentImporterVectorLockedAndCorruptPDFs() async throws {
        let (store, tmpDir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        await store.bootstrap()

        // 1. Multi-page vector PDF import preserves vector text cleanly!
        let multiPDF = tmpDir.appendingPathComponent("LeaseAgreement.pdf")
        try writeSyntheticPDF(at: multiPDF, pages: ["LEASE PAGE ONE", "LEASE PAGE TWO"])
        let (title, pages) = try DocumentImporter.importFile(at: multiPDF)
        XCTAssertEqual(title, "LeaseAgreement")
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(pages[0].sourceKind, .pdfImport)
        XCTAssertNotNil(pages[0].thumbnailData)

        let importedDoc = try await store.appendImportedPayloads(suggestedTitle: title, payloads: pages)
        XCTAssertEqual(importedDoc.pages.count, 2)

        let reExported = try await store.exportSearchablePDF(docID: importedDoc.id)
        XCTAssertEqual(reExported.pageCount, 2)
        let pdfString = (PDFDocument(url: reExported.fileURL)?.string ?? "").uppercased()
        XCTAssertTrue(pdfString.contains("LEASE PAGE ONE"))
        XCTAssertTrue(pdfString.contains("LEASE PAGE TWO"))

        // 2. Password-protected PDF MUST fail cleanly with plain-English message (no crash!)
        let lockedPDF = tmpDir.appendingPathComponent("LockedTax.pdf")
        try writeSyntheticPDF(at: lockedPDF, pages: ["SECRET"], password: "LockMe123")
        XCTAssertThrowsError(try DocumentImporter.importFile(at: lockedPDF)) { err in
            XCTAssertEqual(err as? DocumentImportError, .passwordProtectedPDF)
        }

        // 3. Corrupt/truncated file MUST fail cleanly!
        let corruptPDF = tmpDir.appendingPathComponent("Broken.pdf")
        try Data("%PDF-1.7 truncated garbage".utf8).write(to: corruptPDF)
        XCTAssertThrowsError(try DocumentImporter.importFile(at: corruptPDF)) { err in
            XCTAssertEqual(err as? DocumentImportError, .unreadableFile)
        }
    }

    // MARK: - 3. M2 Red Team: Simulator Camera Fallback, Immutable Context & Zero-Telemetry Privacy Manifest Audit

    @MainActor
    func testCameraControllerBindsImmutableCaptureContext() async throws {
        let controller = CameraCaptureController()
        let docA = UUID()
        let docB = UUID()
        controller.activeCaptureContext = CaptureContext(targetDocumentID: docA)

        let exp = expectation(description: "Simulator capture preserves bound CaptureContext")
        var deliveredResult: CapturedFrameResult?
        controller.onCaptureCompleted = { result in
            deliveredResult = result
            exp.fulfill()
        }
        controller.triggerManualCapture()
        controller.activeCaptureContext = CaptureContext(targetDocumentID: docB)

        await fulfillment(of: [exp], timeout: 3.0)
        XCTAssertEqual(deliveredResult?.context.targetDocumentID, docA, "P0.3: Capture must stay bound to original targetDocumentID!")
        XCTAssertGreaterThan(deliveredResult?.jpegData.count ?? 0, 5000)

        // M5.1 P0.1: Capture transaction MUST remain locked until durable persistence confirms or cancels!
        XCTAssertTrue(controller.isCapturingPhoto)
        // Stale wrong captureID must NOT unlock active transaction
        controller.confirmCapturePersisted(captureID: UUID(), isCardFront: false)
        XCTAssertTrue(controller.isCapturingPhoto)
        // Cancel on simulated persistence failure unlocks for clean retry
        controller.cancelCaptureIfFailed(captureID: deliveredResult?.context.captureID)
        XCTAssertFalse(controller.isCapturingPhoto)
    }

    @MainActor
    func testRedTeamDeleteUndoRestartAndExportPreservesPixelsAndOCR() async throws {
        let (store, tmpDir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        await store.bootstrap()

        let doc = try await store.createDocument(title: "Mom's Medicare Letter")
        let receiptBytes = renderTestReceiptJPEG()
        let (_, page) = try await store.appendCapturedPage(to: doc.id, jpegData: receiptBytes)

        let deadline = Date().addingTimeInterval(8.0)
        while store.processingPageIDs.contains(page.id) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }

        // P1.17: Delayed receipt OCR MUST NEVER overwrite a user's manual title!
        XCTAssertEqual(store.document(id: doc.id)?.title, "Mom's Medicare Letter")

        // P0.2: Delete page -> Undo -> simulate app restart -> Export PDF -> pixels & OCR MUST survive!
        await store.deletePage(docID: doc.id, pageID: page.id)
        XCTAssertTrue(store.document(id: doc.id)?.pages.isEmpty == true)
        await store.undo(docID: doc.id)
        XCTAssertEqual(store.document(id: doc.id)?.pages.count, 1)

        // Simulate cold restart with fresh store & crash recovery
        let restartedStore = try PaperkeepStore(rootURL: tmpDir)
        await restartedStore.bootstrap()
        XCTAssertEqual(restartedStore.document(id: doc.id)?.pages.count, 1)

        let exported = try await restartedStore.exportSearchablePDF(docID: doc.id)
        XCTAssertEqual(exported.pageCount, 1)
        let txt = (PDFDocument(url: exported.fileURL)?.string ?? "").uppercased()
        XCTAssertTrue(txt.contains("PHARMACY"), "Undone page must retain original pixels & OCR across restart!")
    }

    func testPrivacyManifestDeclaresZeroTrackingAndZeroDataCollection() throws {
        let bundle = Bundle(for: PaperkeepStore.self)
        let manifestURL = try XCTUnwrap(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let data = try Data(contentsOf: manifestURL)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertTrue((plist["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty == true)
        XCTAssertTrue((plist["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
    }
}
