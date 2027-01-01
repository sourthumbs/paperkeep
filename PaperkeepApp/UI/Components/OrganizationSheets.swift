import PaperkeepCore
import SwiftUI

// MARK: - Helper to render Folder/Tag Hex Colors cleanly

public extension Color {
    static func fromSRGBHex(_ hex: String) -> Color {
        let rgb = SignatureInkSwatch.parseSRGBHex(hex)
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1.0)
    }
}

// MARK: - Create / Edit Folder Sheet

public struct FolderEditorSheet: View {
    public let title: String
    public let parentFolderName: String?
    public let initialName: String
    public let initialIcon: String
    public let initialColorHex: String
    public var onSave: (String, String, String) -> Void
    public var onCancel: () -> Void

    @State private var name: String
    @State private var iconName: String
    @State private var colorHex: String

    public init(
        title: String,
        parentFolderName: String? = nil,
        initialName: String = "",
        initialIcon: String = "folder.fill",
        initialColorHex: String = FolderColorSwatch.curated[0].hex,
        onSave: @escaping (String, String, String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.title = title
        self.parentFolderName = parentFolderName
        self.initialName = initialName
        self.initialIcon = initialIcon
        self.initialColorHex = initialColorHex
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: initialName)
        _iconName = State(initialValue: initialIcon)
        _colorHex = State(initialValue: initialColorHex)
    }

    private var trimmedName: String {
        TagRecord.normalizedDisplayName(name)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let parentFolderName {
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                            Text("Inside “\(parentFolderName)”")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PaperkeepTheme.surfaceSubtle))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Folder Name")
                            .font(.headline)
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        TextField("For example: Medical, Bills, Taxes", text: $name)
                            .font(.body)
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Color")
                            .font(.headline)
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        HStack(spacing: 12) {
                            ForEach(FolderColorSwatch.curated) { swatch in
                                let selected = colorHex.uppercased() == swatch.hex.uppercased()
                                Button {
                                    colorHex = swatch.hex
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(Color.fromSRGBHex(swatch.hex))
                                            .frame(width: 44, height: 44)
                                            .overlay(
                                                Circle()
                                                    .strokeBorder(selected ? PaperkeepTheme.warmGold : PaperkeepTheme.hairline, lineWidth: selected ? 3 : 1)
                                            )
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.callout.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                }
                                .accessibilityLabel("\(swatch.name) color\(selected ? ", selected" : "")")
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Icon")
                            .font(.headline)
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 10)], spacing: 10) {
                            ForEach(FolderColorSwatch.icons, id: \.symbol) { item in
                                let selected = iconName == item.symbol
                                Button {
                                    iconName = item.symbol
                                } label: {
                                    VStack(spacing: 6) {
                                        Image(systemName: item.symbol)
                                            .font(.title3)
                                            .foregroundStyle(selected ? .white : Color.fromSRGBHex(colorHex))
                                        Text(item.label)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(selected ? .white : PaperkeepTheme.inkPrimary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 62)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(selected ? Color.fromSRGBHex(colorHex) : PaperkeepTheme.surface)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(selected ? Color.clear : PaperkeepTheme.hairline, lineWidth: 1)
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard !trimmedName.isEmpty else { return }
                        onSave(trimmedName, iconName, colorHex)
                    }
                    .font(.headline)
                    .disabled(trimmedName.isEmpty)
                }
            }
        }
    }
}

// MARK: - Move Document to Folder Picker Sheet

public struct DocumentFolderPickerSheet: View {
    @Bindable public var store: PaperkeepStore
    public let documentID: UUID
    public var onDismiss: () -> Void

    @State private var showingNewFolderSheet = false

    public init(store: PaperkeepStore, documentID: UUID, onDismiss: @escaping () -> Void) {
        self.store = store
        self.documentID = documentID
        self.onDismiss = onDismiss
    }

    private var currentFolderID: UUID? {
        store.folder(for: documentID)?.id
    }

