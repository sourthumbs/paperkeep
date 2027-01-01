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
    public let journalPersistenceFailed: Bool

    public init(
        transactionID: UUID,
        affectedDocumentIDs: [UUID],
        skippedDocumentIDs: [UUID],
        failedDocumentIDs: [UUID],
        trashedAt: Date,
        journalPersistenceFailed: Bool = false
    ) {
        self.transactionID = transactionID
        self.affectedDocumentIDs = affectedDocumentIDs
        self.skippedDocumentIDs = skippedDocumentIDs
        self.failedDocumentIDs = failedDocumentIDs
        self.trashedAt = trashedAt
        self.journalPersistenceFailed = journalPersistenceFailed
    }

    public var undoRecord: TrashUndoRecord? {
        affectedDocumentIDs.isEmpty ? nil : TrashUndoRecord(
            transactionID: transactionID,
            documentIDs: affectedDocumentIDs,
            trashedAt: trashedAt
        )
    }
}

/// Frozen per-document Trash confirmation target bound to an exact Trash transaction (M9.2 P0.5).
/// Prevents an older Empty Trash or Delete Forever confirmation from deleting a scan that was restored and re-trashed!
public struct FrozenTrashTarget: Codable, Equatable, Hashable, Sendable {
    public let documentID: UUID
    public let expectedTrashTransactionID: UUID?
    public let expectedTrashedAt: Date?

    public init(documentID: UUID, expectedTrashTransactionID: UUID?, expectedTrashedAt: Date? = nil) {
        self.documentID = documentID
        self.expectedTrashTransactionID = expectedTrashTransactionID
        self.expectedTrashedAt = expectedTrashedAt
    }

