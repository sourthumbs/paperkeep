import Foundation

public enum RepositoryError: Error, LocalizedError, Equatable, Sendable {
    case documentNotFound(UUID)
    case pageNotFound(UUID)
    case invalidImagePayload
    case staleRevisionIgnored
    case staleLibraryGeneration
    case blockedByActiveOperation(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .documentNotFound: return "That scan could not be found."
        case .pageNotFound: return "That page could not be found."
        case .invalidImagePayload: return "The image data could not be saved."
        case .staleRevisionIgnored: return "The page was edited before background work finished."
        case .staleLibraryGeneration: return "The library was reset before this background task finished."
        case .blockedByActiveOperation(let msg): return msg
        case .ioFailure(let msg): return "Storage error: \(msg)"
        }
    }
}

public struct RecoveryReport: Equatable, Sendable {
    public var salvagedPageCount: Int
    public var removedTempFiles: Int
    public var purgedExpiredTrashCount: Int
    public var completedPendingReset: Bool

    public init(
        salvagedPageCount: Int = 0,
        removedTempFiles: Int = 0,
        purgedExpiredTrashCount: Int = 0,
        completedPendingReset: Bool = false
    ) {
        self.salvagedPageCount = salvagedPageCount
        self.removedTempFiles = removedTempFiles
        self.purgedExpiredTrashCount = purgedExpiredTrashCount
        self.completedPendingReset = completedPendingReset
    }
}

/// Scoped Undo token for a batch Move-to-Trash operation (M9).
/// Only restores documents whose `trashedAt` still matches this exact batch timestamp!
public struct TrashUndoRecord: Equatable, Sendable {
    public let transactionID: UUID
    public let documentIDs: [UUID]
    public let trashedAt: Date

    public init(transactionID: UUID = UUID(), documentIDs: [UUID], trashedAt: Date) {
        self.transactionID = transactionID
        self.documentIDs = documentIDs
        self.trashedAt = trashedAt
    }
}

public struct TrashBatchResult: Equatable, Sendable {
    public let transactionID: UUID
    public let affectedDocumentIDs: [UUID]
    public let skippedDocumentIDs: [UUID]
    public let failedDocumentIDs: [UUID]
    public let trashedAt: Date

    public var undoRecord: TrashUndoRecord? {
        affectedDocumentIDs.isEmpty ? nil : TrashUndoRecord(
            transactionID: transactionID,
            documentIDs: affectedDocumentIDs,
            trashedAt: trashedAt
        )
    }
}

public enum PermanentDeleteOutcome: Equatable, Sendable {
    case deleted
    case blockedByActiveOperation
    case notFound
}

public struct PermanentDeleteBatchResult: Equatable, Sendable {
    public let deletedDocumentIDs: [UUID]
    public let blockedDocumentIDs: [UUID]
    public let skippedNotTrashedIDs: [UUID]
    public let failedDocumentIDs: [UUID]
}

public enum InventoryCompleteness: String, Equatable, Sendable {
    case complete
    case partiallyUnreadable
    case unavailable
}

/// Authoritative inventory shown on Stage 1 of Settings → Delete All Data (M9 + M9.1 P1.2).
public struct ResetInventory: Equatable, Sendable {
    public let activeDocumentCount: Int
    public let trashedDocumentCount: Int
    public let folderCount: Int
    public let tagCount: Int
    public let unreadableItemCount: Int
    public let completeness: InventoryCompleteness
    /// Deterministic identity fingerprint so Stage 2 detects swapped documents even if counts are identical!
    public let identityFingerprint: String

    public init(
        activeDocumentCount: Int,
        trashedDocumentCount: Int,
        folderCount: Int,
        tagCount: Int,
        unreadableItemCount: Int,
        completeness: InventoryCompleteness = .complete,
        identityFingerprint: String = ""
    ) {
        self.activeDocumentCount = activeDocumentCount
        self.trashedDocumentCount = trashedDocumentCount
        self.folderCount = folderCount
        self.tagCount = tagCount
        self.unreadableItemCount = unreadableItemCount
        self.completeness = completeness
        self.identityFingerprint = identityFingerprint
    }

    public var totalDocumentCount: Int {
        activeDocumentCount + trashedDocumentCount
    }

    public var hasAnyData: Bool {
        activeDocumentCount > 0 || trashedDocumentCount > 0 || folderCount > 0 || tagCount > 0 || unreadableItemCount > 0 || completeness != .complete
    }
}

public enum ResetMarkerPhase: String, Codable, Equatable, Sendable {
    case authorized
    case oldVaultMoved
    case oldVaultRemoved
    case finalizingAppCleanup
}

private struct BatchTrashJournal: Codable {
    let transactionID: UUID
    var remainingDocumentIDs: [UUID]
    let trashedAt: Date
}

public struct ResetPendingMarker: Codable, Equatable, Sendable {
    public let resetID: UUID
    public let oldGeneration: UUID
    public let pendingVaultPath: String
    public var phase: ResetMarkerPhase
    public let createdAt: Date

    public init(
        resetID: UUID,
        oldGeneration: UUID,
        pendingVaultPath: String,
        phase: ResetMarkerPhase,
        createdAt: Date = Date()
    ) {
        self.resetID = resetID
        self.oldGeneration = oldGeneration
        self.pendingVaultPath = pendingVaultPath
        self.phase = phase
        self.createdAt = createdAt
    }
}

/// Immutable export snapshot leased by `DocumentRepository` so concurrent retakes/deletes
/// NEVER corrupt an in-flight PDF export (P0.2).
public struct ExportPageSnapshot: Sendable {
    public var page: ScannedPage
    public var assetURL: URL
    public var ocrURL: URL?
}

public struct ExportLease: Sendable {
    public var leaseID: UUID
    public var documentID: UUID
    public var documentTitle: String
    public var documentKind: DocumentKind
    public var pages: [ExportPageSnapshot]
}

/// Library-wide immutable snapshot leased by `DocumentRepository` so concurrent captures,
/// retakes, crops, or deletes NEVER corrupt an in-flight `.paperkeep` backup (M8 P0 #11).
public struct LibraryBackupDocumentSnapshot: Sendable {
    public var document: ScanDocument
    public var pageFiles: [(pageID: UUID, originalFilename: String, originalURL: URL, freshOCRFilename: String?, freshOCRURL: URL?)]
}

public struct LibraryBackupLease: Sendable {
    public var leaseID: UUID
    public var createdAt: Date
    public var organization: OrganizationCatalog
    public var documents: [LibraryBackupDocumentSnapshot]
    public var excludedTrashCount: Int
    public var estimatedByteCount: UInt64
}