    private var flattenedFolders: [(folder: FolderRecord, depth: Int)] {
        var result: [(FolderRecord, Int)] = []
        func visit(parentID: UUID?, depth: Int) {
            for child in store.childFolders(of: parentID) {
                result.append((child, depth))
                visit(parentID: child.id, depth: depth + 1)
            }
        }
        visit(parentID: nil, depth: 0)
        return result
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    folderChoiceRow(
                        title: "No Folder (All Scans)",
                        subtitle: "Keep unfiled in your main list",
                        icon: "tray.full.fill",
                        colorHex: "#475569",
                        indentLevel: 0,
                        isSelected: currentFolderID == nil
                    ) {
                        Task {
                            await store.assignDocument(documentID, toFolder: nil)
                            onDismiss()
                        }
                    }

                    ForEach(flattenedFolders, id: \.folder.id) { item in
                        let count = store.activeDocumentCount(inFolder: item.folder.id, includeSubfolders: false)
                        folderChoiceRow(
                            title: item.folder.name,
                            subtitle: count == 1 ? "1 scan" : "\(count) scans",
                            icon: item.folder.iconName,
                            colorHex: item.folder.colorHex,
                            indentLevel: item.depth,
                            isSelected: currentFolderID == item.folder.id
                        ) {
                            Task {
                                await store.assignDocument(documentID, toFolder: item.folder.id)
                                onDismiss()
                            }
                        }
                    }

                    Button {
                        showingNewFolderSheet = true
                    } label: {
                        Label("Create New Folder", systemImage: "folder.badge.plus")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.forestPrimary)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.forestPrimary.opacity(0.4), lineWidth: 1.5))
                    }
                    .padding(.top, 8)
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Move to Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onDismiss)
                }
            }
            .sheet(isPresented: $showingNewFolderSheet) {
                FolderEditorSheet(
                    title: "New Folder",
                    onSave: { name, icon, hex in
                        showingNewFolderSheet = false
                        Task {
                            if let created = try? await store.createFolder(name: name, parentID: nil, iconName: icon, colorHex: hex) {
                                await store.assignDocument(documentID, toFolder: created.id)
                                onDismiss()
                            }
                        }
                    },
                    onCancel: { showingNewFolderSheet = false }
                )
            }
        }
    }

    private func folderChoiceRow(
        title: String,
        subtitle: String,
        icon: String,
        colorHex: String,
        indentLevel: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                if indentLevel > 0 {
                    Spacer()
                        .frame(width: CGFloat(indentLevel) * 20)
                }
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.fromSRGBHex(colorHex))
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.fromSRGBHex(colorHex).opacity(0.14)))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(PaperkeepTheme.inkSecondary)
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(PaperkeepTheme.forestPrimary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(isSelected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.hairline, lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
    }
}

// MARK: - Full Hierarchical Folder Manager Sheet

public struct FolderManagerSheet: View {
    @Bindable public var store: PaperkeepStore
    public var onSelectFolder: (UUID?) -> Void
    public var onSelectUnfiled: () -> Void
    public var onDismiss: () -> Void

    @State private var createParentID: UUID?
    @State private var showingCreateFolder = false
    @State private var folderPendingEdit: FolderRecord?
    @State private var folderPendingDelete: FolderRecord?

    public init(
        store: PaperkeepStore,
        onSelectFolder: @escaping (UUID?) -> Void,
        onSelectUnfiled: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.onSelectFolder = onSelectFolder
        self.onSelectUnfiled = onSelectUnfiled
        self.onDismiss = onDismiss
    }

    private var flattenedFolders: [(folder: FolderRecord, depth: Int)] {
        var result: [(FolderRecord, Int)] = []
        func visit(parentID: UUID?, depth: Int) {
            for child in store.childFolders(of: parentID) {
                result.append((child, depth))
                visit(parentID: child.id, depth: depth + 1)
            }
        }
        visit(parentID: nil, depth: 0)
        return result
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        onSelectFolder(nil)
                        onDismiss()
                    } label: {
                        summaryRow(
                            title: "All Scans",
                            count: store.documents.count,
                            icon: "doc.on.doc.fill",
                            colorHex: "#1D3C34"
                        )
                    }
                    .buttonStyle(PaperkeepTactileButtonStyle())

                    Button {
                        onSelectUnfiled()
                        onDismiss()
                    } label: {
                        summaryRow(
                            title: "Unfiled Scans",
                            count: store.unfiledActiveDocumentCount,
                            icon: "tray.fill",
                            colorHex: "#475569"
                        )
                    }
                    .buttonStyle(PaperkeepTactileButtonStyle())

                    HStack {
                        Text("Your Folders")
                            .font(.headline)
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        Spacer()
                        Button {
                            createParentID = nil
                            showingCreateFolder = true
                        } label: {
                            Label("New Folder", systemImage: "plus")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                        }
                    }
                    .padding(.top, 10)