    public init(document: ScanDocument) {
        self.documentID = document.id
        self.expectedTrashTransactionID = document.trashTransactionID
        self.expectedTrashedAt = document.trashedAt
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
    public let skippedStaleTransactionIDs: [UUID]
    public let failedDocumentIDs: [UUID]

    public init(
        deletedDocumentIDs: [UUID],
        blockedDocumentIDs: [UUID],
        skippedNotTrashedIDs: [UUID],
        skippedStaleTransactionIDs: [UUID] = [],
        failedDocumentIDs: [UUID]
    ) {
        self.deletedDocumentIDs = deletedDocumentIDs
        self.blockedDocumentIDs = blockedDocumentIDs
        self.skippedNotTrashedIDs = skippedNotTrashedIDs
        self.skippedStaleTransactionIDs = skippedStaleTransactionIDs
        self.failedDocumentIDs = failedDocumentIDs
    }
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

public struct VaultIdentity: Codable, Equatable, Sendable {
    public let vaultID: UUID
    public let createdAt: Date

    public init(vaultID: UUID = UUID(), createdAt: Date = Date()) {
        self.vaultID = vaultID
        self.createdAt = createdAt
    }
}

public enum ResetMarkerPhase: String, Codable, Equatable, Sendable {
    case authorized
    case oldVaultMoved
    case oldVaultRemoved
    case finalizingAppCleanup
}

private struct BatchTrashJournalEntry: Codable, Equatable {
    let documentID: UUID
    let expectedLifecycleRevision: Int
}

private struct BatchTrashJournal: Codable, Equatable {
    let transactionID: UUID
    var remainingEntries: [BatchTrashJournalEntry]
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
    /// Persistent vault identity stored in `rootURL/.vault_identity.json` and rotated atomically during
    /// `resetAllLocalData` so stale async callbacks AND stale reset markers can NEVER corrupt a newer vault (M9.2 P0.2).
    public private(set) var libraryGeneration: UUID = UUID()
    private var isResetting: Bool = false
    /// Set as soon as an `.authorized` reset marker is persisted; stays true if the reset fails mid-flight,
    /// blocking ALL new writes into the doomed vault until recovery completes (M9.2 P0.2)!
    public private(set) var pendingResetRecoveryRequired: Bool = false

    // Deterministic internal failure-injection hooks used strictly by M9.2 unit tests (`@testable import`).
    internal var debugFailBeforeResetMoveOnce: Bool = false
    internal var debugFailBatchTrashJournalWriteOnce: Bool = false
    internal var debugFailBatchTrashJournalRewriteOnce: Bool = false
    internal var debugFailBatchTrashManifestDocIDOnce: UUID? = nil

    internal func setDebugFailBeforeResetMoveOnce(_ value: Bool) {
        debugFailBeforeResetMoveOnce = value
    }

    internal func setDebugFailBatchTrashJournalWriteOnce(_ value: Bool) {
        debugFailBatchTrashJournalWriteOnce = value
    }

    internal func setDebugFailBatchTrashJournalRewriteOnce(_ value: Bool) {
        debugFailBatchTrashJournalRewriteOnce = value
    }

    internal func setDebugFailBatchTrashManifestDocIDOnce(_ docID: UUID?) {
        debugFailBatchTrashManifestDocIDOnce = docID
    }

    public nonisolated var resetMarkerURL: URL {
        rootURL.deletingLastPathComponent()
            .appendingPathComponent(".\(rootURL.lastPathComponent).reset-pending.json")
    }

    public nonisolated var vaultIdentityURL: URL {
        rootURL.appendingPathComponent(".vault_identity.json")
    }

    public nonisolated var batchTrashJournalURL: URL {
        rootURL.appendingPathComponent(".batch_trash_journal.json")
    }

    public init(rootURL: URL) throws {
        let localFM = FileManager.default
        let docsURL = rootURL.appendingPathComponent("Documents", isDirectory: true)
        let expURL = rootURL.appendingPathComponent("Exports", isDirectory: true)
        let stagingURL = rootURL.appendingPathComponent("RestoreStaging", isDirectory: true)
        let markerURL = rootURL.deletingLastPathComponent()
            .appendingPathComponent(".\(rootURL.lastPathComponent).reset-pending.json")
        let idURL = rootURL.appendingPathComponent(".vault_identity.json")

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601

        var markerRequiresRecovery = false
        if localFM.fileExists(atPath: markerURL.path),
           let mData = try? Data(contentsOf: markerURL),
           let marker = try? dec.decode(ResetPendingMarker.self, from: mData),
           (marker.phase == .authorized || marker.phase == .oldVaultMoved) {
            markerRequiresRecovery = true
        }

        let resolvedGeneration: UUID
        if let existingIdentityData = try? Data(contentsOf: idURL),
           let existingIdentity = try? dec.decode(VaultIdentity.self, from: existingIdentityData) {
            resolvedGeneration = existingIdentity.vaultID
        } else if !markerRequiresRecovery {
            try localFM.createDirectory(at: docsURL, withIntermediateDirectories: true)
            try localFM.createDirectory(at: expURL, withIntermediateDirectories: true)
            try localFM.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            let identity = VaultIdentity()
            resolvedGeneration = identity.vaultID
            let idData = try enc.encode(identity)
            try idData.write(to: idURL, options: .atomic)
        } else {
            // Do not mint a fresh vault identity while an unfinished `.authorized`/`.oldVaultMoved` reset is pending!
            resolvedGeneration = UUID()
        }

        if !markerRequiresRecovery {
            try localFM.createDirectory(at: docsURL, withIntermediateDirectories: true)
            try localFM.createDirectory(at: expURL, withIntermediateDirectories: true)
            try localFM.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        }

        self.rootURL = rootURL
        self.documentsURL = docsURL
        self.exportsURL = expURL
        self.restoreStagingURL = stagingURL
        self.encoder = enc
        self.decoder = dec
        self.pendingResetRecoveryRequired = markerRequiresRecovery
        self.libraryGeneration = resolvedGeneration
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
        try ensureNotResetting()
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
        try ensureNotResetting()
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
        try ensureNotResetting()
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
        try ensureNotResetting()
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
        guard !pendingResetRecoveryRequired else {
            throw RepositoryError.blockedByActiveOperation("A previous reset did not finish. Please retry Delete All Data or reopen Paperkeep to finish resetting.")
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

    /// Actor-isolated, revision- and generation-checked automatic still-photo crop application (M9.3 P1):
    /// Mutates live on-disk manifest INSIDE the repository actor so an intervening Trash / Restore / Rename
    /// can NEVER be overwritten by a stale pre-await document snapshot!
    @discardableResult
    public func applyAutoCropIfCurrent(
        docID: UUID,
        pageID: UUID,
        expectedRevision: Int,
        expectedGeneration: UUID,
        cropQuad: NormalizedQuad
    ) throws -> (document: ScanDocument, page: ScannedPage, applied: Bool)? {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        guard var doc = try? loadDocument(id: docID),
              let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else {
            return nil
        }
        guard doc.pages[idx].edits.processingRevision == expectedRevision,
              doc.pages[idx].edits.cropQuad == .fullFrame else {
            return (doc, doc.pages[idx], false)
        }
        _ = DocumentMutationEngine.updateCrop(in: &doc, pageID: pageID, cropQuad: cropQuad)
        try updateExistingDocument(doc, expectedGeneration: expectedGeneration)
        return (doc, doc.pages[idx], true)
    }

    public func createDocument(
        title: String = "New Scan",
        kind: DocumentKind = .document,
        expectedGeneration: UUID? = nil
    ) throws -> ScanDocument {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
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
        isCardBackSide: Bool = false,
        expectedGeneration: UUID? = nil
    ) throws -> (ScanDocument, ScannedPage) {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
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
        try updateExistingDocument(doc, expectedGeneration: expectedGeneration)
        return (doc, page)
    }

    /// Persist a preview thumbnail for an imported vector PDF page strictly under generation & existence checks (M9.2 P0.4).
    /// NEVER recreates a missing manifest after a reset or delete!
    @discardableResult
    public func saveImportedPDFThumbnail(
        docID: UUID,
        pageID: UUID,
        expectedRevision: Int,
        expectedGeneration: UUID,
        thumbnailData: Data
    ) throws -> (document: ScanDocument, committed: Bool) {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        var doc = try loadDocument(id: docID)
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }),
              doc.pages[idx].edits.processingRevision == expectedRevision else {
            return (doc, false)
        }
        let dir = pageDirectory(docID: docID, pageID: pageID)
        let thumbName = "thumb_r\(expectedRevision).jpg"
        try writeAtomic(thumbnailData, to: dir.appendingPathComponent(thumbName))
        doc.pages[idx].thumbnailFilename = thumbName
        doc.updatedAt = Date()
        try updateExistingDocument(doc, expectedGeneration: expectedGeneration)
        return (doc, true)
    }

    /// Replace a page's original photo during Retake without mutating any active export lease's files!
    public func retakePage(
        docID: UUID,
        pageID: UUID,
        newOriginalData: Data,
        fileExtension: String = "jpg",
        retainOldAssetsForUndo: Bool = false
    ) throws -> ScanDocument {
        try ensureNotResetting()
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
        try ensureNotResetting()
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
        try ensureNotResetting()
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

    // MARK: - 30-Day Recoverable Trash Archive, Bulk Transactions & Exclusive Full Reset (M9 + M9.2)

    private func writeBatchTrashJournal(_ journal: BatchTrashJournal) throws {
        if debugFailBatchTrashJournalWriteOnce {
            debugFailBatchTrashJournalWriteOnce = false
            throw RepositoryError.ioFailure("Simulated batch trash journal write failure.")
        }
        let data = try encoder.encode(journal)
        try writeAtomic(data, to: batchTrashJournalURL)
    }

    private func clearBatchTrashJournal() throws {
        if fm.fileExists(atPath: batchTrashJournalURL.path) {
            if debugFailBatchTrashJournalWriteOnce {
                debugFailBatchTrashJournalWriteOnce = false
                throw RepositoryError.ioFailure("Simulated batch trash journal clear failure.")
            }
            try fm.removeItem(at: batchTrashJournalURL)
        }
    }

    /// Strict throwing exclusion of `id` from any pending batch-trash journal (M9.2 P0.6).
    /// Must succeed BEFORE acknowledging an explicit restore!
    private func removeDocumentFromPendingBatchTrashJournal(_ id: UUID) throws {
        guard fm.fileExists(atPath: batchTrashJournalURL.path) else { return }
        let data = try Data(contentsOf: batchTrashJournalURL)
        var journal = try decoder.decode(BatchTrashJournal.self, from: data)
        let before = journal.remainingEntries.count
        journal.remainingEntries.removeAll { $0.documentID == id }
        if journal.remainingEntries.count != before {
            if journal.remainingEntries.isEmpty {
                try clearBatchTrashJournal()
            } else {
                try writeBatchTrashJournal(journal)
            }
        }
    }

    public func moveDocumentToTrash(id: UUID, now: Date = Date()) throws -> ScanDocument {
        try ensureNotResetting()
        var doc = try loadDocument(id: id)
        // Never restart the 30-day Trash countdown if already trashed!
        if doc.trashedAt == nil {
            doc.trashedAt = now
            doc.trashTransactionID = UUID()
            doc.trashLifecycleRevision += 1
            doc.updatedAt = now
            try saveManifest(doc)
        }
        return doc
    }

    /// Batch Move-to-Trash with durable lifecycle-bound journal (`remainingEntries`), unique `trashTransactionID`
    /// per batch, strict non-overwrite guard for unresolved pending journals, and throwing journal persistence (M9.2 P0.6).
    public func moveDocumentsToTrash(ids: [UUID], now: Date = Date()) throws -> TrashBatchResult {
        try ensureNotResetting()
        // M9.2 P0.6: NEVER overwrite an unresolved pending batch-trash journal!
        if fm.fileExists(atPath: batchTrashJournalURL.path) {
            throw RepositoryError.blockedByActiveOperation(
                "A previous Trash operation still needs recovery. Please reopen Paperkeep or finish recovery before starting another bulk delete."
            )
        }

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

        var initialEntries: [BatchTrashJournalEntry] = []
        var preSkipped: [UUID] = []
        for id in uniqueIDs {
            if let doc = try? loadDocument(id: id) {
                if doc.isTrashed {
                    preSkipped.append(id)
                } else {
                    initialEntries.append(BatchTrashJournalEntry(
                        documentID: id,
                        expectedLifecycleRevision: doc.trashLifecycleRevision
                    ))
                }
            } else {
                preSkipped.append(id)
            }
        }

        guard !initialEntries.isEmpty else {
            return TrashBatchResult(
                transactionID: txID,
                affectedDocumentIDs: [],
                skippedDocumentIDs: preSkipped,
                failedDocumentIDs: [],
                trashedAt: now
            )
        }

        // Write durable batch journal bound to exact pre-trash lifecycle revisions BEFORE mutating manifests!
        var journal = BatchTrashJournal(transactionID: txID, remainingEntries: initialEntries, trashedAt: now)
        try writeBatchTrashJournal(journal)

        var affected: [UUID] = []
        var skipped: [UUID] = preSkipped
        var failed: [UUID] = []

        for entry in initialEntries {
            let id = entry.documentID
            do {
                if debugFailBatchTrashManifestDocIDOnce == id {
                    debugFailBatchTrashManifestDocIDOnce = nil
                    throw RepositoryError.ioFailure("Simulated manifest write failure during batch trash.")
                }
                var doc = try loadDocument(id: id)
                if doc.isTrashed {
                    skipped.append(id)
                    journal.remainingEntries.removeAll { $0.documentID == id }
                    continue
                }
                doc.trashedAt = now
                doc.trashTransactionID = txID
                doc.trashLifecycleRevision += 1
                doc.updatedAt = now
                try saveManifest(doc)
                affected.append(id)
                journal.remainingEntries.removeAll { $0.documentID == id }
            } catch RepositoryError.documentNotFound {
                skipped.append(id)
                journal.remainingEntries.removeAll { $0.documentID == id }
            } catch {
                failed.append(id)
            }
        }

        var journalPersistenceFailed = false
        do {
            if debugFailBatchTrashJournalRewriteOnce {
                debugFailBatchTrashJournalRewriteOnce = false
                throw RepositoryError.ioFailure("Simulated batch trash journal rewrite failure.")
            }
            if journal.remainingEntries.isEmpty {
                try clearBatchTrashJournal()
            } else {
                // Retain ONLY unresolved failed entries in journal!
                try writeBatchTrashJournal(journal)
            }
        } catch {
            // Retain existing on-disk journal safely and report failure loudly rather than suppressing!
            journalPersistenceFailed = true
        }

        return TrashBatchResult(
            transactionID: txID,
            affectedDocumentIDs: affected,
            skippedDocumentIDs: skipped,
            failedDocumentIDs: failed,
            trashedAt: now,
            journalPersistenceFailed: journalPersistenceFailed
        )
    }

    public func restoreDocumentFromTrash(id: UUID, now: Date = Date()) throws -> ScanDocument {
        try ensureNotResetting()
        var doc = try loadDocument(id: id)
        // M9.2 P0.6: Persist journal exclusion BEFORE acknowledging explicit restore!
        try removeDocumentFromPendingBatchTrashJournal(id)
        doc.trashedAt = nil
        doc.trashTransactionID = nil
        doc.trashLifecycleRevision += 1
        doc.updatedAt = now
        try saveManifest(doc)
        return doc
    }

    /// Restore multiple trashed scans cleanly in one batch (preserving original folders & tags where still valid).
    public func restoreDocumentsFromTrash(ids: [UUID], now: Date = Date()) throws -> [UUID] {
        try ensureNotResetting()
        var restored: [UUID] = []
        for id in Set(ids) {
            guard var doc = try? loadDocument(id: id), doc.isTrashed else { continue }
            try removeDocumentFromPendingBatchTrashJournal(id)
            doc.trashedAt = nil
            doc.trashTransactionID = nil
            doc.trashLifecycleRevision += 1
            doc.updatedAt = now
            try saveManifest(doc)
            restored.append(id)
        }
        return restored
    }

    /// Transaction-ID-scoped Undo for a specific batch Move-to-Trash (M9.1 P1.1 + M9.2 P0.6):
    /// Matches exact `doc.trashTransactionID == record.transactionID`, excludes from any pending journal before acknowledging,
    /// and bumps `trashLifecycleRevision`.
    public func undoTrashBatch(_ record: TrashUndoRecord, now: Date = Date()) throws -> [UUID] {
        try ensureNotResetting()
        var restored: [UUID] = []
        for id in record.documentIDs {
            guard var doc = try? loadDocument(id: id),
                  doc.isTrashed,
                  doc.trashTransactionID == record.transactionID else {
                continue
            }
            try removeDocumentFromPendingBatchTrashJournal(id)
            doc.trashedAt = nil
            doc.trashTransactionID = nil
            doc.trashLifecycleRevision += 1
            doc.updatedAt = now
            try saveManifest(doc)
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
        try removeDocumentFromPendingBatchTrashJournal(id)
        try fm.removeItem(at: dir)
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

    /// Empty Trash / Delete Forever bound to exact frozen Trash transaction targets (M9.2 P0.5 + M9.1 P0.1):
    /// - Strictly revalidates `doc.isTrashed == true` AND exact `trashTransactionID` (or legacy `trashedAt` fallback) per document!
    /// - A scan restored and later re-trashed under a new transaction is NEVER deleted by an older confirmation!
    /// - Blocks (never defers!) deletion of any document pinned by an active export/backup lease.
    public func permanentlyDeleteTrashedDocuments(targets: [FrozenTrashTarget]) throws -> PermanentDeleteBatchResult {
        try ensureNotResetting()
        var seen = Set<UUID>()
        var uniqueTargets: [FrozenTrashTarget] = []
        for t in targets where seen.insert(t.documentID).inserted {
            uniqueTargets.append(t)
        }

        var deleted: [UUID] = []
        var blocked: [UUID] = []
        var skippedNotTrashed: [UUID] = []
        var skippedStaleTx: [UUID] = []
        var failed: [UUID] = []

        for target in uniqueTargets {
            let id = target.documentID
            do {
                let doc = try loadDocument(id: id)
                guard doc.isTrashed else {
                    skippedNotTrashed.append(id)
                    continue
                }
                if let expectedTx = target.expectedTrashTransactionID {
                    guard doc.trashTransactionID == expectedTx else {
                        skippedStaleTx.append(id)
                        continue
                    }
                } else {
                    // Legacy pre-M9 trashed doc without trashTransactionID: require it is still untagged AND matches exact trashedAt!
                    guard doc.trashTransactionID == nil,
                          let expectedAt = target.expectedTrashedAt,
                          doc.trashedAt == expectedAt else {
                        skippedStaleTx.append(id)
                        continue
                    }
                }
                let dir = documentDirectory(for: id)
                let dirPath = canonicalPath(dir)
                if isPathOrDescendantPinned(dirPath) {
                    blocked.append(id)
                    continue
                }
                try removeDocumentFromPendingBatchTrashJournal(id)
                if fm.fileExists(atPath: dir.path) {
                    try fm.removeItem(at: dir)
                }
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
            skippedStaleTransactionIDs: skippedStaleTx,
            failedDocumentIDs: failed
        )
    }

    /// Convenience wrapper snapshotting live Trash transactions for programmatic/test callers.
    public func permanentlyDeleteTrashedDocuments(ids: [UUID]) throws -> PermanentDeleteBatchResult {
        try ensureNotResetting()
        var targets: [FrozenTrashTarget] = []
        var skippedNotTrashed: [UUID] = []
        for id in Array(NSOrderedSet(array: ids).compactMap { $0 as? UUID }) {
            if let doc = try? loadDocument(id: id) {
                if doc.isTrashed {
                    targets.append(FrozenTrashTarget(document: doc))
                } else {
                    skippedNotTrashed.append(id)
                }
            }
        }
        let res = try permanentlyDeleteTrashedDocuments(targets: targets)
        return PermanentDeleteBatchResult(
            deletedDocumentIDs: res.deletedDocumentIDs,
            blockedDocumentIDs: res.blockedDocumentIDs,
            skippedNotTrashedIDs: skippedNotTrashed + res.skippedNotTrashedIDs,
            skippedStaleTransactionIDs: res.skippedStaleTransactionIDs,
            failedDocumentIDs: res.failedDocumentIDs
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

    private func loadDiskVaultIdentity() -> VaultIdentity? {
        guard fm.fileExists(atPath: vaultIdentityURL.path),
              let data = try? Data(contentsOf: vaultIdentityURL) else {
            return nil
        }
        return try? decoder.decode(VaultIdentity.self, from: data)
    }

    private func writeDiskVaultIdentity(_ identity: VaultIdentity) throws {
        let data = try encoder.encode(identity)
        try writeAtomic(data, to: vaultIdentityURL)
    }

    private func initializeFreshEmptyVault(vaultID: UUID) throws {
        try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
        try writeDiskVaultIdentity(VaultIdentity(vaultID: vaultID))
        libraryGeneration = vaultID
    }

    /// Phased, crash-recoverable full local vault reset with persistent vault-identity binding (M9.2 P0.2 + M9.1 P0.3):
    /// - Persists `.authorized` marker bound to the current vault's on-disk `VaultIdentity.vaultID` AND immediately enters
    ///   `pendingResetRecoveryRequired = true` so if the move fails, NO new writes can enter the doomed vault!
    /// - Advances `.authorized` -> `.oldVaultMoved` -> `.oldVaultRemoved` -> `.finalizingAppCleanup`, writing a brand-new
    ///   persistent `VaultIdentity` inside the freshly created vault!
    @discardableResult
    public func resetAllLocalData(
        expectedGeneration: UUID? = nil,
        completeMarkerImmediately: Bool = true
    ) throws -> UUID {
        guard !isResetting else {
            throw RepositoryError.blockedByActiveOperation("Paperkeep is resetting local data. Please wait a moment.")
        }
        // Allow explicit retry of an interrupted/failed reset directly via `completePendingResetIfNeeded`!
        if pendingResetRecoveryRequired {
            _ = try completePendingResetIfNeeded(clearMarkerIfCoreOnly: completeMarkerImmediately)
            return libraryGeneration
        }
        if let expectedGeneration, expectedGeneration != libraryGeneration {
            throw RepositoryError.staleLibraryGeneration
        }
        guard activeLeasePaths.isEmpty else {
            throw RepositoryError.blockedByActiveOperation(
                "Paperkeep is finishing an export or backup. Please wait until it finishes before deleting your data."
            )
        }

        isResetting = true
        defer { isResetting = false }

        // Ensure current vault has a durable on-disk identity before authorizing reset!
        let oldGeneration: UUID
        if let diskID = loadDiskVaultIdentity()?.vaultID {
            oldGeneration = diskID
        } else {
            oldGeneration = libraryGeneration
            try writeDiskVaultIdentity(VaultIdentity(vaultID: oldGeneration))
        }

        let nextGeneration = UUID()
        deferredDeletePaths.removeAll()

        let resetID = UUID()
        let parentDir = rootURL.deletingLastPathComponent()
        let pendingVaultURL = parentDir.appendingPathComponent(".\(rootURL.lastPathComponent).resetting-\(resetID.uuidString)", isDirectory: true)

        // Phase 1: Durable `.authorized` marker bound to persistent `oldGeneration` + lockout new writes immediately!
        var marker = ResetPendingMarker(
            resetID: resetID,
            oldGeneration: oldGeneration,
            pendingVaultPath: pendingVaultURL.path,
            phase: .authorized,
            createdAt: Date()
        )
        try writeResetMarker(marker)
        pendingResetRecoveryRequired = true
        libraryGeneration = nextGeneration

        if debugFailBeforeResetMoveOnce {
            debugFailBeforeResetMoveOnce = false
            throw RepositoryError.ioFailure("Simulated failure before moving old vault during authorized reset.")
        }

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

        // Phase 4: Recreate clean empty vault with a NEW persistent VaultIdentity -> advance marker to `.finalizingAppCleanup`
        try initializeFreshEmptyVault(vaultID: nextGeneration)
        marker.phase = .finalizingAppCleanup
        try writeResetMarker(marker)
        pendingResetRecoveryRequired = false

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

    /// Phase- and vault-identity-safe startup reset recovery (M9.2 P0.2 + M9.1 P0.3):
    /// - `.authorized`: validates on-disk `VaultIdentity.vaultID == marker.oldGeneration` BEFORE moving `rootURL`!
    ///   If `rootURL` belongs to a DIFFERENT vault identity, NEVER deletes `rootURL` — discards the mismatched marker cleanly!
    /// - `.oldVaultMoved`: old vault already moved to `pendingVaultPath` -> remove `pendingVaultPath` (NEVER touch `rootURL`!).
    /// - `.oldVaultRemoved` / `.finalizingAppCleanup`: old vault is ALREADY gone! Ensure empty dirs + vault identity exist,
    ///   NEVER delete a newly initialized library, and return `true` so `PaperkeepStore.bootstrap()` finishes cleanup & removes marker!
    @discardableResult
    public func completePendingResetIfNeeded(clearMarkerIfCoreOnly: Bool = true) throws -> Bool {
        guard fm.fileExists(atPath: resetMarkerURL.path) else {
            pendingResetRecoveryRequired = false
            return false
        }
        let data = try Data(contentsOf: resetMarkerURL)
        var marker = try decoder.decode(ResetPendingMarker.self, from: data)
        let pendingURL = URL(fileURLWithPath: marker.pendingVaultPath)

        switch marker.phase {
        case .authorized:
            if !fm.fileExists(atPath: pendingURL.path), fm.fileExists(atPath: rootURL.path) {
                let currentDiskID = loadDiskVaultIdentity()?.vaultID
                guard currentDiskID == marker.oldGeneration else {
                    // M9.2 P0.2: Refuse to move or delete a vault whose persistent identity does NOT match the authorized marker!
                    if let currentDiskID {
                        libraryGeneration = currentDiskID
                    }
                    try fm.removeItem(at: resetMarkerURL)
                    pendingResetRecoveryRequired = false
                    return false
                }
                try fm.moveItem(at: rootURL, to: pendingURL)
            }
            marker.phase = .oldVaultMoved
            try writeResetMarker(marker)
            if fm.fileExists(atPath: pendingURL.path) {
                try fm.removeItem(at: pendingURL)
            }
            marker.phase = .oldVaultRemoved
            try writeResetMarker(marker)
            try initializeFreshEmptyVault(vaultID: UUID())
            marker.phase = .finalizingAppCleanup
            try writeResetMarker(marker)

        case .oldVaultMoved:
            // NEVER move/delete `rootURL` here — only remove the already-moved `pendingURL`!
            if fm.fileExists(atPath: pendingURL.path) {
                try fm.removeItem(at: pendingURL)
            }
            marker.phase = .oldVaultRemoved
            try writeResetMarker(marker)
            if let existing = loadDiskVaultIdentity() {
                try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
                libraryGeneration = existing.vaultID
            } else {
                try initializeFreshEmptyVault(vaultID: UUID())
            }
            marker.phase = .finalizingAppCleanup
            try writeResetMarker(marker)

        case .oldVaultRemoved:
            // Old vault already removed! NEVER touch any new scans in `rootURL`!
            if let existing = loadDiskVaultIdentity() {
                try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
                libraryGeneration = existing.vaultID
            } else {
                try initializeFreshEmptyVault(vaultID: UUID())
            }
            marker.phase = .finalizingAppCleanup
            try writeResetMarker(marker)

        case .finalizingAppCleanup:
            // Old vault already gone & empty vault initialized! NEVER touch any new scans in `rootURL`!
            if let existing = loadDiskVaultIdentity() {
                try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: restoreStagingURL, withIntermediateDirectories: true)
                libraryGeneration = existing.vaultID
            } else {
                try initializeFreshEmptyVault(vaultID: UUID())
            }
        }

        pendingResetRecoveryRequired = false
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

    public func saveOrganizationCatalog(_ catalog: OrganizationCatalog, expectedGeneration: UUID? = nil) throws {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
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
        expectedGeneration: UUID? = nil,
        _ transform: @Sendable (inout OrganizationCatalog) throws -> T
    ) throws -> (catalog: OrganizationCatalog, value: T) {
        try ensureNotResetting(expectedGeneration: expectedGeneration)
        let loaded = loadOrganizationCatalogWithStatus()
        if case .unsupportedFutureSchema = loaded.status {
            throw RepositoryError.ioFailure("Folders were saved by a newer version of Paperkeep. Please update the app before changing folders.")
        }
        var catalog = loaded.catalog
        let result = try transform(&catalog)
        let reconciled = OrganizationEngine.reconciled(catalog)
        try saveOrganizationCatalog(reconciled, expectedGeneration: expectedGeneration)
        return (reconciled, result)
    }

    @discardableResult
    public func mutateOrganizationCatalog(
        expectedGeneration: UUID? = nil,
        _ transform: @Sendable (inout OrganizationCatalog) throws -> Void
    ) throws -> OrganizationCatalog {
        let (catalog, _) = try mutateOrganizationCatalog(expectedGeneration: expectedGeneration) { cat -> Bool in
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

        // M9.2 P0.6: Reconcile ONLY unresolved `remainingEntries` whose on-disk `trashLifecycleRevision` still matches
        // the exact pre-trash revision recorded in the journal — NEVER re-trashes an explicitly restored scan!
        if fm.fileExists(atPath: batchTrashJournalURL.path),
           let jData = try? Data(contentsOf: batchTrashJournalURL),
           var batchJournal = try? decoder.decode(BatchTrashJournal.self, from: jData) {
            var stillPending: [BatchTrashJournalEntry] = []
            for entry in batchJournal.remainingEntries {
                do {
                    var doc = try loadDocument(id: entry.documentID)
                    if !doc.isTrashed && doc.trashLifecycleRevision == entry.expectedLifecycleRevision {
                        doc.trashedAt = batchJournal.trashedAt
                        doc.trashTransactionID = batchJournal.transactionID
                        doc.trashLifecycleRevision += 1
                        doc.updatedAt = batchJournal.trashedAt
                        try saveManifest(doc)
                    }
                } catch RepositoryError.documentNotFound {
                    continue
                } catch {
                    stillPending.append(entry)
                }
            }
            if stillPending.isEmpty {
                try clearBatchTrashJournal()
                report.removedTempFiles += 1
            } else {
                batchJournal.remainingEntries = stillPending
                try writeBatchTrashJournal(batchJournal)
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
