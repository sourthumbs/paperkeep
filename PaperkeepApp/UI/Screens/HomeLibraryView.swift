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

    @State private var navigationPath: [UUID] = []
    @State private var activeCameraSession: ActiveCameraSession?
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

    private var filteredDocuments: [ScanDocument] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.documents }
        return store.documents.filter { doc in
            if doc.title.lowercased().contains(q) { return true }
            if doc.kind.plainEnglishLabel.lowercased().contains(q) { return true }
            if let merchant = doc.receiptInfo?.merchant, merchant.lowercased().contains(q) { return true }
            if let total = doc.receiptInfo?.totalAmount, total.lowercased().contains(q) { return true }
            if let name = doc.contactInfo?.fullName, name.lowercased().contains(q) { return true }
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
                        giantScanHeroButton
                        importActionRow
                        recentScansSection
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 36)
                }

                if let banner = store.bannerMessage {
                    CalmToastBanner(message: banner)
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
                        Text("Documents, receipts, cards, or books")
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
                            Text("Documents, receipts, cards, or books")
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

    // MARK: - Recent Scans List (Single Column, 64pt+ Rows, Safe Trash)

    private var recentScansSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Recent Scans")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !store.documents.isEmpty {
                    Text("\(store.documents.count)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(PaperkeepTheme.surfaceSubtle))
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

    private var emptyScansCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 40))
                .foregroundStyle(PaperkeepTheme.warmGold)
            Text(searchQuery.isEmpty ? "No scans yet" : "No matching scans")
                .font(.title3.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
            Text(
                searchQuery.isEmpty
                    ? "Tap the big Scan button above to scan a letter, receipt, Medicare card, or book page. Everything stays privately on your iPhone."
                    : "Try searching with another word from the document title."
            )
            .font(.callout)
            .foregroundStyle(PaperkeepTheme.inkSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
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

    @ViewBuilder
    private func recentScanRow(_ doc: ScanDocument) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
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
                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
        )
    }

    private func rowOptionsMenu(for doc: ScanDocument) -> some View {
        Menu {
            Button {
                navigationPath.append(doc.id)
            } label: {
                Label("Open Scan", systemImage: "doc.text.magnifyingglass")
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
        Task {
            do {
                let draft = try await store.createDocument()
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
                payloads: payloads
            )
            navigationPath.append(doc.id)
        } catch {
            store.showBanner(error.localizedDescription)
        }
    }

    private func handlePickedFiles(_ urls: [URL]) async {
        isImporting = true
        defer { isImporting = false }
        do {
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
                payloads: allPayloads
            )
            navigationPath.append(doc.id)
        } catch {
            store.showBanner(error.localizedDescription)
        }
    }
}