                    if flattenedFolders.isEmpty {
                        VStack(spacing: 10) {
                            Text("No folders yet")
                                .font(.headline)
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                            Text("Create folders like Medical, Bills, or Taxes to keep your scans neatly organized.")
                                .font(.callout)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    } else {
                        ForEach(flattenedFolders, id: \.folder.id) { item in
                            folderRow(item.folder, depth: item.depth)
                        }
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDismiss)
                        .font(.headline)
                }
            }
            .sheet(isPresented: $showingCreateFolder) {
                let parentName = createParentID.flatMap { store.organization.foldersByID[$0]?.name }
                FolderEditorSheet(
                    title: parentName == nil ? "New Folder" : "New Subfolder",
                    parentFolderName: parentName,
                    onSave: { name, icon, hex in
                        showingCreateFolder = false
                        let pid = createParentID
                        Task {
                            _ = try? await store.createFolder(name: name, parentID: pid, iconName: icon, colorHex: hex)
                        }
                    },
                    onCancel: { showingCreateFolder = false }
                )
            }
            .sheet(item: $folderPendingEdit) { folder in
                FolderEditorSheet(
                    title: "Edit Folder",
                    initialName: folder.name,
                    initialIcon: folder.iconName,
                    initialColorHex: folder.colorHex,
                    onSave: { name, icon, hex in
                        folderPendingEdit = nil
                        Task {
                            await store.renameFolder(id: folder.id, newName: name, iconName: icon, colorHex: hex)
                        }
                    },
                    onCancel: { folderPendingEdit = nil }
                )
            }
            .alert(
                "Delete “\(folderPendingDelete?.name ?? "Folder")”?",
                isPresented: Binding(
                    get: { folderPendingDelete != nil },
                    set: { if !$0 { folderPendingDelete = nil } }
                )
            ) {
                Button("Delete Folder", role: .destructive) {
                    if let target = folderPendingDelete {
                        Task { await store.deleteFolder(id: target.id) }
                    }
                    folderPendingDelete = nil
                }
                Button("Cancel", role: .cancel) { folderPendingDelete = nil }
            } message: {
                let dest = folderPendingDelete?.parentID.flatMap { store.organization.foldersByID[$0]?.name } ?? "All Scans"
                Text("Your scans will be kept and moved to \(dest).")
            }
        }
    }

    private func summaryRow(title: String, count: Int, icon: String, colorHex: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.fromSRGBHex(colorHex))
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.fromSRGBHex(colorHex).opacity(0.14)))
            Text(title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
            Spacer()
            Text("\(count)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkSecondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 60)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
    }

    private func folderRow(_ folder: FolderRecord, depth: Int) -> some View {
        let count = store.activeDocumentCount(inFolder: folder.id, includeSubfolders: true)
        let currentDepth = store.folderDepth(folder.id)

        return HStack(spacing: 12) {
            Button {
                onSelectFolder(folder.id)
                onDismiss()
            } label: {
                HStack(spacing: 12) {
                    if depth > 0 {
                        Spacer().frame(width: CGFloat(depth) * 18)
                    }
                    Image(systemName: folder.iconName)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.fromSRGBHex(folder.colorHex))
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.fromSRGBHex(folder.colorHex).opacity(0.14)))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.name)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        Text(count == 1 ? "1 scan" : "\(count) scans")
                            .font(.footnote)
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                    }

                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                if currentDepth < OrganizationCatalog.maxFolderDepth {
                    Button {
                        createParentID = folder.id
                        showingCreateFolder = true
                    } label: {
                        Label("New Subfolder", systemImage: "folder.badge.plus")
                    }
                }

                Button {
                    folderPendingEdit = folder
                } label: {
                    Label("Rename or Change Icon", systemImage: "pencil")
                }

                if folder.parentID != nil {
                    Button {
                        Task { await store.moveFolder(id: folder.id, toParentID: nil) }
                    } label: {
                        Label("Move to Top Level", systemImage: "arrow.up.to.line")
                    }
                }

                Divider()

                Button(role: .destructive) {
                    folderPendingDelete = folder
                } label: {
                    Label("Delete Folder", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(PaperkeepTheme.inkSecondary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Options for \(folder.name)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 62)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
    }
}

// MARK: - Document Tags Editor Sheet

public struct DocumentTagsSheet: View {
    @Bindable public var store: PaperkeepStore
    public let documentID: UUID
    public var onDismiss: () -> Void

    @State private var newTagDraft = ""
    @State private var tagPendingRename: TagRecord?
    @State private var renameDraft = ""

    public init(store: PaperkeepStore, documentID: UUID, onDismiss: @escaping () -> Void) {
        self.store = store
        self.documentID = documentID
        self.onDismiss = onDismiss
    }

    private var assignedTagIDs: Set<UUID> {
        Set(store.tags(for: documentID).map(\.id))
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Add a Tag")
                            .font(.headline)
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        HStack(spacing: 10) {
                            TextField("For example: Tax 2027, Paid, Doctor", text: $newTagDraft)
                                .font(.body)
                                .padding(13)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))

