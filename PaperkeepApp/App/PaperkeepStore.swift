import Contacts
import Foundation
import PaperkeepCore
import SwiftUI
import UIKit

public struct DocumentUndoEntry: Sendable {
    public let label: String
    public let snapshot: ScanDocument
}

public enum OrganizationUndoAction: Sendable {
    case folderDeletion(FolderDeletionUndoRecord)
    case tagDeletion(tag: TagRecord, documentIDs: [UUID])
}

public struct OrganizationUndoEntry: Sendable {
    public let label: String
    public let action: OrganizationUndoAction
}

public struct IncomingBackupSession: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let url: URL

    public init(id: UUID = UUID(), url: URL) {
        self.id = id
        self.url = url
    }
}

/// Generation-bound import session token (M9.2 P0.4) ensuring an asynchronous photo/PDF import started
/// before Delete All Data can NEVER create or resurrect a document after reset!
public struct ImportSessionToken: Equatable, Sendable {
    public let sessionID: UUID
    public let libraryGeneration: UUID

    public init(sessionID: UUID = UUID(), libraryGeneration: UUID) {
        self.sessionID = sessionID
        self.libraryGeneration = libraryGeneration
    }
}

/// Central `@MainActor` store coordinating Paperkeep's disk-backed vault,
/// bounded background image-processing + Vision OCR queue, Undo safety, and 30-day Trash Archive.
@MainActor
@Observable
public final class PaperkeepStore {
    public private(set) var documents: [ScanDocument] = []
    public private(set) var trashedDocuments: [ScanDocument] = []
    public private(set) var organization: OrganizationCatalog = .empty
    public private(set) var isLoaded: Bool = false
    public private(set) var processingPageIDs: Set<UUID> = []
    public private(set) var isExporting: Bool = false
    public private(set) var isCreatingBackup: Bool = false
    public private(set) var isAcquiringIncomingBackup: Bool = false
    public private(set) var isStagingRestore: Bool = false
    public private(set) var isCommittingRestore: Bool = false
    public private(set) var isResettingAllData: Bool = false
    public private(set) var uiResetGeneration: Int = 0
    public private(set) var exportProgress: Double = 0
    public private(set) var bannerMessage: String?
    public private(set) var bannerUndoOrganizationAction: Bool = false
    public private(set) var bannerUndoTrashAction: Bool = false
    public private(set) var errorMessage: String?
    public var pendingIncomingBackupSession: IncomingBackupSession?
    public private(set) var lastBackupCreatedAt: Date?

