import Foundation

public enum OrganizationError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case folderNotFound(UUID)
    case parentFolderNotFound(UUID)
    case tagNotFound(UUID)
    case selfParentingNotAllowed
    case descendantCycleNotAllowed
    case maxFolderDepthExceeded(maxDepth: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Please enter a name."
        case .folderNotFound:
            return "That folder could not be found."
        case .parentFolderNotFound:
            return "The destination folder could not be found."
        case .tagNotFound:
            return "That tag could not be found."
        case .selfParentingNotAllowed:
            return "A folder cannot be placed inside itself."
        case .descendantCycleNotAllowed:
            return "A folder cannot be moved inside one of its own subfolders."
        case .maxFolderDepthExceeded(let maxDepth):
            return "Folders can be nested up to \(maxDepth) levels deep."
        }
    }
}

public struct FolderColorSwatch: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let hex: String

    public init(name: String, hex: String) {
        self.id = hex
        self.name = name
        self.hex = hex
    }

    public static let curated: [FolderColorSwatch] = [
        FolderColorSwatch(name: "Forest", hex: "#1D3C34"),
        FolderColorSwatch(name: "Gold", hex: "#B87822"),
        FolderColorSwatch(name: "Royal Blue", hex: "#1D4E89"),
        FolderColorSwatch(name: "Burgundy", hex: "#8B2635"),
        FolderColorSwatch(name: "Slate", hex: "#475569"),
        FolderColorSwatch(name: "Plum", hex: "#5B327A"),
    ]

    public static let icons: [(symbol: String, label: String)] = [
        ("folder.fill", "Folder"),
        ("heart.text.square.fill", "Medical"),
        ("dollarsign.circle.fill", "Bills"),
        ("house.fill", "Home"),
        ("shield.fill", "Insurance"),
        ("car.fill", "Auto"),
        ("briefcase.fill", "Work"),
        ("doc.text.fill", "Taxes"),
    ]
}

/// Hierarchical folder record stored inside the single authoritative `OrganizationCatalog`.
public struct FolderRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var parentID: UUID?
    public var iconName: String
    public var colorHex: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        parentID: UUID? = nil,
        iconName: String = "folder.fill",
        colorHex: String = "#1D3C34",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.iconName = iconName
        self.colorHex = colorHex
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Stable tag identity with normalized comparison key so renaming and backup merging remain atomic.
public struct TagRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var displayName: String
    public var comparisonKey: String
    public var colorHex: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        displayName: String,
        colorHex: String = "#1D3C34",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        let cleaned = Self.normalizedDisplayName(displayName)
        self.id = id
        self.displayName = cleaned
        self.comparisonKey = Self.canonicalComparisonKey(for: cleaned)
        self.colorHex = colorHex
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Trims outer whitespace and collapses consecutive spaces while preserving user capitalization and accents.
    public static func normalizedDisplayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(whereSeparator: \.isWhitespace)
        return parts.joined(separator: " ").precomposedStringWithCanonicalMapping
    }

    /// Stable NFC-normalized case-folded comparison key (preserves distinct accented words!).
    public static func canonicalComparisonKey(for raw: String) -> String {
        normalizedDisplayName(raw).lowercased()
    }
}

/// Single authoritative organization catalog persisted atomically in `organization.json`.
/// Guarantees that deleting a folder, reparenting child folders, and reassigning hundreds of documents
/// happen in ONE atomic file replacement — never split across hundreds of document manifests!
/// Active documents are ALWAYS independently discoverable from `DocumentRepository` even if this file is damaged.
public struct OrganizationCatalog: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maxFolderDepth = 3

    public var schemaVersion: Int
    public var revision: Int
    public var foldersByID: [UUID: FolderRecord]
    public var tagsByID: [UUID: TagRecord]
    public var documentFolderAssignments: [UUID: UUID]
    public var documentTagAssignments: [UUID: [UUID]]
    public var updatedAt: Date

    public init(
        schemaVersion: Int = OrganizationCatalog.currentSchemaVersion,
        revision: Int = 1,
        foldersByID: [UUID: FolderRecord] = [:],
        tagsByID: [UUID: TagRecord] = [:],
        documentFolderAssignments: [UUID: UUID] = [:],
        documentTagAssignments: [UUID: [UUID]] = [:],
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.foldersByID = foldersByID
        self.tagsByID = tagsByID
        self.documentFolderAssignments = documentFolderAssignments
        self.documentTagAssignments = documentTagAssignments
        self.updatedAt = updatedAt
    }

    public static let empty = OrganizationCatalog()
}

