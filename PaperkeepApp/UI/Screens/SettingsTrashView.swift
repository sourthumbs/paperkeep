import PaperkeepCore
import SwiftUI

/// Settings & 30-Day Recoverable Trash Archive.
/// Every toggle uses plain English and defaults to the safest elderly-friendly setting.
public struct SettingsTrashView: View {
    @Bindable public var store: PaperkeepStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmPermanentDelete: ScanDocument?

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
                    if store.trashedDocuments.isEmpty {
                        HStack(spacing: 12) {
                            Image(systemName: "trash")
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                            Text("Trash is empty")
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                        .padding(.vertical, 6)
                    } else {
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
                                        confirmPermanentDelete = doc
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
            .alert("Delete Forever?", isPresented: Binding(
                get: { confirmPermanentDelete != nil },
                set: { if !$0 { confirmPermanentDelete = nil } }
            )) {
                Button("Delete Forever", role: .destructive) {
                    if let doc = confirmPermanentDelete {
                        Task { await store.permanentlyDelete(docID: doc.id) }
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
