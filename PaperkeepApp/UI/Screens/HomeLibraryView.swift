import PaperkeepCore
import PhotosUI
import SwiftUI
import UIKit

/// Screen 1 — Paperkeep Home.
/// Built around the purest Apple calm:
/// - Single giant high-contrast "Scan" button (no mode picker clutter on Home!)
/// - Clear "Import Photo or PDF" action
/// - Single-column 64pt+ "Recent Scans" list with swipe-to-delete OFF by default
/// - Scales effortlessly through AX5 Accessibility Dynamic Type
public struct HomeLibraryView: View {
    @Bindable public var store: PaperkeepStore

    private struct ActiveCameraSession: Identifiable {
        let id = UUID()
        let documentID: UUID
    }

    private enum FolderScope: Equatable {
        case allScans
        case unfiled
        case folder(UUID)
    }

    @State private var navigationPath: [UUID] = []
    @State private var activeCameraSession: ActiveCameraSession?
    @State private var folderScope: FolderScope = .allScans
    @State private var selectedTagFilterIDs: Set<UUID> = []
    @State private var isSelectingScans = false
    @State private var selectedScanIDs: Set<UUID> = []
    @State private var frozenDeleteCandidateIDs: [UUID]?
    @State private var showingFolderManager = false
    @State private var showingTagFilter = false
    @State private var showingNewSubfolderSheet = false
    @State private var documentPendingFolderPicker: ScanDocument?
    @State private var documentPendingTags: ScanDocument?
    @State private var showingImportDialog = false
    @State private var showingPhotoPicker = false
    @State private var showingFilePicker = false
    @State private var showingSettings = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var searchQuery = ""
    @State private var documentPendingRename: ScanDocument?
    @State private var renameDraft = ""
    @State private var isImporting = false
    @State private var didApplyLaunchDestination = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(store: PaperkeepStore) {
        self.store = store
    }

    private var activeFolder: FolderRecord? {
        if case .folder(let id) = folderScope {
            return store.organization.foldersByID[id]
        }
        return nil
    }