/// Narrowly scoped inverse record for undoing a folder deletion WITHOUT overwriting unrelated newer
/// folders, document assignments, tag edits, or Trash actions (M7.1 P0.2).
public struct FolderDeletionUndoRecord: Hashable, Sendable {
    public let deletedFolder: FolderRecord
    public let originalParentID: UUID?
    public let fallbackParentID: UUID?
    public let reparentedChildFolderIDs: [UUID]
    public let reassignedDocumentIDs: [UUID]

    public init(
        deletedFolder: FolderRecord,
        originalParentID: UUID?,
        fallbackParentID: UUID?,
        reparentedChildFolderIDs: [UUID],
        reassignedDocumentIDs: [UUID]
    ) {
        self.deletedFolder = deletedFolder
        self.originalParentID = originalParentID
        self.fallbackParentID = fallbackParentID
        self.reparentedChildFolderIDs = reparentedChildFolderIDs
        self.reassignedDocumentIDs = reassignedDocumentIDs
    }
}

/// Pure, cycle-proof, depth-verified graph engine for folders, tags, and safe recovery.
public enum OrganizationEngine {
    /// Root is depth 0; a top-level folder has depth 1; max supported depth is `OrganizationCatalog.maxFolderDepth` (3).
    public static func depth(of folderID: UUID, in catalog: OrganizationCatalog) -> Int {
        var current: UUID? = folderID
        var visited = Set<UUID>()
        var depth = 0
        while let id = current, let record = catalog.foldersByID[id], !visited.contains(id) {
            visited.insert(id)
            depth += 1
            current = record.parentID
        }
        return depth
    }

    /// Height of the subtree rooted at `folderID` (a leaf folder has height 1; parent of a leaf has height 2).
    public static func subtreeHeight(of folderID: UUID, in catalog: OrganizationCatalog) -> Int {
        var visited = Set<UUID>()
        return computeSubtreeHeight(folderID, in: catalog, visited: &visited)
    }

    private static func computeSubtreeHeight(
        _ folderID: UUID,
        in catalog: OrganizationCatalog,
        visited: inout Set<UUID>
    ) -> Int {
        guard catalog.foldersByID[folderID] != nil, !visited.contains(folderID) else { return 0 }
        visited.insert(folderID)
        let children = catalog.foldersByID.values.filter { $0.parentID == folderID }
        var maxChild = 0
        for child in children {
            maxChild = max(maxChild, computeSubtreeHeight(child.id, in: catalog, visited: &visited))
        }
        return 1 + maxChild
    }

    /// True if `candidateDescendantID` is equal to `ancestorID` or sits anywhere underneath it.
    public static func isDescendant(
        _ candidateDescendantID: UUID,
        of ancestorID: UUID,
        in catalog: OrganizationCatalog
    ) -> Bool {
        var current: UUID? = candidateDescendantID
        var visited = Set<UUID>()
        while let id = current, !visited.contains(id) {
            if id == ancestorID { return true }
            visited.insert(id)
            current = catalog.foldersByID[id]?.parentID
        }
        return false
    }

