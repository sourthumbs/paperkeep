import Foundation

public enum RepositoryError: Error, LocalizedError, Sendable {
    case documentNotFound(UUID)
    case pageNotFound(UUID)
    case invalidImagePayload
    case staleRevisionIgnored
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .documentNotFound: return "That scan could not be found."
        case .pageNotFound: return "That page could not be found."
        case .invalidImagePayload: return "The image data could not be saved."
        case .staleRevisionIgnored: return "The page was edited before background work finished."
        case .ioFailure(let msg): return "Storage error: \(msg)"
        }
    }
}

public struct RecoveryReport: Equatable, Sendable {
    public var salvagedPageCount: Int
    public var removedTempFiles: Int
    public var purgedExpiredTrashCount: Int

    public init(salvagedPageCount: Int = 0, removedTempFiles: Int = 0, purgedExpiredTrashCount: Int = 0) {
        self.salvagedPageCount = salvagedPageCount
        self.removedTempFiles = removedTempFiles
        self.purgedExpiredTrashCount = purgedExpiredTrashCount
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

    private func isPathPinned(_ path: String) -> Bool {
        activeLeasePaths.values.contains { $0.contains(path) }
    }

    private func scheduleRemoveIfUnpinned(_ url: URL) {
        let cp = canonicalPath(url)
        if isPathPinned(cp) {
            deferredDeletePaths.insert(cp)
        } else {
            try? fm.removeItem(atPath: cp)
        }
    }

    private func flushDeferredDeletes() {
        var remaining = Set<String>()
        for path in deferredDeletePaths {
            if isPathPinned(path) {
                remaining.insert(path)
            } else {
                try? fm.removeItem(atPath: path)
            }
        }
        deferredDeletePaths = remaining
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
        let data = try encoder.encode(doc)
        try writeAtomic(data, to: manifestURL(for: doc.id))
    }

    public func createDocument(title: String = "New Scan", kind: DocumentKind = .document) throws -> ScanDocument {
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

    /// Commit revision-addressed processed JPEG & thumbnail ONLY if page still exists at `expectedRevision` (P0.1).
    @discardableResult
    public func saveProcessedAssets(
        docID: UUID,
        pageID: UUID,
        expectedRevision: Int,
        processedData: Data,
        thumbnailData: Data?,
        pixelWidth: Int,
        pixelHeight: Int
    ) throws -> (document: ScanDocument, committed: Bool) {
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
        try saveManifest(doc)
        if let oldProc, oldProc.lastPathComponent != procName {
            scheduleRemoveIfUnpinned(oldProc)
        }
        return (doc, true)
    }

    /// Revision-checked async OCR commit (P0.1): discards stale OCR if page was cropped, retaken, or deleted!
    @discardableResult
    public func saveOCRRecord(docID: UUID, pageID: UUID, record: OCRPageRecord) throws -> (document: ScanDocument, committed: Bool) {
        var doc = try loadDocument(id: docID)
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else {
            // Page was deleted while OCR was in flight -> silently discard stale result!
            return (doc, false)
        }
        guard record.processingRevision == doc.pages[idx].edits.processingRevision else {
            // Page was cropped/rotated/retaken while OCR was in flight -> discard stale OCR!
            return (doc, false)
        }
        let data = try encoder.encode(record)
        let dest = ocrFileURL(docID: docID, pageID: pageID, revision: record.processingRevision)
        try writeAtomic(data, to: dest)
        doc.pages[idx].ocrRevision = record.processingRevision
        doc.updatedAt = Date()
        try saveManifest(doc)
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

    // MARK: - 30-Day Recoverable Trash Archive

    public func moveDocumentToTrash(id: UUID, now: Date = Date()) throws -> ScanDocument {
        var doc = try loadDocument(id: id)
        doc.trashedAt = now
        doc.updatedAt = now
        try saveManifest(doc)
        return doc
    }

    public func restoreDocumentFromTrash(id: UUID, now: Date = Date()) throws -> ScanDocument {
        var doc = try loadDocument(id: id)
        doc.trashedAt = nil
        doc.updatedAt = now
        try saveManifest(doc)
        return doc
    }

    public func permanentlyDeleteDocument(id: UUID) throws {
        let dir = documentDirectory(for: id)
        if fm.fileExists(atPath: dir.path) {
            // M8.1 P1.1: Respect active export/backup leases — defer deletion if any path inside `dir` is pinned!
            let dirPath = canonicalPath(dir)
            let pinnedInside = activeLeasePaths.values.contains { set in
                set.contains { $0 == dirPath || $0.hasPrefix(dirPath + "/") }
            }
            if pinnedInside {
                deferredDeletePaths.insert(dirPath)
            } else {
                try fm.removeItem(at: dir)
            }
        }
        var catalog = loadOrganizationCatalog()
        let beforeRev = catalog.revision
        OrganizationEngine.purgeDocumentReferences(docID: id, in: &catalog)
        if catalog.revision != beforeRev {
            try? saveOrganizationCatalog(catalog)
        }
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

    public func recoverInterruptedWrites(now: Date = Date(), trashRetentionDays: Int = 30) throws -> RecoveryReport {
        var report = RecoveryReport()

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
