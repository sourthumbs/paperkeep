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
        let p0 = restartedStore.document(id: doc.id)?.pages.first
        XCTAssertTrue(
            txt.contains("PHARMACY"),
            "Undone page must retain original pixels & OCR across restart! txt='\(txt)' ocrRev=\(String(describing: p0?.ocrRevision)) procRev=\(String(describing: p0?.edits.processingRevision)) crop=\(String(describing: p0?.edits.cropQuad)) searchablePages=\(exported.includedSearchableTextPages)"
        )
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

    // MARK: - 4. M7 Red Team: Folders, Tags, Concurrent OCR Safety, Trash Restore & Single-Undo Signature

    @MainActor
    func testM7FoldersTagsConcurrentOCRSafetyTrashRestoreAndSingleUndoSignature() async throws {
        let (store, tmpDir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        await store.bootstrap()

        // 1. Create folder + scan inside it while OCR runs asynchronously
        let medical = try await store.createFolder(name: "Medical")
        let doc = try await store.createDocument(title: "Clinic Receipt", folderID: medical.id)
        let (_, page) = try await store.appendCapturedPage(to: doc.id, jpegData: renderTestReceiptJPEG())

        // Assign a tag & move to a child folder WHILE OCR is actively running!
        let bills = try await store.createFolder(name: "Bills", parentID: medical.id)
        await store.assignDocument(doc.id, toFolder: bills.id)
        let createdTag = await store.createOrFindTag(name: "Urgent")
        let urgentTag = try XCTUnwrap(createdTag)
        await store.toggleTag(urgentTag.id, forDocument: doc.id)

        // Wait for background OCR to finish
        let deadline = Date().addingTimeInterval(8.0)
        while store.processingPageIDs.contains(page.id) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }

        // Astra Gate #22: Concurrent OCR completion MUST NEVER revert folder or tag assignments!
        XCTAssertEqual(store.folder(for: doc.id)?.id, bills.id)
        XCTAssertEqual(store.tags(for: doc.id).map(\.id), [urgentTag.id])

        // 2. Astra Gate #21: Trash doc -> delete its folder -> restore doc from Trash -> doc safely visible in All Scans!
        await store.moveToTrash(docID: doc.id)
        await store.deleteFolder(id: bills.id)
        await store.restoreFromTrash(docID: doc.id)
        XCTAssertEqual(store.documents.count, 1)
        // Because bills was reparented to medical, doc's assignment moved to medical cleanly!
        XCTAssertEqual(store.folder(for: doc.id)?.id, medical.id)

        // Delete top-level medical -> Undo restores medical AND doc assignment!
        await store.deleteFolder(id: medical.id)
        XCTAssertNil(store.folder(for: doc.id))
        XCTAssertEqual(store.documents.count, 1, "Deleting folder must NEVER delete scans!")
        XCTAssertTrue(store.canUndoOrganization)
        await store.undoOrganization()
        XCTAssertEqual(store.folder(for: doc.id)?.id, medical.id)

        // 3. Signature single-transaction move + single Undo restores exact original placement!
        let initialRect = NormalizedRect(x: 0.20, y: 0.15, width: 0.35, height: 0.12)
        let movedRect = NormalizedRect(x: 0.55, y: 0.70, width: 0.40, height: 0.14)
        let sig = SignaturePlacement(
            strokes: [SignatureStroke(points: [NormalizedPoint(x: 0.1, y: 0.2), NormalizedPoint(x: 0.9, y: 0.8)])],
            placementRect: initialRect,
            inkHex: "#1646A0"
        )
        await store.addSignature(docID: doc.id, pageID: page.id, signature: sig)
        await store.updateSignature(docID: doc.id, pageID: page.id, signatureID: sig.id, placementRect: movedRect)
        XCTAssertEqual(store.document(id: doc.id)?.pages[0].edits.signatures[0].placementRect, movedRect)

        // Single Undo restores exact initial placement!
        await store.undo(docID: doc.id)
        XCTAssertEqual(store.document(id: doc.id)?.pages[0].edits.signatures[0].placementRect, initialRect)
    }

    // MARK: - 5. M8 Red Team: End-to-End Encrypted Store Backup & Cross-Device Restore

    @MainActor
    func testM8StoreEndToEndEncryptedBackupAndRestoreBetweenTwoPhones() async throws {
        UserDefaults.standard.removeObject(forKey: "paperkeep.pref.lastBackupCreatedAt")
        let (storeA, dirA) = try makeTempStore()
        let (storeB, dirB) = try makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        await storeA.bootstrap()
        await storeB.bootstrap()

        // Phone A creates a folder, tag, and scanned receipt
        let medical = try await storeA.createFolder(name: "Medical")
        let createdInsuranceTag = await storeA.createOrFindTag(name: "Insurance")
        let tag = try XCTUnwrap(createdInsuranceTag)
        let docA = try await storeA.createDocument(title: "Pharmacy Receipt", folderID: medical.id)
        let (_, pageA) = try await storeA.appendCapturedPage(to: docA.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)
        await storeA.toggleTag(tag.id, forDocument: docA.id)

        let deadlineA = Date().addingTimeInterval(8.0)
        while storeA.processingPageIDs.contains(pageA.id) && Date() < deadlineA {
            try await Task.sleep(for: .milliseconds(100))
        }

        // Create encrypted backup from Phone A (P1.5: timestamp updates ONLY on confirmed share/save completion!)
        let summary = try await storeA.createBackupArchive(password: "MySecureTransfer1!")
        XCTAssertTrue(summary.isEncrypted)
        XCTAssertEqual(summary.documentCount, 1)
        XCTAssertNil(storeA.lastBackupCreatedAt, "P1.5: Must not claim backup saved before share/export completes!")
        storeA.recordConfirmedBackupSaved(date: summary.createdAt)
        XCTAssertNotNil(storeA.lastBackupCreatedAt)

        // Phone B already has its own scan
        let docB = try await storeB.createDocument(title: "Phone B Native Scan")
        _ = try await storeB.appendCapturedPage(to: docB.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)

        // Phone B acquires (off MainActor!), inspects, stages, and commits Phone A's backup!
        let localCopy = try await storeB.acquireLocalCopyOfIncomingBackup(from: summary.fileURL)
        defer { try? FileManager.default.removeItem(at: localCopy) }
        let inspected = try storeB.inspectBackupArchive(at: localCopy)
        XCTAssertTrue(inspected.isEncrypted)

        let plan = try await storeB.stageBackupRestore(from: localCopy, password: "MySecureTransfer1!")
        XCTAssertEqual(plan.willAddCount, 1)
        let outcome = try await storeB.commitBackupRestore(plan)
        XCTAssertEqual(outcome.addedCount, 1)

        // Verify Phone B now has BOTH scans + restored folder & tag!
        XCTAssertEqual(storeB.documents.count, 2)
        XCTAssertEqual(storeB.folder(for: docA.id)?.name, "Medical")
        XCTAssertEqual(storeB.tags(for: docA.id).map(\.displayName), ["Insurance"])
    }

    // MARK: - 6. M9 Red Team: Multi-Select Trash, Undo, Mass Delete, Empty Trash & Full Reset

    @MainActor
    func testM9StoreMultiSelectTrashUndoMassDeleteEmptyTrashAndFullReset() async throws {
        let (store, tmpDir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        await store.bootstrap()

        let folder = try await store.createFolder(name: "Bills")
        let createdTag = await store.createOrFindTag(name: "Paid")
        let tag = try XCTUnwrap(createdTag)
        var docIDs: [UUID] = []
        for i in 1...4 {
            let d = try await store.createDocument(title: "Bill \(i)", folderID: folder.id)
            _ = try await store.appendCapturedPage(to: d.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)
            await store.toggleTag(tag.id, forDocument: d.id)
            docIDs.append(d.id)
        }
        store.voiceGuidanceEnabled = true
        store.recordConfirmedBackupSaved(date: Date())

        // 1. Multi-select move 2 scans to Trash -> Undo restores both!
        let batch = await store.moveDocumentsToTrash(ids: [docIDs[0], docIDs[1]])
        XCTAssertEqual(batch?.affectedDocumentIDs.count, 2)
        XCTAssertEqual(store.documents.count, 2)
        XCTAssertEqual(store.trashedDocuments.count, 2)
        XCTAssertTrue(store.canUndoTrashBatch)
        await store.undoLastTrashBatch()
        XCTAssertEqual(store.documents.count, 4)
        XCTAssertEqual(store.trashedDocuments.count, 0)

        // 2. Move All Active Scans to Trash -> Restore All returns all 4 with folders/tags intact!
        _ = await store.moveAllActiveScansToTrash()
        XCTAssertEqual(store.documents.count, 0)
        XCTAssertEqual(store.trashedDocuments.count, 4)
        let restoredCount = await store.restoreAllFromTrash()
        XCTAssertEqual(restoredCount, 4)
        XCTAssertEqual(store.documents.count, 4)
        XCTAssertEqual(store.folder(for: docIDs[0])?.id, folder.id)

        // 3. Move 2 to Trash -> freeze those 2 -> trash a 3rd AFTER confirmation opened -> Empty Trash deletes ONLY the frozen 2 (M9.1 P0.5)!
        _ = await store.moveDocumentsToTrash(ids: [docIDs[0], docIDs[1]])
        let frozenTrashIDs = [docIDs[0], docIDs[1]]
        _ = await store.moveDocumentsToTrash(ids: [docIDs[2]])
        let emptyRes = await store.emptyTrash(frozenIDs: frozenTrashIDs)
        XCTAssertEqual(emptyRes?.deletedDocumentIDs.count, 2)
        XCTAssertEqual(store.documents.count, 1)
        XCTAssertEqual(store.trashedDocuments.map(\.id), [docIDs[2]], "P0.5: Scan trashed AFTER confirmation opened must NOT be deleted!")
        // Individual Delete Forever rejects an active (restored) document!
        await store.permanentlyDeleteTrashed(docID: docIDs[3])
        XCTAssertEqual(store.documents.count, 1, "P0.5: Individual Delete Forever must reject non-trashed scan!")

        // 4. Full "Delete All Data" reset wipes remaining scans, folders, tags, temp exports, and resets preferences cleanly!
        let fakeTempExport = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaperkeepExports", isDirectory: true)
            .appendingPathComponent("sensitive-export.pdf")
        try FileManager.default.createDirectory(at: fakeTempExport.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: fakeTempExport)

        let prevGen = store.uiResetGeneration
        try await store.resetAllLocalData()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fakeTempExport.path), "P0.3: Temp exports must be wiped immediately on full reset!")
        XCTAssertEqual(store.documents.count, 0)
        XCTAssertEqual(store.trashedDocuments.count, 0)
        XCTAssertTrue(store.organization.foldersByID.isEmpty)
        XCTAssertTrue(store.organization.tagsByID.isEmpty)
        XCTAssertFalse(store.voiceGuidanceEnabled)
        XCTAssertTrue(store.autoCaptureEnabled)
        XCTAssertNil(store.lastBackupCreatedAt)
        XCTAssertEqual(store.uiResetGeneration, prevGen + 1)

        // 5. P0.3: Simulated crash in `.finalizingAppCleanup` finishes temp & pref cleanup on next `bootstrap()`!
        try FileManager.default.createDirectory(at: fakeTempExport.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("interrupted".utf8).write(to: fakeTempExport)
        store.voiceGuidanceEnabled = true
        let pendingCleanupMarker = ResetPendingMarker(
            resetID: UUID(),
            oldGeneration: UUID(),
            pendingVaultPath: "/tmp/already-gone",
            phase: .finalizingAppCleanup
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(pendingCleanupMarker).write(to: store.repository.resetMarkerURL)
        let rebootedStore = try PaperkeepStore(rootURL: tmpDir)
        await rebootedStore.bootstrap()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fakeTempExport.path), "P0.3: Startup recovery must finish temp cleanup!")
        XCTAssertFalse(rebootedStore.voiceGuidanceEnabled, "P0.3: Startup recovery must reset Paperkeep preferences!")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.repository.resetMarkerURL.path))

        // Creating & exporting a brand-new scan right after full reset works cleanly!
        let fresh = try await store.createDocument(title: "Fresh After Reset")
        _ = try await store.appendCapturedPage(to: fresh.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)
        let exported = try await store.exportSearchablePDF(docID: fresh.id)
        XCTAssertEqual(exported.pageCount, 1)
    }

    // MARK: - 7. M9.2 Red Team Gate: PDF Import After Reset, Restore During Reset, Frozen Trash Transactions

    @MainActor
    func testM92StoreImportAfterResetRestoreDuringResetAndFrozenTrashTransactions() async throws {
        let (store, tmpDir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        await store.bootstrap()

        // 1. P0.4: PDF import started BEFORE reset MUST be rejected when resuming AFTER reset!
        let samplePDFURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperkeep-m92-sample-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: samplePDFURL) }
        let pdfData = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { ctx in
            ctx.beginPage()
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 18)]
            ("Paperkeep Vector Import" as NSString).draw(at: CGPoint(x: 24, y: 40), withAttributes: attrs)
        }
        try pdfData.write(to: samplePDFURL)
        let (importedTitle, pdfPayloads) = try DocumentImporter.importFile(at: samplePDFURL)
        XCTAssertEqual(pdfPayloads.count, 1)

        let preResetSession = try await store.beginImportSession()
        let preResetGen = preResetSession.libraryGeneration

        // User runs full reset while import was preparing!
        try await store.resetAllLocalData()

        do {
            _ = try await store.appendImportedPayloads(
                suggestedTitle: importedTitle,
                payloads: pdfPayloads,
                importSession: preResetSession
            )
            XCTFail("P0.4: Pre-reset PDF import session MUST be rejected after reset!")
        } catch let err as RepositoryError {
            XCTAssertEqual(err, .staleLibraryGeneration)
        }
        store.endImportSession(preResetSession)
        XCTAssertTrue(store.documents.isEmpty, "P0.4: Post-reset library must remain empty after rejected stale PDF import!")

        // Direct imported-PDF thumbnail commit with stale generation MUST also be rejected!
        do {
            _ = try await store.repository.saveImportedPDFThumbnail(
                docID: UUID(),
                pageID: UUID(),
                expectedRevision: 1,
                expectedGeneration: preResetGen,
                thumbnailData: Data([0xFF, 0xD8, 0xFF, 0xD9])
            )
            XCTFail("P0.4: Stale PDF thumbnail commit must fail with staleLibraryGeneration!")
        } catch let err as RepositoryError {
            XCTAssertEqual(err, .staleLibraryGeneration)
        }

        // 2. P0.5: Empty Trash AND Individual Delete Forever reject restored-and-retrashed scans!
        let docA = try await store.createDocument(title: "Important Receipt")
        _ = try await store.appendCapturedPage(to: docA.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)
        _ = await store.moveDocumentsToTrash(ids: [docA.id])
        let trashedV1 = try XCTUnwrap(store.trashedDocuments.first(where: { $0.id == docA.id }))
        let frozenTargetT1 = FrozenTrashTarget(document: trashedV1)

        // Restore and re-trash under a newer transaction T2!
        await store.restoreFromTrash(docID: docA.id)
        _ = await store.moveDocumentsToTrash(ids: [docA.id])
        let trashedV2 = try XCTUnwrap(store.trashedDocuments.first(where: { $0.id == docA.id }))
        XCTAssertNotEqual(trashedV1.trashTransactionID, trashedV2.trashTransactionID)

        // Older Empty Trash confirmation MUST keep Scan A safe!
        let emptyRes = await store.emptyTrash(frozenTargets: [frozenTargetT1])
        XCTAssertEqual(emptyRes?.deletedDocumentIDs, [])
        XCTAssertEqual(emptyRes?.skippedStaleTransactionIDs, [docA.id])
        XCTAssertEqual(store.trashedDocuments.map(\.id), [docA.id])

        // Older Individual Delete Forever confirmation MUST keep Scan A safe!
        let singleRes = await store.permanentlyDeleteTrashed(target: frozenTargetT1)
        XCTAssertEqual(singleRes?.deletedDocumentIDs, [])
        XCTAssertEqual(singleRes?.skippedStaleTransactionIDs, [docA.id])
        XCTAssertEqual(store.trashedDocuments.map(\.id), [docA.id])

        // 3. P0.4: Restore commit AND new imports MUST be rejected during active reset AND when reset recovery is pending!
        await store.restoreFromTrash(docID: docA.id)
        let backup = try await store.createBackupArchive(password: nil)
        let (storeB, tmpDirB) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tmpDirB) }
        await storeB.bootstrap()
        let stagedPlan = try await storeB.stageBackupRestore(from: backup.fileURL, password: nil)
        XCTAssertEqual(stagedPlan.willAddCount, 1)

        // 3a. Store-level `isResettingAllData == true` immediately rejects restore commit & new import sessions!
        storeB.setDebugIsResettingAllDataForTesting(true)
        do {
            _ = try await storeB.commitBackupRestore(stagedPlan)
            XCTFail("P0.4: commitBackupRestore MUST be rejected while isResettingAllData is true!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }
        do {
            _ = try await storeB.beginImportSession()
            XCTFail("P0.4: beginImportSession MUST be rejected while isResettingAllData is true!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }
        storeB.setDebugIsResettingAllDataForTesting(false)

        // 3b. Repository-level pending `.authorized` reset marker ALSO rejects restore commit!
        let currentGenB = await storeB.repository.libraryGeneration
        let pendingMarker = ResetPendingMarker(
            resetID: UUID(),
            oldGeneration: currentGenB,
            pendingVaultPath: tmpDirB.deletingLastPathComponent().appendingPathComponent(".resetting-block-\(UUID().uuidString)").path,
            phase: .authorized
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(pendingMarker).write(to: storeB.repository.resetMarkerURL)
        let lockedStoreB = try PaperkeepStore(rootURL: tmpDirB)
        do {
            _ = try await lockedStoreB.commitBackupRestore(stagedPlan)
            XCTFail("P0.4: Restore commit MUST be rejected while an authorized reset is pending!")
        } catch {
            // Expected blocked error!
        }
        try? FileManager.default.removeItem(at: storeB.repository.resetMarkerURL)
        storeB.cancelBackupRestore(stagedPlan)
    }

    // MARK: - 8. M9.3 Red Team Gate: Incoming Backup Acquisition & Staging vs Reset Lifecycle

    @MainActor
    func testResetWhileIncomingBackupAcquisitionIsSuspended() async throws {
        let (storeA, tmpDirA) = try makeTempStore()
        let (storeB, tmpDirB) = try makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tmpDirA)
            try? FileManager.default.removeItem(at: tmpDirB)
        }
        await storeA.bootstrap()
        await storeB.bootstrap()

        let docA = try await storeA.createDocument(title: "Cloud Transfer Scan")
        _ = try await storeA.appendCapturedPage(to: docA.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)
        let backup = try await storeA.createBackupArchive(password: nil)

        // Suspend incoming backup acquisition cleanly to simulate slow cloud provider download
        storeB.debugIncomingAcquireDelayNanoseconds = 600_000_000
        let acquireTask = Task { @MainActor in
            try await storeB.acquireLocalCopyOfIncomingBackup(from: backup.fileURL)
        }

        // Wait until acquisition is registered as active on the store
        let waitDeadline = Date().addingTimeInterval(2.0)
        while !storeB.isAcquiringIncomingBackup && Date() < waitDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(storeB.isAcquiringIncomingBackup, "Incoming acquisition must be tracked by store!")

        // Attempting Delete All Data while incoming acquisition is suspended MUST be blocked!
        do {
            try await storeB.resetAllLocalData()
            XCTFail("M9.3 P0.4: Reset MUST block while incoming backup acquisition is in flight!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }

        // Cancel the suspended acquisition (e.g., sheet closed) -> reset now succeeds and leaves ZERO incoming temp files!
        acquireTask.cancel()
        _ = try? await acquireTask.value
        storeB.debugIncomingAcquireDelayNanoseconds = 0
        XCTAssertFalse(storeB.isAcquiringIncomingBackup)

        try await storeB.resetAllLocalData()
        let incomingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaperkeepIncomingBackups", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: incomingRoot.path), "M9.3 P0.4: Zero incoming backup temp artifacts may survive reset!")
    }

    @MainActor
    func testDismissDuringRestoreStagingThenResetLeavesNoArtifacts() async throws {
        let (storeA, tmpDirA) = try makeTempStore()
        let (storeB, tmpDirB) = try makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tmpDirA)
            try? FileManager.default.removeItem(at: tmpDirB)
        }
        await storeA.bootstrap()
        await storeB.bootstrap()

        let docA = try await storeA.createDocument(title: "Staged Restore Scan")
        _ = try await storeA.appendCapturedPage(to: docA.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)
        let backup = try await storeA.createBackupArchive(password: nil)
        let localCopy = try await storeB.acquireLocalCopyOfIncomingBackup(from: backup.fileURL)

        // Hold staging open after extracting payload to simulate user dismissing sheet mid-verification!
        storeB.debugRestoreStageDelayNanoseconds = 600_000_000
        let stageTask = Task { @MainActor in
            try await storeB.stageBackupRestore(from: localCopy, password: nil)
        }

        let waitDeadline = Date().addingTimeInterval(2.0)
        while !storeB.isStagingRestore && Date() < waitDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(storeB.isStagingRestore, "Restore staging must be tracked by store!")

        // Reset MUST block while restore staging is actively running!
        do {
            try await storeB.resetAllLocalData()
            XCTFail("M9.3 P0.4: Reset MUST block while restore staging is in flight!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }

        // Simulate user closing the sheet mid-staging -> cancels task AND scrubs staged directory automatically!
        stageTask.cancel()
        do {
            _ = try await stageTask.value
            XCTFail("Cancelled restore staging must throw CancellationError!")
        } catch is CancellationError {
            // Expected!
        }
        storeB.debugRestoreStageDelayNanoseconds = 0
        XCTAssertFalse(storeB.isStagingRestore)

        // Verify zero staged restore directories remain even BEFORE reset, AND after reset zero artifacts exist!
        let stagingPath = await storeB.repository.restoreStagingURL.path
        let remainingStaged = (try? FileManager.default.contentsOfDirectory(atPath: stagingPath)) ?? []
        XCTAssertTrue(remainingStaged.isEmpty, "M9.3 P0.4: Cancelled restore staging must clean its staged directory immediately!")

        try await storeB.resetAllLocalData()
        let postResetStaged = (try? FileManager.default.contentsOfDirectory(atPath: stagingPath)) ?? []
        XCTAssertTrue(postResetStaged.isEmpty)
        let incomingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaperkeepIncomingBackups", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: incomingRoot.path))
    }

    @MainActor
    func testPreWorkerSuspensionBlocksResetImmediatelyBeforeWorkerLaunch() async throws {
        let (storeA, tmpDirA) = try makeTempStore()
        let (storeB, tmpDirB) = try makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tmpDirA)
            try? FileManager.default.removeItem(at: tmpDirB)
        }
        await storeA.bootstrap()
        await storeB.bootstrap()

        let docA = try await storeA.createDocument(title: "Pre-Worker Window Scan")
        _ = try await storeA.appendCapturedPage(to: docA.id, jpegData: renderTestReceiptJPEG(), autoDetectStillQuad: false)
        let backup = try await storeA.createBackupArchive(password: nil)

        // Suspend immediately after generation fetch BEFORE detached worker creation!
        storeB.debugPostGenerationFetchDelayNanoseconds = 400_000_000
        let acquireTask = Task { @MainActor in
            try await storeB.acquireLocalCopyOfIncomingBackup(from: backup.fileURL)
        }

        // Wait one yield so acquireLocalCopyOfIncomingBackup enters its pre-worker suspension
        await Task.yield()
        XCTAssertTrue(storeB.isAcquiringIncomingBackup, "M9.4 P0.4: Acquisition MUST be registered synchronously before the first await!")

        // Reset MUST be blocked during the pre-worker generation-fetch window!
        do {
            try await storeB.resetAllLocalData()
            XCTFail("M9.4 P0.4: Reset must NOT bypass synchronous pre-await operation registration!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }

        acquireTask.cancel()
        _ = try? await acquireTask.value
        storeB.debugPostGenerationFetchDelayNanoseconds = 0
        XCTAssertFalse(storeB.isAcquiringIncomingBackup)

        // Same check for `stageBackupRestore` during its pre-worker window!
        let localCopy = try await storeB.acquireLocalCopyOfIncomingBackup(from: backup.fileURL)
        storeB.debugPostGenerationFetchDelayNanoseconds = 400_000_000
        let stageTask = Task { @MainActor in
            try await storeB.stageBackupRestore(from: localCopy, password: nil)
        }
        await Task.yield()
        XCTAssertTrue(storeB.isStagingRestore, "M9.4 P0.4: Restore staging MUST be registered synchronously before the first await!")

        do {
            try await storeB.resetAllLocalData()
            XCTFail("M9.4 P0.4: Reset must NOT bypass synchronous pre-await staging registration!")
        } catch let err as RepositoryError {
            if case .blockedByActiveOperation = err { /* expected */ } else { XCTFail("Unexpected error: \(err)") }
        }

        stageTask.cancel()
        _ = try? await stageTask.value
        storeB.debugPostGenerationFetchDelayNanoseconds = 0
        XCTAssertFalse(storeB.isStagingRestore)
        try await storeB.resetAllLocalData()
    }
}