/// Crash-safe, file-backed document repository with immutable revision-addressed assets,
/// export leases, revision-checked async commits, and durable deletion tombstones.
public actor DocumentRepository {
    public let rootURL: URL
    public let documentsURL: URL
    public let exportsURL: URL
    public let restoreStagingURL: URL
    private let fm = FileManager.default
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Active export leases pinning immutable file paths so concurrent edits cannot delete them mid-export.
    private var activeLeasePaths: [UUID: Set<String>] = [:]
    private var deferredDeletePaths: Set<String> = []
    /// Monotonic generation token rotated atomically during `resetAllLocalData` so stale async callbacks
    /// (OCR, delayed captures, background exports) from an earlier library can NEVER resurrect deleted scans!
    public private(set) var libraryGeneration: UUID = UUID()
    private var isResetting: Bool = false

    public nonisolated var resetMarkerURL: URL {
        rootURL.deletingLastPathComponent()
            .appendingPathComponent(".\(rootURL.lastPathComponent).reset-pending.json")
    }

    private nonisolated var batchTrashJournalURL: URL {
        rootURL.appendingPathComponent(".batch_trash_journal.json")
    }

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.documentsURL = rootURL.appendingPathComponent("Documents", isDirectory: true)
        self.exportsURL = rootURL.appendingPathComponent("Exports", isDirectory: true)
        self.restoreStagingURL = rootURL.appendingPathComponent("RestoreStaging", isDirectory: true)
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601

        try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
    }

    public var hasActiveLeases: Bool {
        !activeLeasePaths.isEmpty
    }

    // MARK: - Paths (Revision-Addressed Immutable Assets!)

    public nonisolated var organizationURL: URL {
        rootURL.appendingPathComponent("organization.json")
    }

    public nonisolated var organizationBackupURL: URL {
        rootURL.appendingPathComponent("organization.lastgood.json")
    }

    public nonisolated func documentDirectory(for docID: UUID) -> URL {
        documentsURL.appendingPathComponent(docID.uuidString, isDirectory: true)
    }

    public nonisolated func manifestURL(for docID: UUID) -> URL {
        documentDirectory(for: docID).appendingPathComponent("manifest.json")
    }

    public nonisolated func pageDirectory(docID: UUID, pageID: UUID) -> URL {
        documentDirectory(for: docID)
            .appendingPathComponent("pages", isDirectory: true)
            .appendingPathComponent(pageID.uuidString, isDirectory: true)
    }

    public nonisolated func originalFileURL(docID: UUID, page: ScannedPage) -> URL {
        pageDirectory(docID: docID, pageID: page.id).appendingPathComponent(page.originalFilename)
    }

    public nonisolated func processedFileURL(docID: UUID, page: ScannedPage) -> URL? {
        guard let fn = page.processedFilename else { return nil }
        return pageDirectory(docID: docID, pageID: page.id).appendingPathComponent(fn)
    }

    public nonisolated func thumbnailFileURL(docID: UUID, page: ScannedPage) -> URL? {
        guard let fn = page.thumbnailFilename else { return nil }
        return pageDirectory(docID: docID, pageID: page.id).appendingPathComponent(fn)
    }

    public nonisolated func ocrFileURL(docID: UUID, pageID: UUID, revision: Int) -> URL {
        pageDirectory(docID: docID, pageID: pageID).appendingPathComponent("ocr_r\(revision).json")
    }

    // MARK: - Export Leases (P0.2)

    private func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Acquire an immutable export snapshot pinned against concurrent retakes, crops, or page deletions.
    public func acquireExportLease(for docID: UUID) throws -> ExportLease {
        let doc = try loadDocument(id: docID)
        let leaseID = UUID()
        var pinned = Set<String>()
        var snaps: [ExportPageSnapshot] = []

        for page in doc.pages {
            let assetURL = processedFileURL(docID: docID, page: page) ?? originalFileURL(docID: docID, page: page)
            pinned.insert(canonicalPath(assetURL))
            var ocrURL: URL?
            if let rev = page.ocrRevision, page.hasFreshOCR {
                let candidate = ocrFileURL(docID: docID, pageID: page.id, revision: rev)
                if fm.fileExists(atPath: candidate.path) {
                    ocrURL = candidate
                    pinned.insert(canonicalPath(candidate))
                }
            }
            snaps.append(ExportPageSnapshot(page: page, assetURL: assetURL, ocrURL: ocrURL))
        }
        activeLeasePaths[leaseID] = pinned
        return ExportLease(
            leaseID: leaseID,
            documentID: doc.id,
            documentTitle: doc.title,
            documentKind: doc.kind,
            pages: snaps
        )
    }

    public func releaseExportLease(_ leaseID: UUID) {
        activeLeasePaths.removeValue(forKey: leaseID)
        flushDeferredDeletes()
    }

    /// Strict backup inventory (M8.1 P0.5): NEVER swallows directory read errors or undecodable manifests!
    /// Guarantees a backup never silently omits an existing user document or damaged organization catalog.
    private func strictBackupInventory() throws -> (active: [ScanDocument], trashedCount: Int) {
        let entries = try fm.contentsOfDirectory(
            at: documentsURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        var active: [ScanDocument] = []
        var trashedCount = 0
        for dir in entries {
            guard let dirUUID = UUID(uuidString: dir.lastPathComponent) else { continue }
            let isDir = (try dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let mURL = dir.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: mURL.path) else {
                throw RepositoryError.ioFailure("A scan folder (\(dir.lastPathComponent)) is missing its manifest and cannot be safely backed up.")
            }
            let data = try Data(contentsOf: mURL)
            let doc = try decoder.decode(ScanDocument.self, from: data)
            guard doc.id == dirUUID else {
                throw RepositoryError.ioFailure("Scan manifest identity does not match its storage directory (\(dir.lastPathComponent)).")
            }
            if doc.isTrashed {
                trashedCount += 1
            } else {
                active.append(doc)
            }
        }
        return (active.sorted { $0.updatedAt > $1.updatedAt }, trashedCount)
    }

    /// Acquire a coherent library-wide immutable snapshot pinning every active document's authoritative assets (M8 P0 #11 + M8.1 P0.5).
    /// Fails loudly if ANY document manifest is unreadable, organization catalog is unavailable/corrupt, or original asset is missing!
    public func acquireLibraryBackupLease(now: Date = Date()) throws -> LibraryBackupLease {
        let inventory = try strictBackupInventory()
        let activeDocs = inventory.active
        let orgResult = loadOrganizationCatalogWithStatus()
        switch orgResult.status {
        case .clean, .recoveredFromBackup:
            break
        case .quarantinedCorrupt:
            throw RepositoryError.ioFailure("Your folder catalog needed repair before backing up. Please retry now that it has been reset.")
        case .unsupportedFutureSchema:
            throw RepositoryError.ioFailure("Folders were created by a newer version of Paperkeep. Please update before creating a backup.")
        }
        let org = orgResult.catalog
        let leaseID = UUID()
        var pinned = Set<String>()
        var docSnapshots: [LibraryBackupDocumentSnapshot] = []
        var totalBytes: UInt64 = 0

        for doc in activeDocs {
            // Pin the document directory itself too so permanent deletion defers cleanly while leased (M8.1 P1.1)!
            pinned.insert(canonicalPath(documentDirectory(for: doc.id)))
            var pageEntries: [(pageID: UUID, originalFilename: String, originalURL: URL, freshOCRFilename: String?, freshOCRURL: URL?)] = []
            for page in doc.pages {
                let origURL = originalFileURL(docID: doc.id, page: page)
                guard fm.fileExists(atPath: origURL.path) else {
                    throw RepositoryError.ioFailure("Missing original scan file for \"\(doc.title)\".")
                }
                pinned.insert(canonicalPath(origURL))
                if let sz = (try? fm.attributesOfItem(atPath: origURL.path)[.size] as? NSNumber)?.uint64Value {
                    totalBytes += sz
                }

                var ocrName: String?
                var ocrURL: URL?
                if let rev = page.ocrRevision, page.hasFreshOCR {
                    let candidate = ocrFileURL(docID: doc.id, pageID: page.id, revision: rev)
                    if fm.fileExists(atPath: candidate.path) {
                        ocrName = candidate.lastPathComponent
                        ocrURL = candidate
                        pinned.insert(canonicalPath(candidate))
                        if let sz = (try? fm.attributesOfItem(atPath: candidate.path)[.size] as? NSNumber)?.uint64Value {
                            totalBytes += sz
                        }
                    }
                }
                pageEntries.append((
                    pageID: page.id,
                    originalFilename: page.originalFilename,
                    originalURL: origURL,
                    freshOCRFilename: ocrName,
                    freshOCRURL: ocrURL
                ))
            }
            docSnapshots.append(LibraryBackupDocumentSnapshot(document: doc, pageFiles: pageEntries))
        }

        activeLeasePaths[leaseID] = pinned
        return LibraryBackupLease(
            leaseID: leaseID,
            createdAt: now,
            organization: org,
            documents: docSnapshots,
            excludedTrashCount: inventory.trashedCount,
            estimatedByteCount: totalBytes
        )
    }

    /// True if a live or trashed document directory already exists on disk for `docID`.
    public func documentDirectoryExists(id: UUID) -> Bool {
        fm.fileExists(atPath: documentDirectory(for: id).path)
    }

    /// Exclusive atomic publication of a complete pre-validated staged document directory (M8.1 P0.1 + P0.3 + P1.2):
    /// - NEVER overwrites an existing live or trashed document directory!
    /// - Publishes the complete document (all original page files + OCR + manifest.json) in ONE same-volume move
    ///   so startup recovery can NEVER see a half-written live document directory!
    public func publishPreparedDocumentDirectory(from preparedDir: URL, documentID: UUID) throws {
        let destDir = documentDirectory(for: documentID)
        guard !fm.fileExists(atPath: destDir.path) else {
            throw RepositoryError.ioFailure("Destination scan \(documentID.uuidString) already exists and cannot be overwritten.")
        }
        try fm.moveItem(at: preparedDir, to: destDir)
    }

    /// Convenience wrapper for tests/direct callers that builds a complete staged directory outside `Documents/`
    /// and exclusively moves it into place using streaming file copies (zero whole-file Data loading!).
    public func publishRestoredDocument(
        manifest: ScanDocument,
        pageSources: [(pageID: UUID, originalFilename: String, sourceOriginalURL: URL, ocrFilename: String?, sourceOCRURL: URL?)]
    ) throws {
        let prepDir = restoreStagingURL.appendingPathComponent(".prep-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: prepDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: prepDir) }

        var cleanDoc = manifest
        for i in cleanDoc.pages.indices {
            cleanDoc.pages[i].processedFilename = nil
            cleanDoc.pages[i].thumbnailFilename = nil
        }

        for src in pageSources {
            let pageDir = prepDir
                .appendingPathComponent("pages", isDirectory: true)
                .appendingPathComponent(src.pageID.uuidString, isDirectory: true)
            try fm.createDirectory(at: pageDir, withIntermediateDirectories: true)
            let safeOrigName = URL(fileURLWithPath: src.originalFilename).lastPathComponent
            let destOrig = pageDir.appendingPathComponent(safeOrigName)
            try fm.copyItem(at: src.sourceOriginalURL, to: destOrig)

            if let ocrName = src.ocrFilename, let srcOCR = src.sourceOCRURL, fm.fileExists(atPath: srcOCR.path) {
                let safeOCRName = URL(fileURLWithPath: ocrName).lastPathComponent
                let destOCR = pageDir.appendingPathComponent(safeOCRName)
                try fm.copyItem(at: srcOCR, to: destOCR)
            }
        }
        let manifestData = try encoder.encode(cleanDoc)
        try writeAtomic(manifestData, to: prepDir.appendingPathComponent("manifest.json"))
        try publishPreparedDocumentDirectory(from: prepDir, documentID: cleanDoc.id)
    }

    /// True if `path` itself OR any descendant inside `path` is currently pinned by any active lease (M9 overlapping-lease fix!).
    private func isPathOrDescendantPinned(_ path: String) -> Bool {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return activeLeasePaths.values.contains { pinnedSet in
            pinnedSet.contains { pinned in
                pinned == path || pinned.hasPrefix(prefix) || path.hasPrefix(pinned.hasSuffix("/") ? pinned : pinned + "/")
            }
        }
    }

    private func scheduleRemoveIfUnpinned(_ url: URL) {
        let cp = canonicalPath(url)
        if isPathOrDescendantPinned(cp) {
            deferredDeletePaths.insert(cp)
        } else {
            try? fm.removeItem(atPath: cp)
        }
    }

    private func flushDeferredDeletes() {
        var remaining = Set<String>()
        for path in deferredDeletePaths {
            if isPathOrDescendantPinned(path) {
                remaining.insert(path)
            } else {
                try? fm.removeItem(atPath: path)
            }
        }
        deferredDeletePaths = remaining
    }

    private func ensureNotResetting(expectedGeneration: UUID? = nil) throws {
        guard !isResetting else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        if let expectedGeneration, expectedGeneration != libraryGeneration {
            throw RepositoryError.staleLibraryGeneration
        }
    }

    // MARK: - Atomic Persistence

    private func writeAtomic(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            #if os(iOS)
            try data.write(to: tmp, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: tmp, options: [.atomic])
            #endif
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: destination)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw RepositoryError.ioFailure(error.localizedDescription)
        }
    }

    public func saveManifest(_ doc: ScanDocument) throws {
        try ensureNotResetting()
        let data = try encoder.encode(doc)
        try writeAtomic(data, to: manifestURL(for: doc.id))
    }

    /// Update an EXISTING document only if it still exists on disk and matches `expectedGeneration` (M9).
    /// Prevents delayed async tasks from resurrecting a deleted scan!
    public func updateExistingDocument(_ doc: ScanDocument, expectedGeneration: UUID? = nil) throws {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        let url = manifestURL(for: doc.id)
        guard fm.fileExists(atPath: url.path) else {
            throw RepositoryError.documentNotFound(doc.id)
        }
        let data = try encoder.encode(doc)
        try writeAtomic(data, to: url)
    }

    /// Safely commit smart OCR-derived metadata (receipt / business card / auto-title) ONLY if:
    /// - Library generation still matches (no reset occurred),
    /// - Document still exists on disk (never recreates a deleted scan!),
    /// - First page still matches `pageID` and `expectedProcessingRevision`,
    /// - Preserves live `trashedAt` and user-edited titles untouched! (M9 concurrency fix)
    @discardableResult
    public func commitOCRMetadataIfCurrent(
        docID: UUID,
        pageID: UUID,
        expectedProcessingRevision: Int,
        expectedGeneration: UUID? = nil,
        receiptInfo: ExtractedReceiptInfo?,
        contactInfo: ExtractedContactInfo?,
        suggestedKind: DocumentKind?,
        suggestedAutoTitle: String?
    ) throws -> Bool {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        guard var doc = try? loadDocument(id: docID),
              doc.pages.first?.id == pageID,
              doc.pages.first?.edits.processingRevision == expectedProcessingRevision else {
            return false
        }
        var changed = false
        if let receiptInfo {
            doc.receiptInfo = receiptInfo
            changed = true
        }
        if let contactInfo {
            doc.contactInfo = contactInfo
            changed = true
        }
        if let suggestedKind, doc.kind == .document {
            doc.kind = suggestedKind
            changed = true
        }
        if let suggestedAutoTitle,
           doc.title.hasPrefix("Scan ") || doc.title.hasPrefix("Document ") {
            doc.title = suggestedAutoTitle
            changed = true
        }
        if changed {
            try updateExistingDocument(doc, expectedGeneration: expectedGeneration)
        }
        return changed
    }

    public func createDocument(title: String = "New Scan", kind: DocumentKind = .document) throws -> ScanDocument {
        try ensureNotResetting()
        let doc = ScanDocument(title: title, kind: kind)
        try saveManifest(doc)
        return doc
    }

    public func loadDocument(id: UUID) throws -> ScanDocument {
        let url = manifestURL(for: id)
        guard fm.fileExists(atPath: url.path) else {
            throw RepositoryError.documentNotFound(id)
        }
        let data = try Data(contentsOf: url)
        return try decoder.decode(ScanDocument.self, from: data)
    }

    public func listDocuments(includeTrashed: Bool = false, onlyTrashed: Bool = false) throws -> [ScanDocument] {
        guard let entries = try? fm.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil) else {
            return []
        }
        var docs: [ScanDocument] = []
        for dir in entries {
            let mURL = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: mURL),
                  let doc = try? decoder.decode(ScanDocument.self, from: data) else {
                continue
            }
            if onlyTrashed {
                if doc.isTrashed { docs.append(doc) }
            } else if includeTrashed || !doc.isTrashed {
                docs.append(doc)
            }
        }
        return docs.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func appendCapturedPage(
        to docID: UUID,
        originalData: Data,
        fileExtension: String = "jpg",
        sourceKind: PageSourceKind = .cameraCapture,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        sourcePDFPageIndex: Int? = nil,
        isCardBackSide: Bool = false
    ) throws -> (ScanDocument, ScannedPage) {
        guard !originalData.isEmpty else { throw RepositoryError.invalidImagePayload }
        var doc = try loadDocument(id: docID)
        let pageID = UUID()
        let filename = "original_r1.\(fileExtension)"
        let page = ScannedPage(
            id: pageID,
            sourceKind: sourceKind,
            originalFilename: filename,
            sourcePDFPageIndex: sourcePDFPageIndex,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isCardBackSide: isCardBackSide
        )
        let dest = originalFileURL(docID: docID, page: page)
        try writeAtomic(originalData, to: dest)
        doc.pages.append(page)
        doc.updatedAt = Date()
        try saveManifest(doc)
        return (doc, page)
    }

    /// Replace a page's original photo during Retake without mutating any active export lease's files!
    public func retakePage(
        docID: UUID,
        pageID: UUID,
        newOriginalData: Data,
        fileExtension: String = "jpg",
        retainOldAssetsForUndo: Bool = false
    ) throws -> ScanDocument {
        guard !newOriginalData.isEmpty else { throw RepositoryError.invalidImagePayload }
        var doc = try loadDocument(id: docID)
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else {
            throw RepositoryError.pageNotFound(pageID)
        }
        let oldOrigURL = originalFileURL(docID: docID, page: doc.pages[idx])
        let oldProcURL = processedFileURL(docID: docID, page: doc.pages[idx])
        let nextRev = doc.pages[idx].edits.processingRevision + 1
        let newOrigName = "original_r\(nextRev).\(fileExtension)"
        let newOrigURL = pageDirectory(docID: docID, pageID: pageID).appendingPathComponent(newOrigName)

        try writeAtomic(newOriginalData, to: newOrigURL)
        doc.pages[idx].originalFilename = newOrigName
        doc.pages[idx].edits.processingRevision = nextRev
        doc.pages[idx].edits.cropQuad = .fullFrame
        doc.pages[idx].edits.rotationDegrees = 0
        doc.pages[idx].processedFilename = nil
        doc.pages[idx].ocrRevision = nil
        doc.updatedAt = Date()
        try saveManifest(doc)

        if !retainOldAssetsForUndo {
            scheduleRemoveIfUnpinned(oldOrigURL)
            if let oldProcURL { scheduleRemoveIfUnpinned(oldProcURL) }
        }
        return doc
    }

    /// Delete a page with durable tombstone AND lease-aware deferred file cleanup!
    /// Pass `retainAssetsForUndo: true` when an in-session Undo stack may restore the page;
    /// tombstoned assets are automatically purged on next startup by `recoverInterruptedWrites()`.
    public func deletePage(
        docID: UUID,
        pageID: UUID,
        retainAssetsForUndo: Bool = false
    ) throws -> (ScanDocument, ScannedPage) {
        var doc = try loadDocument(id: docID)
        guard let removed = DocumentMutationEngine.removePage(in: &doc, pageID: pageID) else {
            throw RepositoryError.pageNotFound(pageID)
        }
        try saveManifest(doc)
        if !retainAssetsForUndo {
            let pDir = pageDirectory(docID: docID, pageID: pageID)
            if let files = try? fm.contentsOfDirectory(at: pDir, includingPropertiesForKeys: nil) {
                for f in files { scheduleRemoveIfUnpinned(f) }
            }
        }
        return (doc, removed)
    }

    /// Restore an earlier manifest snapshot (e.g. Undo), reconciling tombstones and verifying disk assets exist (P0.2).
    public func restoreDocumentSnapshot(_ snapshot: ScanDocument) throws -> ScanDocument {
        var restored = snapshot
        for page in restored.pages {
            restored.deletedPageIDs.remove(page.id)
            let orig = originalFileURL(docID: restored.id, page: page)
            guard fm.fileExists(atPath: orig.path) else {
                throw RepositoryError.pageNotFound(page.id)
            }
        }
        restored.updatedAt = Date()
        try saveManifest(restored)
        return restored
    }

    /// Commit revision-addressed processed JPEG & thumbnail ONLY if page still exists at `expectedRevision` & `expectedGeneration` (P0.1 + M9).
    @discardableResult
    public func saveProcessedAssets(
        docID: UUID,
        pageID: UUID,
        expectedRevision: Int,
        expectedGeneration: UUID? = nil,
        processedData: Data,
        thumbnailData: Data?,
        pixelWidth: Int,
        pixelHeight: Int
    ) throws -> (document: ScanDocument, committed: Bool) {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        var doc = try loadDocument(id: docID)
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }),
              doc.pages[idx].edits.processingRevision == expectedRevision else {
            return (doc, false)
        }
        let dir = pageDirectory(docID: docID, pageID: pageID)
        let oldProc = processedFileURL(docID: docID, page: doc.pages[idx])
        let procName = "processed_r\(expectedRevision).jpg"
        try writeAtomic(processedData, to: dir.appendingPathComponent(procName))
        doc.pages[idx].processedFilename = procName
        doc.pages[idx].pixelWidth = pixelWidth
        doc.pages[idx].pixelHeight = pixelHeight
        if let thumb = thumbnailData {
            let thumbName = "thumb_r\(expectedRevision).jpg"
            try writeAtomic(thumb, to: dir.appendingPathComponent(thumbName))
            doc.pages[idx].thumbnailFilename = thumbName
        }
        doc.updatedAt = Date()
        try updateExistingDocument(doc, expectedGeneration: expectedGeneration)
        if let oldProc, oldProc.lastPathComponent != procName {
            scheduleRemoveIfUnpinned(oldProc)
        }
        return (doc, true)
    }

    /// Revision- & generation-checked async OCR commit (P0.1 + M9): discards stale OCR if page was cropped, retaken, deleted, or vault reset!
    @discardableResult
    public func saveOCRRecord(
        docID: UUID,
        pageID: UUID,
        record: OCRPageRecord,
        expectedGeneration: UUID? = nil
    ) throws -> (document: ScanDocument, committed: Bool) {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        var doc = try loadDocument(id: docID)
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else {
            return (doc, false)
        }
        guard record.processingRevision == doc.pages[idx].edits.processingRevision else {
            return (doc, false)
        }
        let data = try encoder.encode(record)
        let dest = ocrFileURL(docID: docID, pageID: pageID, revision: record.processingRevision)
        try writeAtomic(data, to: dest)
        doc.pages[idx].ocrRevision = record.processingRevision
        doc.updatedAt = Date()
        try updateExistingDocument(doc, expectedGeneration: expectedGeneration)
        return (doc, true)
    }

    public func loadOCRRecord(from url: URL) -> OCRPageRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(OCRPageRecord.self, from: data)
    }

    public func loadOCRRecord(docID: UUID, page: ScannedPage) -> OCRPageRecord? {
        guard let rev = page.ocrRevision, page.hasFreshOCR else { return nil }
        return loadOCRRecord(from: ocrFileURL(docID: docID, pageID: page.id, revision: rev))
    }

    // MARK: - 30-Day Recoverable Trash Archive, Bulk Transactions & Exclusive Full Reset (M9)

    public func moveDocumentToTrash(id: UUID, now: Date = Date()) throws -> ScanDocument {
        try ensureNotResetting()
        var doc = try loadDocument(id: id)
        // Never restart the 30-day Trash countdown if already trashed!
        if doc.trashedAt == nil {
            doc.trashedAt = now
            doc.trashTransactionID = UUID()
            doc.updatedAt = now
            try saveManifest(doc)
        }
        return doc
    }

    /// Batch Move-to-Trash with a durable per-item journal (`remainingDocumentIDs`), unique `trashTransactionID`
    /// per batch (M9.1 P0.6 + P1.1), and preservation of existing Trash deadlines for already-trashed scans!
    public func moveDocumentsToTrash(ids: [UUID], now: Date = Date()) throws -> TrashBatchResult {
        try ensureNotResetting()
        let uniqueIDs = Array(NSOrderedSet(array: ids).compactMap { $0 as? UUID })
        let txID = UUID()

        guard !uniqueIDs.isEmpty else {
            return TrashBatchResult(
                transactionID: txID,
                affectedDocumentIDs: [],
                skippedDocumentIDs: [],
                failedDocumentIDs: [],
                trashedAt: now
            )
        }

        // Write durable batch journal tracking remaining unresolved IDs before mutating manifests!
        var journal = BatchTrashJournal(transactionID: txID, remainingDocumentIDs: uniqueIDs, trashedAt: now)
        try writeAtomic(try encoder.encode(journal), to: batchTrashJournalURL)

        var affected: [UUID] = []
        var skipped: [UUID] = []
        var failed: [UUID] = []

        for id in uniqueIDs {
            do {
                var doc = try loadDocument(id: id)
                if doc.isTrashed {
                    skipped.append(id)
                    journal.remainingDocumentIDs.removeAll { $0 == id }
                    continue
                }
                doc.trashedAt = now
                doc.trashTransactionID = txID
                doc.updatedAt = now
                try saveManifest(doc)
                affected.append(id)
                journal.remainingDocumentIDs.removeAll { $0 == id }
            } catch RepositoryError.documentNotFound {
                skipped.append(id)
                journal.remainingDocumentIDs.removeAll { $0 == id }
            } catch {
                failed.append(id)
            }
        }

        if journal.remainingDocumentIDs.isEmpty {
            try? fm.removeItem(at: batchTrashJournalURL)
        } else {
            // Retain ONLY unresolved failed IDs in journal so already-moved (or later restored!) docs are NEVER re-trashed!
            try? writeAtomic(try encoder.encode(journal), to: batchTrashJournalURL)
        }

        return TrashBatchResult(
            transactionID: txID,
            affectedDocumentIDs: affected,
            skippedDocumentIDs: skipped,
            failedDocumentIDs: failed,
            trashedAt: now
        )
    }

    private func removeDocumentFromPendingBatchTrashJournal(_ id: UUID) {
        guard fm.fileExists(atPath: batchTrashJournalURL.path),
              let data = try? Data(contentsOf: batchTrashJournalURL),
              var journal = try? decoder.decode(BatchTrashJournal.self, from: data) else {
            return
        }
        let before = journal.remainingDocumentIDs.count
        journal.remainingDocumentIDs.removeAll { $0 == id }
        if journal.remainingDocumentIDs.count != before {
            if journal.remainingDocumentIDs.isEmpty {
                try? fm.removeItem(at: batchTrashJournalURL)
            } else {
                try? writeAtomic(try encoder.encode(journal), to: batchTrashJournalURL)
            }
        }
    }

    public func restoreDocumentFromTrash(id: UUID, now: Date = Date()) throws -> ScanDocument {
        try ensureNotResetting()
        var doc = try loadDocument(id: id)
        doc.trashedAt = nil
        doc.trashTransactionID = nil
        doc.updatedAt = now
        try saveManifest(doc)
        removeDocumentFromPendingBatchTrashJournal(id)
        return doc
    }

    /// Restore multiple trashed scans cleanly in one batch (preserving original folders & tags where still valid).
    public func restoreDocumentsFromTrash(ids: [UUID], now: Date = Date()) throws -> [UUID] {
        try ensureNotResetting()
        var restored: [UUID] = []
        for id in Set(ids) {
            guard var doc = try? loadDocument(id: id), doc.isTrashed else { continue }
            doc.trashedAt = nil
            doc.trashTransactionID = nil
            doc.updatedAt = now
            try saveManifest(doc)
            removeDocumentFromPendingBatchTrashJournal(id)
            restored.append(id)
        }
        return restored
    }

    /// Transaction-ID-scoped Undo for a specific batch Move-to-Trash (M9.1 P1.1):
    /// Matches exact `doc.trashTransactionID == record.transactionID`, so two trash operations within the same second
    /// NEVER collide and a restored-then-retrashed scan is NEVER resurrected by an older Undo!
    public func undoTrashBatch(_ record: TrashUndoRecord, now: Date = Date()) throws -> [UUID] {
        try ensureNotResetting()
        var restored: [UUID] = []
        for id in record.documentIDs {
            guard var doc = try? loadDocument(id: id),
                  doc.isTrashed,
                  doc.trashTransactionID == record.transactionID else {
                continue
            }
            doc.trashedAt = nil
            doc.trashTransactionID = nil
            doc.updatedAt = now
            try saveManifest(doc)
            removeDocumentFromPendingBatchTrashJournal(id)
            restored.append(id)
        }
        return restored
    }

    /// Permanently delete a document ONLY when no active export/backup lease pins any file inside it (M9.1 P0.1).
    /// Eliminates deferred whole-document deletion so a subsequently restored scan can NEVER be deleted on lease release!
    @discardableResult
    public func permanentlyDeleteDocumentWithOutcome(id: UUID) throws -> PermanentDeleteOutcome {
        try ensureNotResetting()
        let dir = documentDirectory(for: id)
        guard fm.fileExists(atPath: dir.path) else {
            return .notFound
        }
        let dirPath = canonicalPath(dir)
        if isPathOrDescendantPinned(dirPath) {
            return .blockedByActiveOperation
        }
        try fm.removeItem(at: dir)
        removeDocumentFromPendingBatchTrashJournal(id)
        var catalog = loadOrganizationCatalog()
        let beforeRev = catalog.revision
        OrganizationEngine.purgeDocumentReferences(docID: id, in: &catalog)
        if catalog.revision != beforeRev {
            try? saveOrganizationCatalog(catalog)
        }
        return .deleted
    }

    public func permanentlyDeleteDocument(id: UUID) throws {
        let outcome = try permanentlyDeleteDocumentWithOutcome(id: id)
        if outcome == .blockedByActiveOperation {
            throw RepositoryError.blockedByActiveOperation("That scan is currently being exported or backed up. Please try again in a moment.")
        }
    }

    /// Empty Trash / Delete Forever (M9 + M9.1 P0.1 + P0.5):
    /// - Strictly revalidates `doc.isTrashed == true` on EVERY document right before removal.
    /// - Blocks (never defers!) deletion of any document pinned by an active export/backup lease so restored scans survive!
    public func permanentlyDeleteTrashedDocuments(ids: [UUID]) throws -> PermanentDeleteBatchResult {
        try ensureNotResetting()
        let uniqueIDs = Array(NSOrderedSet(array: ids).compactMap { $0 as? UUID })
        var deleted: [UUID] = []
        var blocked: [UUID] = []
        var skippedNotTrashed: [UUID] = []
        var failed: [UUID] = []

        for id in uniqueIDs {
            do {
                let doc = try loadDocument(id: id)
                guard doc.isTrashed else {
                    skippedNotTrashed.append(id)
                    continue
                }
                let dir = documentDirectory(for: id)
                let dirPath = canonicalPath(dir)
                if isPathOrDescendantPinned(dirPath) {
                    blocked.append(id)
                    continue
                }
                if fm.fileExists(atPath: dir.path) {
                    try fm.removeItem(at: dir)
                }
                removeDocumentFromPendingBatchTrashJournal(id)
                deleted.append(id)
            } catch RepositoryError.documentNotFound {
                continue
            } catch {
                failed.append(id)
            }
        }

        if !deleted.isEmpty {
            let loaded = loadOrganizationCatalogWithStatus()
            if loaded.status == .clean || loaded.status == .recoveredFromBackup {
                var catalog = loaded.catalog
                let beforeRev = catalog.revision
                for id in deleted {
                    OrganizationEngine.purgeDocumentReferences(docID: id, in: &catalog)
                }
                if catalog.revision != beforeRev {
                    try? saveOrganizationCatalog(catalog)
                }
            }
        }

        return PermanentDeleteBatchResult(
            deletedDocumentIDs: deleted,
            blockedDocumentIDs: blocked,
            skippedNotTrashedIDs: skippedNotTrashed,
            failedDocumentIDs: failed
        )
    }

    /// Authoritative local inventory for Settings → Delete All Data (M9.1 P1.2):
    /// Distinguishes `.complete` vs `.partiallyUnreadable` vs `.unavailable` and returns an identity fingerprint!
    public func inspectResetInventory() -> ResetInventory {
        var active = 0
        var trashed = 0
        var unreadable = 0
        var completeness: InventoryCompleteness = .complete
        var identityTokens: [String] = []

        do {
            let entries = try fm.contentsOfDirectory(
                at: documentsURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for dir in entries {
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let mURL = dir.appendingPathComponent("manifest.json")
                if let data = try? Data(contentsOf: mURL),
                   let doc = try? decoder.decode(ScanDocument.self, from: data) {
                    if doc.isTrashed { trashed += 1 } else { active += 1 }
                    identityTokens.append("doc:\(doc.id.uuidString):\(doc.isTrashed ? "T" : "A"):\(doc.pages.count)")
                } else {
                    unreadable += 1
                    completeness = .partiallyUnreadable
                    identityTokens.append("unreadable:\(dir.lastPathComponent)")
                }
            }
        } catch {
            completeness = .unavailable
            unreadable += 1
        }

        let orgResult = loadOrganizationCatalogWithStatus()
        switch orgResult.status {
        case .clean, .recoveredFromBackup:
            for fid in orgResult.catalog.foldersByID.keys { identityTokens.append("f:\(fid.uuidString)") }
            for tid in orgResult.catalog.tagsByID.keys { identityTokens.append("t:\(tid.uuidString)") }
        case .quarantinedCorrupt, .unsupportedFutureSchema:
            unreadable += 1
            if completeness == .complete { completeness = .partiallyUnreadable }
            identityTokens.append("org:damaged")
        }

        let fingerprint = identityTokens.sorted().joined(separator: "|")
        return ResetInventory(
            activeDocumentCount: active,
            trashedDocumentCount: trashed,
            folderCount: orgResult.catalog.foldersByID.count,
            tagCount: orgResult.catalog.tagsByID.count,
            unreadableItemCount: unreadable,
            completeness: completeness,
            identityFingerprint: fingerprint
        )
    }

    /// Phased, crash-recoverable full local vault reset (M9.1 P0.2 + P0.3):
    /// - Writes explicit phased marker: `.authorized` -> `.oldVaultMoved` -> `.oldVaultRemoved` -> `.finalizingAppCleanup`.
    /// - Leaves marker in `.finalizingAppCleanup` until caller finishes temp/UserDefaults cleanup and calls `markResetCompleted()`
    ///   (or completes automatically if `completeMarkerAfterVaultWipe == true` for headless Core callers).
    /// - NEVER suppresses marker write/remove errors, and recovery NEVER deletes a newly created post-reset vault!
    @discardableResult
    public func resetAllLocalData(
        expectedGeneration: UUID? = nil,
        completeMarkerImmediately: Bool = true
    ) throws -> UUID {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        guard activeLeasePaths.isEmpty else {
            throw RepositoryError.blockedByActiveOperation(
                "Paperkeep is finishing an export or backup. Please wait until it finishes before deleting your data."
            )
        }

        isResetting = true
        defer { isResetting = false }

        let oldGeneration = libraryGeneration
        let nextGeneration = UUID()
        libraryGeneration = nextGeneration
        deferredDeletePaths.removeAll()

        let resetID = UUID()
        let parentDir = rootURL.deletingLastPathComponent()
        let pendingVaultURL = parentDir.appendingPathComponent(".\(rootURL.lastPathComponent).resetting-\(resetID.uuidString)", isDirectory: true)

        // Phase 1: Durable `.authorized` marker bound to `oldGeneration`
        var marker = ResetPendingMarker(
            resetID: resetID,
            oldGeneration: oldGeneration,
            pendingVaultPath: pendingVaultURL.path,
            phase: .authorized,
            createdAt: Date()
        )
        try writeResetMarker(marker)

        // Phase 2: Move old vault atomically on same volume -> advance marker to `.oldVaultMoved`
        if fm.fileExists(atPath: rootURL.path) {
            try fm.moveItem(at: rootURL, to: pendingVaultURL)
        }
        marker.phase = .oldVaultMoved
        try writeResetMarker(marker)

        // Phase 3: Recursively remove moved old vault -> advance marker to `.oldVaultRemoved` BEFORE recreating fresh vault!
        if fm.fileExists(atPath: pendingVaultURL.path) {
            try fm.removeItem(at: pendingVaultURL)
        }
        guard !fm.fileExists(atPath: pendingVaultURL.path) else {
            throw RepositoryError.ioFailure("Could not finish removing local data. Please try again.")
        }
        marker.phase = .oldVaultRemoved
        try writeResetMarker(marker)

        // Phase 4: Recreate clean empty vault -> advance marker to `.finalizingAppCleanup`
        try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
        marker.phase = .finalizingAppCleanup
        try writeResetMarker(marker)

        if completeMarkerImmediately {
            try markResetCompleted()
        }
        return nextGeneration
    }

    /// Durably clears the reset marker ONLY AFTER all app-level temporary files & preferences have been removed (M9.1 P0.2 + P0.3).
    /// Throws on failure rather than suppressing with `try?`!
    public func markResetCompleted() throws {
        if fm.fileExists(atPath: resetMarkerURL.path) {
            try fm.removeItem(at: resetMarkerURL)
        }
    }

    private func writeResetMarker(_ marker: ResetPendingMarker) throws {
        let data = try encoder.encode(marker)
        try data.write(to: resetMarkerURL, options: .atomic)
    }

    /// Phase-safe startup reset recovery (M9.1 P0.2 + P0.3):
    /// - `.authorized`: crash happened before/during move -> move `rootURL` (only if pending doesn't exist yet) & remove pending vault.
    /// - `.oldVaultMoved`: old vault already moved to `pendingVaultPath` -> remove `pendingVaultPath` (NEVER touch `rootURL`!).
    /// - `.oldVaultRemoved` / `.finalizingAppCleanup`: old vault is ALREADY gone! Ensure empty dirs exist, NEVER delete a
    ///   newly initialized library, and return `true` so `PaperkeepStore.bootstrap()` finishes temp/UserDefaults cleanup & removes marker!
    @discardableResult
    public func completePendingResetIfNeeded(clearMarkerIfCoreOnly: Bool = true) throws -> Bool {
        guard fm.fileExists(atPath: resetMarkerURL.path) else { return false }
        let data = try Data(contentsOf: resetMarkerURL)
        var marker = try decoder.decode(ResetPendingMarker.self, from: data)
        let pendingURL = URL(fileURLWithPath: marker.pendingVaultPath)

        switch marker.phase {
        case .authorized:
            if !fm.fileExists(atPath: pendingURL.path), fm.fileExists(atPath: rootURL.path) {
                try fm.moveItem(at: rootURL, to: pendingURL)
            }
            marker.phase = .oldVaultMoved
            try writeResetMarker(marker)
            if fm.fileExists(atPath: pendingURL.path) {
                try fm.removeItem(at: pendingURL)
            }
            marker.phase = .oldVaultRemoved
            try writeResetMarker(marker)
            try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
            marker.phase = .finalizingAppCleanup
            try writeResetMarker(marker)

        case .oldVaultMoved:
            // NEVER move/delete `rootURL` here — only remove the already-moved `pendingURL`!
            if fm.fileExists(atPath: pendingURL.path) {
                try fm.removeItem(at: pendingURL)
            }
            marker.phase = .oldVaultRemoved
            try writeResetMarker(marker)
            try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
            marker.phase = .finalizingAppCleanup
            try writeResetMarker(marker)

        case .oldVaultRemoved:
            // Old vault already removed! NEVER touch any new scans in `rootURL`!
            try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
            marker.phase = .finalizingAppCleanup
            try writeResetMarker(marker)

        case .finalizingAppCleanup:
            // Old vault already gone & empty vault initialized! NEVER touch any new scans in `rootURL`!
            try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
        }

        libraryGeneration = UUID()
        if clearMarkerIfCoreOnly {
            try markResetCompleted()
        }
        return true
    }

    // MARK: - Single Authoritative Organization Catalog (Atomic `organization.json`)

    public enum OrganizationLoadStatus: Equatable, Sendable {
        case clean
        case recoveredFromBackup
        case quarantinedCorrupt
        case unsupportedFutureSchema(Int)
    }

    public struct OrganizationLoadResult: Sendable {
        public let catalog: OrganizationCatalog
        public let status: OrganizationLoadStatus
    }

    /// Loads and reconciles `organization.json` without EVER silently clobbering corrupt or future-schema files (M7.1 P0.5 + M8.1 P0.5).
    /// - Missing primary AND missing mirror -> clean empty catalog.
    /// - Unsupported future schemaVersion (in primary or mirror) -> leaves disk untouched and returns `.unsupportedFutureSchema`.
    /// - Corrupt primary with valid mirror -> auto-recovers from mirror (`.recoveredFromBackup`).
    /// - Corrupt primary or corrupt mirror with no valid fallback -> preserves forensic copy AND leaves corrupt file in place
    ///   so repeated reads/backups deterministically return `.quarantinedCorrupt` until explicit `saveOrganizationCatalog` recovery!
    public func loadOrganizationCatalogWithStatus() -> OrganizationLoadResult {
        let url = organizationURL
        guard fm.fileExists(atPath: url.path) else {
            guard fm.fileExists(atPath: organizationBackupURL.path) else {
                return OrganizationLoadResult(catalog: .empty, status: .clean)
            }
            do {
                let backupData = try Data(contentsOf: organizationBackupURL)
                let recovered = try decoder.decode(OrganizationCatalog.self, from: backupData)
                if recovered.schemaVersion > OrganizationCatalog.currentSchemaVersion {
                    return OrganizationLoadResult(
                        catalog: .empty,
                        status: .unsupportedFutureSchema(recovered.schemaVersion)
                    )
                }
                let healed = OrganizationEngine.reconciled(recovered)
                try? writeAtomic(backupData, to: url)
                return OrganizationLoadResult(catalog: healed, status: .recoveredFromBackup)
            } catch {
                preserveForensicCopyIfNeeded(of: organizationBackupURL, prefix: "organization.mirror.corrupt")
                return OrganizationLoadResult(catalog: .empty, status: .quarantinedCorrupt)
            }
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try decoder.decode(OrganizationCatalog.self, from: data)
            if decoded.schemaVersion > OrganizationCatalog.currentSchemaVersion {
                return OrganizationLoadResult(
                    catalog: .empty,
                    status: .unsupportedFutureSchema(decoded.schemaVersion)
                )
            }
            return OrganizationLoadResult(
                catalog: OrganizationEngine.reconciled(decoded),
                status: .clean
            )
        } catch {
            preserveForensicCopyIfNeeded(of: url, prefix: "organization.corrupt")

            // Attempt recovery from last known-good mirror if present and valid
            if fm.fileExists(atPath: organizationBackupURL.path),
               let backupData = try? Data(contentsOf: organizationBackupURL),
               let recovered = try? decoder.decode(OrganizationCatalog.self, from: backupData),
               recovered.schemaVersion <= OrganizationCatalog.currentSchemaVersion {
                let healed = OrganizationEngine.reconciled(recovered)
                try? writeAtomic(backupData, to: url)
                return OrganizationLoadResult(catalog: healed, status: .recoveredFromBackup)
            }
            // Leave corrupt primary file in place so repeated backup attempts stay fail-closed until explicit save/recovery!
            return OrganizationLoadResult(catalog: .empty, status: .quarantinedCorrupt)
        }
    }

    private func preserveForensicCopyIfNeeded(of damagedURL: URL, prefix: String) {
        let existingForensic = (try? fm.contentsOfDirectory(atPath: rootURL.path))?
            .contains { $0.hasPrefix("\(prefix).") } ?? false
        if !existingForensic {
            let stamp = Int(Date().timeIntervalSince1970)
            let copyURL = rootURL.appendingPathComponent("\(prefix).\(stamp).json")
            try? fm.copyItem(at: damagedURL, to: copyURL)
        }
    }

    public func loadOrganizationCatalog() -> OrganizationCatalog {
        loadOrganizationCatalogWithStatus().catalog
    }

    public func saveOrganizationCatalog(_ catalog: OrganizationCatalog) throws {
        // Never overwrite an on-disk file belonging to a newer unsupported schema version!
        if fm.fileExists(atPath: organizationURL.path),
           let existingData = try? Data(contentsOf: organizationURL),
           let existing = try? decoder.decode(OrganizationCatalog.self, from: existingData),
           existing.schemaVersion > OrganizationCatalog.currentSchemaVersion {
            throw RepositoryError.ioFailure("Folders were saved by a newer version of Paperkeep. Please update the app before changing folders.")
        }
        let reconciled = OrganizationEngine.reconciled(catalog)
        let data = try encoder.encode(reconciled)
        try writeAtomic(data, to: organizationURL)
        try? writeAtomic(data, to: organizationBackupURL)
    }

    @discardableResult
    public func mutateOrganizationCatalog<T: Sendable>(
        _ transform: @Sendable (inout OrganizationCatalog) throws -> T
    ) throws -> (catalog: OrganizationCatalog, value: T) {
        let loaded = loadOrganizationCatalogWithStatus()
        if case .unsupportedFutureSchema = loaded.status {
            throw RepositoryError.ioFailure("Folders were saved by a newer version of Paperkeep. Please update the app before changing folders.")
        }
        var catalog = loaded.catalog
        let result = try transform(&catalog)
        let reconciled = OrganizationEngine.reconciled(catalog)
        try saveOrganizationCatalog(reconciled)
        return (reconciled, result)
    }

    @discardableResult
    public func mutateOrganizationCatalog(
        _ transform: @Sendable (inout OrganizationCatalog) throws -> Void
    ) throws -> OrganizationCatalog {
        let (catalog, _) = try mutateOrganizationCatalog { cat -> Bool in
            try transform(&cat)
            return true
        }
        return catalog
    }

    // MARK: - Startup Crash Recovery (Respecting Deletion Tombstones P0.4!)

    public func recoverInterruptedWrites(
        now: Date = Date(),
        trashRetentionDays: Int = 30,
        clearResetMarkerAfterVaultRecovery: Bool = true
    ) throws -> RecoveryReport {
        var report = RecoveryReport()

        // M9.1 P0.2 + P0.3: ALWAYS complete any interrupted full reset BEFORE touching restore journals or orphan salvage!
        if try completePendingResetIfNeeded(clearMarkerIfCoreOnly: clearResetMarkerAfterVaultRecovery) {
            report.completedPendingReset = true
            return report
        }

        // M9.1 P0.6: Reconcile ONLY unresolved `remainingDocumentIDs` from an interrupted batch Trash journal,
        // retaining journal if any manifest write fails!
        if fm.fileExists(atPath: batchTrashJournalURL.path),
           let jData = try? Data(contentsOf: batchTrashJournalURL),
           var batchJournal = try? decoder.decode(BatchTrashJournal.self, from: jData) {
            var stillPending: [UUID] = []
            for id in batchJournal.remainingDocumentIDs {
                do {
                    var doc = try loadDocument(id: id)
                    if !doc.isTrashed {
                        doc.trashedAt = batchJournal.trashedAt
                        doc.trashTransactionID = batchJournal.transactionID
                        doc.updatedAt = batchJournal.trashedAt
                        try saveManifest(doc)
                    }
                } catch RepositoryError.documentNotFound {
                    continue
                } catch {
                    stillPending.append(id)
                }
            }
            if stillPending.isEmpty {
                try? fm.removeItem(at: batchTrashJournalURL)
                report.removedTempFiles += 1
            } else {
                batchJournal.remainingDocumentIDs = stillPending
                try? writeAtomic(try encoder.encode(batchJournal), to: batchTrashJournalURL)
            }
        }

        // M8.1 P0.3: Reconcile any durable write-ahead RestoreJournal BEFORE cleaning staging directories!
        // Reconciles BOTH `committedSourceToDestMap` AND any `intendedSourceToDestMap` entries whose live directory
        // already moved into `Documents/` before termination, and RETAINS staging if catalog persistence fails!
        if let stagedItems = try? fm.contentsOfDirectory(at: restoreStagingURL, includingPropertiesForKeys: nil) {
            for item in stagedItems {
                let journalURL = item.appendingPathComponent("restore_journal.json")
                if fm.fileExists(atPath: journalURL.path) {
                    guard let jData = try? Data(contentsOf: journalURL),
                          let journal = try? decoder.decode(VaultRestoreJournal.self, from: jData) else {
                        // Retain unreadable journal directory rather than destroying potentially recoverable metadata!
                        continue
                    }
                    if journal.phase != .completed {
                        var effectiveMap = journal.committedSourceToDestMap
                        for (srcID, destID) in journal.intendedSourceToDestMap where effectiveMap[srcID] == nil {
                            if documentDirectoryExists(id: destID) {
                                effectiveMap[srcID] = destID
                            }
                        }
                        if !effectiveMap.isEmpty {
                            let orgURL = item.appendingPathComponent("payload/organization.json")
                            guard let orgData = try? Data(contentsOf: orgURL),
                                  let backupOrg = try? decoder.decode(OrganizationCatalog.self, from: orgData) else {
                                // Retain staging when recovery payload cannot be loaded yet!
                                continue
                            }
                            let finalMap = effectiveMap
                            do {
                                _ = try mutateOrganizationCatalog { live in
                                    _ = VaultBackupEngine.mergeOrganizationCatalog(
                                        backupOrg: OrganizationEngine.reconciled(backupOrg),
                                        sourceToDestDocMap: finalMap,
                                        into: &live
                                    )
                                }
                            } catch {
                                // Retain staging & journal on catalog write failure so next startup retries cleanly!
                                continue
                            }
                        }
                    }
                }
                try? fm.removeItem(at: item)
                report.removedTempFiles += 1
            }
        }

        guard let docDirs = try? fm.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil) else {
            return report
        }
        let cutoff = now.addingTimeInterval(-Double(trashRetentionDays) * 86_400.0)

        for dir in docDirs {
            if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let fileURL as URL in enumerator {
                    if fileURL.lastPathComponent.hasSuffix(".tmp") {
                        try? fm.removeItem(at: fileURL)
                        report.removedTempFiles += 1
                    }
                }
            }

            let mURL = dir.appendingPathComponent("manifest.json")
            let pagesDir = dir.appendingPathComponent("pages", isDirectory: true)
            let pageSubdirs = (try? fm.contentsOfDirectory(at: pagesDir, includingPropertiesForKeys: nil)) ?? []

            var doc: ScanDocument
            if let data = try? Data(contentsOf: mURL),
               let decoded = try? decoder.decode(ScanDocument.self, from: data) {
                doc = decoded
            } else if let docUUID = UUID(uuidString: dir.lastPathComponent), !pageSubdirs.isEmpty {
                doc = ScanDocument(id: docUUID, title: "Recovered Scan", createdAt: now, updatedAt: now)
            } else {
                continue
            }

            if let trashedAt = doc.trashedAt, trashedAt < cutoff {
                try? fm.removeItem(at: dir)
                report.purgedExpiredTrashCount += 1
                continue
            }

            let knownIDs = Set(doc.pages.map(\.id))
            var modified = false
            for pDir in pageSubdirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let pid = UUID(uuidString: pDir.lastPathComponent), !knownIDs.contains(pid) else { continue }
                // P0.4: NEVER resurrect a page that has a durable deletion tombstone!
                if doc.deletedPageIDs.contains(pid) {
                    try? fm.removeItem(at: pDir)
                    continue
                }
                let files = (try? fm.contentsOfDirectory(atPath: pDir.path)) ?? []
                if let orig = files.sorted().first(where: { $0.hasPrefix("original") && !$0.hasSuffix(".tmp") }) {
                    let salvaged = ScannedPage(id: pid, originalFilename: orig)
                    doc.pages.append(salvaged)
                    report.salvagedPageCount += 1
                    modified = true
                }
            }
            if modified || !fm.fileExists(atPath: mURL.path) {
                doc.updatedAt = now
                try saveManifest(doc)
            }
        }
        return report
    }
}
