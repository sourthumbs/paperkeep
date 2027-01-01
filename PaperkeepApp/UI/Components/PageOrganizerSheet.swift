import PaperkeepCore
import SwiftUI

/// Accessible page organizer supporting BOTH drag-and-drop AND explicit Move Earlier / Move Later / Remove buttons
/// so users with tremor, arthritis, or VoiceOver can reorder multi-page scans effortlessly.
public struct PageOrganizerSheet: View {
    @Bindable public var store: PaperkeepStore
    public let documentID: UUID
    @Environment(\.dismiss) private var dismiss

    public init(store: PaperkeepStore, documentID: UUID) {
        self.store = store
        self.documentID = documentID
    }

    private var pages: [ScannedPage] {
        store.document(id: documentID)?.pages ?? []
    }

    public var body: some View {
        NavigationStack {
            List {
                ForEach(Array(pages.enumerated()), id: \.element.id) { idx, page in
                    HStack(spacing: 14) {
                        BoundedDiskImageView(
                            url: store.thumbnailURL(docID: documentID, page: page),
                            maxPixelSize: 200,
                            contentMode: .fill
                        )
                        .frame(width: 54, height: 70)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Page \(idx + 1)")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                            Text(page.isCardBackSide ? "Card Back" : page.edits.enhancement.plainEnglishLabel)
                                .font(.footnote)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }

                        Spacer()

                        HStack(spacing: 8) {
                            Button {
                                Task { await store.movePage(docID: documentID, fromIndex: idx, toIndex: idx - 1) }
                            } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(idx > 0 ? PaperkeepTheme.forestPrimary : PaperkeepTheme.inkSecondary.opacity(0.3))
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.borderless)
                            .disabled(idx == 0)
                            .accessibilityLabel("Move Page \(idx + 1) earlier")

                            Button {
                                Task { await store.movePage(docID: documentID, fromIndex: idx, toIndex: idx + 1) }
                            } label: {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(idx < pages.count - 1 ? PaperkeepTheme.forestPrimary : PaperkeepTheme.inkSecondary.opacity(0.3))
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.borderless)
                            .disabled(idx >= pages.count - 1)
                            .accessibilityLabel("Move Page \(idx + 1) later")

                            Button(role: .destructive) {
                                Task { await store.deletePage(docID: documentID, pageID: page.id) }
                            } label: {
                                Image(systemName: "trash.circle")
                                    .font(.title2)
                                    .foregroundStyle(PaperkeepTheme.destructive)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove Page \(idx + 1)")
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onMove { source, destination in
                    guard let from = source.first else { return }
                    let to = destination > from ? destination - 1 : destination
                    Task { await store.movePage(docID: documentID, fromIndex: from, toIndex: to) }
                }
            }
            .navigationTitle("Organize Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if store.canUndo(docID: documentID) {
                        Button("Undo") {
                            Task { await store.undo(docID: documentID) }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .font(.headline)
                }
            }
        }
    }
}
