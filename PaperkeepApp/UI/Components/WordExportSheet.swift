import PaperkeepCore
import SwiftUI
import UIKit

/// Calm, elderly-friendly Structured Word / Apple Pages (`.docx`) Preview, Review & Export Sheet.
/// Shows reconstructed Headings, Paragraphs, Lists & Tables, surfaces any low-confidence words honestly,
/// lets the user tap any block to fix a word before exporting, and exports a standards-compliant `.docx`.
public struct WordExportSheet: View {
    @Bindable public var store: PaperkeepStore
    public let documentID: UUID
    public var onShareFile: (URL) -> Void
    public var onDismiss: () -> Void

    @State private var structuredDoc: StructuredDocument?
    @State private var isAnalyzing = true
    @State private var isWritingFile = false
    @State private var errorText: String?

    @State private var editingLocation: (pageIdx: Int, blockIdx: Int, tableRow: Int?, tableCol: Int?)?
    @State private var editDraftText: String = ""

    public init(
        store: PaperkeepStore,
        documentID: UUID,
        onShareFile: @escaping (URL) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.documentID = documentID
        self.onShareFile = onShareFile
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                PaperkeepTheme.canvas.ignoresSafeArea()

                if isAnalyzing {
                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.25)
                        Text("Reading & structuring document…")
                            .font(.headline)
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        Text("Detecting headings, paragraphs, lists, and tables on your iPhone.")
                            .font(.callout)
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                } else if let errorText {
                    VStack(spacing: 16) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 44))
                            .foregroundStyle(PaperkeepTheme.warmGold)
                        Text(errorText)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button("Close", action: onDismiss)
                            .buttonStyle(.borderedProminent)
                            .tint(PaperkeepTheme.forestPrimary)
                    }
                } else if let doc = structuredDoc {
                    VStack(spacing: 0) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if !doc.warnings.isEmpty {
                                    lowConfidenceBanner(warnings: doc.warnings)
                                }

                                Text("Tap any paragraph or heading below to fix a word before saving.")
                                    .font(.footnote)
                                    .foregroundStyle(PaperkeepTheme.inkSecondary)

                                ForEach(Array(doc.pages.enumerated()), id: \.element.id) { pIdx, page in
                                    VStack(alignment: .leading, spacing: 12) {
                                        if doc.pages.count > 1 {
                                            Text("Page \(page.pageNumber)")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(PaperkeepTheme.warmGold)
                                                .textCase(.uppercase)
                                        }

                                        ForEach(Array(page.blocks.enumerated()), id: \.element.id) { bIdx, block in
                                            blockCard(block: block, pageIdx: pIdx, blockIdx: bIdx)
                                        }
                                    }
                                    .padding(18)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .fill(PaperkeepTheme.surface)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                                    )
                                }
                            }
                            .padding(20)
                        }

                        bottomExportBar(doc: doc)
                    }
                }
            }
            .navigationTitle("Word / Pages Document")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onDismiss)
                }
            }
            .task {
                await analyzeDocument()
            }
            .alert("Edit Text", isPresented: Binding(
                get: { editingLocation != nil },
                set: { if !$0 { editingLocation = nil } }
            )) {
                TextField("Text", text: $editDraftText, axis: .vertical)
                Button("Save") {
                    commitBlockEdit()
                }
                Button("Cancel", role: .cancel) {
                    editingLocation = nil
                }
            } message: {
                Text("Correct any misread word before exporting to Word or Apple Pages.")
            }
        }
    }

    // MARK: - Honest Low-Confidence Warning Banner

    private func lowConfidenceBanner(warnings: [RecognitionWarning]) -> some View {
        let previewWords = Array(Set(warnings.map(\.wordText))).prefix(6).joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 6) {
            Label("\(warnings.count) faint or uncertain word\(warnings.count == 1 ? "" : "s") detected", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(PaperkeepTheme.warmGold)
            Text("Please double-check: \(previewWords)")
                .font(.footnote)
                .foregroundStyle(PaperkeepTheme.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PaperkeepTheme.warmGold.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PaperkeepTheme.warmGold.opacity(0.5), lineWidth: 1)
        )
    }

    // MARK: - Formatted Block Preview Cards

    @ViewBuilder
    private func blockCard(block: DocumentBlock, pageIdx: Int, blockIdx: Int) -> some View {
        switch block {
        case .heading(_, let level, let text, _, _):
            Button {
                startEditing(pageIdx: pageIdx, blockIdx: blockIdx, text: text)
            } label: {
                Text(text)
                    .font(level <= 1 ? .title2.weight(.bold) : (level == 2 ? .title3.weight(.bold) : .headline.weight(.bold)))
                    .foregroundStyle(PaperkeepTheme.forestPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)

        case .paragraph(_, let text, _, _):
            Button {
                startEditing(pageIdx: pageIdx, blockIdx: blockIdx, text: text)
            } label: {
                Text(text)
                    .font(.body)
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)

        case .listItem(_, let kind, let text, _):
            Button {
                startEditing(pageIdx: pageIdx, blockIdx: blockIdx, text: text)
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Text({
                        switch kind {
                        case .bullet: return "•"
                        case .ordered(let m): return m
                        }
                    }())
                    .font(.body.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.forestPrimary)
                    Text(text)
                        .font(.body)
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .multilineTextAlignment(.leading)
                }
            }
            .buttonStyle(.plain)

        case .table(_, let rows, let hasHeader, _):
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    HStack(spacing: 8) {
                        ForEach(Array(row.enumerated()), id: \.offset) { cIdx, cell in
                            Button {
                                startEditing(pageIdx: pageIdx, blockIdx: blockIdx, text: cell, tableRow: rIdx, tableCol: cIdx)
                            } label: {
                                Text(cell.isEmpty ? "—" : cell)
                                    .font(hasHeader && rIdx == 0 ? .footnote.weight(.bold) : .footnote)
                                    .foregroundStyle(cell.isEmpty ? PaperkeepTheme.inkSecondary : PaperkeepTheme.inkPrimary)
                                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Row \(rIdx + 1) column \(cIdx + 1): \(cell.isEmpty ? "empty" : cell). Double tap to edit.")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(hasHeader && rIdx == 0 ? PaperkeepTheme.surfaceSubtle : Color.clear)
                    if rIdx < rows.count - 1 {
                        Divider()
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - Bottom Export Bar

    private func bottomExportBar(doc: StructuredDocument) -> some View {
        VStack(spacing: 10) {
            Button {
                Task { await exportAndShare(doc: doc) }
            } label: {
                HStack(spacing: 10) {
                    if isWritingFile {
                        ProgressView().tint(PaperkeepTheme.forestOnPrimary)
                    } else {
                        Image(systemName: "doc.richtext.fill")
                            .font(.title3.weight(.semibold))
                    }
                    Text(isWritingFile ? "Creating Word File…" : "Share Word / Pages (.docx)")
                        .font(.headline.weight(.bold))
                }
                .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                .frame(maxWidth: .infinity, minHeight: 58)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
            }
            .disabled(isWritingFile || doc.totalBlockCount == 0)
            .buttonStyle(PaperkeepTactileButtonStyle())

            Button {
                UIPasteboard.general.string = doc.plainTextSummary
                store.showBanner("Copied structured text to clipboard.")
                onDismiss()
            } label: {
                Label("Copy Formatted Text", systemImage: "doc.on.doc")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.canvas))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            PaperkeepTheme.surface
                .overlay(alignment: .top) { Rectangle().fill(PaperkeepTheme.hairline).frame(height: 1) }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - Actions

    private func analyzeDocument() async {
        isAnalyzing = true
        defer { isAnalyzing = false }
        do {
            let result = try await store.buildStructuredDocument(docID: documentID)
            if result.totalBlockCount == 0 {
                errorText = "No readable text was found on this scan."
            } else {
                structuredDoc = result
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func startEditing(pageIdx: Int, blockIdx: Int, text: String, tableRow: Int? = nil, tableCol: Int? = nil) {
        editDraftText = text
        editingLocation = (pageIdx, blockIdx, tableRow, tableCol)
    }

    private func commitBlockEdit() {
        guard let loc = editingLocation, var doc = structuredDoc else { return }
        let updated = editDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard doc.pages.indices.contains(loc.pageIdx),
              doc.pages[loc.pageIdx].blocks.indices.contains(loc.blockIdx) else {
            editingLocation = nil
            return
        }
        switch doc.pages[loc.pageIdx].blocks[loc.blockIdx] {
        case .heading(let id, let level, _, let align, _):
            if !updated.isEmpty {
                doc.pages[loc.pageIdx].blocks[loc.blockIdx] = .heading(id: id, level: level, text: updated, alignment: align, confidence: 1.0)
            }
        case .paragraph(let id, _, let align, _):
            if !updated.isEmpty {
                doc.pages[loc.pageIdx].blocks[loc.blockIdx] = .paragraph(id: id, text: updated, alignment: align, confidence: 1.0)
            }
        case .listItem(let id, let kind, _, _):
            if !updated.isEmpty {
                doc.pages[loc.pageIdx].blocks[loc.blockIdx] = .listItem(id: id, kind: kind, text: updated, confidence: 1.0)
            }
        case .table(let id, var rows, let hasHeader, _):
            if let r = loc.tableRow, let c = loc.tableCol, rows.indices.contains(r), rows[r].indices.contains(c) {
                rows[r][c] = updated // Allows clearing or correcting any cell (M6.1 P0.1)!
                doc.pages[loc.pageIdx].blocks[loc.blockIdx] = .table(id: id, rows: rows, hasHeaderRow: hasHeader, confidence: 1.0)
            }
        }
        structuredDoc = doc
        editingLocation = nil
    }

    private func exportAndShare(doc: StructuredDocument) async {
        isWritingFile = true
        defer { isWritingFile = false }
        do {
            let res = try await store.exportWordDocument(docID: documentID, structuredDocument: doc)
            onShareFile(res.fileURL)
        } catch {
            store.showBanner(error.localizedDescription)
        }
    }
}
