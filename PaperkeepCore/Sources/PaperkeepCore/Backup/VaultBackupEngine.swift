import CryptoKit
import Foundation

// MARK: - Backup & Restore Models

public struct BackupDocumentRecord: Codable, Equatable, Sendable {
    public let documentID: UUID
    public let title: String
    public let pageCount: Int
    public let contentSHA256: String
    public let updatedAt: Date
}

public struct BackupArchiveManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let backupID: UUID
    public let createdAt: Date
    public let appVersion: String
    public let documentCount: Int
    public let folderCount: Int
    public let tagCount: Int
    public let excludedTrashCount: Int
    public let documents: [BackupDocumentRecord]
}

public struct BackupExportSummary: Equatable, Sendable {
    public let fileURL: URL
    public let backupID: UUID
    public let createdAt: Date
    public let documentCount: Int
    public let folderCount: Int
    public let tagCount: Int
    public let excludedTrashCount: Int
    public let archiveByteCount: Int64
    public let isEncrypted: Bool
}

public struct BackupInspectionInfo: Equatable, Sendable {
    public let formatVersion: Int
    public let isEncrypted: Bool
    public let fileSizeBytes: Int64
}

public enum RestoreDocumentAction: Equatable, Sendable {
    case importNew
    case skipDuplicate
    case keepBothConflictCopy(conflictDocumentID: UUID)
    case skipPreviouslyTrashed
}

public struct PlannedDocumentRestore: Equatable, Sendable {
    public let sourceDocumentID: UUID
    public let title: String
    public let pageCount: Int
    public let contentSHA256: String
    public let action: RestoreDocumentAction
}

public struct RestorePlan: Equatable, Sendable {
    public let restoreID: UUID
    public let stagedDirectory: URL
    public let manifest: BackupArchiveManifest
    public let isEncrypted: Bool
    public let plannedDocuments: [PlannedDocumentRestore]

    public var willAddCount: Int {
        plannedDocuments.filter { $0.action == .importNew }.count
    }

    public var alreadyHereCount: Int {
        plannedDocuments.filter { $0.action == .skipDuplicate }.count
    }

    public var conflictCopiesCount: Int {
        plannedDocuments.filter {
            if case .keepBothConflictCopy = $0.action { return true }
            return false
        }.count
    }

    public var previouslyTrashedCount: Int {
        plannedDocuments.filter { $0.action == .skipPreviouslyTrashed }.count
    }
}

public struct RestoreOutcome: Equatable, Sendable {
    public let addedCount: Int
    public let conflictCopiesAddedCount: Int
    public let skippedDuplicateCount: Int
    public let skippedTrashedCount: Int
    public let mergedFolderCount: Int
    public let mergedTagCount: Int
    public let restoredDocumentIDs: [UUID]
}

public enum RestoreJournalPhase: String, Codable, Sendable {
    case publishingDocuments
    case mergingOrganization
    case completed
}

/// Durable write-ahead restore journal persisted inside `RestoreStaging/<restoreID>/restore_journal.json` (M8.1 P0.3).
/// Records BOTH write-ahead intent (`intendedSourceToDestMap`) BEFORE publishing each document AND confirmed
/// commits (`committedSourceToDestMap`), closing even the crash window between directory move and journal update!
public struct VaultRestoreJournal: Codable, Sendable {
    public let restoreID: UUID
    public let backupID: UUID
    public let startedAt: Date
    public var phase: RestoreJournalPhase
    public var intendedSourceToDestMap: [UUID: UUID]
    public var committedSourceToDestMap: [UUID: UUID]

    public init(
        restoreID: UUID,
        backupID: UUID,
        startedAt: Date,
        phase: RestoreJournalPhase,
        intendedSourceToDestMap: [UUID: UUID] = [:],
        committedSourceToDestMap: [UUID: UUID] = [:]
    ) {
        self.restoreID = restoreID
        self.backupID = backupID
        self.startedAt = startedAt
        self.phase = phase
        self.intendedSourceToDestMap = intendedSourceToDestMap
        self.committedSourceToDestMap = committedSourceToDestMap
    }

    private enum CodingKeys: String, CodingKey {
        case restoreID, backupID, startedAt, phase, intendedSourceToDestMap, committedSourceToDestMap
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.restoreID = try c.decode(UUID.self, forKey: .restoreID)
        self.backupID = try c.decode(UUID.self, forKey: .backupID)
        self.startedAt = try c.decode(Date.self, forKey: .startedAt)
        self.phase = try c.decode(RestoreJournalPhase.self, forKey: .phase)
        self.intendedSourceToDestMap = try c.decodeIfPresent([UUID: UUID].self, forKey: .intendedSourceToDestMap) ?? [:]
        self.committedSourceToDestMap = try c.decodeIfPresent([UUID: UUID].self, forKey: .committedSourceToDestMap) ?? [:]
    }
}