    /// Ordered breadcrumb path from top-level folder down to `folderID` (cycle-safe).
    public static func breadcrumbPath(to folderID: UUID, in catalog: OrganizationCatalog) -> [FolderRecord] {
        var chain: [FolderRecord] = []
        var current: UUID? = folderID
        var visited = Set<UUID>()
        while let id = current, let record = catalog.foldersByID[id], !visited.contains(id) {
            visited.insert(id)
            chain.append(record)
            current = record.parentID
        }
        return chain.reversed()
    }

    /// Direct child folders of `parentID` (nil = top-level folders), sorted cleanly by localized name.
    public static func childFolders(of parentID: UUID?, in catalog: OrganizationCatalog) -> [FolderRecord] {
        catalog.foldersByID.values
            .filter { $0.parentID == parentID }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// All folder IDs inside a folder's subtree (including `folderID` itself), cycle-safe.
    public static func descendantFolderIDs(including folderID: UUID, in catalog: OrganizationCatalog) -> Set<UUID> {
        var result = Set<UUID>()
        var queue = [folderID]
        while let curr = queue.popLast() {
            guard catalog.foldersByID[curr] != nil, !result.contains(curr) else { continue }
            result.insert(curr)
            for child in catalog.foldersByID.values where child.parentID == curr {
                queue.append(child.id)
            }
        }
        return result
    }

    /// All tags sorted cleanly by localized display name.
    public static func allTags(in catalog: OrganizationCatalog) -> [TagRecord] {
        catalog.tagsByID.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// Tags assigned to a specific document (only returning valid existing tags).
    public static func tags(forDocument docID: UUID, in catalog: OrganizationCatalog) -> [TagRecord] {
        let ids = catalog.documentTagAssignments[docID] ?? []
        return ids.compactMap { catalog.tagsByID[$0] }
    }

    /// Resolved folder assigned to a document, or `nil` if unfiled or pointing to a deleted folder.
    public static func folder(forDocument docID: UUID, in catalog: OrganizationCatalog) -> FolderRecord? {
        guard let fid = catalog.documentFolderAssignments[docID] else { return nil }
        return catalog.foldersByID[fid]
    }

    // MARK: - Folder Mutations

    @discardableResult
    public static func createFolder(
        name: String,
        parentID: UUID? = nil,
        iconName: String = "folder.fill",
        colorHex: String = "#1D3C34",
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws -> FolderRecord {
        let cleaned = TagRecord.normalizedDisplayName(name)
        guard !cleaned.isEmpty else { throw OrganizationError.emptyName }
        if let parentID {
            guard catalog.foldersByID[parentID] != nil else {
                throw OrganizationError.parentFolderNotFound(parentID)
            }
            let destDepth = depth(of: parentID, in: catalog)
            if destDepth + 1 > OrganizationCatalog.maxFolderDepth {
                throw OrganizationError.maxFolderDepthExceeded(maxDepth: OrganizationCatalog.maxFolderDepth)
            }
        }
        let folder = FolderRecord(
            name: cleaned,
            parentID: parentID,
            iconName: iconName,
            colorHex: colorHex,
            createdAt: now,
            updatedAt: now
        )
        catalog.foldersByID[folder.id] = folder
        bump(&catalog, now: now)
        return folder
    }

    public static func renameFolder(
        id: UUID,
        newName: String,
        iconName: String? = nil,
        colorHex: String? = nil,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws {
        guard var folder = catalog.foldersByID[id] else { throw OrganizationError.folderNotFound(id) }
        let cleaned = TagRecord.normalizedDisplayName(newName)
        guard !cleaned.isEmpty else { throw OrganizationError.emptyName }
        folder.name = cleaned
        if let iconName { folder.iconName = iconName }
        if let colorHex { folder.colorHex = colorHex }
        folder.updatedAt = now
        catalog.foldersByID[id] = folder
        bump(&catalog, now: now)
    }

    /// Move `folderID` under `newParentID` (`nil` = Root), validating cycles AND full subtree depth!
    public static func moveFolder(
        id: UUID,
        toParentID newParentID: UUID?,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws {
        guard var folder = catalog.foldersByID[id] else { throw OrganizationError.folderNotFound(id) }
        if let newParentID {
            if newParentID == id { throw OrganizationError.selfParentingNotAllowed }
            guard catalog.foldersByID[newParentID] != nil else {
                throw OrganizationError.parentFolderNotFound(newParentID)
            }
            if isDescendant(newParentID, of: id, in: catalog) {
                throw OrganizationError.descendantCycleNotAllowed
            }
            let destDepth = depth(of: newParentID, in: catalog)
            let movedHeight = subtreeHeight(of: id, in: catalog)
            if destDepth + movedHeight > OrganizationCatalog.maxFolderDepth {
                throw OrganizationError.maxFolderDepthExceeded(maxDepth: OrganizationCatalog.maxFolderDepth)
            }
        }
        folder.parentID = newParentID
        folder.updatedAt = now
        catalog.foldersByID[id] = folder
        bump(&catalog, now: now)
    }

    /// Delete a folder safely in ONE atomic catalog mutation, returning a scoped inverse record for safe Undo:
    /// - NEVER deletes any documents!
    /// - Reparents all direct child folders AND all assigned documents up to the deleted folder's parent (or root/All Scans).
    @discardableResult
    public static func deleteFolderWithUndo(
        id: UUID,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws -> FolderDeletionUndoRecord {
        guard let target = catalog.foldersByID.removeValue(forKey: id) else {
            throw OrganizationError.folderNotFound(id)
        }
        let fallbackParentID = target.parentID.flatMap { catalog.foldersByID[$0] != nil ? $0 : nil }

        // Reparent direct children cleanly
        var reparentedChildren: [UUID] = []
        for (childID, var child) in catalog.foldersByID where child.parentID == id {
            child.parentID = fallbackParentID
            child.updatedAt = now
            catalog.foldersByID[childID] = child
            reparentedChildren.append(childID)
        }

        // Reassign documents from deleted folder to parent folder (or root/unfiled if top-level)
        var reassignedDocs: [UUID] = []
        for (docID, assignedFolderID) in catalog.documentFolderAssignments where assignedFolderID == id {
            if let fallbackParentID {
                catalog.documentFolderAssignments[docID] = fallbackParentID
            } else {
                catalog.documentFolderAssignments.removeValue(forKey: docID)
            }
            reassignedDocs.append(docID)
        }

        bump(&catalog, now: now)
        return FolderDeletionUndoRecord(
            deletedFolder: target,
            originalParentID: target.parentID,
            fallbackParentID: fallbackParentID,
            reparentedChildFolderIDs: reparentedChildren,
            reassignedDocumentIDs: reassignedDocs
        )
    }

    public static func deleteFolder(
        id: UUID,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws {
        _ = try deleteFolderWithUndo(id: id, in: &catalog, now: now)
    }

    /// Scoped Undo of a prior folder deletion (M7.1 P0.2):
    /// - Restores the folder (at its original parent if still valid & depth-safe, else at root).
    /// - Reattaches ONLY child folders still sitting at `fallbackParentID` (preserving later explicit user moves!).
    /// - Reassigns ONLY currently-active (non-trashed!) documents still sitting at `fallbackParentID`
    ///   (preserving subsequent moves, newly created documents, tag edits, and Trash actions!).
    public static func undoFolderDeletion(
        _ record: FolderDeletionUndoRecord,
        activeDocumentIDs: Set<UUID>,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) {
        var restored = record.deletedFolder
        if let origParent = record.originalParentID,
           catalog.foldersByID[origParent] != nil,
           depth(of: origParent, in: catalog) + 1 <= OrganizationCatalog.maxFolderDepth {
            restored.parentID = origParent
        } else {
            restored.parentID = nil
        }
        restored.updatedAt = now
        catalog.foldersByID[restored.id] = restored

        let restoredDepth = depth(of: restored.id, in: catalog)
        for childID in record.reparentedChildFolderIDs {
            guard var child = catalog.foldersByID[childID],
                  child.parentID == record.fallbackParentID,
                  !isDescendant(restored.id, of: childID, in: catalog) else {
                continue
            }
            let childHeight = subtreeHeight(of: childID, in: catalog)
            if restoredDepth + childHeight <= OrganizationCatalog.maxFolderDepth {
                child.parentID = restored.id
                child.updatedAt = now
                catalog.foldersByID[childID] = child
            }
        }

        for docID in record.reassignedDocumentIDs where activeDocumentIDs.contains(docID) {
            // Only restore membership if the user hasn't explicitly moved this document elsewhere since deletion!
            if catalog.documentFolderAssignments[docID] == record.fallbackParentID {
                catalog.documentFolderAssignments[docID] = restored.id
            }
        }

        bump(&catalog, now: now)
    }

    // MARK: - Document Folder & Tag Assignments

    public static func assignDocument(
        _ docID: UUID,
        toFolder folderID: UUID?,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws {
        if let folderID {
            guard catalog.foldersByID[folderID] != nil else {
                throw OrganizationError.folderNotFound(folderID)
            }
            catalog.documentFolderAssignments[docID] = folderID
        } else {
            catalog.documentFolderAssignments.removeValue(forKey: docID)
        }
        bump(&catalog, now: now)
    }

    @discardableResult
    public static func createOrFindTag(
        name: String,
        colorHex: String = "#1D3C34",
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws -> TagRecord {
        let cleaned = TagRecord.normalizedDisplayName(name)
        guard !cleaned.isEmpty else { throw OrganizationError.emptyName }
        let key = TagRecord.canonicalComparisonKey(for: cleaned)
        if let existing = catalog.tagsByID.values.first(where: { $0.comparisonKey == key }) {
            return existing
        }
        let record = TagRecord(displayName: cleaned, colorHex: colorHex, createdAt: now, updatedAt: now)
        catalog.tagsByID[record.id] = record
        bump(&catalog, now: now)
        return record
    }

    /// Rename a tag atomically. If `newName` matches an existing tag's comparison key,
    /// cleanly merges all document assignments into that existing tag!
    @discardableResult
    public static func renameTag(
        id: UUID,
        newName: String,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws -> TagRecord {
        guard var tag = catalog.tagsByID[id] else { throw OrganizationError.tagNotFound(id) }
        let cleaned = TagRecord.normalizedDisplayName(newName)
        guard !cleaned.isEmpty else { throw OrganizationError.emptyName }
        let nextKey = TagRecord.canonicalComparisonKey(for: cleaned)

        if let mergeTarget = catalog.tagsByID.values.first(where: { $0.id != id && $0.comparisonKey == nextKey }) {
            // Merge `id` into `mergeTarget.id` across every document assignment!
            for (docID, tagIDs) in catalog.documentTagAssignments where tagIDs.contains(id) {
                var updated = tagIDs.filter { $0 != id }
                if !updated.contains(mergeTarget.id) {
                    updated.append(mergeTarget.id)
                }
                catalog.documentTagAssignments[docID] = updated
            }
            catalog.tagsByID.removeValue(forKey: id)
            bump(&catalog, now: now)
            return mergeTarget
        } else {
            tag.displayName = cleaned
            tag.comparisonKey = nextKey
            tag.updatedAt = now
            catalog.tagsByID[id] = tag
            bump(&catalog, now: now)
            return tag
        }
    }

    public static func deleteTag(
        id: UUID,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws {
        guard catalog.tagsByID.removeValue(forKey: id) != nil else {
            throw OrganizationError.tagNotFound(id)
        }
        for (docID, tagIDs) in catalog.documentTagAssignments {
            let filtered = tagIDs.filter { $0 != id }
            if filtered.isEmpty {
                catalog.documentTagAssignments.removeValue(forKey: docID)
            } else if filtered.count != tagIDs.count {
                catalog.documentTagAssignments[docID] = filtered
            }
        }
        bump(&catalog, now: now)
    }

    public static func setTags(
        _ tagIDs: [UUID],
        forDocument docID: UUID,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) {
        var uniqueValid: [UUID] = []
        var seen = Set<UUID>()
        for tid in tagIDs where catalog.tagsByID[tid] != nil && !seen.contains(tid) {
            seen.insert(tid)
            uniqueValid.append(tid)
        }
        if uniqueValid.isEmpty {
            catalog.documentTagAssignments.removeValue(forKey: docID)
        } else {
            catalog.documentTagAssignments[docID] = uniqueValid
        }
        bump(&catalog, now: now)
    }

    public static func toggleTag(
        _ tagID: UUID,
        forDocument docID: UUID,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) throws {
        guard catalog.tagsByID[tagID] != nil else { throw OrganizationError.tagNotFound(tagID) }
        var current = catalog.documentTagAssignments[docID] ?? []
        if let idx = current.firstIndex(of: tagID) {
            current.remove(at: idx)
        } else {
            current.append(tagID)
        }
        setTags(current, forDocument: docID, in: &catalog, now: now)
    }

    /// Remove references to a permanently purged document.
    public static func purgeDocumentReferences(
        docID: UUID,
        in catalog: inout OrganizationCatalog,
        now: Date = Date()
    ) {
        let removedFolder = catalog.documentFolderAssignments.removeValue(forKey: docID) != nil
        let removedTags = catalog.documentTagAssignments.removeValue(forKey: docID) != nil
        if removedFolder || removedTags {
            bump(&catalog, now: now)
        }
    }

    // MARK: - Defensive Reconciliation & Graph Healing

    /// Reconciles any imported or damaged catalog:
    /// - Breaks cycles & missing-parent references by lifting affected folders safely to root.
    /// - Clamps depth > maxFolderDepth by lifting deep folders safely to root.
    /// - Drops dangling folder/tag assignments so documents stay visible in All Scans (never hidden!).
    public static func reconciled(_ input: OrganizationCatalog) -> OrganizationCatalog {
        var catalog = input

        // 1. Repair missing parents & self-parents
        for (id, var folder) in catalog.foldersByID {
            if let pid = folder.parentID {
                if pid == id || catalog.foldersByID[pid] == nil {
                    folder.parentID = nil
                    catalog.foldersByID[id] = folder
                }
            }
        }

        // 2. Break any cycles cleanly by lifting the closing node to root
        for id in catalog.foldersByID.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            var current: UUID? = id
            var visited = Set<UUID>()
            while let curr = current, let rec = catalog.foldersByID[curr] {
                visited.insert(curr)
                if let pid = rec.parentID, visited.contains(pid) {
                    var fixed = rec
                    fixed.parentID = nil
                    catalog.foldersByID[curr] = fixed
                    break
                }
                current = rec.parentID
            }
        }

        // 3. Enforce max depth if tampered/imported beyond supported depth
        for id in catalog.foldersByID.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            if depth(of: id, in: catalog) > OrganizationCatalog.maxFolderDepth,
               var folder = catalog.foldersByID[id] {
                folder.parentID = nil
                catalog.foldersByID[id] = folder
            }
        }

        // 4. Clean dangling folder & tag references
        catalog.documentFolderAssignments = catalog.documentFolderAssignments.filter { _, fid in
            catalog.foldersByID[fid] != nil
        }

        var cleanedTagMap: [UUID: [UUID]] = [:]
        for (docID, tids) in catalog.documentTagAssignments {
            var seen = Set<UUID>()
            let valid = tids.filter { catalog.tagsByID[$0] != nil && seen.insert($0).inserted }
            if !valid.isEmpty {
                cleanedTagMap[docID] = valid
            }
        }
        catalog.documentTagAssignments = cleanedTagMap

        return catalog
    }

    private static func bump(_ catalog: inout OrganizationCatalog, now: Date) {
        catalog.revision += 1
        catalog.updatedAt = now
    }
}