    private var filteredDocuments: [ScanDocument] {
        var result = store.documents

        // 1. Folder scope filter (All Scans ALWAYS returns every active document!)
        switch folderScope {
        case .allScans:
            break
        case .unfiled:
            result = result.filter { store.folder(for: $0.id) == nil }
        case .folder(let fid):
            if store.organization.foldersByID[fid] != nil {
                let validIDs = OrganizationEngine.descendantFolderIDs(including: fid, in: store.organization)
                result = result.filter { doc in
                    guard let assigned = store.organization.documentFolderAssignments[doc.id] else { return false }
                    return validIDs.contains(assigned)
                }
            }
        }

        // 2. Active tag filters (AND across selected tags)
        let validSelectedTags = selectedTagFilterIDs.filter { store.organization.tagsByID[$0] != nil }
        if !validSelectedTags.isEmpty {
            result = result.filter { doc in
                let docTags = Set(store.tags(for: doc.id).map(\.id))
                return validSelectedTags.isSubset(of: docTags)
            }
        }

        // 3. Search text across title, kind, receipt, contact, folder name, and tag names
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return result }
        return result.filter { doc in
            if doc.title.lowercased().contains(q) { return true }
            if doc.kind.plainEnglishLabel.lowercased().contains(q) { return true }
            if let merchant = doc.receiptInfo?.merchant, merchant.lowercased().contains(q) { return true }
            if let total = doc.receiptInfo?.totalAmount, total.lowercased().contains(q) { return true }
            if let name = doc.contactInfo?.fullName, name.lowercased().contains(q) { return true }
            if let folder = store.folder(for: doc.id), folder.name.lowercased().contains(q) { return true }
            if store.tags(for: doc.id).contains(where: { $0.displayName.lowercased().contains(q) }) { return true }
            return false
        }
    }

    public var body: some View {
        NavigationStack(path: $navigationPath) {
            ZStack(alignment: .bottom) {
                PaperkeepTheme.canvas
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        headerBar
                        if !isSelectingScans {
                            giantScanHeroButton
                            importActionRow
                            folderNavigationStrip
                        }
                        recentScansSection
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, isSelectingScans ? 110 : 36)
                }

                if isSelectingScans {
                    selectionBottomActionBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if let banner = store.bannerMessage {
                    let undoTitle: String? = (store.bannerUndoOrganizationAction && store.canUndoOrganization)
                        || (store.bannerUndoTrashAction && store.canUndoTrashBatch) ? "Undo" : nil
                    CalmToastBanner(
                        message: banner,
                        actionTitle: undoTitle,
                        onAction: {
                            Task {
                                if store.bannerUndoTrashAction && store.canUndoTrashBatch {
                                    await store.undoLastTrashBatch()
                                } else if store.bannerUndoOrganizationAction && store.canUndoOrganization {
                                    await store.undoOrganization()
                                }
                            }
                        }
                    )
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(PaperkeepTheme.sheetCalmAnimation(reduceMotion: reduceMotion), value: store.bannerMessage)
            .navigationBarHidden(true)
            .navigationDestination(for: UUID.self) { docID in
                DocumentReviewView(store: store, documentID: docID)
            }
            #if DEBUG
            .onChange(of: store.documents.count) { _, count in
                applyDebugLaunchDestinationIfNeeded(docCount: count)
            }
            .task {
                applyDebugLaunchDestinationIfNeeded(docCount: store.documents.count)
            }
            #endif
        }
        .fullScreenCover(item: $activeCameraSession) { session in
            CameraScanView(
                store: store,
                documentID: session.documentID,
                onFinished: { finishedDocID in
                    activeCameraSession = nil
                    if let doc = store.document(id: finishedDocID), !doc.pages.isEmpty {
                        navigationPath = [finishedDocID]
                    } else {
                        // User cancelled before scanning any page -> silently clean empty draft!
                        Task { await store.permanentlyDelete(docID: finishedDocID) }
                    }
                }
            )
        }
        .confirmationDialog("Import Photo or PDF", isPresented: $showingImportDialog, titleVisibility: .visible) {
            Button("Choose from Photos") {
                showingPhotoPicker = true
            }
            Button("Choose a File or PDF") {
                showingFilePicker = true
            }
            Button("Cancel", role: .cancel) {}
        }
        .photosPicker(
            isPresented: $showingPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 25,
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await handlePickedPhotos(items) }
        }
        .sheet(isPresented: $showingFilePicker) {
            NativeDocumentPicker(
                onPickedURLs: { urls in
                    showingFilePicker = false
                    guard !urls.isEmpty else { return }
                    Task { await handlePickedFiles(urls) }
                },
                onCancel: {
                    showingFilePicker = false
                }
            )
        }
        .sheet(isPresented: $showingSettings) {
            SettingsTrashView(store: store)
        }
        .sheet(isPresented: $showingFolderManager) {
            FolderManagerSheet(
                store: store,
                onSelectFolder: { fid in
                    folderScope = fid.map { .folder($0) } ?? .allScans
                },
                onSelectUnfiled: {
                    folderScope = .unfiled
                },
                onDismiss: { showingFolderManager = false }
            )
        }
        .sheet(isPresented: $showingTagFilter) {
            TagFilterSheet(store: store, selectedTagIDs: $selectedTagFilterIDs) {
                showingTagFilter = false
            }
        }
        .sheet(isPresented: $showingNewSubfolderSheet) {
            let parent = activeFolder
            FolderEditorSheet(
                title: parent == nil ? "New Folder" : "New Subfolder",
                parentFolderName: parent?.name,
                onSave: { name, icon, hex in
                    showingNewSubfolderSheet = false
                    Task {
                        if let created = try? await store.createFolder(name: name, parentID: parent?.id, iconName: icon, colorHex: hex) {
                            folderScope = .folder(created.id)
                        }
                    }
                },
                onCancel: { showingNewSubfolderSheet = false }
            )
        }
        .sheet(item: $documentPendingFolderPicker) { doc in
            DocumentFolderPickerSheet(store: store, documentID: doc.id) {
                documentPendingFolderPicker = nil
            }
        }
        .sheet(item: $documentPendingTags) { doc in
            DocumentTagsSheet(store: store, documentID: doc.id) {
                documentPendingTags = nil
            }
        }
        .onChange(of: store.organization.revision) { _, _ in
            // If current folder was deleted, return cleanly to All Scans and cancel selection so scope never silently widens!
            if case .folder(let id) = folderScope, store.organization.foldersByID[id] == nil {
                folderScope = .allScans
                exitSelectionMode()
            }
            selectedTagFilterIDs = selectedTagFilterIDs.filter { store.organization.tagsByID[$0] != nil }
        }
        .onChange(of: store.documents.count) { _, _ in
            // Keep selected IDs strictly bounded to currently visible filtered documents
            let visibleIDs = Set(filteredDocuments.map(\.id))
            selectedScanIDs = selectedScanIDs.intersection(visibleIDs)
            if isSelectingScans && filteredDocuments.isEmpty {
                exitSelectionMode()
            }
        }
        .confirmationDialog(
            "Move \(frozenDeleteCandidateIDs?.count ?? 0) Scan\((frozenDeleteCandidateIDs?.count ?? 0) == 1 ? "" : "s") to Trash?",
            isPresented: Binding(
                get: { frozenDeleteCandidateIDs != nil },
                set: { if !$0 { frozenDeleteCandidateIDs = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Move \(frozenDeleteCandidateIDs?.count ?? 0) Scan\((frozenDeleteCandidateIDs?.count ?? 0) == 1 ? "" : "s") to Trash", role: .destructive) {
                if let idsToTrash = frozenDeleteCandidateIDs {
                    frozenDeleteCandidateIDs = nil
                    exitSelectionMode()
                    Task { _ = await store.moveDocumentsToTrash(ids: idsToTrash) }
                }
            }
            Button("Cancel", role: .cancel) {
                frozenDeleteCandidateIDs = nil
            }
        } message: {
            if let folder = activeFolder, !store.childFolders(of: folder.id).isEmpty {
                Text("Includes scans in subfolders of “\(folder.name)”. You can restore them from Trash Archive in Settings for 30 days.")
            } else {
                Text("You can restore them from Trash Archive in Settings for 30 days.")
            }
        }
        .alert("Rename Scan", isPresented: Binding(
            get: { documentPendingRename != nil },
            set: { if !$0 { documentPendingRename = nil } }
        )) {
            TextField("Document name", text: $renameDraft)
            Button("Save") {
                if let doc = documentPendingRename {
                    let next = renameDraft
                    Task { await store.renameDocument(docID: doc.id, newTitle: next) }
                }
                documentPendingRename = nil
            }
            Button("Cancel", role: .cancel) {
                documentPendingRename = nil
            }
        }
        .alert("Something Went Wrong", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.clearError() } }
        )) {
            Button("OK", role: .cancel) { store.clearError() }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Paperkeep")
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .accessibilityAddTraits(.isHeader)
                Text("Private on-device scanner")
                    .font(.subheadline)
                    .foregroundStyle(PaperkeepTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                showingSettings = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                        .frame(width: 52, height: 52)
                        .background(
                            Circle()
                                .fill(PaperkeepTheme.surface)
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                        )

                    if !store.trashedDocuments.isEmpty {
                        Circle()
                            .fill(PaperkeepTheme.warmGold)
                            .frame(width: 11, height: 11)
                            .offset(x: -2, y: 2)
                    }
                }
            }
            .buttonStyle(PaperkeepTactileButtonStyle())
            .accessibilityLabel("Settings and Trash")
        }
        .padding(.top, 4)
    }

    // MARK: - Single Giant Calm "Scan" Hero Button (Adaptive for AX5!)

    private var giantScanHeroButton: some View {
        Button {
            startNewScanSession()
        } label: {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(PaperkeepTheme.warmGold.opacity(0.22))
                                    .frame(width: 56, height: 56)
                                Image(systemName: "doc.viewfinder.fill")
                                    .font(.system(size: 28, weight: .semibold))
                                    .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            }
                            Text("Scan")
                                .font(.title.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.forestOnPrimary.opacity(0.85))
                        }
                        Text(activeFolder.map { "Saving into “\($0.name)”" } ?? "Documents, receipts, cards, or books")
                            .font(.callout)
                            .foregroundStyle(PaperkeepTheme.forestOnPrimary.opacity(0.90))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(spacing: 18) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(PaperkeepTheme.warmGold.opacity(0.22))
                                .frame(width: 62, height: 62)
                            Image(systemName: "doc.viewfinder.fill")
                                .font(.system(size: 30, weight: .semibold))
                                .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Scan")
                                .font(.title.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            Text(activeFolder.map { "Saving into “\($0.name)”" } ?? "Documents, receipts, cards, or books")
                                .font(.callout)
                                .foregroundStyle(PaperkeepTheme.forestOnPrimary.opacity(0.88))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 4)

                        Image(systemName: "chevron.right")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.forestOnPrimary.opacity(0.85))
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, minHeight: 102, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(PaperkeepTheme.forestPrimary)
                    .shadow(color: PaperkeepTheme.forestPrimary.opacity(0.22), radius: 14, y: 6)
            )
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
        .accessibilityLabel("Scan a document, receipt, card, or book")
        .accessibilityIdentifier("home.scanButton")
    }

    // MARK: - Import Photo or PDF Secondary Action

    private var importActionRow: some View {
        Button {
            showingImportDialog = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(PaperkeepTheme.forestPrimary)
                    .frame(width: 32)
                Text(isImporting ? "Importing…" : "Import Photo or PDF")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 6)
                if isImporting {
                    ProgressView()
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(PaperkeepTheme.forestPrimary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, minHeight: 60)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(PaperkeepTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
            )
        }
        .disabled(isImporting)
        .buttonStyle(PaperkeepTactileButtonStyle())
        .accessibilityIdentifier("home.importButton")
    }

    // MARK: - Calm Folder Strip & Breadcrumbs (Single Row, Elderly-First!)

    private var folderNavigationStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    folderPill(
                        title: "All Scans",
                        icon: nil,
                        isSelected: folderScope == .allScans
                    ) {
                        folderScope = .allScans
                    }

                    let topFolders = store.childFolders(of: nil)
                    if !topFolders.isEmpty {
                        folderPill(
                            title: "Unfiled",
                            icon: nil,
                            isSelected: folderScope == .unfiled
                        ) {
                            folderScope = .unfiled
                        }
                    }

                    ForEach(topFolders) { folder in
                        let isSelected: Bool = {
                            guard let active = activeFolder else { return false }
                            let path = store.breadcrumbPath(to: active.id)
                            return path.first?.id == folder.id
                        }()
                        folderPill(
                            title: folder.name,
                            icon: folder.iconName,
                            accentHex: folder.colorHex,
                            isSelected: isSelected
                        ) {
                            folderScope = .folder(folder.id)
                        }
                    }

                    Button {
                        showingFolderManager = true
                    } label: {
                        Label(topFolders.isEmpty ? "Folders" : "More", systemImage: "folder.badge.plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 42)
                            .background(Capsule().fill(PaperkeepTheme.surface))
                            .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }

                    if !store.allTags().isEmpty || !selectedTagFilterIDs.isEmpty {
                        Button {
                            showingTagFilter = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "tag.fill")
                                Text(selectedTagFilterIDs.isEmpty ? "Filter" : "Tags (\(selectedTagFilterIDs.count))")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(selectedTagFilterIDs.isEmpty ? PaperkeepTheme.inkPrimary : PaperkeepTheme.forestOnPrimary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 42)
                            .background(Capsule().fill(selectedTagFilterIDs.isEmpty ? PaperkeepTheme.surface : PaperkeepTheme.forestPrimary))
                            .overlay(Capsule().strokeBorder(selectedTagFilterIDs.isEmpty ? PaperkeepTheme.hairline : Color.clear, lineWidth: 1))
                        }
                    }
                }
            }

            // Collapsible Breadcrumbs + Subfolder strip when inside a folder
            if let currentFolder = activeFolder {
                let path = store.breadcrumbPath(to: currentFolder.id)
                let children = store.childFolders(of: currentFolder.id)
                let currentDepth = store.folderDepth(currentFolder.id)

                VStack(alignment: .leading, spacing: 8) {
                    if dynamicTypeSize.isAccessibilitySize {
                        // Graceful compact parent link at AX5 Dynamic Type!
                        Button {
                            if let parentID = currentFolder.parentID {
                                folderScope = .folder(parentID)
                            } else {
                                folderScope = .allScans
                            }
                        } label: {
                            let parentTitle = currentFolder.parentID.flatMap { store.organization.foldersByID[$0]?.name } ?? "All Scans"
                            Label("Back to \(parentTitle)", systemImage: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                        }
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Button("All Scans") { folderScope = .allScans }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(PaperkeepTheme.inkSecondary)
                                ForEach(path) { node in
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(PaperkeepTheme.inkSecondary.opacity(0.6))
                                    Button(node.name) {
                                        folderScope = .folder(node.id)
                                    }
                                    .font(.footnote.weight(node.id == currentFolder.id ? .bold : .semibold))
                                    .foregroundStyle(node.id == currentFolder.id ? PaperkeepTheme.inkPrimary : PaperkeepTheme.inkSecondary)
                                }
                            }
                        }
                    }

                    if !children.isEmpty || currentDepth < OrganizationCatalog.maxFolderDepth {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(children) { sub in
                                    Button {
                                        folderScope = .folder(sub.id)
                                    } label: {
                                        Label(sub.name, systemImage: sub.iconName)
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                                            .padding(.horizontal, 12)
                                            .frame(minHeight: 36)
                                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PaperkeepTheme.surface))
                                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                                    }
                                }

                                if currentDepth < OrganizationCatalog.maxFolderDepth {
                                    Button {
                                        showingNewSubfolderSheet = true
                                    } label: {
                                        Label("Subfolder", systemImage: "plus")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(PaperkeepTheme.forestPrimary)
                                            .padding(.horizontal, 12)
                                            .frame(minHeight: 36)
                                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PaperkeepTheme.surfaceSubtle))
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func folderPill(
        title: String,
        icon: String?,
        accentHex: String? = nil,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .foregroundStyle(
                            isSelected ? PaperkeepTheme.forestOnPrimary :
                                (accentHex.map { Color.fromSRGBHex($0) } ?? PaperkeepTheme.forestPrimary)
                        )
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isSelected ? PaperkeepTheme.forestOnPrimary : PaperkeepTheme.inkPrimary)
            .padding(.horizontal, 14)
            .frame(minHeight: 42)
            .background(Capsule().fill(isSelected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.surface))
            .overlay(Capsule().strokeBorder(isSelected ? Color.clear : PaperkeepTheme.hairline, lineWidth: 1))
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
    }

    // MARK: - Recent Scans List (Single Column, 64pt+ Rows, Safe Trash)

    private var sectionHeadingTitle: String {
        switch folderScope {
        case .allScans: return "Recent Scans"
        case .unfiled: return "Unfiled Scans"
        case .folder: return activeFolder?.name ?? "Recent Scans"
        }
    }

    private var selectAllScopedLabel: String {
        let count = filteredDocuments.count
        let allVisibleIDs = Set(filteredDocuments.map(\.id))
        if !allVisibleIDs.isEmpty && allVisibleIDs.isSubset(of: selectedScanIDs) {
            return "Deselect All"
        }
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Select All \(count) Results"
        }
        if !selectedTagFilterIDs.isEmpty {
            return "Select All \(count) Matches"
        }
        if let folder = activeFolder {
            return "Select All \(count) in \(folder.name)"
        }
        if folderScope == .unfiled {
            return "Select All \(count) Unfiled"
        }
        return "Select All \(count)"
    }

    private var recentScansSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if isSelectingScans {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("\(selectedScanIDs.count) Selected")
                                    .font(.headline.weight(.bold))
                                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                                Spacer()
                                Button("Cancel") { exitSelectionMode() }
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(PaperkeepTheme.inkSecondary)
                                    .frame(minHeight: 46)
                            }
                            selectAllScopeButton
                        }
                    } else {
                        HStack(spacing: 10) {
                            selectAllScopeButton
                            Spacer(minLength: 4)
                            Text("\(selectedScanIDs.count) Selected")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                            Button("Cancel") { exitSelectionMode() }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .frame(minHeight: 46)
                                .padding(.leading, 4)
                        }
                    }
                }
            } else {
                HStack(spacing: 10) {
                    Text(sectionHeadingTitle)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                        .accessibilityAddTraits(.isHeader)
                    if !filteredDocuments.isEmpty {
                        Text("\(filteredDocuments.count)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(PaperkeepTheme.surfaceSubtle))
                    }
                    Spacer()
                    if !filteredDocuments.isEmpty {
                        Button {
                            withAnimation(PaperkeepTheme.controlPressAnimation(reduceMotion: reduceMotion)) {
                                isSelectingScans = true
                                selectedScanIDs.removeAll()
                            }
                        } label: {
                            Text("Select")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 38)
                                .background(Capsule().fill(PaperkeepTheme.surface))
                                .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                        }
                        .accessibilityLabel("Select multiple scans to delete")
                    }
                }
            }

            if store.documents.count >= 4 {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(PaperkeepTheme.inkSecondary)
                    TextField("Search scans", text: $searchQuery)
                        .font(.body)
                        .textInputAutocapitalization(.never)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(PaperkeepTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                )
            }

            if filteredDocuments.isEmpty {
                emptyScansCard
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(filteredDocuments) { doc in
                        recentScanRow(doc)
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    private var isFilteredView: Bool {
        folderScope != .allScans || !selectedTagFilterIDs.isEmpty || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var emptyScansCard: some View {
        VStack(spacing: 14) {
            Image(systemName: isFilteredView ? "line.3.horizontal.decrease.circle" : "doc.richtext")
                .font(.system(size: 40))
                .foregroundStyle(PaperkeepTheme.warmGold)

            Text(emptyStateHeading)
                .font(.title3.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)

            Text(emptyStateMessage)
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if isFilteredView {
                Button {
                    folderScope = .allScans
                    selectedTagFilterIDs.removeAll()
                    searchQuery = ""
                } label: {
                    Text("Show All Scans")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                        .padding(.horizontal, 22)
                        .frame(minHeight: 48)
                        .background(Capsule().fill(PaperkeepTheme.forestPrimary))
                }
                .buttonStyle(PaperkeepTactileButtonStyle())
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 34)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(PaperkeepTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
        )
    }

    private var emptyStateHeading: String {
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !selectedTagFilterIDs.isEmpty {
            return "No scans match these filters"
        }
        if let folder = activeFolder {
            return "No scans in “\(folder.name)”"
        }
        if folderScope == .unfiled {
            return "No unfiled scans"
        }
        return "No scans yet"
    }

    private var emptyStateMessage: String {
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !selectedTagFilterIDs.isEmpty {
            return "Your scans are still safe. Clear your search or tag filter to see everything."
        }
        if let folder = activeFolder {
            return "Tap Scan above to save a new document directly into “\(folder.name)”, or move existing scans here."
        }
        if folderScope == .unfiled {
            return "Every scan is currently organized inside a folder."
        }
        return "Tap the big Scan button above to scan a letter, receipt, Medicare card, or book page. Everything stays privately on your iPhone."
    }

    @ViewBuilder
    private func recentScanRow(_ doc: ScanDocument) -> some View {
        let isSelected = selectedScanIDs.contains(doc.id)

        Group {
            if isSelectingScans {
                Button {
                    toggleSelection(for: doc.id)
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(isSelected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.inkSecondary.opacity(0.6))
                            .frame(width: 32)

                        BoundedDiskImageView(
                            url: doc.pages.first.flatMap { store.thumbnailURL(docID: doc.id, page: $0) },
                            maxPixelSize: 220,
                            contentMode: .fill
                        )
                        .frame(width: 50, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text(doc.title)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(subtitle(for: doc))
                                .font(.subheadline)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(doc.title), \(isSelected ? "selected" : "not selected")")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        BoundedDiskImageView(
                            url: doc.pages.first.flatMap { store.thumbnailURL(docID: doc.id, page: $0) },
                            maxPixelSize: 220,
                            contentMode: .fill
                        )
                        .frame(width: 56, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                        )
                        Spacer()
                        rowOptionsMenu(for: doc)
                    }
                    Button {
                        navigationPath.append(doc.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(doc.title)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(subtitle(for: doc))
                                .font(.subheadline)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 14) {
                    Button {
                        navigationPath.append(doc.id)
                    } label: {
                        HStack(spacing: 14) {
                            BoundedDiskImageView(
                                url: doc.pages.first.flatMap { store.thumbnailURL(docID: doc.id, page: $0) },
                                maxPixelSize: 220,
                                contentMode: .fill
                            )
                            .frame(width: 56, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                            )

                            VStack(alignment: .leading, spacing: 5) {
                                Text(doc.title)
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)

                                Text(subtitle(for: doc))
                                    .font(.subheadline)
                                    .foregroundStyle(PaperkeepTheme.inkSecondary)
                                    .lineLimit(2)

                                let docFolder = store.folder(for: doc.id)
                                let docTags = store.tags(for: doc.id)
                                if docFolder != nil || !docTags.isEmpty {
                                    HStack(spacing: 6) {
                                        if let f = docFolder {
                                            Label(f.name, systemImage: f.iconName)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Color.fromSRGBHex(f.colorHex))
                                                .lineLimit(1)
                                        }
                                        ForEach(docTags.prefix(2)) { t in
                                            Text("#\(t.displayName)")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(PaperkeepTheme.surfaceSubtle))
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }

                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    rowOptionsMenu(for: doc)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 84)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(PaperkeepTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    isSelectingScans && isSelected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.hairline,
                    lineWidth: isSelectingScans && isSelected ? 2 : 1
                )
        )
    }

    private var selectionBottomActionBar: some View {
        let count = selectedScanIDs.count
        return VStack(spacing: 0) {
            Button {
                // M9 P0 invariant: freeze exact UUID snapshot when opening confirmation!
                let frozen = filteredDocuments.map(\.id).filter { selectedScanIDs.contains($0) }
                guard !frozen.isEmpty else { return }
                frozenDeleteCandidateIDs = frozen
            } label: {
                Label(
                    count == 0
                        ? "Tap Scans to Select"
                        : "Move \(count) Scan\(count == 1 ? "" : "s") to Trash",
                    systemImage: "trash.fill"
                )
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 58)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(count == 0 ? PaperkeepTheme.inkSecondary.opacity(0.45) : PaperkeepTheme.destructive)
                )
            }
            .disabled(count == 0)
            .buttonStyle(PaperkeepTactileButtonStyle())
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .background(
            PaperkeepTheme.surface
                .overlay(alignment: .top) {
                    Rectangle().fill(PaperkeepTheme.hairline).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var selectAllScopeButton: some View {
        Button {
            let visibleIDs = Set(filteredDocuments.map(\.id))
            if !visibleIDs.isEmpty && visibleIDs.isSubset(of: selectedScanIDs) {
                selectedScanIDs.removeAll()
            } else {
                selectedScanIDs = visibleIDs
            }
        } label: {
            Text(selectAllScopedLabel)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(PaperkeepTheme.forestPrimary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .background(Capsule().fill(PaperkeepTheme.surface))
                .overlay(Capsule().strokeBorder(PaperkeepTheme.forestPrimary.opacity(0.45), lineWidth: 1))
        }
    }

    private func toggleSelection(for docID: UUID) {
        if selectedScanIDs.contains(docID) {
            selectedScanIDs.remove(docID)
        } else {
            selectedScanIDs.insert(docID)
        }
    }

    private func exitSelectionMode() {
        isSelectingScans = false
        selectedScanIDs.removeAll()
    }

    private func rowOptionsMenu(for doc: ScanDocument) -> some View {
        Menu {
            Button {
                navigationPath.append(doc.id)
            } label: {
                Label("Open Scan", systemImage: "doc.text.magnifyingglass")
            }

            Button {
                documentPendingFolderPicker = doc
            } label: {
                Label("Move to Folder", systemImage: "folder")
            }

            Button {
                documentPendingTags = doc
            } label: {
                Label("Tags", systemImage: "tag")
            }

            Button {
                renameDraft = doc.title
                documentPendingRename = doc
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            Divider()

            Button(role: .destructive) {
                Task { await store.moveToTrash(docID: doc.id) }
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 24))
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .frame(width: 48, height: 48)
        }
        .accessibilityLabel("More options for \(doc.title)")
    }

    private func subtitle(for doc: ScanDocument) -> String {
        let count = doc.pages.count
        let pageLabel = count == 1 ? "1 page" : "\(count) pages"
        let dateLabel = doc.updatedAt.formatted(date: .abbreviated, time: .omitted)
        if let total = doc.receiptInfo?.totalAmount {
            return "Receipt · \(total) · \(dateLabel)"
        }
        if doc.kind == .cardDualSided {
            return "Card (\(pageLabel)) · \(dateLabel)"
        }
        return "\(pageLabel) · \(dateLabel)"
    }

    // MARK: - Actions

    private func startNewScanSession() {
        selectedTagFilterIDs.removeAll()
        Task {
            do {
                let draft = try await store.createDocument(folderID: activeFolder?.id)
                activeCameraSession = ActiveCameraSession(documentID: draft.id)
            } catch {
                store.showBanner("Could not start scanner.")
            }
        }
    }

    #if DEBUG
    private func applyDebugLaunchDestinationIfNeeded(docCount: Int) {
        guard !didApplyLaunchDestination else { return }
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--open-camera") {
            didApplyLaunchDestination = true
            startNewScanSession()
        } else if args.contains("--open-first-review"),
                  let first = store.documents.first(where: { !$0.pages.isEmpty }) {
            didApplyLaunchDestination = true
            navigationPath = [first.id]
        }
    }
    #endif

    private func handlePickedPhotos(_ items: [PhotosPickerItem]) async {
        isImporting = true
        defer {
            isImporting = false
            selectedPhotoItems = []
        }
        do {
            // M9.2 P0.4: Capture generation-bound import session BEFORE async photo decoding!
            let session = try await store.beginImportSession()
            defer { store.endImportSession(session) }

            var payloads: [ImportedPagePayload] = []
            for item in items {
                if let data = try await item.loadTransferable(type: Data.self) {
                    let payload = try DocumentImporter.importImageData(data, fileExtension: "jpg")
                    payloads.append(payload)
                }
            }
            guard !payloads.isEmpty else { return }
            let doc = try await store.appendImportedPayloads(
                suggestedTitle: payloads.count == 1 ? "Imported Photo" : "Imported Photos",
                payloads: payloads,
                folderID: activeFolder?.id,
                importSession: session
            )
            navigationPath.append(doc.id)
        } catch RepositoryError.staleLibraryGeneration {
            // Library was reset while import was preparing; discard stale import silently.
        } catch {
            store.showBanner(error.localizedDescription)
        }
    }

    private func handlePickedFiles(_ urls: [URL]) async {
        isImporting = true
        defer { isImporting = false }
        do {
            // M9.2 P0.4: Capture generation-bound import session BEFORE async file acquisition/decoding!
            let session = try await store.beginImportSession()
            defer { store.endImportSession(session) }

            var allPayloads: [ImportedPagePayload] = []
            var firstTitle = "Imported Document"
            for (idx, url) in urls.enumerated() {
                let (title, pages) = try DocumentImporter.importFile(at: url)
                if idx == 0 { firstTitle = title }
                allPayloads.append(contentsOf: pages)
            }
            guard !allPayloads.isEmpty else { return }
            let doc = try await store.appendImportedPayloads(
                suggestedTitle: firstTitle,
                payloads: allPayloads,
                folderID: activeFolder?.id,
                importSession: session
            )
            navigationPath.append(doc.id)
        } catch RepositoryError.staleLibraryGeneration {
            // Library was reset while import was preparing; discard stale import silently.
        } catch {
            store.showBanner(error.localizedDescription)
        }
    }
}