/// Symmetric archive budget shared by BOTH backup writer and restore reader (M8.1 P0.6) so Paperkeep
/// can NEVER create a backup archive that its own restore engine refuses to open!
public struct ArchiveBudget: Sendable {
    public static let maxEntryCount = 50_000
    public static let maxSingleEntryBytes: UInt64 = 512 * 1024 * 1024 // 512 MiB per asset
    public static let maxMetadataEntryBytes: UInt64 = 32 * 1024 * 1024 // 32 MiB for JSON manifests
    public static let maxTotalStreamBytes: UInt64 = 12 * 1024 * 1024 * 1024 // 12 GiB ceiling

    public private(set) var entryCount: Int = 0
    public private(set) var totalBytes: UInt64 = 0

    public init() {}

    public mutating func accountEntry(byteLength: UInt64, isMetadata: Bool = false) throws {
        entryCount += 1
        guard entryCount <= Self.maxEntryCount else {
            throw BackupContainerError.archiveBudgetExceeded
        }
        let singleLimit = isMetadata ? Self.maxMetadataEntryBytes : Self.maxSingleEntryBytes
        guard byteLength <= singleLimit else {
            throw BackupContainerError.archiveBudgetExceeded
        }
        let (nextTotal, overflow) = totalBytes.addingReportingOverflow(byteLength)
        guard !overflow, nextTotal <= Self.maxTotalStreamBytes else {
            throw BackupContainerError.archiveBudgetExceeded
        }
        totalBytes = nextTotal
    }
}

// MARK: - Zero-Server Streaming Vault Backup & Quarantined Restore Engine

public enum VaultBackupEngine {
    public static let maxEntryCount = ArchiveBudget.maxEntryCount
    public static let maxSingleEntryBytes = ArchiveBudget.maxSingleEntryBytes
    public static let maxTotalStreamBytes = ArchiveBudget.maxTotalStreamBytes
    private static let streamCopyBufferBytes = 256 * 1024
    private static let recordKindFile: UInt8 = 1
    private static let recordKindEnd: UInt8 = 2

    /// Neutral privacy-safe generated filename: `Paperkeep Backup 2027-01-05.paperkeep` (zero personal info!).
    public static func defaultBackupFilename(date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return "Paperkeep Backup \(fmt.string(from: date)).paperkeep"
    }