                            Button {
                                let name = newTagDraft
                                newTagDraft = ""
                                Task {
                                    if let tag = await store.createOrFindTag(name: name) {
                                        if !assignedTagIDs.contains(tag.id) {
                                            await store.toggleTag(tag.id, forDocument: documentID)
                                        }
                                    }
                                }
                            } label: {
                                Text("Add")
                                    .font(.headline.weight(.bold))
                                    .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                                    .frame(minWidth: 74, minHeight: 48)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(TagRecord.normalizedDisplayName(newTagDraft).isEmpty ? PaperkeepTheme.inkSecondary.opacity(0.35) : PaperkeepTheme.forestPrimary)
                                    )
                            }
                            .disabled(TagRecord.normalizedDisplayName(newTagDraft).isEmpty)
                        }
                    }

                    let tags = store.allTags()
                    if tags.isEmpty {
                        Text("Tags help you group scans across folders — like “Paid”, “Urgent”, or “2027 Taxes”.")
                            .font(.callout)
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                            .padding(.top, 6)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Tap Tags for This Scan")
                                .font(.headline)
                                .foregroundStyle(PaperkeepTheme.inkPrimary)

                            ForEach(tags) { tag in
                                let selected = assignedTagIDs.contains(tag.id)
                                HStack(spacing: 12) {
                                    Button {
                                        Task { await store.toggleTag(tag.id, forDocument: documentID) }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                                .font(.title3)
                                                .foregroundStyle(selected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.inkSecondary)
                                            Text(tag.displayName)
                                                .font(.headline.weight(.semibold))
                                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Menu {
                                        Button {
                                            renameDraft = tag.displayName
                                            tagPendingRename = tag
                                        } label: {
                                            Label("Rename Tag", systemImage: "pencil")
                                        }
                                        Button(role: .destructive) {
                                            Task { await store.deleteTag(id: tag.id) }
                                        } label: {
                                            Label("Delete Tag", systemImage: "trash")
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                            .font(.title3)
                                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                                            .frame(width: 44, height: 44)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .frame(minHeight: 56)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(selected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.hairline, lineWidth: selected ? 1.5 : 1)
                                )
                            }
                        }
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDismiss)
                        .font(.headline)
                }
            }
            .alert("Rename Tag", isPresented: Binding(
                get: { tagPendingRename != nil },
                set: { if !$0 { tagPendingRename = nil } }
            )) {
                TextField("Tag name", text: $renameDraft)
                Button("Save") {
                    if let t = tagPendingRename {
                        let next = renameDraft
                        Task { await store.renameTag(id: t.id, newName: next) }
                    }
                    tagPendingRename = nil
                }
                Button("Cancel", role: .cancel) { tagPendingRename = nil }
            }
        }
    }
}

// MARK: - Tag Filter Sheet for Home Library

public struct TagFilterSheet: View {
    @Bindable public var store: PaperkeepStore
    @Binding public var selectedTagIDs: Set<UUID>
    public var onDismiss: () -> Void

    public init(store: PaperkeepStore, selectedTagIDs: Binding<Set<UUID>>, onDismiss: @escaping () -> Void) {
        self.store = store
        self._selectedTagIDs = selectedTagIDs
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    let tags = store.allTags()
                    if tags.isEmpty {
                        VStack(spacing: 10) {
                            Text("No tags yet")
                                .font(.headline)
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                            Text("Open any scan and choose Tags to label your documents.")
                                .font(.callout)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    } else {
                        if !selectedTagIDs.isEmpty {
                            Button {
                                selectedTagIDs.removeAll()
                            } label: {
                                Text("Clear Tag Filter")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(PaperkeepTheme.forestPrimary)
                                    .frame(maxWidth: .infinity, minHeight: 46)
                                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                            }
                        }

                        ForEach(tags) { tag in
                            let selected = selectedTagIDs.contains(tag.id)
                            Button {
                                if selected {
                                    selectedTagIDs.remove(tag.id)
                                } else {
                                    selectedTagIDs.insert(tag.id)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "tag.fill")
                                        .font(.title3)
                                        .foregroundStyle(selected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.inkSecondary)
                                    Text(tag.displayName)
                                        .font(.headline.weight(.semibold))
                                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                                    Spacer()
                                }
                                .padding(14)
                                .frame(maxWidth: .infinity, minHeight: 56)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(selected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.hairline, lineWidth: selected ? 1.5 : 1)
                                )
                            }
                            .buttonStyle(PaperkeepTactileButtonStyle())
                        }
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Filter by Tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDismiss)
                        .font(.headline)
                }
            }
        }
    }
}
