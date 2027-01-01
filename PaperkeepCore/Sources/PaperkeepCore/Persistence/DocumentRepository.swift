import Foundation

public enum RepositoryError: Error, LocalizedError, Sendable {
    case documentNotFound(UUID)
    case pageNotFound(UUID)
    case invalidImagePayload
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .documentNotFound: return "That scan could not be found."
        case .pageNotFound: return "That page could not be found."
        case .invalidImagePayload: return "The image data could not be saved."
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

/// Crash-safe, file-backed document repository.
/// Guarantees every committed page survives app termination, OCR failure, or export failure.
public actor DocumentRepository {
    public let rootURL: URL
    public let documentsURL: URL
    public let exportsURL: URL
    private let fm = FileManager.default
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
        self.documentsURL = rootURL.appendingPathComponent("Documents", isDirectory: true)
        self.exportsURL = rootURL.appendingPathComponent("Exports", isDirectory: true)
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601

        try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: exportsURL, withIntermediateDirectories: true)
    }

    // MARK: - Paths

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

    public nonisolated func ocrFileURL(docID: UUID, pageID: UUID) -> URL {
        pageDirectory(docID: docID, pageID: pageID).appendingPathComponent("ocr.json")
    }

    // MARK: - Atomic Persistence

    private func writeAtomic(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: [.atomic])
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

    /// List active (non-trashed) or trashed documents ordered by most recently updated.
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

    /// Commit original image bytes to disk FIRST before updating manifest — crash-safe page durability!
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
        let filename = "original.\(fileExtension)"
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

    public func saveProcessedAssets(
        docID: UUID,
        pageID: UUID,
        processedData: Data,
        thumbnailData: Data?,
        pixelWidth: Int,
        pixelHeight: Int
    ) throws -> ScanDocument {
        var doc = try loadDocument(id: docID)
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else {
            throw RepositoryError.pageNotFound(pageID)
        }
        let dir = pageDirectory(docID: docID, pageID: pageID)
        try writeAtomic(processedData, to: dir.appendingPathComponent("processed.jpg"))
        doc.pages[idx].processedFilename = "processed.jpg"
        doc.pages[idx].pixelWidth = pixelWidth
        doc.pages[idx].pixelHeight = pixelHeight
        if let thumb = thumbnailData {
            try writeAtomic(thumb, to: dir.appendingPathComponent("thumbnail.jpg"))
            doc.pages[idx].thumbnailFilename = "thumbnail.jpg"
        }
        doc.updatedAt = Date()
        try saveManifest(doc)
        return doc
    }

    public func saveOCRRecord(docID: UUID, pageID: UUID, record: OCRPageRecord) throws -> ScanDocument {
        var doc = try loadDocument(id: docID)
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else {
            throw RepositoryError.pageNotFound(pageID)
        }
        let data = try encoder.encode(record)
        try writeAtomic(data, to: ocrFileURL(docID: docID, pageID: pageID))
        // Only mark OCR current if its processingRevision still matches the page's active edits!
        if record.processingRevision == doc.pages[idx].edits.processingRevision {
            doc.pages[idx].ocrRevision = record.processingRevision
        }
        doc.updatedAt = Date()
        try saveManifest(doc)
        return doc
    }

    public func loadOCRRecord(docID: UUID, pageID: UUID) -> OCRPageRecord? {
        let url = ocrFileURL(docID: docID, pageID: pageID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(OCRPageRecord.self, from: data)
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
            try fm.removeItem(at: dir)
        }
    }

    // MARK: - Startup Crash Recovery

    /// Cleans interrupted `.tmp` files, salvages committed page directories whose manifest write
    /// crashed mid-session, and purges Trash items older than `trashRetentionDays` (default 30).
    public func recoverInterruptedWrites(now: Date = Date(), trashRetentionDays: Int = 30) throws -> RecoveryReport {
        var report = RecoveryReport()
        guard let docDirs = try? fm.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil) else {
            return report
        }

        let cutoff = now.addingTimeInterval(-Double(trashRetentionDays) * 86_400.0)

        for dir in docDirs {
            // 1. Clean any leftover temp files inside document directory tree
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
                // Manifest was lost/corrupted while pages exist on disk -> salvage into recovered document!
                doc = ScanDocument(id: docUUID, title: "Recovered Scan", createdAt: now, updatedAt: now)
            } else {
                continue
            }

            // 2. Purge expired trash older than 30 days
            if let trashedAt = doc.trashedAt, trashedAt < cutoff {
                try? fm.removeItem(at: dir)
                report.purgedExpiredTrashCount += 1
                continue
            }

            // 3. Salvage any orphaned committed page directories not yet listed in manifest.json
            let knownIDs = Set(doc.pages.map(\.id))
            var modified = false
            for pDir in pageSubdirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let pid = UUID(uuidString: pDir.lastPathComponent), !knownIDs.contains(pid) else { continue }
                let candidates = ["original.heic", "original.jpg", "original.png", "original.pdf"]
                if let found = candidates.first(where: { fm.fileExists(atPath: pDir.appendingPathComponent($0).path) }) {
                    let salvaged = ScannedPage(id: pid, originalFilename: found)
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