    /// Fast O(1) header inspection (reads only 64 bytes — decrypts nothing and touches no live library state).
    public static func inspectBackup(at url: URL) throws -> BackupInspectionInfo {
        let header = try PaperkeepBackupContainer.inspectHeader(at: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return BackupInspectionInfo(
            formatVersion: Int(header.formatVersion),
            isEncrypted: header.isEncrypted,
            fileSizeBytes: size
        )
    }

    // MARK: - Create Portable `.paperkeep` Backup

    public static func createBackup(
        repository: DocumentRepository,
        destinationURL: URL,
        password: String?,
        appVersion: String = "1.0.0",
        kdfIterations: UInt32 = BackupContainerHeader.defaultKDFIterations,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> BackupExportSummary {
        let lease = try await repository.acquireLibraryBackupLease()
        defer {
            Task { await repository.releaseExportLease(lease.leaseID) }
        }

        let fm = FileManager.default
        let destDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let rawStreamURL = destDir.appendingPathComponent(".pkbk_stream_\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: rawStreamURL) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        // 1. Compute deterministic content fingerprints for every document in the pinned snapshot
        var docRecords: [BackupDocumentRecord] = []
        docRecords.reserveCapacity(lease.documents.count)
        let totalDocs = max(1, lease.documents.count)
        for (idx, snap) in lease.documents.enumerated() {
            let contentHash = try computeDocumentContentHash(
                document: snap.document,
                pageFiles: snap.pageFiles.map { ($0.pageID, $0.originalURL, $0.freshOCRURL) }
            )
            docRecords.append(BackupDocumentRecord(
                documentID: snap.document.id,
                title: snap.document.title,
                pageCount: snap.document.pages.count,
                contentSHA256: contentHash,
                updatedAt: snap.document.updatedAt
            ))
            onProgress?(0.20 * Double(idx + 1) / Double(totalDocs))
        }

        let backupID = UUID()
        let archiveManifest = BackupArchiveManifest(
            schemaVersion: BackupArchiveManifest.currentSchemaVersion,
            backupID: backupID,
            createdAt: lease.createdAt,
            appVersion: appVersion,
            documentCount: lease.documents.count,
            folderCount: lease.organization.foldersByID.count,
            tagCount: lease.organization.tagsByID.count,
            excludedTrashCount: lease.excludedTrashCount,
            documents: docRecords
        )

        // 2. Write streaming inner record file enforcing the EXACT same ArchiveBudget as restore (M8.1 P0.6)!
        fm.createFile(atPath: rawStreamURL.path, contents: nil, attributes: fileProtectionAttributes())
        let writer = try FileHandle(forWritingTo: rawStreamURL)
        defer { try? writer.close() }

        var budget = ArchiveBudget()
        try writeStreamEntry(
            path: "backup_manifest.json",
            data: try encoder.encode(archiveManifest),
            isMetadata: true,
            budget: &budget,
            to: writer
        )
        try writeStreamEntry(
            path: "organization.json",
            data: try encoder.encode(lease.organization),
            isMetadata: true,
            budget: &budget,
            to: writer
        )

        for (idx, snap) in lease.documents.enumerated() {
            if Task.isCancelled {
                throw CancellationError()
            }
            let docPrefix = "documents/\(snap.document.id.uuidString)"
            var cleanManifest = snap.document
            for i in cleanManifest.pages.indices {
                cleanManifest.pages[i].processedFilename = nil
                cleanManifest.pages[i].thumbnailFilename = nil
            }
            try writeStreamEntry(
                path: "\(docPrefix)/manifest.json",
                data: try encoder.encode(cleanManifest),
                isMetadata: true,
                budget: &budget,
                to: writer
            )

            for pf in snap.pageFiles {
                let safeOrig = URL(fileURLWithPath: pf.originalFilename).lastPathComponent
                try writeStreamEntry(
                    path: "\(docPrefix)/pages/\(pf.pageID.uuidString)/\(safeOrig)",
                    fromFileURL: pf.originalURL,
                    isMetadata: false,
                    budget: &budget,
                    to: writer
                )
                if let ocrName = pf.freshOCRFilename, let ocrURL = pf.freshOCRURL {
                    let safeOCR = URL(fileURLWithPath: ocrName).lastPathComponent
                    try writeStreamEntry(
                        path: "\(docPrefix)/pages/\(pf.pageID.uuidString)/\(safeOCR)",
                        fromFileURL: ocrURL,
                        isMetadata: true,
                        budget: &budget,
                        to: writer
                    )
                }
            }
            onProgress?(0.20 + 0.45 * Double(idx + 1) / Double(totalDocs))
        }

        try writer.write(contentsOf: Data([recordKindEnd]))
        try writer.synchronize()
        try writer.close()

        // 3. Seal into chunked AES-256-GCM (or checksummed) `.paperkeep` archive
        onProgress?(0.70)
        try PaperkeepBackupContainer.sealFile(
            from: rawStreamURL,
            to: destinationURL,
            password: password,
            kdfIterations: kdfIterations
        )
        onProgress?(0.85)

        // 4. Full streaming cryptographic verification pass on the published archive (M8.1 P0.6)!
        let verifiedHeader = try PaperkeepBackupContainer.verifyArchiveIntegrity(
            at: destinationURL,
            password: password
        )
        let attrs = try fm.attributesOfItem(atPath: destinationURL.path)
        let byteSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        onProgress?(1.0)

        return BackupExportSummary(
            fileURL: destinationURL,
            backupID: backupID,
            createdAt: lease.createdAt,
            documentCount: lease.documents.count,
            folderCount: lease.organization.foldersByID.count,
            tagCount: lease.organization.tagsByID.count,
            excludedTrashCount: lease.excludedTrashCount,
            archiveByteCount: byteSize,
            isEncrypted: verifiedHeader.isEncrypted
        )
    }

    // MARK: - Phase 1: Quarantined Staging, Full Cryptographic Verification & Overlap-Only Merge Planning

    public static func stageAndPlanRestore(
        archiveURL: URL,
        password: String?,
        repository: DocumentRepository,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RestorePlan {
        let fm = FileManager.default
        let restoreID = UUID()
        let stagingDir = repository.restoreStagingURL.appendingPathComponent(restoreID.uuidString, isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        do {
            // 1. Decrypt/verify EVERY chunk + GCM auth tags + isFinal EOF terminator into quarantined stream file
            let decryptedStreamURL = stagingDir.appendingPathComponent("verified.stream")
            onProgress?(0.15)
            let header = try PaperkeepBackupContainer.openFile(
                from: archiveURL,
                to: decryptedStreamURL,
                password: password,
                maxOutputBytes: ArchiveBudget.maxTotalStreamBytes
            )
            onProgress?(0.45)

            // 2. Unpack verified stream strictly inside quarantined stagingDir (enforcing symmetric ArchiveBudget!)
            let filesRoot = stagingDir.appendingPathComponent("payload", isDirectory: true)
            try unpackVerifiedStream(from: decryptedStreamURL, into: filesRoot)
            try? fm.removeItem(at: decryptedStreamURL)
            onProgress?(0.70)

            // 3. Validate backup_manifest.json, organization.json, and EVERY referenced document & page asset!
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            let manifestURL = filesRoot.appendingPathComponent("backup_manifest.json")
            guard fm.fileExists(atPath: manifestURL.path) else {
                throw BackupContainerError.corruptedArchive("missing backup_manifest.json")
            }
            let manifest = try decoder.decode(BackupArchiveManifest.self, from: try Data(contentsOf: manifestURL))
            guard manifest.schemaVersion == BackupArchiveManifest.currentSchemaVersion else {
                throw BackupContainerError.unsupportedFormatVersion(manifest.schemaVersion)
            }
            // M8.1 P1.7: Verify declared document count matches manifest list
            guard manifest.documentCount == manifest.documents.count else {
                throw BackupContainerError.corruptedArchive("document count mismatch")
            }

            let orgURL = filesRoot.appendingPathComponent("organization.json")
            guard fm.fileExists(atPath: orgURL.path) else {
                throw BackupContainerError.corruptedArchive("missing organization.json")
            }
            let decodedOrg = try decoder.decode(OrganizationCatalog.self, from: try Data(contentsOf: orgURL))
            guard decodedOrg.schemaVersion <= OrganizationCatalog.currentSchemaVersion else {
                throw BackupContainerError.unsupportedFormatVersion(decodedOrg.schemaVersion)
            }

            // Build fast ID index of existing active & trashed documents without hashing non-overlapping scans (M8.1 P1.6)!
            let existingActive = try await repository.listDocuments(includeTrashed: false)
            let existingTrashed = try await repository.listDocuments(onlyTrashed: true)
            let activeByID = Dictionary(uniqueKeysWithValues: existingActive.map { ($0.id, $0) })
            let trashedIDs = Set(existingTrashed.map(\.id))

            func liveContentHash(for docID: UUID) -> String? {
                guard let doc = activeByID[docID] else { return nil }
                let pageFiles: [(UUID, URL, URL?)] = doc.pages.compactMap { page in
                    let orig = repository.originalFileURL(docID: doc.id, page: page)
                    guard fm.fileExists(atPath: orig.path) else { return nil }
                    let ocr: URL? = (page.hasFreshOCR && page.ocrRevision != nil)
                        ? repository.ocrFileURL(docID: doc.id, pageID: page.id, revision: page.ocrRevision!)
                        : nil
                    return (page.id, orig, (ocr != nil && fm.fileExists(atPath: ocr!.path)) ? ocr : nil)
                }
                guard pageFiles.count == doc.pages.count else { return nil }
                return try? computeDocumentContentHash(document: doc, pageFiles: pageFiles)
            }

            // 4. Validate every archived document & construct content-aware, non-overwriting merge plan (M8.1 P0.1 + P1.7)
            var seenDocIDs = Set<UUID>()
            var plannedDestIDs = Set<UUID>()
            var planned: [PlannedDocumentRestore] = []
            for rec in manifest.documents {
                guard seenDocIDs.insert(rec.documentID).inserted else {
                    throw BackupContainerError.corruptedArchive("duplicate document UUID in backup manifest")
                }
                let docDir = filesRoot.appendingPathComponent("documents/\(rec.documentID.uuidString)", isDirectory: true)
                let docManifestURL = docDir.appendingPathComponent("manifest.json")
                guard fm.fileExists(atPath: docManifestURL.path) else {
                    throw BackupContainerError.corruptedArchive("missing manifest for document")
                }
                let doc = try decoder.decode(ScanDocument.self, from: try Data(contentsOf: docManifestURL))
                guard doc.id == rec.documentID else {
                    throw BackupContainerError.corruptedArchive("mismatched document UUID")
                }
                guard doc.pages.count == rec.pageCount else {
                    throw BackupContainerError.corruptedArchive("page count mismatch")
                }

                // Verify unique page IDs + every authoritative original file exists inside the staged payload!
                var seenPageIDs = Set<UUID>()
                var stagedPageFiles: [(UUID, URL, URL?)] = []
                for page in doc.pages {
                    guard seenPageIDs.insert(page.id).inserted else {
                        throw BackupContainerError.corruptedArchive("duplicate page UUID")
                    }
                    let safeOrig = URL(fileURLWithPath: page.originalFilename).lastPathComponent
                    let origURL = docDir
                        .appendingPathComponent("pages/\(page.id.uuidString)", isDirectory: true)
                        .appendingPathComponent(safeOrig)
                    guard fm.fileExists(atPath: origURL.path) else {
                        throw BackupContainerError.corruptedArchive("missing page image asset")
                    }
                    var ocrURL: URL?
                    if let rev = page.ocrRevision, page.hasFreshOCR {
                        let cand = docDir
                            .appendingPathComponent("pages/\(page.id.uuidString)", isDirectory: true)
                            .appendingPathComponent("ocr_r\(rev).json")
                        if fm.fileExists(atPath: cand.path) {
                            ocrURL = cand
                        }
                    }
                    stagedPageFiles.append((page.id, origURL, ocrURL))
                }

                // M8.1 P1.7: Verify reconstructed document content matches stored backup inventory hash!
                let actualHash = try computeDocumentContentHash(document: doc, pageFiles: stagedPageFiles)
                guard actualHash == rec.contentSHA256 else {
                    throw BackupContainerError.corruptedArchive("document content hash mismatch")
                }

                let action: RestoreDocumentAction
                if trashedIDs.contains(doc.id) {
                    action = .skipPreviouslyTrashed
                } else if activeByID[doc.id] != nil {
                    if liveContentHash(for: doc.id) == actualHash {
                        action = .skipDuplicate
                    } else {
                        // M8.1 P0.1: Three explicit conflict outcomes — NEVER overwrite an edited or trashed conflict copy!
                        let detConflictID = deterministicConflictUUID(sourceDocID: doc.id, contentHash: actualHash)
                        if activeByID[detConflictID] != nil {
                            if liveContentHash(for: detConflictID) == actualHash {
                                // Exact unedited restored copy already present -> idempotent skip!
                                action = .skipDuplicate
                            } else {
                                // User edited the earlier restored copy! Allocate a brand-new unused UUID so BOTH survive!
                                var freshID = UUID()
                                while activeByID[freshID] != nil || trashedIDs.contains(freshID) || plannedDestIDs.contains(freshID) {
                                    freshID = UUID()
                                }
                                plannedDestIDs.insert(freshID)
                                action = .keepBothConflictCopy(conflictDocumentID: freshID)
                            }
                        } else if trashedIDs.contains(detConflictID) || plannedDestIDs.contains(detConflictID) {
                            // Conflict destination is in Trash or already claimed -> allocate a brand-new unused UUID!
                            var freshID = UUID()
                            while activeByID[freshID] != nil || trashedIDs.contains(freshID) || plannedDestIDs.contains(freshID) {
                                freshID = UUID()
                            }
                            plannedDestIDs.insert(freshID)
                            action = .keepBothConflictCopy(conflictDocumentID: freshID)
                        } else {
                            plannedDestIDs.insert(detConflictID)
                            action = .keepBothConflictCopy(conflictDocumentID: detConflictID)
                        }
                    }
                } else {
                    plannedDestIDs.insert(doc.id)
                    action = .importNew
                }

                planned.append(PlannedDocumentRestore(
                    sourceDocumentID: doc.id,
                    title: doc.title,
                    pageCount: doc.pages.count,
                    contentSHA256: actualHash,
                    action: action
                ))
            }

            onProgress?(1.0)
            return RestorePlan(
                restoreID: restoreID,
                stagedDirectory: stagingDir,
                manifest: manifest,
                isEncrypted: header.isEncrypted,
                plannedDocuments: planned
            )
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    public static func cancelRestorePlan(_ plan: RestorePlan) {
        try? FileManager.default.removeItem(at: plan.stagedDirectory)
    }

    // MARK: - Phase 2: Durable Journaled Complete-Directory Publication & Identity-Safe Organization Merge

    public static func commitRestorePlan(
        _ plan: RestorePlan,
        repository: DocumentRepository,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RestoreOutcome {
        let fm = FileManager.default
        let filesRoot = plan.stagedDirectory.appendingPathComponent("payload", isDirectory: true)
        guard fm.fileExists(atPath: filesRoot.path) else {
            throw BackupContainerError.corruptedArchive("staged restore payload missing")
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let journalURL = plan.stagedDirectory.appendingPathComponent("restore_journal.json")
        var journal = VaultRestoreJournal(
            restoreID: plan.restoreID,
            backupID: plan.manifest.backupID,
            startedAt: Date(),
            phase: .publishingDocuments,
            committedSourceToDestMap: [:]
        )
        try writeJournal(journal, to: journalURL, encoder: encoder)

        var addedCount = 0
        var conflictCopiesCount = 0
        var skippedDuplicates = 0
        var skippedTrashed = 0
        var restoredDocIDs: [UUID] = []

        let preparedRoot = plan.stagedDirectory.appendingPathComponent("preparedDocuments", isDirectory: true)
        try fm.createDirectory(at: preparedRoot, withIntermediateDirectories: true)

        let total = max(1, plan.plannedDocuments.count)
        for (idx, item) in plan.plannedDocuments.enumerated() {
            switch item.action {
            case .skipDuplicate:
                skippedDuplicates += 1
            case .skipPreviouslyTrashed:
                skippedTrashed += 1
            case .importNew, .keepBothConflictCopy:
                let docDir = filesRoot.appendingPathComponent("documents/\(item.sourceDocumentID.uuidString)", isDirectory: true)
                var doc = try decoder.decode(
                    ScanDocument.self,
                    from: try Data(contentsOf: docDir.appendingPathComponent("manifest.json"))
                )
                doc.trashedAt = nil
                for i in doc.pages.indices {
                    doc.pages[i].processedFilename = nil
                    doc.pages[i].thumbnailFilename = nil
                }

                // Revalidate destination availability at commit time (M8.1 P0.1): NEVER overwrite if occupied since planning!
                var destDocID: UUID
                var isConflictCopy: Bool
                if case .keepBothConflictCopy(let conflictID) = item.action {
                    destDocID = conflictID
                    isConflictCopy = true
                } else {
                    destDocID = doc.id
                    isConflictCopy = false
                }

                if await repository.documentDirectoryExists(id: destDocID) {
                    // Destination became occupied after planning -> allocate a fresh unused UUID & preserve both!
                    var fresh = UUID()
                    while await repository.documentDirectoryExists(id: fresh) {
                        fresh = UUID()
                    }
                    destDocID = fresh
                    isConflictCopy = true
                }

                doc.id = destDocID
                if isConflictCopy {
                    if !doc.title.hasSuffix("(Restored Copy)") {
                        doc.title = "\(doc.title) (Restored Copy)"
                    }
                }

                // M8.1 P0.3 + P1.2: Prepare COMPLETE document directory outside `Documents/` using streaming file copies!
                let prepDocDir = preparedRoot.appendingPathComponent(destDocID.uuidString, isDirectory: true)
                try fm.createDirectory(at: prepDocDir, withIntermediateDirectories: true)

                for page in doc.pages {
                    let safeOrig = URL(fileURLWithPath: page.originalFilename).lastPathComponent
                    let srcPageDir = docDir.appendingPathComponent("pages/\(page.id.uuidString)", isDirectory: true)
                    let dstPageDir = prepDocDir.appendingPathComponent("pages/\(page.id.uuidString)", isDirectory: true)
                    try fm.createDirectory(at: dstPageDir, withIntermediateDirectories: true)
                    try fm.copyItem(
                        at: srcPageDir.appendingPathComponent(safeOrig),
                        to: dstPageDir.appendingPathComponent(safeOrig)
                    )
                    if let rev = page.ocrRevision, page.hasFreshOCR {
                        let srcOCR = srcPageDir.appendingPathComponent("ocr_r\(rev).json")
                        if fm.fileExists(atPath: srcOCR.path) {
                            try fm.copyItem(at: srcOCR, to: dstPageDir.appendingPathComponent("ocr_r\(rev).json"))
                        }
                    }
                }
                let manifestBytes = try encoder.encode(doc)
                try manifestBytes.write(to: prepDocDir.appendingPathComponent("manifest.json"), options: .atomic)

                // M8.1 P0.3: Persist write-ahead intent BEFORE moving directory into `Documents/` so even a crash
                // immediately after `moveItem` and before the post-move journal update recovers folder/tag links!
                journal.intendedSourceToDestMap[item.sourceDocumentID] = destDocID
                try writeJournal(journal, to: journalURL, encoder: encoder)

                // Single exclusive atomic same-volume directory move into live `Documents/<destDocID>`!
                try await repository.publishPreparedDocumentDirectory(from: prepDocDir, documentID: destDocID)

                if isConflictCopy {
                    conflictCopiesCount += 1
                } else {
                    addedCount += 1
                }
                restoredDocIDs.append(destDocID)
                journal.committedSourceToDestMap[item.sourceDocumentID] = destDocID
                try writeJournal(journal, to: journalURL, encoder: encoder)
            }
            onProgress?(0.85 * Double(idx + 1) / Double(total))
        }

        // Persist phase transition BEFORE merging organization catalog so crash recovery knows to finish it!
        journal.phase = .mergingOrganization
        try writeJournal(journal, to: journalURL, encoder: encoder)

        let backupOrg = OrganizationEngine.reconciled(
            try decoder.decode(
                OrganizationCatalog.self,
                from: try Data(contentsOf: filesRoot.appendingPathComponent("organization.json"))
            )
        )

        let capturedMap = journal.committedSourceToDestMap
        let (_, mergeCounts): (OrganizationCatalog, (folders: Int, tags: Int)) = try await repository.mutateOrganizationCatalog { live in
            Self.mergeOrganizationCatalog(backupOrg: backupOrg, sourceToDestDocMap: capturedMap, into: &live)
        }

        journal.phase = .completed
        try? writeJournal(journal, to: journalURL, encoder: encoder)
        try? fm.removeItem(at: plan.stagedDirectory)
        onProgress?(1.0)

        return RestoreOutcome(
            addedCount: addedCount,
            conflictCopiesAddedCount: conflictCopiesCount,
            skippedDuplicateCount: skippedDuplicates,
            skippedTrashedCount: skippedTrashed,
            mergedFolderCount: mergeCounts.folders,
            mergedTagCount: mergeCounts.tags,
            restoredDocumentIDs: restoredDocIDs
        )
    }

    /// Identity-safe non-destructive OrganizationCatalog merge (M8.1 P0.7):
    /// - NEVER overwrites a locally renamed tag or folder merely because the backup shares its UUID!
    /// - Unifies matching comparison keys cleanly, remaps conflicting tag UUIDs to fresh identities, and reconciles depth/cycles.
    public static func mergeOrganizationCatalog(
        backupOrg: OrganizationCatalog,
        sourceToDestDocMap: [UUID: UUID],
        into live: inout OrganizationCatalog
    ) -> (folders: Int, tags: Int) {
        var addedFolders = 0
        var addedTags = 0

        // 1. Merge folders without overwriting any live folder record
        for (fid, folder) in backupOrg.foldersByID {
            if live.foldersByID[fid] == nil {
                live.foldersByID[fid] = folder
                addedFolders += 1
            }
        }
        live = OrganizationEngine.reconciled(live)

        // 2. Identity-safe tag merge (M8.1 P0.7):
        //    - Same comparisonKey -> reuse existing live tag ID.
        //    - Unused UUID -> insert backup tag at its UUID.
        //    - UUID occupied by a DIFFERENT locally renamed tag -> PRESERVE live tag & allocate fresh UUID for backup tag!
        var backupTagIDToLiveTagID: [UUID: UUID] = [:]
        for (tid, bTag) in backupOrg.tagsByID {
            if let existingByName = live.tagsByID.values.first(where: { $0.comparisonKey == bTag.comparisonKey }) {
                backupTagIDToLiveTagID[tid] = existingByName.id
            } else if live.tagsByID[tid] == nil {
                live.tagsByID[tid] = bTag
                backupTagIDToLiveTagID[tid] = tid
                addedTags += 1
            } else {
                // Live tag at `tid` was renamed locally -> preserve live tag untouched and create new identity for backup tag!
                let freshTagID = UUID()
                let remapped = TagRecord(
                    id: freshTagID,
                    displayName: bTag.displayName,
                    colorHex: bTag.colorHex,
                    createdAt: bTag.createdAt,
                    updatedAt: bTag.updatedAt
                )
                live.tagsByID[freshTagID] = remapped
                backupTagIDToLiveTagID[tid] = freshTagID
                addedTags += 1
            }
        }

        // 3. Apply folder & tag assignments for restored documents cleanly
        for (sourceDocID, destDocID) in sourceToDestDocMap {
            if let backupFolderID = backupOrg.documentFolderAssignments[sourceDocID],
               live.foldersByID[backupFolderID] != nil,
               live.documentFolderAssignments[destDocID] == nil {
                live.documentFolderAssignments[destDocID] = backupFolderID
            }
            if let backupTagIDs = backupOrg.documentTagAssignments[sourceDocID] {
                let mapped = backupTagIDs.compactMap { backupTagIDToLiveTagID[$0] }
                var existing = live.documentTagAssignments[destDocID] ?? []
                for tid in mapped where !existing.contains(tid) {
                    existing.append(tid)
                }
                if !existing.isEmpty {
                    live.documentTagAssignments[destDocID] = existing
                }
            }
        }
        live.revision += 1
        live.updatedAt = Date()
        return (addedFolders, addedTags)
    }

    // MARK: - Streaming Record Format (64-bit sizes, per-entry SHA-256, symmetric ArchiveBudget)

    private static func writeJournal(_ journal: VaultRestoreJournal, to url: URL, encoder: JSONEncoder) throws {
        let data = try encoder.encode(journal)
        try data.write(to: url, options: .atomic)
    }

    private static func validateArchivePath(_ path: String) throws {
        guard !path.isEmpty,
              path.utf8.count <= 512,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("\0"),
              !path.split(separator: "/").contains(".."),
              !path.split(separator: "/").contains(".") else {
            throw BackupContainerError.invalidEntryPath(path)
        }
    }

    private static func writeStreamEntry(
        path: String,
        data: Data,
        isMetadata: Bool,
        budget: inout ArchiveBudget,
        to writer: FileHandle
    ) throws {
        try validateArchivePath(path)
        try budget.accountEntry(byteLength: UInt64(data.count), isMetadata: isMetadata)
        let pathBytes = Data(path.utf8)
        let digest = Data(SHA256.hash(data: data))
        var header = Data(capacity: 1 + 2 + pathBytes.count + 8)
        header.append(recordKindFile)
        header.appendLE(UInt16(pathBytes.count))
        header.append(pathBytes)
        header.appendLE(UInt64(data.count))
        try writer.write(contentsOf: header)
        try writer.write(contentsOf: data)
        try writer.write(contentsOf: digest)
    }

    private static func writeStreamEntry(
        path: String,
        fromFileURL sourceURL: URL,
        isMetadata: Bool,
        budget: inout ArchiveBudget,
        to writer: FileHandle
    ) throws {
        try validateArchivePath(path)
        let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let byteLen = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        try budget.accountEntry(byteLength: byteLen, isMetadata: isMetadata)

        let pathBytes = Data(path.utf8)
        var header = Data(capacity: 1 + 2 + pathBytes.count + 8)
        header.append(recordKindFile)
        header.appendLE(UInt16(pathBytes.count))
        header.append(pathBytes)
        header.appendLE(byteLen)
        try writer.write(contentsOf: header)

        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        var hasher = SHA256()
        var written: UInt64 = 0

        while written < byteLen {
            let step = Int(min(UInt64(streamCopyBufferBytes), byteLen - written))
            guard let chunk = try reader.read(upToCount: step), !chunk.isEmpty else {
                throw BackupContainerError.corruptedArchive("unexpected EOF reading source asset")
            }
            hasher.update(data: chunk)
            try writer.write(contentsOf: chunk)
            written += UInt64(chunk.count)
        }

        let digest = Data(hasher.finalize())
        try writer.write(contentsOf: digest)
    }

    private static func unpackVerifiedStream(from streamURL: URL, into rootDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let canonicalRoot = rootDir.standardizedFileURL.resolvingSymlinksInPath().path

        let reader = try FileHandle(forReadingFrom: streamURL)
        defer { try? reader.close() }

        var seenPaths = Set<String>()
        var budget = ArchiveBudget()
        var sawEnd = false

        while let kindData = try reader.read(upToCount: 1), !kindData.isEmpty {
            let kind = kindData[0]
            if kind == recordKindEnd {
                sawEnd = true
                if let extra = try reader.read(upToCount: 1), !extra.isEmpty {
                    throw BackupContainerError.corruptedArchive("trailing data after archive end marker")
                }
                break
            }
            guard kind == recordKindFile else {
                throw BackupContainerError.corruptedArchive("unknown archive record kind")
            }

            guard let pathLenData = try reader.read(upToCount: 2), pathLenData.count == 2 else {
                throw BackupContainerError.corruptedArchive("truncated entry path length")
            }
            let pathLen = Int(pathLenData.readLE_UInt16(at: 0))
            guard pathLen > 0, pathLen <= 512,
                  let pathBytes = try reader.read(upToCount: pathLen), pathBytes.count == pathLen,
                  let relPath = String(data: pathBytes, encoding: .utf8) else {
                throw BackupContainerError.corruptedArchive("invalid entry path")
            }
            try validateArchivePath(relPath)
            guard seenPaths.insert(relPath).inserted else {
                throw BackupContainerError.duplicateEntryPath(relPath)
            }

            guard let lenData = try reader.read(upToCount: 8), lenData.count == 8 else {
                throw BackupContainerError.corruptedArchive("truncated entry byte length")
            }
            let byteLen = lenData.readLE_UInt64(at: 0)
            let isMetadata = relPath.hasSuffix(".json")
            try budget.accountEntry(byteLength: byteLen, isMetadata: isMetadata)

            let destURL = rootDir.appendingPathComponent(relPath)
            let destDir = destURL.deletingLastPathComponent()
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let canonicalDest = destDir.standardizedFileURL.resolvingSymlinksInPath().path
            guard canonicalDest == canonicalRoot || canonicalDest.hasPrefix(canonicalRoot + "/") else {
                throw BackupContainerError.invalidEntryPath(relPath)
            }

            fm.createFile(atPath: destURL.path, contents: nil, attributes: fileProtectionAttributes())
            let writer = try FileHandle(forWritingTo: destURL)
            defer { try? writer.close() }

            var hasher = SHA256()
            var remaining = byteLen
            while remaining > 0 {
                let step = Int(min(UInt64(streamCopyBufferBytes), remaining))
                guard let slice = try reader.read(upToCount: step), !slice.isEmpty else {
                    throw BackupContainerError.corruptedArchive("truncated entry body")
                }
                hasher.update(data: slice)
                try writer.write(contentsOf: slice)
                remaining -= UInt64(slice.count)
            }
            try writer.close()

            guard let expectedDigest = try reader.read(upToCount: 32), expectedDigest.count == 32 else {
                throw BackupContainerError.corruptedArchive("truncated entry SHA-256")
            }
            let actualDigest = Data(hasher.finalize())
            guard actualDigest == expectedDigest else {
                throw BackupContainerError.corruptedArchive("entry integrity check failed")
            }
        }

        guard sawEnd else {
            throw BackupContainerError.corruptedArchive("missing end-of-archive record")
        }
    }

    // MARK: - Authoritative Content Hashing & Deterministic Conflict UUIDs

    public static func computeDocumentContentHash(
        document: ScanDocument,
        pageFiles: [(pageID: UUID, originalURL: URL, freshOCRURL: URL?)]
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        var hasher = SHA256()
        let baseTitle: String = document.title.hasSuffix(" (Restored Copy)")
            ? String(document.title.dropLast(" (Restored Copy)".count))
            : document.title
        hasher.update(data: Data(baseTitle.utf8))
        hasher.update(data: Data(document.kind.rawValue.utf8))
        if let receipt = document.receiptInfo {
            hasher.update(data: try encoder.encode(receipt))
        }
        if let contact = document.contactInfo {
            hasher.update(data: try encoder.encode(contact))
        }

        let filesByPageID = Dictionary(uniqueKeysWithValues: pageFiles.map { ($0.pageID, ($0.originalURL, $0.freshOCRURL)) })
        for page in document.pages {
            hasher.update(data: Data(page.id.uuidString.utf8))
            hasher.update(data: Data(page.sourceKind.rawValue.utf8))
            hasher.update(data: try encoder.encode(page.edits))
            if let (origURL, ocrURL) = filesByPageID[page.id] {
                try hashFileStreaming(at: origURL, into: &hasher)
                if let ocrURL {
                    try hashFileStreaming(at: ocrURL, into: &hasher)
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hashFileStreaming(at url: URL, into hasher: inout SHA256) throws {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        while let chunk = try reader.read(upToCount: streamCopyBufferBytes), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
    }

    public static func deterministicConflictUUID(sourceDocID: UUID, contentHash: String) -> UUID {
        var input = Data("paperkeep-conflict-v1:".utf8)
        input.append(Data(sourceDocID.uuidString.utf8))
        input.append(Data(":".utf8))
        input.append(Data(contentHash.utf8))
        let digest = Array(SHA256.hash(data: input))
        var bytes: [UInt8] = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func fileProtectionAttributes() -> [FileAttributeKey: Any]? {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        return nil
        #endif
    }
}
