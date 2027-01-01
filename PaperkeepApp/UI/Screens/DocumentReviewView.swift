import PaperkeepCore
import SwiftUI
import UIKit

/// Screen 3 — Review & Send.
/// Instant zero-spinner preview with 3-tap Share/Print, accessible Previous/Next page controls,
/// smart receipt/card helpers, handwritten signing, non-destructive editing, and Undo safety.
public struct DocumentReviewView: View {
    @Bindable public var store: PaperkeepStore
    public let documentID: UUID

    @State private var currentPageIndex: Int = 0
    @State private var showingSendOptions = false
    @State private var showingEditSheet = false
    @State private var showingAdjustmentsSheet = false
    @State private var showingCropSheet = false
    @State private var showingSignatureSheet = false
    @State private var signatureSession: SignatureEditingSession?
    @State private var showingOrganizerSheet = false
    @State private var showingFolderPicker = false
    @State private var showingTagsSheet = false
    @State private var showingWordExportSheet = false
    @State private var showingAddPageCamera = false
    @State private var retakeTargetPageID: UUID?
    @State private var showingRenameAlert = false
    @State private var renameDraft = ""
    @State private var showingCopiedTextSheet = false
    @State private var copiedTextContent = ""
    @State private var shareFileURL: URL?
    @State private var showingContactSheet = false
    @State private var isPreparingAction = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(store: PaperkeepStore, documentID: UUID) {
        self.store = store
        self.documentID = documentID
    }

    private var document: ScanDocument? {
        store.document(id: documentID)
    }