    // Elderly-safe user preferences (swipe-to-delete STRICTLY OFF by default!)
    public var autoCaptureEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCaptureEnabled, forKey: Self.autoCaptureKey) }
    }
    public var voiceGuidanceEnabled: Bool {
        didSet { UserDefaults.standard.set(voiceGuidanceEnabled, forKey: Self.voiceGuidanceKey) }
    }
    public var swipeToDeleteEnabled: Bool {
        didSet { UserDefaults.standard.set(swipeToDeleteEnabled, forKey: Self.swipeDeleteKey) }
    }

    public let repository: DocumentRepository
    private var undoStacks: [UUID: [DocumentUndoEntry]] = [:]
    private var organizationUndoStack: [OrganizationUndoEntry] = []
    private var trashUndoStack: [TrashUndoRecord] = []
    private var processingQueue: [(docID: UUID, pageID: UUID, autoDetectQuad: Bool, generation: UUID)] = []
    private var processingLoopTask: Task<Void, Never>?
    private var activeProcessingLoopID: UUID?
    private var delayedIncomingURLTask: Task<Void, Never>?
    private var activeImportSessionIDs: Set<UUID> = []
    private var activeIncomingAcquisitionIDs: Set<UUID> = []
    private var activeRestoreStagingIDs: Set<UUID> = []
    private var isProcessingLoopActive = false

    // Deterministic internal hooks used strictly by M9.3/M9.4 unit tests (`@testable import`).
    internal var debugIncomingAcquireDelayNanoseconds: UInt64 = 0
    internal var debugRestoreStageDelayNanoseconds: UInt64 = 0
    internal var debugPostGenerationFetchDelayNanoseconds: UInt64 = 0

    private static let autoCaptureKey = "paperkeep.pref.autoCapture"
    private static let voiceGuidanceKey = "paperkeep.pref.voiceGuidance"
    private static let swipeDeleteKey = "paperkeep.pref.swipeToDelete"
    private static let lastBackupKey = "paperkeep.pref.lastBackupCreatedAt"

    public init(rootURL: URL? = nil) throws {
        let vaultURL: URL
        if let rootURL {
            vaultURL = rootURL
        } else {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            vaultURL = appSupport.appendingPathComponent("PaperkeepVault", isDirectory: true)
        }
        self.repository = try DocumentRepository(rootURL: vaultURL)

        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.autoCaptureKey) == nil {
            self.autoCaptureEnabled = true
        } else {
            self.autoCaptureEnabled = defaults.bool(forKey: Self.autoCaptureKey)
        }
        self.voiceGuidanceEnabled = defaults.bool(forKey: Self.voiceGuidanceKey)
        self.swipeToDeleteEnabled = defaults.bool(forKey: Self.swipeDeleteKey) // Default false!
        self.lastBackupCreatedAt = defaults.object(forKey: Self.lastBackupKey) as? Date
    }

    public func bootstrap() async {
        do {
            let report = try await repository.recoverInterruptedWrites(clearResetMarkerAfterVaultRecovery: false)
            if report.completedPendingReset {
                // M9.1 P0.3: Finish app-level temp & preference cleanup before removing the durable reset marker!
                try await finalizeAppLevelResetCleanupAndClearMarker()
            } else {
                Self.cleanupStaleTempExports()
            }
            // Clean up any abandoned 0-page empty drafts left behind if app was killed mid-camera
            let allActive = try await repository.listDocuments(includeTrashed: false)
            for doc in allActive where doc.pages.isEmpty {
                try? await repository.permanentlyDeleteDocument(id: doc.id)
            }
            try await reloadLists()
            isLoaded = true
            if report.completedPendingReset {
                showBanner("Finished resetting Paperkeep cleanly.")
            } else if report.salvagedPageCount > 0 {
                showBanner("Recovered \(report.salvagedPageCount) interrupted page(s) safely.")
            }
        } catch {
            errorMessage = error.localizedDescription
            isLoaded = true
        }
    }

    private static func cleanupStaleTempExports() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-3600)
        for folderName in ["PaperkeepExports", "PaperkeepIncomingBackups"] {
            let root = fm.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { continue }
            for item in items {
                let mod = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mod < cutoff {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    public func reloadLists() async throws {
        self.documents = try await repository.listDocuments(includeTrashed: false)
        self.trashedDocuments = try await repository.listDocuments(onlyTrashed: true)
        let orgResult = await repository.loadOrganizationCatalogWithStatus()
        self.organization = orgResult.catalog
        switch orgResult.status {
        case .clean:
            break
        case .recoveredFromBackup:
            showBanner("Recovered your folders safely from backup.")
        case .quarantinedCorrupt:
            showBanner("Folder list needed repair. All your scans are safe in All Scans.")
        case .unsupportedFutureSchema:
            showBanner("Folders were created by a newer Paperkeep version. All scans are safe in All Scans.")
        }
    }

    public func document(id: UUID) -> ScanDocument? {
        documents.first(where: { $0.id == id }) ?? trashedDocuments.first(where: { $0.id == id })
    }

    // MARK: - Capture & Creation

    public func createDocument(
        title: String? = nil,
        kind: DocumentKind = .document,
        folderID: UUID? = nil,
        expectedGeneration: UUID? = nil
    ) async throws -> ScanDocument {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        let finalTitle = title ?? Self.defaultTitle(for: kind)
        let doc = try await repository.createDocument(
            title: finalTitle,
            kind: kind,
            expectedGeneration: expectedGeneration
        )
        if let folderID, organization.foldersByID[folderID] != nil {
            _ = try? await repository.mutateOrganizationCatalog(expectedGeneration: expectedGeneration) { catalog in
                try OrganizationEngine.assignDocument(doc.id, toFolder: folderID, in: &catalog)
            }
        }
        try await reloadLists()
        return doc
    }

    public func beginImportSession() async throws -> ImportSessionToken {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait until it finishes before importing.")
        }
        let gen = await repository.libraryGeneration
        let token = ImportSessionToken(libraryGeneration: gen)
        activeImportSessionIDs.insert(token.sessionID)
        return token
    }

    public func endImportSession(_ token: ImportSessionToken) {
        activeImportSessionIDs.remove(token.sessionID)
    }

    public func appendCapturedPage(
        to docID: UUID,
        jpegData: Data,
        autoDetectStillQuad: Bool = true,
        isCardBackSide: Bool = false,
        looksLikeCard: Bool = false
    ) async throws -> (ScanDocument, ScannedPage) {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        let gen = await repository.libraryGeneration
        let (docAfterAppend, page) = try await repository.appendCapturedPage(
            to: docID,
            originalData: jpegData,
            fileExtension: "jpg",
            sourceKind: .cameraCapture,
            isCardBackSide: isCardBackSide,
            expectedGeneration: gen
        )
        var doc = docAfterAppend
        if looksLikeCard && doc.pages.count == 1 && doc.kind == .document {
            doc.kind = .cardDualSided
            if doc.title.hasPrefix("Scan ") || doc.title.hasPrefix("Document ") {
                doc.title = Self.defaultTitle(for: .cardDualSided)
            }
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
        }
        try await reloadLists()

        enqueueProcessing(docID: doc.id, pageID: page.id, autoDetectQuad: autoDetectStillQuad)
        return (doc, doc.pages.first(where: { $0.id == page.id }) ?? page)
    }

    public func appendImportedPayloads(
        to existingDocID: UUID? = nil,
        suggestedTitle: String,
        payloads: [ImportedPagePayload],
        folderID: UUID? = nil,
        importSession: ImportSessionToken? = nil,
        expectedGeneration: UUID? = nil
    ) async throws -> ScanDocument {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait until it finishes before importing.")
        }
        if let importSession {
            guard activeImportSessionIDs.contains(importSession.sessionID) else {
                throw RepositoryError.staleLibraryGeneration
            }
        }
        let gen: UUID
        if let importSession {
            gen = importSession.libraryGeneration
        } else if let expectedGeneration {
            gen = expectedGeneration
        } else {
            gen = await repository.libraryGeneration
        }
        let liveGen = await repository.libraryGeneration
        guard gen == liveGen else {
            throw RepositoryError.staleLibraryGeneration
        }

        var doc: ScanDocument
        if let existingDocID, let found = document(id: existingDocID) {
            doc = found
        } else {
            doc = try await createDocument(
                title: suggestedTitle,
                kind: .document,
                folderID: folderID,
                expectedGeneration: gen
            )
        }

        for payload in payloads {
            guard !isResettingAllData else {
                throw RepositoryError.staleLibraryGeneration
            }
            if let importSession, !activeImportSessionIDs.contains(importSession.sessionID) {
                throw RepositoryError.staleLibraryGeneration
            }
            let (updated, page) = try await repository.appendCapturedPage(
                to: doc.id,
                originalData: payload.data,
                fileExtension: payload.fileExtension,
                sourceKind: payload.sourceKind,
                pixelWidth: payload.pixelWidth ?? 0,
                pixelHeight: payload.pixelHeight ?? 0,
                sourcePDFPageIndex: payload.sourcePDFPageIndex,
                expectedGeneration: gen
            )
            doc = updated

            if let thumb = payload.thumbnailData, payload.sourceKind == .pdfImport {
                // M9.2 P0.4: Strictly generation- & existence-checked thumbnail commit (never recreates deleted manifests!)
                let thumbCommit = try await repository.saveImportedPDFThumbnail(
                    docID: doc.id,
                    pageID: page.id,
                    expectedRevision: page.edits.processingRevision,
                    expectedGeneration: gen,
                    thumbnailData: thumb
                )
                doc = thumbCommit.document
                if let txt = payload.embeddedPDFText {
                    let record = OCRPageRecord(
                        processingRevision: page.edits.processingRevision,
                        lines: [OCRLineRecord(text: txt, box: NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9), confidence: 1.0)]
                    )
                    doc = try await repository.saveOCRRecord(
                        docID: doc.id,
                        pageID: page.id,
                        record: record,
                        expectedGeneration: gen
                    ).document
                }
            } else {
                enqueueProcessing(docID: doc.id, pageID: page.id)
            }
        }
        try await reloadLists()
        return doc
    }

    // MARK: - Non-Destructive Editing with Undo

    public func canUndo(docID: UUID) -> Bool {
        !(undoStacks[docID]?.isEmpty ?? true)
    }

    public func lastUndoLabel(docID: UUID) -> String? {
        undoStacks[docID]?.last?.label
    }

    private func pushUndo(doc: ScanDocument, label: String) {
        var stack = undoStacks[doc.id] ?? []
        stack.append(DocumentUndoEntry(label: label, snapshot: doc))
        if stack.count > 20 { stack.removeFirst() }
        undoStacks[doc.id] = stack
    }

    public func undo(docID: UUID) async {
        guard var stack = undoStacks[docID], let entry = stack.popLast() else { return }
        undoStacks[docID] = stack
        do {
            let restored = try await repository.restoreDocumentSnapshot(entry.snapshot)
            try await reloadLists()
            for page in restored.pages where page.sourceKind != .pdfImport && !page.hasFreshOCR {
                enqueueProcessing(docID: docID, pageID: page.id)
            }
            showBanner("Undid \(entry.label.lowercased()).")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func renameDocument(docID: UUID, newTitle: String) async {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var doc = document(id: docID) else { return }
        let gen = await repository.libraryGeneration
        pushUndo(doc: doc, label: "Rename")
        doc.title = trimmed
        doc.updatedAt = Date()
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func rotatePage(docID: UUID, pageID: UUID, clockwise: Bool = true) async {
        guard var doc = document(id: docID) else { return }
        let gen = await repository.libraryGeneration
        pushUndo(doc: doc, label: "Rotate Page")
        let turns = clockwise ? 1 : 3
        var changed = false
        for _ in 0..<turns {
            if DocumentMutationEngine.rotatePageClockwise(in: &doc, pageID: pageID) {
                changed = true
            }
        }
        guard changed else { return }
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
            enqueueProcessing(docID: docID, pageID: pageID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func updateEnhancement(docID: UUID, pageID: UUID, preset: EnhancementPreset) async {
        guard var doc = document(id: docID) else { return }
        let gen = await repository.libraryGeneration
        pushUndo(doc: doc, label: "Look Change")
        guard DocumentMutationEngine.updateEnhancement(in: &doc, pageID: pageID, preset: preset) else { return }
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
            enqueueProcessing(docID: docID, pageID: pageID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func updateAdjustments(docID: UUID, pageID: UUID, adjustments: PageAdjustments) async {
        guard var doc = document(id: docID) else { return }
        let gen = await repository.libraryGeneration
        pushUndo(doc: doc, label: "Photo Adjustments")
        guard DocumentMutationEngine.updateAdjustments(in: &doc, pageID: pageID, adjustments: adjustments) else { return }
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
            enqueueProcessing(docID: docID, pageID: pageID)
            showBanner(adjustments.isNeutral ? "Reset adjustments." : "Saved photo adjustments.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Explicit, reversible user-triggered trim of empty outer white margins (never applied silently!).
    public func trimBlankMargins(docID: UUID, pageID: UUID) async {
        guard let doc = document(id: docID),
              let page = doc.pages.first(where: { $0.id == pageID }),
              page.sourceKind != .pdfImport else { return }
        let origURL = repository.originalFileURL(docID: docID, page: page)
        let edits = page.edits
        do {
            let trimmed = try await Task.detached(priority: .userInitiated) {
                try ImageProcessingEngine.processPage(
                    originalURL: origURL,
                    edits: edits,
                    trimDeadOuterMargin: true
                )
            }.value
            pushUndo(doc: doc, label: "Trim Blank Margins")
            _ = try await repository.retakePage(
                docID: docID,
                pageID: pageID,
                newOriginalData: trimmed.jpegData,
                retainOldAssetsForUndo: true
            )
            try await reloadLists()
            enqueueProcessing(docID: docID, pageID: pageID, autoDetectQuad: false)
            showBanner("Trimmed blank margins. Tap Undo to restore.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func updateCrop(docID: UUID, pageID: UUID, quad: NormalizedQuad) async {
        guard var doc = document(id: docID) else { return }
        let gen = await repository.libraryGeneration
        pushUndo(doc: doc, label: "Crop")
        guard DocumentMutationEngine.updateCrop(in: &doc, pageID: pageID, cropQuad: quad) else { return }
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
            enqueueProcessing(docID: docID, pageID: pageID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func movePage(docID: UUID, fromIndex: Int, toIndex: Int) async {
        guard var doc = document(id: docID),
              doc.pages.indices.contains(fromIndex) else { return }
        let gen = await repository.libraryGeneration
        let pageID = doc.pages[fromIndex].id
        pushUndo(doc: doc, label: "Reorder Pages")
        guard DocumentMutationEngine.movePage(in: &doc, pageID: pageID, toIndex: toIndex) else { return }
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deletePage(docID: UUID, pageID: UUID) async {
        guard let doc = document(id: docID) else { return }
        pushUndo(doc: doc, label: "Remove Page")
        do {
            _ = try await repository.deletePage(docID: docID, pageID: pageID, retainAssetsForUndo: true)
            try await reloadLists()
            showBanner("Page removed. Tap Undo if you need it back.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func retakePage(docID: UUID, pageID: UUID, newJPEG: Data) async {
        guard let before = document(id: docID) else { return }
        pushUndo(doc: before, label: "Retake Page")
        do {
            _ = try await repository.retakePage(
                docID: docID,
                pageID: pageID,
                newOriginalData: newJPEG,
                retainOldAssetsForUndo: true
            )
            try await reloadLists()
            enqueueProcessing(docID: docID, pageID: pageID, autoDetectQuad: true)
            showBanner("Page retaken.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func splitBookSpread(docID: UUID, pageID: UUID) async {
        guard let doc = document(id: docID),
              let pageIndex = doc.pages.firstIndex(where: { $0.id == pageID }) else { return }
        let page = doc.pages[pageIndex]
        let origURL = repository.originalFileURL(docID: docID, page: page)
        let cropQuad = page.edits.cropQuad
        let enhancement = page.edits.enhancement
        let gen = await repository.libraryGeneration
        do {
            let splitResult = try await Task.detached(priority: .userInitiated) {
                try ImageProcessingEngine.splitBookSpreadPage(
                    originalURL: origURL,
                    outerQuad: cropQuad,
                    enhancement: enhancement
                )
            }.value
            guard await repository.libraryGeneration == gen else { return }

            pushUndo(doc: doc, label: "Split Book Pages")
            var updated = try await repository.retakePage(docID: docID, pageID: pageID, newOriginalData: splitResult.left.jpegData)
            let (withRight, rightPage) = try await repository.appendCapturedPage(
                to: docID,
                originalData: splitResult.right.jpegData,
                fileExtension: "jpg",
                sourceKind: .cameraCapture
            )
            updated = withRight
            // Move the right page right next to the left page!
            _ = DocumentMutationEngine.movePage(in: &updated, pageID: rightPage.id, toIndex: pageIndex + 1)
            try await repository.updateExistingDocument(updated, expectedGeneration: gen)
            try await reloadLists()
            enqueueProcessing(docID: docID, pageID: pageID)
            enqueueProcessing(docID: docID, pageID: rightPage.id)
            showBanner("Split into 2 separate pages.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func addSignature(
        docID: UUID,
        pageID: UUID,
        signature: SignaturePlacement,
        expectedProcessingRevision: Int? = nil
    ) async -> Bool {
        guard var doc = document(id: docID) else { return false }
        let gen = await repository.libraryGeneration
        let before = doc
        guard DocumentMutationEngine.addSignature(
            in: &doc,
            pageID: pageID,
            signature: signature,
            expectedProcessingRevision: expectedProcessingRevision
        ) else {
            showBanner("Page changed before signature was saved. Please place it again.")
            return false
        }
        pushUndo(doc: before, label: "Add Signature")
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
            showBanner("Signature placed.")
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func updateSignature(
        docID: UUID,
        pageID: UUID,
        signatureID: UUID,
        placementRect: NormalizedRect,
        inkHex: String? = nil,
        expectedProcessingRevision: Int? = nil
    ) async -> Bool {
        guard var doc = document(id: docID) else { return false }
        let gen = await repository.libraryGeneration
        let before = doc
        guard DocumentMutationEngine.updateSignature(
            in: &doc,
            pageID: pageID,
            signatureID: signatureID,
            placementRect: placementRect,
            inkHex: inkHex,
            expectedProcessingRevision: expectedProcessingRevision
        ) else {
            showBanner("Page changed before signature was saved. Please place it again.")
            return false
        }
        pushUndo(doc: before, label: "Move Signature")
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
            showBanner("Signature saved.")
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func removeSignature(
        docID: UUID,
        pageID: UUID,
        signatureID: UUID,
        expectedProcessingRevision: Int? = nil
    ) async -> Bool {
        guard var doc = document(id: docID) else { return false }
        let gen = await repository.libraryGeneration
        let before = doc
        guard DocumentMutationEngine.removeSignature(
            in: &doc,
            pageID: pageID,
            signatureID: signatureID,
            expectedProcessingRevision: expectedProcessingRevision
        ) else {
            return false
        }
        pushUndo(doc: before, label: "Remove Signature")
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
            showBanner("Signature removed. Tap Undo to bring it back.")
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    public func clearSignatures(docID: UUID, pageID: UUID) async {
        guard var doc = document(id: docID),
              let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else { return }
        let gen = await repository.libraryGeneration
        pushUndo(doc: doc, label: "Remove Signature")
        doc.pages[idx].edits.signatures.removeAll()
        doc.updatedAt = Date()
        do {
            try await repository.updateExistingDocument(doc, expectedGeneration: gen)
            try await reloadLists()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Folders & Tags (Single Authoritative Atomic OrganizationCatalog)

    public var canUndoOrganization: Bool {
        !organizationUndoStack.isEmpty
    }

    public var lastOrganizationUndoLabel: String? {
        organizationUndoStack.last?.label
    }

    private func pushOrganizationUndo(label: String, action: OrganizationUndoAction) {
        organizationUndoStack.append(OrganizationUndoEntry(label: label, action: action))
        if organizationUndoStack.count > 15 {
            organizationUndoStack.removeFirst()
        }
    }

    /// Scoped Undo for organization deletions (M7.1 P0.2): NEVER overwrites unrelated newer folders,
    /// newer document assignments, tag edits, or Trash actions!
    public func undoOrganization() async {
        guard let entry = organizationUndoStack.popLast() else { return }
        let activeDocIDs = Set(documents.map(\.id))
        do {
            let updated: OrganizationCatalog
            switch entry.action {
            case .folderDeletion(let record):
                updated = try await repository.mutateOrganizationCatalog { catalog in
                    OrganizationEngine.undoFolderDeletion(record, activeDocumentIDs: activeDocIDs, in: &catalog)
                }
            case .tagDeletion(let tag, let docIDs):
                updated = try await repository.mutateOrganizationCatalog { catalog in
                    if catalog.tagsByID[tag.id] == nil &&
                        !catalog.tagsByID.values.contains(where: { $0.comparisonKey == tag.comparisonKey }) {
                        catalog.tagsByID[tag.id] = tag
                    }
                    let targetID = catalog.tagsByID[tag.id]?.id
                        ?? catalog.tagsByID.values.first(where: { $0.comparisonKey == tag.comparisonKey })?.id
                    if let targetID {
                        for docID in docIDs where activeDocIDs.contains(docID) {
                            var list = catalog.documentTagAssignments[docID] ?? []
                            if !list.contains(targetID) {
                                list.append(targetID)
                                catalog.documentTagAssignments[docID] = list
                            }
                        }
                    }
                    catalog.revision += 1
                    catalog.updatedAt = Date()
                }
            }
            self.organization = updated
            showBanner("Undid \(entry.label.lowercased()).")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func folder(for docID: UUID) -> FolderRecord? {
        OrganizationEngine.folder(forDocument: docID, in: organization)
    }

    public func tags(for docID: UUID) -> [TagRecord] {
        OrganizationEngine.tags(forDocument: docID, in: organization)
    }

    public func childFolders(of parentID: UUID?) -> [FolderRecord] {
        OrganizationEngine.childFolders(of: parentID, in: organization)
    }

    public func breadcrumbPath(to folderID: UUID) -> [FolderRecord] {
        OrganizationEngine.breadcrumbPath(to: folderID, in: organization)
    }

    public func allTags() -> [TagRecord] {
        OrganizationEngine.allTags(in: organization)
    }

    public func folderDepth(_ folderID: UUID) -> Int {
        OrganizationEngine.depth(of: folderID, in: organization)
    }

    public func activeDocumentCount(inFolder folderID: UUID, includeSubfolders: Bool = true) -> Int {
        let validFolderIDs: Set<UUID> = includeSubfolders
            ? OrganizationEngine.descendantFolderIDs(including: folderID, in: organization)
            : [folderID]
        return documents.filter { doc in
            guard let fid = organization.documentFolderAssignments[doc.id] else { return false }
            return validFolderIDs.contains(fid)
        }.count
    }

    public var unfiledActiveDocumentCount: Int {
        documents.filter { doc in
            OrganizationEngine.folder(forDocument: doc.id, in: organization) == nil
        }.count
    }

    @discardableResult
    public func createFolder(
        name: String,
        parentID: UUID? = nil,
        iconName: String = "folder.fill",
        colorHex: String = "#1D3C34"
    ) async throws -> FolderRecord {
        let (updated, created): (OrganizationCatalog, FolderRecord) = try await repository.mutateOrganizationCatalog { catalog in
            try OrganizationEngine.createFolder(
                name: name,
                parentID: parentID,
                iconName: iconName,
                colorHex: colorHex,
                in: &catalog
            )
        }
        self.organization = updated
        showBanner("Created folder “\(created.name)”.")
        return created
    }

    public func renameFolder(id: UUID, newName: String, iconName: String? = nil, colorHex: String? = nil) async {
        do {
            let updated = try await repository.mutateOrganizationCatalog { catalog in
                try OrganizationEngine.renameFolder(
                    id: id,
                    newName: newName,
                    iconName: iconName,
                    colorHex: colorHex,
                    in: &catalog
                )
            }
            self.organization = updated
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func moveFolder(id: UUID, toParentID: UUID?) async {
        do {
            let updated = try await repository.mutateOrganizationCatalog { catalog in
                try OrganizationEngine.moveFolder(id: id, toParentID: toParentID, in: &catalog)
            }
            self.organization = updated
            showBanner("Moved folder.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteFolder(id: UUID) async {
        let folderName = organization.foldersByID[id]?.name ?? "Folder"
        let parentName = organization.foldersByID[id]?.parentID.flatMap { organization.foldersByID[$0]?.name }
        do {
            let (updated, undoRecord): (OrganizationCatalog, FolderDeletionUndoRecord) = try await repository.mutateOrganizationCatalog { catalog in
                try OrganizationEngine.deleteFolderWithUndo(id: id, in: &catalog)
            }
            self.organization = updated
            pushOrganizationUndo(label: "Delete Folder", action: .folderDeletion(undoRecord))
            let destLabel = parentName ?? "All Scans"
            showBanner("Deleted “\(folderName)”. Your scans were kept in \(destLabel).", withOrganizationUndo: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func assignDocument(_ docID: UUID, toFolder folderID: UUID?) async {
        do {
            let updated = try await repository.mutateOrganizationCatalog { catalog in
                try OrganizationEngine.assignDocument(docID, toFolder: folderID, in: &catalog)
            }
            self.organization = updated
            if let folderID, let folder = updated.foldersByID[folderID] {
                showBanner("Moved to “\(folder.name)”.")
            } else {
                showBanner("Removed from folder. Still in All Scans.")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func createOrFindTag(name: String, colorHex: String = "#1D3C34") async -> TagRecord? {
        do {
            let (updated, tag): (OrganizationCatalog, TagRecord) = try await repository.mutateOrganizationCatalog { catalog in
                try OrganizationEngine.createOrFindTag(name: name, colorHex: colorHex, in: &catalog)
            }
            self.organization = updated
            return tag
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func renameTag(id: UUID, newName: String) async {
        do {
            let updated = try await repository.mutateOrganizationCatalog { catalog in
                _ = try OrganizationEngine.renameTag(id: id, newName: newName, in: &catalog)
            }
            self.organization = updated
            showBanner("Updated tag.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteTag(id: UUID) async {
        guard let deletedTag = organization.tagsByID[id] else { return }
        let affectedDocs = organization.documentTagAssignments.compactMap { docID, tids in
            tids.contains(id) ? docID : nil
        }
        do {
            let updated = try await repository.mutateOrganizationCatalog { catalog in
                try OrganizationEngine.deleteTag(id: id, in: &catalog)
            }
            self.organization = updated
            pushOrganizationUndo(label: "Delete Tag", action: .tagDeletion(tag: deletedTag, documentIDs: affectedDocs))
            showBanner("Removed tag. Your scans were kept.", withOrganizationUndo: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleTag(_ tagID: UUID, forDocument docID: UUID) async {
        do {
            let updated = try await repository.mutateOrganizationCatalog { catalog in
                try OrganizationEngine.toggleTag(tagID, forDocument: docID, in: &catalog)
            }
            self.organization = updated
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func setTags(_ tagIDs: [UUID], forDocument docID: UUID) async {
        do {
            let updated = try await repository.mutateOrganizationCatalog { catalog in
                OrganizationEngine.setTags(tagIDs, forDocument: docID, in: &catalog)
            }
            self.organization = updated
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - 30-Day Trash Archive, Bulk Delete & Full Local Reset (M9)

    public var canUndoTrashBatch: Bool {
        !trashUndoStack.isEmpty
    }

    public func moveToTrash(docID: UUID) async {
        _ = await moveDocumentsToTrash(ids: [docID])
    }

    /// Move one or many scans to the 30-day Trash Archive in a single journaled batch with one-tap Undo!
    @discardableResult
    public func moveDocumentsToTrash(ids: [UUID]) async -> TrashBatchResult? {
        guard !ids.isEmpty else { return nil }
        do {
            let result = try await repository.moveDocumentsToTrash(ids: ids)
            if let undoRec = result.undoRecord {
                trashUndoStack.append(undoRec)
                if trashUndoStack.count > 10 { trashUndoStack.removeFirst() }
            }
            try await reloadLists()
            let count = result.affectedDocumentIDs.count
            let failedCount = result.failedDocumentIDs.count
            if result.journalPersistenceFailed {
                errorMessage = "Storage is low and Paperkeep could not finish saving Trash state. Please free space and reopen Paperkeep."
            } else if count > 0 && failedCount > 0 {
                showBanner("Moved \(count) scan\(count == 1 ? "" : "s") to Trash. \(failedCount) could not be moved.", withTrashUndo: true)
            } else if count == 1 {
                showBanner("Moved to Trash. Kept safely for 30 days.", withTrashUndo: true)
            } else if count > 1 {
                showBanner("Moved \(count) scans to Trash. Kept safely for 30 days.", withTrashUndo: true)
            } else if failedCount > 0 {
                errorMessage = "Could not move \(failedCount) scan\(failedCount == 1 ? "" : "s") to Trash. Please try again."
            }
            return result
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Move every active scan in the library into 30-day recoverable Trash (preserving folders, tags & existing Trash clocks).
    @discardableResult
    public func moveAllActiveScansToTrash(frozenIDs: [UUID]? = nil) async -> TrashBatchResult? {
        let ids = frozenIDs ?? documents.map(\.id)
        return await moveDocumentsToTrash(ids: ids)
    }

    public func undoLastTrashBatch() async {
        guard let record = trashUndoStack.popLast() else { return }
        do {
            let restored = try await repository.undoTrashBatch(record)
            try await reloadLists()
            if restored.count == 1 {
                showBanner("Restored 1 scan from Trash.")
            } else if restored.count > 1 {
                showBanner("Restored \(restored.count) scans from Trash.")
            } else {
                showBanner("Those scans were already restored or updated.")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func restoreFromTrash(docID: UUID) async {
        do {
            _ = try await repository.restoreDocumentFromTrash(id: docID)
            try await reloadLists()
            showBanner("Restored to Recent Scans.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func restoreAllFromTrash() async -> Int {
        let ids = trashedDocuments.map(\.id)
        guard !ids.isEmpty else { return 0 }
        do {
            let restored = try await repository.restoreDocumentsFromTrash(ids: ids)
            try await reloadLists()
            let n = restored.count
            showBanner(n == 1 ? "Restored 1 scan from Trash." : "Restored \(n) scans from Trash.")
            return n
        } catch {
            errorMessage = error.localizedDescription
            return 0
        }
    }

    /// Permanently delete a single abandoned empty camera draft (internal cleanup).
    public func permanentlyDelete(docID: UUID) async {
        do {
            let outcome = try await repository.permanentlyDeleteDocumentWithOutcome(id: docID)
            try await reloadLists()
            switch outcome {
            case .deleted:
                showBanner("Permanently removed.")
            case .blockedByActiveOperation:
                showBanner("That scan is currently being exported or backed up. Try again in a moment.")
            case .notFound:
                break
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Permanently delete a single scan ONLY if it is still in Trash under the exact confirmed transaction (M9.2 P0.5)!
    public func permanentlyDeleteTrashed(target: FrozenTrashTarget) async -> PermanentDeleteBatchResult? {
        await emptyTrash(frozenTargets: [target])
    }

    public func permanentlyDeleteTrashed(docID: UUID) async {
        guard let doc = trashedDocuments.first(where: { $0.id == docID }) else { return }
        _ = await emptyTrash(frozenTargets: [FrozenTrashTarget(document: doc)])
    }

    /// Empty Trash permanently for an explicit frozen set of transaction-bound Trash targets (M9.2 P0.5 + M9.1 P0.1 + P1.4):
    /// strictly revalidates `isTrashed == true` AND exact `trashTransactionID` per document so restored-and-retrashed scans
    /// or leased scans are NEVER deleted by an older confirmation!
    @discardableResult
    public func emptyTrash(frozenTargets: [FrozenTrashTarget]? = nil) async -> PermanentDeleteBatchResult? {
        let targets = frozenTargets ?? trashedDocuments.map(FrozenTrashTarget.init(document:))
        guard !targets.isEmpty else { return nil }
        do {
            let res = try await repository.permanentlyDeleteTrashedDocuments(targets: targets)
            try await reloadLists()
            let deletedCount = res.deletedDocumentIDs.count
            let blockedCount = res.blockedDocumentIDs.count
            let failedCount = res.failedDocumentIDs.count
            let staleCount = res.skippedStaleTransactionIDs.count
            if failedCount > 0 || blockedCount > 0 || staleCount > 0 {
                var parts: [String] = []
                if deletedCount > 0 { parts.append("\(deletedCount) deleted") }
                if blockedCount > 0 { parts.append("\(blockedCount) busy in an active export") }
                if staleCount > 0 { parts.append("\(staleCount) changed since confirmation and kept safe") }
                if failedCount > 0 { parts.append("\(failedCount) could not be deleted") }
                showBanner(parts.joined(separator: " · ") + ".")
            } else if deletedCount > 0 {
                showBanner(deletedCount == 1 ? "Permanently deleted 1 scan from Trash." : "Permanently deleted \(deletedCount) scans from Trash.")
            }
            return res
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func emptyTrash(frozenIDs: [UUID]) async -> PermanentDeleteBatchResult? {
        let byID = Dictionary(uniqueKeysWithValues: trashedDocuments.map { ($0.id, $0) })
        let targets = frozenIDs.compactMap { id -> FrozenTrashTarget? in
            if let doc = byID[id] { return FrozenTrashTarget(document: doc) }
            return nil
        }
        return await emptyTrash(frozenTargets: targets)
    }

    public func inspectResetInventory() async -> ResetInventory {
        await repository.inspectResetInventory()
    }

    internal func setDebugIsResettingAllDataForTesting(_ value: Bool) {
        isResettingAllData = value
    }

    /// Returns a plain-English reason if an active export, backup, incoming acquisition, restore staging/commit, or lease currently blocks full reset.
    public func activeResetBlockerDescription() async -> String? {
        if isCommittingRestore {
            return "Paperkeep is finishing a backup restore. Please wait until it finishes before deleting your data."
        }
        if isAcquiringIncomingBackup || !activeIncomingAcquisitionIDs.isEmpty {
            return "Paperkeep is reading an incoming backup file. Please wait until it finishes before deleting your data."
        }
        if isStagingRestore || !activeRestoreStagingIDs.isEmpty {
            return "Paperkeep is verifying a backup file. Please wait until it finishes before deleting your data."
        }
        if isCreatingBackup {
            return "Paperkeep is finishing a backup. Please wait until it finishes before deleting your data."
        }
        if isExporting {
            return "Paperkeep is finishing a document export. Please wait until it finishes before deleting your data."
        }
        if await repository.hasActiveLeases {
            return "Paperkeep is finishing an export or backup. Please wait until it finishes before deleting your data."
        }
        return nil
    }

    /// Full local app reset (M9.1 P0.2 + P0.3 + P0.4 + P1.3):
    /// - Acquires `isResettingAllData = true` BEFORE checking blockers so no new export/backup/restore can race in!
    /// - Cancels and AWAITS in-flight background processing loop termination.
    /// - Runs phased crash-recoverable vault wipe, purges all owned temp/Inbox dirs (propagating errors!),
    ///   clears Paperkeep UserDefaults, and clears the durable reset marker ONLY AFTER every phase succeeds!
    public func resetAllLocalData() async throws {
        guard !isResettingAllData else { return }
        isResettingAllData = true
        defer { isResettingAllData = false }

        if let blocker = await activeResetBlockerDescription() {
            throw RepositoryError.blockedByActiveOperation(blocker)
        }

        // 1. Cancel and AWAIT in-flight background processing, invalidate all outstanding import sessions,
        // and cancel delayed incoming URL tasks (M9.2 P0.4)
        activeImportSessionIDs.removeAll()
        processingQueue.removeAll()
        processingPageIDs.removeAll()
        let oldLoop = processingLoopTask
        oldLoop?.cancel()
        await oldLoop?.value
        processingLoopTask = nil
        activeProcessingLoopID = nil
        isProcessingLoopActive = false
        delayedIncomingURLTask?.cancel()
        delayedIncomingURLTask = nil
        pendingIncomingBackupSession = nil

        // 2. Phased vault wipe (leaves marker in `.finalizingAppCleanup` until step 3 succeeds!)
        _ = try await repository.resetAllLocalData(completeMarkerImmediately: false)

        // 3. Purge all owned temp/Inbox directories, clear Paperkeep preferences, and durably remove reset marker!
        try await finalizeAppLevelResetCleanupAndClearMarker()

        // 4. Clear all in-memory Undo stacks, lists, and bump root UI generation!
        undoStacks.removeAll()
        organizationUndoStack.removeAll()
        trashUndoStack.removeAll()
        documents = []
        trashedDocuments = []
        organization = .empty
        bannerMessage = nil
        bannerUndoOrganizationAction = false
        bannerUndoTrashAction = false
        errorMessage = nil
        uiResetGeneration += 1
        showBanner("Paperkeep has been reset.")
    }

    private func finalizeAppLevelResetCleanupAndClearMarker() async throws {
        // Propagate removal errors so the durable reset marker stays intact for retry if cleanup fails (M9.1 P0.3)!
        try Self.purgeAllOwnedTempDirectoriesStrict()

        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.autoCaptureKey)
        defaults.removeObject(forKey: Self.voiceGuidanceKey)
        defaults.removeObject(forKey: Self.swipeDeleteKey)
        defaults.removeObject(forKey: Self.lastBackupKey)
        self.autoCaptureEnabled = true
        self.voiceGuidanceEnabled = false
        self.swipeToDeleteEnabled = false
        self.lastBackupCreatedAt = nil

        try await repository.markResetCompleted()
    }

    private static func purgeAllOwnedTempDirectoriesStrict() throws {
        let fm = FileManager.default
        for folderName in ["PaperkeepExports", "PaperkeepIncomingBackups"] {
            let dir = fm.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
        }
        // M9.2 P0.3 polish: propagate unexpected Documents directory-resolution errors so Inbox cleanup is never silently skipped!
        let docsDir = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let inbox = docsDir.appendingPathComponent("Inbox", isDirectory: true)
        if fm.fileExists(atPath: inbox.path) {
            try fm.removeItem(at: inbox)
        }
    }

    // MARK: - Export, OCR Copy & Helpers

    public func exportSearchablePDF(
        docID: UUID,
        options: PDFExportOptions = PDFExportOptions()
    ) async throws -> PDFExportResult {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        guard let doc = document(id: docID) else {
            throw PDFExportError.emptyDocument
        }
        isExporting = true
        exportProgress = 0
        defer {
            isExporting = false
            exportProgress = 0
        }

        let safeName = Self.sanitizedFilename(doc.title)
        var exportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaperkeepExports", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        var rvals = URLResourceValues()
        rvals.isExcludedFromBackup = true
        try? exportRoot.setResourceValues(rvals)
        let exportDir = exportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destURL = exportDir.appendingPathComponent("\(safeName).pdf")

        return try await SearchablePDFEngine.exportPDF(
            document: doc,
            repository: repository,
            destinationURL: destURL,
            options: options,
            onProgress: { [weak self] done, total in
                Task { @MainActor [weak self] in
                    self?.exportProgress = Double(done) / Double(max(1, total))
                }
            }
        )
    }

    public func buildStructuredDocument(docID: UUID) async throws -> StructuredDocument {
        try await WordDocumentExporter.buildStructuredDocument(
            documentID: docID,
            repository: repository
        )
    }

    public func exportWordDocument(
        docID: UUID,
        structuredDocument: StructuredDocument
    ) async throws -> WordExportResult {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        isExporting = true
        defer { isExporting = false }

        let safeName = Self.sanitizedFilename(structuredDocument.title)
        var exportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaperkeepExports", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        var rvals = URLResourceValues()
        rvals.isExcludedFromBackup = true
        try? exportRoot.setResourceValues(rvals)
        let exportDir = exportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destURL = exportDir.appendingPathComponent("\(safeName).docx")

        return try await Task.detached(priority: .userInitiated) {
            try WordDocumentExporter.exportDOCX(structuredDocument: structuredDocument, destinationURL: destURL)
        }.value
    }

    // MARK: - M8 Zero-Server Encrypted Backup & Phone-to-Phone Transfer

    public func createBackupArchive(
        password: String?,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> BackupExportSummary {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        isCreatingBackup = true
        defer { isCreatingBackup = false }

        var exportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaperkeepExports", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        var rvals = URLResourceValues()
        rvals.isExcludedFromBackup = true
        try? exportRoot.setResourceValues(rvals)

        let exportDir = exportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let filename = VaultBackupEngine.defaultBackupFilename()
        let destURL = exportDir.appendingPathComponent(filename)

        let repo = repository
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let summary = try await Task.detached(priority: .userInitiated) {
            try await VaultBackupEngine.createBackup(
                repository: repo,
                destinationURL: destURL,
                password: password,
                appVersion: appVer,
                onProgress: onProgress
            )
        }.value

        return summary
    }

    /// Record confirmed backup save ONLY after system share/export reports completion (M8.1 P1.5).
    public func recordConfirmedBackupSaved(date: Date = Date()) {
        lastBackupCreatedAt = date
        UserDefaults.standard.set(date, forKey: Self.lastBackupKey)
    }

    /// Safely copies an incoming Files / AirDrop / cloud provider `.paperkeep` archive into protected local staging
    /// OFF the main actor (M8.1 P1.4 + M9.3 P0.4) as a store-tracked, generation-bound, reset-exclusive operation!
    /// Cancelling the caller or resetting the library automatically scrubs the temporary copy with zero leftover artifacts.
    public func acquireLocalCopyOfIncomingBackup(from sourceURL: URL) async throws -> URL {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        // M9.4 P0.4: Register operation synchronously BEFORE the first `await` to eliminate MainActor reentrancy!
        let opID = UUID()
        let startResetEpoch = uiResetGeneration
        activeIncomingAcquisitionIDs.insert(opID)
        isAcquiringIncomingBackup = true
        defer {
            activeIncomingAcquisitionIDs.remove(opID)
            isAcquiringIncomingBackup = !activeIncomingAcquisitionIDs.isEmpty
        }

        let originatingGeneration = await repository.libraryGeneration
        if debugPostGenerationFetchDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: debugPostGenerationFetchDelayNanoseconds)
        }
        guard !Task.isCancelled else { throw CancellationError() }
        guard !isResettingAllData, uiResetGeneration == startResetEpoch else {
            throw RepositoryError.staleLibraryGeneration
        }

        let delayNS = debugIncomingAcquireDelayNanoseconds
        let task = Task.detached(priority: .userInitiated) { () throws -> URL in
            try Task.checkCancellation()
            if delayNS > 0 {
                try await Task.sleep(nanoseconds: delayNS)
            }
            try Task.checkCancellation()

            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { sourceURL.stopAccessingSecurityScopedResource() }
            }

            let fm = FileManager.default
            var incomingRoot = fm.temporaryDirectory
                .appendingPathComponent("PaperkeepIncomingBackups", isDirectory: true)
            try fm.createDirectory(at: incomingRoot, withIntermediateDirectories: true)
            var rvals = URLResourceValues()
            rvals.isExcludedFromBackup = true
            try? incomingRoot.setResourceValues(rvals)

            let localCopy = incomingRoot.appendingPathComponent("\(UUID().uuidString).paperkeep")

            var coordError: NSError?
            var copyError: Error?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { coordinatedURL in
                do {
                    if fm.fileExists(atPath: localCopy.path) {
                        try fm.removeItem(at: localCopy)
                    }
                    try fm.copyItem(at: coordinatedURL, to: localCopy)
                } catch {
                    copyError = error
                }
            }
            if let coordError {
                try? fm.removeItem(at: localCopy)
                throw coordError
            }
            if let copyError {
                try? fm.removeItem(at: localCopy)
                throw copyError
            }
            if Task.isCancelled {
                try? fm.removeItem(at: localCopy)
                throw CancellationError()
            }
            return localCopy
        }

        let localCopy = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }

        let currentGen = await repository.libraryGeneration
        if Task.isCancelled || isResettingAllData || uiResetGeneration != startResetEpoch || currentGen != originatingGeneration {
            try? FileManager.default.removeItem(at: localCopy)
            throw Task.isCancelled ? CancellationError() : RepositoryError.staleLibraryGeneration
        }
        return localCopy
    }

    public func inspectBackupArchive(at localURL: URL) throws -> BackupInspectionInfo {
        try VaultBackupEngine.inspectBackup(at: localURL)
    }

    /// Store-tracked, generation-bound, cancellation-safe restore staging (M9.3 + M9.4 P0.4).
    /// Registers synchronously BEFORE the first `await` so reset cannot race in during generation fetch!
    public func stageBackupRestore(
        from localURL: URL,
        password: String?,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RestorePlan {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        // M9.4 P0.4: Register operation synchronously BEFORE the first `await` to eliminate MainActor reentrancy!
        let opID = UUID()
        let startResetEpoch = uiResetGeneration
        activeRestoreStagingIDs.insert(opID)
        isStagingRestore = true
        defer {
            activeRestoreStagingIDs.remove(opID)
            isStagingRestore = !activeRestoreStagingIDs.isEmpty
        }

        let originatingGeneration = await repository.libraryGeneration
        if debugPostGenerationFetchDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: debugPostGenerationFetchDelayNanoseconds)
        }
        guard !Task.isCancelled else { throw CancellationError() }
        guard !isResettingAllData, uiResetGeneration == startResetEpoch else {
            throw RepositoryError.staleLibraryGeneration
        }

        let delayNS = debugRestoreStageDelayNanoseconds
        let repo = repository
        let task = Task.detached(priority: .userInitiated) { () throws -> RestorePlan in
            try Task.checkCancellation()
            let plan = try await VaultBackupEngine.stageAndPlanRestore(
                archiveURL: localURL,
                password: password,
                repository: repo,
                onProgress: onProgress
            )
            if delayNS > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayNS)
                } catch {
                    VaultBackupEngine.cancelRestorePlan(plan)
                    throw error
                }
            }
            if Task.isCancelled {
                VaultBackupEngine.cancelRestorePlan(plan)
                throw CancellationError()
            }
            return plan
        }

        let plan = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }

        let currentGen = await repository.libraryGeneration
        if Task.isCancelled || isResettingAllData || uiResetGeneration != startResetEpoch || currentGen != originatingGeneration {
            VaultBackupEngine.cancelRestorePlan(plan)
            throw Task.isCancelled ? CancellationError() : RepositoryError.staleLibraryGeneration
        }
        return plan
    }

    public func commitBackupRestore(
        _ plan: RestorePlan,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RestoreOutcome {
        guard !isResettingAllData else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait until it finishes before restoring a backup.")
        }
        guard !isCommittingRestore else {
            throw BackupContainerError.ioFailure("Another restore is already in progress.")
        }
        isCommittingRestore = true
        defer { isCommittingRestore = false }

        let repo = repository
        let outcome = try await Task.detached(priority: .userInitiated) {
            try await VaultBackupEngine.commitRestorePlan(plan, repository: repo, onProgress: onProgress)
        }.value

        try await reloadLists()

        // Lazily rebuild derived processed previews & thumbnails in background for restored camera/photo pages!
        for docID in outcome.restoredDocumentIDs {
            if let doc = document(id: docID) {
                for page in doc.pages where page.sourceKind != .pdfImport {
                    enqueueProcessing(docID: doc.id, pageID: page.id, autoDetectQuad: false)
                }
            }
        }

        let totalAdded = outcome.addedCount + outcome.conflictCopiesAddedCount
        if totalAdded > 0 {
            showBanner("Restored \(totalAdded) scan\(totalAdded == 1 ? "" : "s"). Your existing scans were kept.")
        } else {
            showBanner("All scans from this backup are already on this iPhone.")
        }
        return outcome
    }

    public func cancelBackupRestore(_ plan: RestorePlan) {
        // M8.1 P0.2: Never delete staged files while a restore commit is actively publishing!
        guard !isCommittingRestore else { return }
        VaultBackupEngine.cancelRestorePlan(plan)
    }

    public func handleIncomingBackupURL(_ url: URL) {
        guard !isResettingAllData else { return }
        guard isLoaded else {
            // Delay until startup recovery completes (M8.1 P1.9), cancellable by reset!
            delayedIncomingURLTask?.cancel()
            delayedIncomingURLTask = Task { @MainActor [weak self] in
                while let self, !self.isLoaded, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard !Task.isCancelled else { return }
                self?.handleIncomingBackupURL(url)
            }
            return
        }
        if isCommittingRestore || pendingIncomingBackupSession != nil {
            showBanner("Finish your current backup restore before opening another one.")
            return
        }
        pendingIncomingBackupSession = IncomingBackupSession(url: url)
    }

    public func fullRecognizedText(for docID: UUID) async -> String {
        guard let doc = document(id: docID) else { return "" }
        var sections: [String] = []
        for page in doc.pages {
            if let ocr = await repository.loadOCRRecord(docID: doc.id, page: page),
               ocr.processingRevision == page.edits.processingRevision,
               !ocr.fullText.isEmpty {
                sections.append(ocr.fullText)
            }
        }
        return sections.joined(separator: "\n\n")
    }

    public func displayImageURL(docID: UUID, page: ScannedPage) -> URL {
        if let processed = repository.processedFileURL(docID: docID, page: page) {
            return processed
        }
        return repository.originalFileURL(docID: docID, page: page)
    }

    public func thumbnailURL(docID: UUID, page: ScannedPage) -> URL? {
        if let thumb = repository.thumbnailFileURL(docID: docID, page: page) {
            return thumb
        }
        if page.sourceKind != .pdfImport {
            return displayImageURL(docID: docID, page: page)
        }
        return nil
    }

    public func showBanner(
        _ text: String,
        withOrganizationUndo: Bool = false,
        withTrashUndo: Bool = false
    ) {
        bannerMessage = text
        bannerUndoOrganizationAction = withOrganizationUndo
        bannerUndoTrashAction = withTrashUndo
        let duration: Double = (withOrganizationUndo || withTrashUndo) ? 6.5 : 3.5
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            if self?.bannerMessage == text {
                self?.bannerMessage = nil
                self?.bannerUndoOrganizationAction = false
                self?.bannerUndoTrashAction = false
            }
        }
    }

    public func clearError() {
        errorMessage = nil
    }

    // MARK: - Bounded Serial Background Processing + On-Device Vision OCR

    private func enqueueProcessing(docID: UUID, pageID: UUID, autoDetectQuad: Bool = false) {
        guard !isResettingAllData else { return }
        // Insert synchronously BEFORE spawning async task so callers & UI immediately see active processing!
        processingPageIDs.insert(pageID)
        Task { @MainActor [weak self] in
            guard let self, !self.isResettingAllData else {
                self?.processingPageIDs.remove(pageID)
                return
            }
            let gen = await self.repository.libraryGeneration
            if !self.processingQueue.contains(where: { $0.docID == docID && $0.pageID == pageID }) {
                self.processingQueue.append((docID, pageID, autoDetectQuad, gen))
            }
            guard !self.isProcessingLoopActive else { return }
            let loopID = UUID()
            self.activeProcessingLoopID = loopID
            self.isProcessingLoopActive = true
            self.processingLoopTask = Task { @MainActor [weak self] in
                await self?.drainProcessingQueue(loopID: loopID)
            }
        }
    }

    private func drainProcessingQueue(loopID: UUID) async {
        defer {
            // M9.1 P0.4: Only clear active loop handle if this exact loopID is still the active one!
            if activeProcessingLoopID == loopID {
                isProcessingLoopActive = false
                processingLoopTask = nil
                activeProcessingLoopID = nil
            }
        }
        while !processingQueue.isEmpty && !Task.isCancelled && !isResettingAllData && activeProcessingLoopID == loopID {
            let job = processingQueue.removeFirst()
            await processSinglePage(
                docID: job.docID,
                pageID: job.pageID,
                autoDetectQuad: job.autoDetectQuad,
                originatingGeneration: job.generation
            )
            processingPageIDs.remove(job.pageID)
        }
    }

    private func processSinglePage(
        docID: UUID,
        pageID: UUID,
        autoDetectQuad: Bool,
        originatingGeneration: UUID
    ) async {
        guard !Task.isCancelled, !isResettingAllData else { return }
        guard await repository.libraryGeneration == originatingGeneration else { return }
        guard var doc = try? await repository.loadDocument(id: docID),
              var page = doc.pages.first(where: { $0.id == pageID }),
              page.sourceKind != .pdfImport else {
            return
        }
        let origURL = repository.originalFileURL(docID: docID, page: page)

        // P0.1 + M9.3 P1: Run document segmentation directly on the actual upright captured still photo,
        // then commit via actor-isolated, revision-checked `applyAutoCropIfCurrent` so live `trashedAt` / rename state is NEVER clobbered!
        if autoDetectQuad && page.edits.cropQuad == .fullFrame {
            let initialRev = page.edits.processingRevision
            let stillQuad = await Task.detached(priority: .userInitiated) {
                LocalOCREngine.detectDocumentQuad(imageURL: origURL)
            }.value
            guard !Task.isCancelled, await repository.libraryGeneration == originatingGeneration else { return }
            if let stillQuad {
                guard let applied = try? await repository.applyAutoCropIfCurrent(
                    docID: docID,
                    pageID: pageID,
                    expectedRevision: initialRev,
                    expectedGeneration: originatingGeneration,
                    cropQuad: stillQuad
                ) else {
                    return
                }
                // M9.4 P1: If the page changed revision (e.g. retaken or manually cropped) while auto-crop ran,
                // abort this stale processing job rather than mixing an older `origURL` with a newer revision!
                guard applied.applied else { return }
                doc = applied.document
                page = applied.page
            }
        }

        let expectedRevision = page.edits.processingRevision
        let edits = page.edits

        do {
            // 1. Perspective crop + rotation + conservative ink-safe enhancement
            let processed = try await Task.detached(priority: .userInitiated) {
                try ImageProcessingEngine.processPage(originalURL: origURL, edits: edits)
            }.value
            guard !Task.isCancelled, await repository.libraryGeneration == originatingGeneration else { return }

            let assetCommit = try await repository.saveProcessedAssets(
                docID: docID,
                pageID: pageID,
                expectedRevision: expectedRevision,
                expectedGeneration: originatingGeneration,
                processedData: processed.jpegData,
                thumbnailData: processed.thumbnailData,
                pixelWidth: processed.pixelWidth,
                pixelHeight: processed.pixelHeight
            )
            guard assetCommit.committed,
                  let updatedPage = assetCommit.document.pages.first(where: { $0.id == pageID }),
                  let processedURL = repository.processedFileURL(docID: docID, page: updatedPage) else {
                return
            }

            // 2. On-device Vision OCR on the freshly rendered processed page!
            let ocr = try await Task.detached(priority: .utility) {
                try LocalOCREngine.recognizeText(imageURL: processedURL, processingRevision: expectedRevision)
            }.value
            guard !Task.isCancelled, await repository.libraryGeneration == originatingGeneration else { return }

            let ocrCommit = try await repository.saveOCRRecord(
                docID: docID,
                pageID: pageID,
                record: ocr,
                expectedGeneration: originatingGeneration
            )
            if ocrCommit.committed {
                // M9 Concurrency Fix: Commit smart OCR metadata via generation- & existence-checked repository method
                // so delayed OCR can NEVER resurrect a deleted scan OR overwrite `trashedAt`!
                let receipt = DocumentMutationEngine.extractReceiptInfo(from: ocr.fullText)
                let contact = receipt == nil ? DocumentMutationEngine.extractContactInfo(from: ocr.fullText) : nil
                let suggestedKind: DocumentKind? = receipt != nil ? .receipt : (contact != nil ? .businessCard : nil)
                let suggestedTitle: String? = receipt.map { "\(String(($0.merchant ?? "Store").prefix(24))) Receipt" }
                _ = try? await repository.commitOCRMetadataIfCurrent(
                    docID: docID,
                    pageID: pageID,
                    expectedProcessingRevision: expectedRevision,
                    expectedGeneration: originatingGeneration,
                    receiptInfo: receipt,
                    contactInfo: contact,
                    suggestedKind: suggestedKind,
                    suggestedAutoTitle: suggestedTitle
                )
            }
            guard !Task.isCancelled, await repository.libraryGeneration == originatingGeneration else { return }
            try? await reloadLists()
        } catch {
            // Silently tolerate cancelled/deleted/reset mid-flight jobs; never crash UI!
        }
    }

    private static func defaultTitle(for kind: DocumentKind) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM d"
        let dateStr = fmt.string(from: Date())
        switch kind {
        case .document: return "Document — \(dateStr)"
        case .cardDualSided: return "ID Card — \(dateStr)"
        case .receipt: return "Receipt — \(dateStr)"
        case .bookSpread: return "Book Pages — \(dateStr)"
        case .businessCard: return "Business Card — \(dateStr)"
        case .whiteboard: return "Notes — \(dateStr)"
        }
    }

    private static func sanitizedFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Paperkeep-Scan" : cleaned
    }
}
