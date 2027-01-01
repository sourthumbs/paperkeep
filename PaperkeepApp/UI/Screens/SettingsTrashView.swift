import PaperkeepCore
import SwiftUI

/// Settings & 30-Day Recoverable Trash Archive.
/// Every toggle uses plain English and defaults to the safest elderly-friendly setting.
public struct SettingsTrashView: View {
    private struct FrozenActiveSelection: Equatable {
        let documentIDs: [UUID]
    }

    private struct FrozenPermanentDeleteRequest: Equatable {
        let title: String
        let target: FrozenTrashTarget
    }

    @Bindable public var store: PaperkeepStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmPermanentDelete: FrozenPermanentDeleteRequest?
    @State private var confirmMoveAllSelection: FrozenActiveSelection?
    @State private var confirmEmptyTrashTargets: [FrozenTrashTarget]?
    @State private var showingDeleteAllDataSheet = false

    public init(store: PaperkeepStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("100% Free & Private Forever", systemImage: "checkmark.shield.fill")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.forestPrimary)
                        Text("Paperkeep has zero subscriptions, zero ads, zero watermarks, zero accounts, and zero analytics or network tracking. All scanning and text recognition run 100% on this device (and participate only in your own iOS device backup if you enable backups in iOS Settings).")
                            .font(.callout)
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 6)
                }

                Section("Scanning Comfort") {
                    Toggle(isOn: $store.autoCaptureEnabled) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Automatic Capture")
                                .font(.body.weight(.semibold))
                            Text("Takes the photo automatically when you hold still. You can always tap the big button instead.")
                                .font(.footnote)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                    }
                    .tint(PaperkeepTheme.forestPrimary)

                    Toggle(isOn: $store.voiceGuidanceEnabled) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Spoken Camera Hints")
                                .font(.body.weight(.semibold))
                            Text("Calmly reads framing tips like \"Hold still\" and \"Turn the card over.\" Never reads your document's contents aloud.")
                                .font(.footnote)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                    }
                    .tint(PaperkeepTheme.forestPrimary)
                }

                Section {
                    NavigationLink {
                        TransferBackupView(store: store)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "externaldrive.badge.icloud")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                                .frame(width: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Backup & Transfer to New iPhone")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                                Text(
                                    store.lastBackupCreatedAt.map { "Last backup: \($0.formatted(date: .abbreviated, time: .omitted))" }
                                        ?? "Save encrypted backups to iCloud Drive, Google Drive, Dropbox, or AirDrop"
                                )
                                .font(.footnote)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("Backup & Transfer")
                } footer: {
                    Text("Zero Paperkeep servers. Move all your scans, folders, and tags safely whenever you switch iPhones.")
                }

                Section {
                    Button(role: .destructive) {
                        // M9.1 P0.5: Freeze the exact active document UUIDs when confirmation opens!
                        let ids = store.documents.map(\.id)
                        if !ids.isEmpty {
                            confirmMoveAllSelection = FrozenActiveSelection(documentIDs: ids)
                        }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "trash.slash")
                                .font(.title3.weight(.semibold))
                                .frame(width: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Move All Scans to Trash")
                                    .font(.body.weight(.semibold))
                                Text(
                                    store.documents.isEmpty
                                        ? "No active scans to remove"
                                        : "Moves all \(store.documents.count) active scan\(store.documents.count == 1 ? "" : "s") into 30-day Trash"
                                )
                                .font(.footnote)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(store.documents.isEmpty)
                } header: {
                    Text("Storage & Bulk Actions")
                } footer: {
                    Text("Moving scans to Trash keeps them recoverable for 30 days and leaves your folders and tags intact.")
                }

                Section {
                    if store.trashedDocuments.isEmpty {
                        HStack(spacing: 12) {
                            Image(systemName: "trash")
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                            Text("Trash is empty")
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                        .padding(.vertical, 6)
                    } else {
                        HStack(spacing: 10) {
                            Button {
                                Task { _ = await store.restoreAllFromTrash() }
                            } label: {
                                Label("Restore All", systemImage: "arrow.uturn.backward.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(PaperkeepTheme.forestPrimary)

                            Button(role: .destructive) {
                                // M9.2 P0.5: Freeze exact (docID, trashTransactionID) targets when confirmation opens!
                                let targets = store.trashedDocuments.map(FrozenTrashTarget.init(document:))
                                if !targets.isEmpty {
                                    confirmEmptyTrashTargets = targets
                                }
                            } label: {
                                Label("Empty Trash", systemImage: "trash.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 4)

                        ForEach(store.trashedDocuments) { doc in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(doc.title)
                                            .font(.headline)
                                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                                        Text("\(doc.pages.count) page(s) · Kept safely for 30 days")
                                            .font(.footnote)
                                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                                    }
                                    Spacer()
                                }

                                HStack(spacing: 12) {
                                    Button {
                                        Task { await store.restoreFromTrash(docID: doc.id) }
                                    } label: {
                                        Label("Restore", systemImage: "arrow.uturn.backward.circle.fill")
                                            .font(.subheadline.weight(.semibold))
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(PaperkeepTheme.forestPrimary)

                                    Button(role: .destructive) {
                                        // M9.2 P0.5: Bind individual Delete Forever to this exact Trash transaction!
                                        confirmPermanentDelete = FrozenPermanentDeleteRequest(
                                            title: doc.title,
                                            target: FrozenTrashTarget(document: doc)
                                        )
                                    } label: {
                                        Text("Delete Forever")
                                            .font(.subheadline.weight(.semibold))
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                } header: {
                    Text("Trash Archive (30 Days)")
                } footer: {
                    Text("Deleted scans stay here for 30 days so nothing is ever lost by mistake.")
                }

                Section {
                    Button(role: .destructive) {
                        showingDeleteAllDataSheet = true
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.title3.weight(.semibold))
                                .frame(width: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Delete All Data…")
                                    .font(.body.weight(.bold))
                                Text("Permanently erase every scan, folder, tag, and setting on this iPhone")
                                    .font(.footnote)
                                    .foregroundStyle(PaperkeepTheme.inkSecondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("Reset Paperkeep")
                } footer: {
                    Text("For peace of mind before switching or giving away your phone. Backups you saved to Files or cloud drives are never affected.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .font(.headline)
                }
            }
            .alert(
                "Move All \(confirmMoveAllSelection?.documentIDs.count ?? 0) Scans to Trash?",
                isPresented: Binding(
                    get: { confirmMoveAllSelection != nil },
                    set: { if !$0 { confirmMoveAllSelection = nil } }
                )
            ) {
                Button("Move All to Trash", role: .destructive) {
                    if let sel = confirmMoveAllSelection {
                        confirmMoveAllSelection = nil
                        Task { _ = await store.moveAllActiveScansToTrash(frozenIDs: sel.documentIDs) }
                    }
                }
                Button("Cancel", role: .cancel) { confirmMoveAllSelection = nil }
            } message: {
                Text("You can restore them from Trash Archive for 30 days. Your folders and tags will stay intact.")
            }
            .alert(
                "Empty Trash (\(confirmEmptyTrashTargets?.count ?? 0) Scans)?",
                isPresented: Binding(
                    get: { confirmEmptyTrashTargets != nil },
                    set: { if !$0 { confirmEmptyTrashTargets = nil } }
                )
            ) {
                Button("Empty Trash", role: .destructive) {
                    if let targets = confirmEmptyTrashTargets {
                        confirmEmptyTrashTargets = nil
                        Task { _ = await store.emptyTrash(frozenTargets: targets) }
                    }
                }
                Button("Cancel", role: .cancel) { confirmEmptyTrashTargets = nil }
            } message: {
                Text("This permanently deletes only those \(confirmEmptyTrashTargets?.count ?? 0) scans currently in Trash from your iPhone and cannot be undone.")
            }
            .sheet(isPresented: $showingDeleteAllDataSheet) {
                DeleteAllDataSheet(
                    store: store,
                    onResetComplete: {
                        showingDeleteAllDataSheet = false
                        dismiss()
                    },
                    onCancel: {
                        showingDeleteAllDataSheet = false
                    }
                )
            }
            .alert("Delete Forever?", isPresented: Binding(
                get: { confirmPermanentDelete != nil },
                set: { if !$0 { confirmPermanentDelete = nil } }
            )) {
                Button("Delete Forever", role: .destructive) {
                    if let req = confirmPermanentDelete {
                        // M9.2 P0.5: Strictly revalidate `isTrashed == true` AND exact `trashTransactionID`!
                        Task { _ = await store.permanentlyDeleteTrashed(target: req.target) }
                    }
                    confirmPermanentDelete = nil
                }
                Button("Keep in Trash", role: .cancel) {
                    confirmPermanentDelete = nil
                }
            } message: {
                Text("This permanently removes \"\(confirmPermanentDelete?.title ?? "")\" from your iPhone and cannot be undone.")
            }
        }
    }
}
