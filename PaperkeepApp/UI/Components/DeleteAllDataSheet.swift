import PaperkeepCore
import SwiftUI

/// Dedicated elderly-first, two-stage confirmation sheet for Settings → "Delete All Data".
/// - Stage 1: Honest authoritative inventory of everything on this iPhone + optional Backup button (never auto-deletes after backup!).
/// - Stage 2: Native destructive confirmation dialog checking live blockers & inventory changes right before reset.
/// - Never requires typing "DELETE" (accessible for arthritis, low vision, and VoiceOver!).
public struct DeleteAllDataSheet: View {
    @Bindable public var store: PaperkeepStore
    public var onResetComplete: () -> Void
    public var onCancel: () -> Void

    @State private var inventory: ResetInventory?
    @State private var blockerMessage: String?
    @State private var showingBackupSheet = false
    @State private var showingStageTwoConfirmation = false
    @State private var confirmedInventorySnapshot: ResetInventory?
    @State private var isResetting = false
    @State private var didCompleteReset = false
    @State private var errorMessage: String?

    public init(
        store: PaperkeepStore,
        onResetComplete: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.store = store
        self.onResetComplete = onResetComplete
        self.onCancel = onCancel
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if didCompleteReset {
                        completionCard
                    } else if isResetting {
                        progressCard
                    } else {
                        stageOneReviewContent
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Delete All Data")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isResetting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !didCompleteReset {
                        Button("Cancel", action: onCancel)
                            .disabled(isResetting)
                    }
                }
            }
            .task {
                await refreshInventoryAndBlockers()
            }
            .sheet(isPresented: $showingBackupSheet) {
                CreateBackupSheet(store: store, isAirDropTransfer: false) {
                    showingBackupSheet = false
                    // Never auto-continue to deletion after backup; just refresh inventory cleanly!
                    Task { await refreshInventoryAndBlockers() }
                }
            }
            .confirmationDialog(
                stageTwoTitle,
                isPresented: $showingStageTwoConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete All Data", role: .destructive) {
                    Task { await executeConfirmedReset() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You cannot undo this action. Files and backups you saved elsewhere will not be changed.")
            }
        }
    }

    private var stageTwoTitle: String {
        let inv = confirmedInventorySnapshot ?? inventory
        if inv?.completeness == .unavailable {
            return "Permanently delete all local scans and reset Paperkeep?"
        }
        let count = inv?.totalDocumentCount ?? 0
        if count == 0 {
            return "Permanently delete all local data and reset Paperkeep?"
        }
        return "Permanently delete \(count) scan\(count == 1 ? "" : "s") and reset Paperkeep?"
    }

    @ViewBuilder
    private var stageOneReviewContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(PaperkeepTheme.destructive)
                Text("Delete All Paperkeep Data?")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
            }

            Text("This will permanently remove from this iPhone:")
                .font(.callout.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)

            if let inv = inventory {
                VStack(alignment: .leading, spacing: 8) {
                    if inv.completeness == .unavailable {
                        inventoryLine(icon: "exclamationmark.circle.fill", text: "All local scans and files in Paperkeep (exact count unavailable)")
                    } else {
                        inventoryLine(icon: "doc.text.fill", text: "\(inv.activeDocumentCount) scan\(inv.activeDocumentCount == 1 ? "" : "s")")
                        inventoryLine(icon: "trash.fill", text: "\(inv.trashedDocumentCount) scan\(inv.trashedDocumentCount == 1 ? "" : "s") in Trash")
                        inventoryLine(icon: "folder.fill", text: "\(inv.folderCount) folder\(inv.folderCount == 1 ? "" : "s")")
                        inventoryLine(icon: "tag.fill", text: "\(inv.tagCount) tag\(inv.tagCount == 1 ? "" : "s")")
                        if inv.unreadableItemCount > 0 {
                            inventoryLine(icon: "doc.badge.ellipsis", text: "Plus \(inv.unreadableItemCount) damaged local file\(inv.unreadableItemCount == 1 ? "" : "s")")
                        }
                    }
                }
                .padding(.vertical, 4)
            } else {
                ProgressView()
                    .padding(.vertical, 8)
            }

            Text("Your signatures, edits, saved text, temporary files, and settings will also be removed.")
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("Backups and files you saved elsewhere (such as iCloud Drive, Google Drive, Dropbox, Photos, or AirDrop) will remain untouched.")
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Label("This cannot be undone.", systemImage: "hand.raised.fill")
                .font(.callout.weight(.bold))
                .foregroundStyle(PaperkeepTheme.destructive)
                .padding(.top, 4)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))

        if let blockerMessage {
            HStack(spacing: 10) {
                Image(systemName: "clock.fill")
                    .foregroundStyle(PaperkeepTheme.warmGold)
                Text(blockerMessage)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.goldWash))
        }

        if let errorMessage {
            Text(errorMessage)
                .font(.callout.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.destructive)
                .fixedSize(horizontal: false, vertical: true)
        }

        // Optional safety ramp: let users save a backup first (never auto-continues to deletion!)
        if (inventory?.activeDocumentCount ?? 0) > 0 {
            VStack(alignment: .leading, spacing: 8) {
                if (inventory?.trashedDocumentCount ?? 0) > 0 {
                    Text("Backups include your active scans only. Restore anything you want to keep from Trash first.")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    showingBackupSheet = true
                } label: {
                    Label("Create a Backup First", systemImage: "lock.doc.fill")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
                }
                .buttonStyle(PaperkeepTactileButtonStyle())
            }
        } else if (inventory?.trashedDocumentCount ?? 0) > 0 {
            Text("All of your scans are currently in Trash. Restore anything you want to back up before deleting all data.")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Button {
            Task { await requestStageTwoConfirmation() }
        } label: {
            Text("Continue to Delete")
                .font(.headline.weight(.bold))
                .foregroundStyle(blockerMessage == nil ? PaperkeepTheme.destructive : PaperkeepTheme.inkSecondary)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(blockerMessage == nil ? PaperkeepTheme.destructive.opacity(0.55) : PaperkeepTheme.hairline, lineWidth: 1.5)
                )
        }
        .disabled(blockerMessage != nil || inventory == nil)
        .buttonStyle(PaperkeepTactileButtonStyle())

        Button(action: onCancel) {
            Text("Cancel")
                .font(.headline.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surfaceSubtle))
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
    }

    private var progressCard: some View {
        VStack(spacing: 14) {
            ProgressView()
                .scaleEffect(1.1)
                .tint(PaperkeepTheme.forestPrimary)
            Text("Deleting Local Data…")
                .font(.headline.weight(.bold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
            Text("Removing all scans, folders, tags, and settings from this iPhone.")
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
    }

    private var completionCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(PaperkeepTheme.forestPrimary)
            Text("Paperkeep Has Been Reset")
                .font(.title2.weight(.bold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
                .multilineTextAlignment(.center)
            Text("Your scans and settings have been removed from this iPhone. Files and backups you saved elsewhere have not been changed.")
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button(action: onResetComplete) {
                Text("Done")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
            }
            .buttonStyle(PaperkeepTactileButtonStyle())
            .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
    }

    private func inventoryLine(icon: String, text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(PaperkeepTheme.forestPrimary)
                .frame(width: 24)
            Text(text)
                .font(.body.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
        }
    }

    private func refreshInventoryAndBlockers() async {
        inventory = await store.inspectResetInventory()
        blockerMessage = await store.activeResetBlockerDescription()
    }

    private func requestStageTwoConfirmation() async {
        errorMessage = nil
        let freshBlocker = await store.activeResetBlockerDescription()
        if let freshBlocker {
            blockerMessage = freshBlocker
            return
        }
        let freshInventory = await store.inspectResetInventory()
        if let prev = inventory, freshInventory != prev {
            // Inventory changed while user was reading Stage 1 -> refresh summary and require another tap!
            inventory = freshInventory
            errorMessage = "Your scan list just updated. Please review the updated numbers above and tap Continue to Delete again."
            return
        }
        confirmedInventorySnapshot = freshInventory
        showingStageTwoConfirmation = true
    }

    private func executeConfirmedReset() async {
        errorMessage = nil
        // Final check that inventory didn't change between Stage 1 and Stage 2 confirmation!
        let latestInventory = await store.inspectResetInventory()
        if let snapshot = confirmedInventorySnapshot, latestInventory != snapshot {
            inventory = latestInventory
            errorMessage = "Your library changed before deletion started. Please review the updated summary and confirm again."
            return
        }
        isResetting = true
        defer { isResetting = false }
        do {
            try await store.resetAllLocalData()
            didCompleteReset = true
        } catch {
            errorMessage = error.localizedDescription
            await refreshInventoryAndBlockers()
        }
    }
}