    private var currentPage: ScannedPage? {
        guard let pages = document?.pages, !pages.isEmpty else { return nil }
        let safeIndex = min(max(0, currentPageIndex), pages.count - 1)
        return pages[safeIndex]
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            PaperkeepTheme.canvas.ignoresSafeArea()

            if let doc = document, !doc.pages.isEmpty {
                VStack(spacing: 0) {
                    if signatureSession == nil {
                        smartMetadataStrip(for: doc)
                    }

                    if let activeSession = signatureSession,
                       let editingPage = doc.pages.first(where: { $0.id == activeSession.pageID }) {
                        // Dedicated non-paging surface during Signature Editing Mode:
                        // guarantees TabView NEVER steals 1-finger drag or 2-finger pinch!
                        dedicatedSignatureEditingStage(doc: doc, page: editingPage)
                        SignatureEditingControlBar(
                            session: Binding(
                                get: { signatureSession ?? activeSession },
                                set: { signatureSession = $0 }
                            ),
                            onDelete: { handleDeleteEditingSignature() },
                            onCancel: { signatureSession = nil },
                            onCommit: { Task { await commitEditingSignature() } }
                        )
                    } else {
                        pageStage(for: doc)
                        if doc.pages.count > 1 {
                            pageNavigatorBar(count: doc.pages.count)
                        }
                        bottomActionDock(for: doc)
                    }
                }
            } else {
                emptyDocumentRecoveryView
            }

            if let banner = store.bannerMessage {
                CalmToastBanner(message: banner)
                    .padding(.bottom, 168)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(PaperkeepTheme.sheetCalmAnimation(reduceMotion: reduceMotion), value: store.bannerMessage)
        .onChange(of: currentPage?.edits.processingRevision) { _, newRev in
            if let session = signatureSession, let newRev, session.processingRevision != newRev {
                signatureSession = nil
            }
        }
        .navigationTitle(signatureSession != nil ? "Place Signature" : (document?.title ?? "Scan"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(signatureSession != nil)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if signatureSession == nil {
                    if store.canUndo(docID: documentID) {
                        Button {
                            Task { await store.undo(docID: documentID) }
                        } label: {
                            Label("Undo", systemImage: "arrow.uturn.backward")
                                .font(.subheadline.weight(.semibold))
                        }
                        .accessibilityLabel("Undo \(store.lastUndoLabel(docID: documentID) ?? "last change")")
                    }

                    Menu {
                        Button {
                            showingFolderPicker = true
                        } label: {
                            Label("Move to Folder", systemImage: "folder")
                        }

                        Button {
                            showingTagsSheet = true
                        } label: {
                            Label("Tags", systemImage: "tag")
                        }

                        Divider()

                        Button {
                            showingWordExportSheet = true
                        } label: {
                            Label("Export to Word / Pages (.docx)", systemImage: "doc.richtext")
                        }

                        Button {
                            Task { await openExtractedText() }
                        } label: {
                            Label("Copy Words from Scan", systemImage: "doc.on.doc")
                        }

                        Button {
                            renameDraft = document?.title ?? ""
                            showingRenameAlert = true
                        } label: {
                            Label("Rename Scan", systemImage: "pencil")
                        }

                        if let page = currentPage, page.sourceKind != .pdfImport {
                            Button {
                                Task { await store.splitBookSpread(docID: documentID, pageID: page.id) }
                            } label: {
                                Label("Split 2 Book Pages", systemImage: "book.pages")
                            }
                        }

                        if let page = currentPage, !page.edits.signatures.isEmpty {
                            Button(role: .destructive) {
                                Task { await store.clearSignatures(docID: documentID, pageID: page.id) }
                            } label: {
                                Label("Remove All Signatures", systemImage: "xmark.circle")
                            }
                        }

                        Divider()

                        Button(role: .destructive) {
                            Task {
                                await store.moveToTrash(docID: documentID)
                                dismiss()
                            }
                        } label: {
                            Label("Move Scan to Trash", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                    }
                    .accessibilityLabel("More document options")
                }
            }
        }
        .sheet(isPresented: $showingSendOptions) {
            sendAndPrintSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingEditSheet) {
            if let page = currentPage {
                pageEditSheet(page: page)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: $showingCropSheet) {
            if let page = currentPage {
                CropEditorSheet(
                    imageURL: store.repository.originalFileURL(docID: documentID, page: page),
                    initialQuad: page.edits.cropQuad,
                    onApply: { newQuad in
                        showingCropSheet = false
                        Task { await store.updateCrop(docID: documentID, pageID: page.id, quad: newQuad) }
                    },
                    onCancel: { showingCropSheet = false }
                )
            }
        }
        .sheet(isPresented: $showingAdjustmentsSheet) {
            if let page = currentPage {
                PageAdjustmentsSheet(
                    originalURL: store.repository.originalFileURL(docID: documentID, page: page),
                    baseEdits: page.edits,
                    onApply: { newAdjustments in
                        showingAdjustmentsSheet = false
                        Task { await store.updateAdjustments(docID: documentID, pageID: page.id, adjustments: newAdjustments) }
                    },
                    onCancel: { showingAdjustmentsSheet = false }
                )
            }
        }
        .sheet(isPresented: $showingSignatureSheet) {
            if let page = currentPage {
                SignaturePadSheet(
                    onPlaceSignature: { strokes, inkHex, physicalAspect in
                        showingSignatureSheet = false
                        // Compute aspect-preserving initial box in normalized page space
                        let pageAspect: Double = (page.pixelWidth > 0 && page.pixelHeight > 0)
                            ? (Double(page.pixelWidth) / Double(page.pixelHeight))
                            : (8.5 / 11.0)
                        let initialW = 0.40
                        let rawH = (initialW * pageAspect) / max(0.65, physicalAspect)
                        let initialH = min(0.28, max(0.06, rawH))
                        let placement = SignaturePlacement(
                            strokes: strokes,
                            placementRect: CoordinateMath.clampedSignatureRect(
                                NormalizedRect(x: 0.5 - initialW * 0.5, y: 0.12, width: initialW, height: initialH)
                            ),
                            inkHex: inkHex
                        )
                        // Enter interactive drag + pinch editing mode immediately!
                        signatureSession = SignatureEditingSession(
                            documentID: documentID,
                            pageID: page.id,
                            signature: placement,
                            processingRevision: page.edits.processingRevision,
                            isNewSignature: true
                        )
                    },
                    onCancel: { showingSignatureSheet = false }
                )
            }
        }
        .sheet(isPresented: $showingFolderPicker) {
            DocumentFolderPickerSheet(store: store, documentID: documentID) {
                showingFolderPicker = false
            }
        }
        .sheet(isPresented: $showingTagsSheet) {
            DocumentTagsSheet(store: store, documentID: documentID) {
                showingTagsSheet = false
            }
        }
        .sheet(isPresented: $showingOrganizerSheet) {
            PageOrganizerSheet(store: store, documentID: documentID)
        }
        .sheet(isPresented: $showingWordExportSheet) {
            WordExportSheet(
                store: store,
                documentID: documentID,
                onShareFile: { docxURL in
                    showingWordExportSheet = false
                    shareFileURL = docxURL
                },
                onDismiss: { showingWordExportSheet = false }
            )
        }
        .sheet(isPresented: $showingCopiedTextSheet) {
            extractedTextSheet
        }
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { shareFileURL = nil } }
        )) {
            if let url = shareFileURL {
                NativeShareSheet(items: [url]) {
                    shareFileURL = nil
                }
            }
        }
        .sheet(isPresented: $showingContactSheet) {
            if let contact = document?.contactInfo {
                AddBusinessCardContactSheet(contactInfo: contact) {
                    showingContactSheet = false
                }
            }
        }
        .fullScreenCover(isPresented: $showingAddPageCamera) {
            CameraScanView(
                store: store,
                documentID: documentID,
                retakePageID: retakeTargetPageID,
                onFinished: { _ in
                    showingAddPageCamera = false
                    retakeTargetPageID = nil
                    if let count = document?.pages.count, count > 0 {
                        currentPageIndex = min(currentPageIndex, count - 1)
                    }
                }
            )
        }
        .alert("Rename Scan", isPresented: $showingRenameAlert) {
            TextField("Document name", text: $renameDraft)
            Button("Save") {
                let next = renameDraft
                Task { await store.renameDocument(docID: documentID, newTitle: next) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Smart Metadata Chips (Only Shown When Relevant!)

    @ViewBuilder
    private func smartMetadataStrip(for doc: ScanDocument) -> some View {
        let hasReceipt = doc.receiptInfo != nil
        let hasContact = doc.contactInfo?.hasActionableField == true
        let isCard = doc.kind == .cardDualSided
        let assignedFolder = store.folder(for: doc.id)
        let assignedTags = store.tags(for: doc.id)

        if hasReceipt || hasContact || isCard || assignedFolder != nil || !assignedTags.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if let folder = assignedFolder {
                        Button {
                            showingFolderPicker = true
                        } label: {
                            Label(folder.name, systemImage: folder.iconName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.fromSRGBHex(folder.colorHex))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(PaperkeepTheme.surface))
                                .overlay(Capsule().strokeBorder(Color.fromSRGBHex(folder.colorHex).opacity(0.45), lineWidth: 1))
                        }
                    }

                    ForEach(assignedTags) { tag in
                        Button {
                            showingTagsSheet = true
                        } label: {
                            Label(tag.displayName, systemImage: "tag.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(PaperkeepTheme.surfaceSubtle))
                        }
                    }

                    if let receipt = doc.receiptInfo {
                        let summary = [receipt.merchant, receipt.totalAmount, receipt.dateText]
                            .compactMap { $0 }
                            .joined(separator: " · ")
                        Label(summary.isEmpty ? "Receipt detected" : summary, systemImage: "receipt")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(PaperkeepTheme.surface))
                            .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }

                    if isCard {
                        Label("Front & back print on 1 sheet", systemImage: "rectangle.on.rectangle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(PaperkeepTheme.surface))
                            .overlay(Capsule().strokeBorder(PaperkeepTheme.warmGold.opacity(0.6), lineWidth: 1))
                    }

                    if hasContact {
                        Button {
                            showingContactSheet = true
                        } label: {
                            Label("Add to Contacts", systemImage: "person.crop.circle.badge.plus")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(PaperkeepTheme.forestPrimary))
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: - Instant Page Preview Canvas & Dedicated Signature Editing Surface

    private func dedicatedSignatureEditingStage(doc: ScanDocument, page: ScannedPage) -> some View {
        PageSignatureCanvasView(
            imageURL: page.sourceKind == .pdfImport
                ? store.thumbnailURL(docID: doc.id, page: page)
                : store.displayImageURL(docID: doc.id, page: page),
            fallbackPixelSize: CGSize(width: CGFloat(page.pixelWidth), height: CGFloat(page.pixelHeight)),
            signatures: page.edits.signatures,
            editingSession: $signatureSession,
            isEditingMode: true,
            onSelectSignature: { _ in },
            onDeleteEditingSignature: { handleDeleteEditingSignature() }
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func pageStage(for doc: ScanDocument) -> some View {
        TabView(selection: $currentPageIndex) {
            ForEach(Array(doc.pages.enumerated()), id: \.element.id) { idx, page in
                ZStack {
                    PageSignatureCanvasView(
                        imageURL: page.sourceKind == .pdfImport
                            ? store.thumbnailURL(docID: doc.id, page: page)
                            : store.displayImageURL(docID: doc.id, page: page),
                        fallbackPixelSize: CGSize(width: CGFloat(page.pixelWidth), height: CGFloat(page.pixelHeight)),
                        signatures: page.edits.signatures,
                        editingSession: $signatureSession,
                        isEditingMode: false,
                        onSelectSignature: { tappedSig in
                            signatureSession = SignatureEditingSession(
                                documentID: doc.id,
                                pageID: page.id,
                                signature: tappedSig,
                                processingRevision: page.edits.processingRevision,
                                isNewSignature: false
                            )
                        },
                        onDeleteEditingSignature: {}
                    )
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    if store.processingPageIDs.contains(page.id) {
                        VStack {
                            Spacer()
                            HStack(spacing: 8) {
                                ProgressView()
                                    .scaleEffect(0.85)
                                Text("Making text searchable…")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(PaperkeepTheme.surface.opacity(0.95)))
                            .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                            .padding(.bottom, 16)
                        }
                    } else if !page.edits.signatures.isEmpty {
                        VStack {
                            Spacer()
                            Text("Tap signature to move or resize")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(PaperkeepTheme.surface.opacity(0.92)))
                                .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                                .padding(.bottom, 12)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
    }

    // MARK: - Accessible Page Navigator Bar (Never Swipe-Only!)

    private func pageNavigatorBar(count: Int) -> some View {
        HStack(spacing: 14) {
            Button {
                withAnimation(PaperkeepTheme.controlPressAnimation(reduceMotion: reduceMotion)) {
                    currentPageIndex = max(0, currentPageIndex - 1)
                }
            } label: {
                Label("Previous", systemImage: "chevron.left")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(currentPageIndex > 0 ? PaperkeepTheme.inkPrimary : PaperkeepTheme.inkSecondary.opacity(0.4))
                    .frame(minWidth: 96, minHeight: 44)
                    .background(Capsule().fill(PaperkeepTheme.surface))
                    .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
            }
            .disabled(currentPageIndex == 0)

            Spacer()

            Button {
                showingOrganizerSheet = true
            } label: {
                Text("Page \(min(currentPageIndex + 1, count)) of \(count)")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
            }
            .accessibilityHint("Double tap to reorder pages")

            Spacer()

            Button {
                withAnimation(PaperkeepTheme.controlPressAnimation(reduceMotion: reduceMotion)) {
                    currentPageIndex = min(count - 1, currentPageIndex + 1)
                }
            } label: {
                HStack(spacing: 4) {
                    Text("Next")
                    Image(systemName: "chevron.right")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(currentPageIndex < count - 1 ? PaperkeepTheme.inkPrimary : PaperkeepTheme.inkSecondary.opacity(0.4))
                .frame(minWidth: 96, minHeight: 44)
                .background(Capsule().fill(PaperkeepTheme.surface))
                .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
            }
            .disabled(currentPageIndex >= count - 1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    // MARK: - Bottom Action Dock (Giant "Send or Print" + Calm Secondary Tools)

    private func bottomActionDock(for doc: ScanDocument) -> some View {
        VStack(spacing: 12) {
            Button {
                showingSendOptions = true
            } label: {
                HStack(spacing: 12) {
                    if isPreparingAction || store.isExporting {
                        ProgressView()
                            .tint(PaperkeepTheme.forestOnPrimary)
                    } else {
                        Image(systemName: "square.and.arrow.up.fill")
                            .font(.title3.weight(.bold))
                    }
                    Text(store.isExporting ? "Preparing PDF…" : "Send or Print")
                        .font(.title3.weight(.bold))
                }
                .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                .frame(maxWidth: .infinity, minHeight: 60)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(PaperkeepTheme.forestPrimary)
                )
            }
            .disabled(isPreparingAction || store.isExporting)
            .buttonStyle(PaperkeepTactileButtonStyle())
            .accessibilityIdentifier("review.sendOrPrintButton")

            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        secondaryDockButton(title: "Add Page", icon: "plus.viewfinder") {
                            retakeTargetPageID = nil
                            showingAddPageCamera = true
                        }
                        secondaryDockButton(title: "Edit", icon: "slider.horizontal.3") {
                            showingEditSheet = true
                        }
                        secondaryDockButton(title: "Sign", icon: "signature") {
                            showingSignatureSheet = true
                        }
                        secondaryDockButton(title: "Pages", icon: "rectangle.stack") {
                            showingOrganizerSheet = true
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        secondaryDockButton(title: "Add Page", icon: "plus.viewfinder") {
                            retakeTargetPageID = nil
                            showingAddPageCamera = true
                        }

                        secondaryDockButton(title: "Edit", icon: "slider.horizontal.3") {
                            showingEditSheet = true
                        }

                        secondaryDockButton(title: "Sign", icon: "signature") {
                            showingSignatureSheet = true
                        }

                        secondaryDockButton(title: "Pages", icon: "rectangle.stack") {
                            showingOrganizerSheet = true
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .background(
            PaperkeepTheme.surface
                .overlay(alignment: .top) {
                    Rectangle().fill(PaperkeepTheme.hairline).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func secondaryDockButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(PaperkeepTheme.inkPrimary)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(PaperkeepTheme.canvas)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
    }

    // MARK: - Send or Print Sheet (3 Giant Unmistakable Actions)

    private var sendAndPrintSheet: some View {
        NavigationStack {
            VStack(spacing: 14) {
                sendActionRow(
                    title: "Share PDF",
                    subtitle: "Send by Mail, Messages, AirDrop, or Save to Files",
                    icon: "doc.fill",
                    isPrimary: true
                ) {
                    showingSendOptions = false
                    Task { await exportAndSharePDF() }
                }

                sendActionRow(
                    title: "Export to Word / Pages (.docx)",
                    subtitle: "Editable headings, lists & tables — opens in Microsoft Word and Apple Pages",
                    icon: "doc.richtext.fill",
                    isPrimary: false
                ) {
                    showingSendOptions = false
                    showingWordExportSheet = true
                }

                sendActionRow(
                    title: "Print",
                    subtitle: "Print directly to any AirPrint printer",
                    icon: "printer.fill",
                    isPrimary: false
                ) {
                    showingSendOptions = false
                    Task { await exportAndPrintPDF() }
                }

                sendActionRow(
                    title: "Save Image to Photos",
                    subtitle: "Saves this scanned page into your Photos library",
                    icon: "photo.badge.arrow.down",
                    isPrimary: false
                ) {
                    showingSendOptions = false
                    Task { await saveCurrentPageToPhotos() }
                }

                Spacer()
            }
            .padding(20)
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Send or Print")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { showingSendOptions = false }
                }
            }
        }
    }

    private func sendActionRow(
        title: String,
        subtitle: String,
        icon: String,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(isPrimary ? PaperkeepTheme.forestOnPrimary : PaperkeepTheme.forestPrimary)
                    .frame(width: 44, height: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isPrimary ? .white.opacity(0.18) : PaperkeepTheme.surfaceSubtle)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(isPrimary ? PaperkeepTheme.forestOnPrimary : PaperkeepTheme.inkPrimary)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(isPrimary ? PaperkeepTheme.forestOnPrimary.opacity(0.88) : PaperkeepTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(isPrimary ? PaperkeepTheme.forestPrimary : PaperkeepTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(isPrimary ? Color.clear : PaperkeepTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
    }

    // MARK: - Calm Page Edit Sheet (Rotate, Crop, Look Presets, Retake, Remove)

    private func pageEditSheet(page: ScannedPage) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if page.sourceKind != .pdfImport {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Page Look")
                                .font(.headline)
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                                ForEach(EnhancementPreset.allCases, id: \.self) { preset in
                                    let selected = page.edits.enhancement == preset
                                    Button {
                                        Task { await store.updateEnhancement(docID: documentID, pageID: page.id, preset: preset) }
                                    } label: {
                                        Text(preset.plainEnglishLabel)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(selected ? PaperkeepTheme.forestOnPrimary : PaperkeepTheme.inkPrimary)
                                            .frame(maxWidth: .infinity, minHeight: 50)
                                            .background(
                                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                    .fill(selected ? PaperkeepTheme.forestPrimary : PaperkeepTheme.surface)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                    .strokeBorder(selected ? Color.clear : PaperkeepTheme.hairline, lineWidth: 1)
                                            )
                                    }
                                    .buttonStyle(PaperkeepTactileButtonStyle())
                                }
                            }
                        }

                        VStack(spacing: 10) {
                            editActionButton(title: "Exposure, Contrast & Lighting", icon: "sun.max") {
                                showingEditSheet = false
                                showingAdjustmentsSheet = true
                            }

                            editActionButton(title: "Rotate Right (90°)", icon: "rotate.right") {
                                Task { await store.rotatePage(docID: documentID, pageID: page.id, clockwise: true) }
                            }

                            editActionButton(title: "Adjust Corners & Crop", icon: "crop") {
                                showingEditSheet = false
                                showingCropSheet = true
                            }

                            editActionButton(title: "Trim Blank Margins", icon: "arrow.down.right.and.arrow.up.left") {
                                showingEditSheet = false
                                Task { await store.trimBlankMargins(docID: documentID, pageID: page.id) }
                            }

                            editActionButton(title: "Retake This Page", icon: "camera.rotate") {
                                showingEditSheet = false
                                retakeTargetPageID = page.id
                                showingAddPageCamera = true
                            }
                        }
                    } else {
                        Text("This page was imported directly from a PDF to keep every word crisp.")
                            .font(.callout)
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                    }

                    Button(role: .destructive) {
                        showingEditSheet = false
                        Task {
                            await store.deletePage(docID: documentID, pageID: page.id)
                            if let count = document?.pages.count, count > 0 {
                                currentPageIndex = min(currentPageIndex, count - 1)
                            }
                        }
                    } label: {
                        Label("Remove This Page", systemImage: "trash")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.destructive)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(PaperkeepTheme.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(PaperkeepTheme.destructive.opacity(0.35), lineWidth: 1)
                            )
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Edit Page \(currentPageIndex + 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingEditSheet = false }
                        .font(.headline)
                }
            }
        }
    }

    private func editActionButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.forestPrimary)
                    .frame(width: 30)
                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(PaperkeepTheme.inkSecondary)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(PaperkeepTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
    }

    // MARK: - Copy Words Sheet

    private var extractedTextSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ScrollView {
                    Text(copiedTextContent.isEmpty ? "No readable words were found on this scan yet." : copiedTextContent)
                        .font(.body)
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(PaperkeepTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                )

                if !copiedTextContent.isEmpty {
                    Button {
                        UIPasteboard.general.string = copiedTextContent
                        showingCopiedTextSheet = false
                        store.showBanner("Copied all words to clipboard.")
                    } label: {
                        Label("Copy All Words", systemImage: "doc.on.doc.fill")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
                    }
                    .buttonStyle(PaperkeepTactileButtonStyle())
                }
            }
            .padding(20)
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Words on This Scan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingCopiedTextSheet = false }
                }
            }
        }
    }

    private var emptyDocumentRecoveryView: some View {
        VStack(spacing: 18) {
            Image(systemName: "doc.badge.plus")
                .font(.system(size: 46))
                .foregroundStyle(PaperkeepTheme.warmGold)
            Text("No pages in this scan")
                .font(.title3.weight(.bold))
            HStack(spacing: 12) {
                if store.canUndo(docID: documentID) {
                    Button("Undo") {
                        Task { await store.undo(docID: documentID) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PaperkeepTheme.forestPrimary)
                }
                Button("Add Page") {
                    showingAddPageCamera = true
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(28)
    }

    // MARK: - Action Implementations

    private func exportAndSharePDF() async {
        isPreparingAction = true
        defer { isPreparingAction = false }
        do {
            let result = try await store.exportSearchablePDF(docID: documentID)
            shareFileURL = result.fileURL
        } catch {
            store.showBanner(error.localizedDescription)
        }
    }

    private func exportAndPrintPDF() async {
        isPreparingAction = true
        defer { isPreparingAction = false }
        do {
            let result = try await store.exportSearchablePDF(docID: documentID)
            AirPrintHelper.printPDF(at: result.fileURL, jobName: document?.title ?? "Paperkeep Scan")
        } catch {
            store.showBanner(error.localizedDescription)
        }
    }

    private func saveCurrentPageToPhotos() async {
        guard let page = currentPage else { return }
        let url = store.displayImageURL(docID: documentID, page: page)
        if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
            store.showBanner("Saved page image to Photos.")
        } else {
            store.showBanner("Could not save image to Photos.")
        }
    }

    private func openExtractedText() async {
        copiedTextContent = await store.fullRecognizedText(for: documentID)
        showingCopiedTextSheet = true
    }

    private func commitEditingSignature() async {
        guard let session = signatureSession else { return }
        signatureSession = nil
        if session.isNewSignature {
            let sig = SignaturePlacement(
                id: session.signatureID,
                strokes: session.strokes,
                placementRect: session.draftPlacement,
                inkHex: session.draftInk
            )
            await store.addSignature(
                docID: session.documentID,
                pageID: session.pageID,
                signature: sig,
                expectedProcessingRevision: session.processingRevision
            )
        } else if session.draftPlacement != session.originalPlacement || session.draftInk != session.originalInk {
            await store.updateSignature(
                docID: session.documentID,
                pageID: session.pageID,
                signatureID: session.signatureID,
                placementRect: session.draftPlacement,
                inkHex: session.draftInk,
                expectedProcessingRevision: session.processingRevision
            )
        }
    }

    private func handleDeleteEditingSignature() {
        guard let session = signatureSession else { return }
        signatureSession = nil
        if !session.isNewSignature {
            Task {
                await store.removeSignature(
                    docID: session.documentID,
                    pageID: session.pageID,
                    signatureID: session.signatureID,
                    expectedProcessingRevision: session.processingRevision
                )
            }
        }
    }
}
