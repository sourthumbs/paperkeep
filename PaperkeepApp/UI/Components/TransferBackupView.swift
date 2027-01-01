import PaperkeepCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

public extension UTType {
    static let paperkeepBackup = UTType(exportedAs: "app.paperkeep.backup", conformingTo: .data)
}

/// Calm, zero-server Backup & Transfer screen inside Settings.
/// Works strictly via native iOS Files & Share providers (iCloud Drive, Google Drive, Dropbox, OneDrive,
/// On My iPhone, External USB, and AirDrop) with zero accounts and zero Paperkeep servers.
public struct TransferBackupView: View {
    @Bindable public var store: PaperkeepStore

    @State private var showingCreateSheet = false
    @State private var showingAirDropGuide = false
    @State private var showingRestorePicker = false
    @State private var restoreSourceURL: URL?

    public init(store: PaperkeepStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Honest zero-server privacy card
                VStack(alignment: .leading, spacing: 10) {
                    Label("Your Scans, Your Storage", systemImage: "lock.shield.fill")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(PaperkeepTheme.forestPrimary)
                    Text("Paperkeep operates no servers and requires no account. Save an encrypted backup file to iCloud Drive, Google Drive, Dropbox, OneDrive, or AirDrop it straight to your new iPhone.")
                        .font(.callout)
                        .foregroundStyle(PaperkeepTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Backups are point-in-time copies — they do not automatically sync changes between devices.")
                        .font(.footnote)
                        .foregroundStyle(PaperkeepTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(PaperkeepTheme.surface))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))

                // 3 Clear Primary Actions
                actionCard(
                    title: "Create Backup",
                    subtitle: "Save all \(store.documents.count) scan\(store.documents.count == 1 ? "" : "s"), folders, and tags to Files, iCloud Drive, Google Drive, or Dropbox",
                    icon: "arrow.up.doc.fill",
                    isPrimary: true
                ) {
                    showingCreateSheet = true
                }

                actionCard(
                    title: "Restore Backup",
                    subtitle: "Add scans from a .paperkeep backup file without removing scans already on this iPhone",
                    icon: "arrow.down.doc.fill",
                    isPrimary: false
                ) {
                    showingRestorePicker = true
                }

                actionCard(
                    title: "Transfer to Another iPhone",
                    subtitle: "Step-by-step AirDrop transfer directly from this iPhone to your new iPhone",
                    icon: "iphone.and.arrow.forward",
                    isPrimary: false
                ) {
                    showingAirDropGuide = true
                }

                // Last backup timestamp & Trash exclusion note
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Last backup created")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                        Spacer()
                        if let date = store.lastBackupCreatedAt {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                        } else {
                            Text("Not yet")
                                .font(.subheadline)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                    }
                    if !store.trashedDocuments.isEmpty {
                        Text("Note: \(store.trashedDocuments.count) scan\(store.trashedDocuments.count == 1 ? "" : "s") currently in Trash are not included in backups.")
                            .font(.footnote)
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
            }
            .padding(20)
        }
        .background(PaperkeepTheme.canvas.ignoresSafeArea())
        .navigationTitle("Backup & Transfer")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingCreateSheet) {
            CreateBackupSheet(store: store, isAirDropTransfer: false) {
                showingCreateSheet = false
            }
        }
        .sheet(isPresented: $showingAirDropGuide) {
            CreateBackupSheet(store: store, isAirDropTransfer: true) {
                showingAirDropGuide = false
            }
        }
        .sheet(isPresented: $showingRestorePicker) {
            BackupFilePicker(
                onPickedURL: { url in
                    showingRestorePicker = false
                    restoreSourceURL = url
                },
                onCancel: { showingRestorePicker = false }
            )
        }
        .sheet(isPresented: Binding(
            get: { restoreSourceURL != nil },
            set: { if !$0 { restoreSourceURL = nil } }
        )) {
            if let url = restoreSourceURL {
                IncomingBackupRestoreSheet(store: store, sourceURL: url) {
                    restoreSourceURL = nil
                }
            }
        }
    }

    private func actionCard(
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
                    .frame(width: 46, height: 46)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isPrimary ? .white.opacity(0.18) : PaperkeepTheme.surfaceSubtle)
                    )
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(isPrimary ? PaperkeepTheme.forestOnPrimary : PaperkeepTheme.inkPrimary)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(isPrimary ? PaperkeepTheme.forestOnPrimary.opacity(0.90) : PaperkeepTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(isPrimary ? PaperkeepTheme.forestOnPrimary.opacity(0.8) : PaperkeepTheme.inkSecondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 82, alignment: .leading)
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
}

// MARK: - Create Protected Backup / AirDrop Transfer Sheet

public struct CreateBackupSheet: View {
    @Bindable public var store: PaperkeepStore
    public let isAirDropTransfer: Bool
    public var onDismiss: () -> Void

    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var showPasswords = false
    @State private var isCreating = false
    @State private var progress: Double = 0
    @State private var errorText: String?
    @State private var exportedSummary: BackupExportSummary?
    @State private var showingShareSheet = false
    @State private var showingUnprotectedConfirm = false

    public init(store: PaperkeepStore, isAirDropTransfer: Bool, onDismiss: @escaping () -> Void) {
        self.store = store
        self.isAirDropTransfer = isAirDropTransfer
        self.onDismiss = onDismiss
    }

    private var passwordsValid: Bool {
        password.count >= 6 && password == confirmPassword
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if isAirDropTransfer {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("How to Move to Your New iPhone")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                            Text("1. Choose a password below and tap Create Protected Backup.\n2. Pick AirDrop and tap your new iPhone.\n3. On your new iPhone, open the file in Paperkeep and enter your password.")
                                .font(.callout)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Protect Your Backup")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                        Text("Choose a password (at least 6 characters) to encrypt your original scans, edits, signatures, folders, and text with AES-256 before saving.")
                            .font(.callout)
                            .foregroundStyle(PaperkeepTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(PaperkeepTheme.warmGold)
                            Text("Paperkeep cannot recover a forgotten backup password.")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PaperkeepTheme.goldWash))
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Group {
                            if showPasswords {
                                TextField("Backup password (6+ characters)", text: $password)
                                TextField("Confirm password", text: $confirmPassword)
                            } else {
                                SecureField("Backup password (6+ characters)", text: $password)
                                SecureField("Confirm password", text: $confirmPassword)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.body)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))

                        Toggle("Show password while typing", isOn: $showPasswords)
                            .font(.subheadline)
                            .tint(PaperkeepTheme.forestPrimary)

                        if !confirmPassword.isEmpty && password != confirmPassword {
                            Text("Passwords do not match yet.")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.destructive)
                        }
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.destructive)
                    }

                    if isCreating {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: progress)
                                .tint(PaperkeepTheme.forestPrimary)
                            Text("Encrypting and verifying your backup…")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                    } else {
                        Button {
                            Task { await runExport(password: password) }
                        } label: {
                            Label(
                                isAirDropTransfer ? "Create Protected Backup for AirDrop" : "Create Protected Backup",
                                systemImage: "lock.fill"
                            )
                            .font(.headline.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            .frame(maxWidth: .infinity, minHeight: 58)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(passwordsValid ? PaperkeepTheme.forestPrimary : PaperkeepTheme.inkSecondary.opacity(0.35))
                            )
                        }
                        .disabled(!passwordsValid)
                        .buttonStyle(PaperkeepTactileButtonStyle())

                        Button {
                            showingUnprotectedConfirm = true
                        } label: {
                            Text("Export Without Password")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                    }

                    if let summary = exportedSummary {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Backup File Ready", systemImage: "checkmark.circle.fill")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                            Text("\(summary.documentCount) scan\(summary.documentCount == 1 ? "" : "s") · \(summary.folderCount) folder\(summary.folderCount == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: summary.archiveByteCount, countStyle: .file))")
                                .font(.subheadline)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                            Text("If you saved to iCloud Drive, Google Drive, Dropbox, or OneDrive, that provider may still be finishing its upload.")
                                .font(.footnote)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                showingShareSheet = true
                            } label: {
                                Label("Save or AirDrop Backup Again", systemImage: "square.and.arrow.up")
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(PaperkeepTheme.forestPrimary)
                                    .frame(maxWidth: .infinity, minHeight: 50)
                                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surfaceSubtle))
                            }
                            .padding(.top, 4)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.forestPrimary.opacity(0.4), lineWidth: 1.5))
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle(isAirDropTransfer ? "Transfer to iPhone" : "Create Backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onDismiss)
                }
            }
            .alert("Export Without Password?", isPresented: $showingUnprotectedConfirm) {
                Button("Export Without Password", role: .destructive) {
                    Task { await runExport(password: nil) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Anyone who gets a copy of this file will be able to read your scans. A password is strongly recommended for cloud drives.")
            }
            .sheet(isPresented: $showingShareSheet) {
                if let url = exportedSummary?.fileURL {
                    NativeShareSheet(
                        items: [url],
                        onComplete: { showingShareSheet = false },
                        onCompletedResult: { completed in
                            if completed, let created = exportedSummary?.createdAt {
                                store.recordConfirmedBackupSaved(date: created)
                            }
                        }
                    )
                }
            }
        }
    }

    private func runExport(password: String?) async {
        isCreating = true
        errorText = nil
        progress = 0.05
        defer { isCreating = false }
        do {
            let summary = try await store.createBackupArchive(password: password) { pct in
                Task { @MainActor in
                    self.progress = pct
                }
            }
            exportedSummary = summary
            showingShareSheet = true
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Quarantined Incoming Backup Restore Confirmation Sheet (Files / AirDrop / Cloud)

public struct IncomingBackupRestoreSheet: View {
    @Bindable public var store: PaperkeepStore
    public let sourceURL: URL
    public var onDismiss: () -> Void

    private enum Phase {
        case acquiring
        case needsPassword(BackupInspectionInfo)
        case verifying
        case readyToConfirm(RestorePlan)
        case committing
        case finished(RestoreOutcome)
        case failed(String)
    }

    @State private var phase: Phase = .acquiring
    @State private var localCopyURL: URL?
    @State private var password = ""
    @State private var passwordError: String?
    @State private var activePlan: RestorePlan?
    @State private var verifyTask: Task<Void, Never>?
    @State private var isDismissed = false
    @State private var progress: Double = 0

    public init(store: PaperkeepStore, sourceURL: URL, onDismiss: @escaping () -> Void) {
        self.store = store
        self.sourceURL = sourceURL
        self.onDismiss = onDismiss
    }

    private var isCommittingPhase: Bool {
        if case .committing = phase { return true }
        return store.isCommittingRestore
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch phase {
                    case .acquiring:
                        statusCard(title: "Waiting for Storage Provider…", detail: "Reading your backup file securely without interrupting Paperkeep.")
                    case .needsPassword(let info):
                        passwordPromptView(info: info)
                    case .verifying:
                        statusCard(title: "Verifying Backup…", detail: "Checking encryption and file integrity before touching your library.")
                    case .readyToConfirm(let plan):
                        confirmPlanView(plan: plan)
                    case .committing:
                        statusCard(title: "Restoring Scans…", detail: "Safely adding scans while keeping everything already on this iPhone. Please keep this screen open.")
                    case .finished(let outcome):
                        finishedView(outcome: outcome)
                    case .failed(let message):
                        failedView(message: message)
                    }
                }
                .padding(20)
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Restore Backup")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isCommittingPhase)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        cleanupAndDismiss()
                    }
                    .disabled(isCommittingPhase)
                }
            }
            .task {
                await beginAcquisition()
            }
            .onDisappear {
                isDismissed = true
                verifyTask?.cancel()
                verifyTask = nil
                // M8.1 P0.2 + M9.3 P0.4: Never delete staged directory while a store-owned commit is in flight,
                // otherwise cancel & scrub all temporary acquisition/staging artifacts cleanly!
                if !store.isCommittingRestore, let plan = activePlan {
                    store.cancelBackupRestore(plan)
                    activePlan = nil
                }
                if !store.isCommittingRestore, let localCopyURL {
                    try? FileManager.default.removeItem(at: localCopyURL)
                    self.localCopyURL = nil
                }
            }
        }
    }

    private func statusCard(title: String, detail: String) -> some View {
        VStack(spacing: 14) {
            ProgressView(value: progress > 0 ? progress : nil)
                .tint(PaperkeepTheme.forestPrimary)
            Text(title)
                .font(.headline.weight(.bold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
            Text(detail)
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
    }

    private func passwordPromptView(info: BackupInspectionInfo) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Protected Paperkeep Backup", systemImage: "lock.doc.fill")
                .font(.title3.weight(.bold))
                .foregroundStyle(PaperkeepTheme.forestPrimary)
            Text("Enter the password you chose when creating this backup (\(ByteCountFormatter.string(fromByteCount: info.fileSizeBytes, countStyle: .file))).")
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            SecureField("Backup password", text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .font(.body)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))

            if let passwordError {
                Text(passwordError)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.destructive)
            }

            Button {
                verifyTask?.cancel()
                verifyTask = Task { await verifyAndPlan(password: password) }
            } label: {
                Text("Unlock & Inspect Backup")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(password.isEmpty ? PaperkeepTheme.inkSecondary.opacity(0.35) : PaperkeepTheme.forestPrimary)
                    )
            }
            .disabled(password.isEmpty)
            .buttonStyle(PaperkeepTactileButtonStyle())
        }
    }

    private func confirmPlanView(plan: RestorePlan) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Ready to Restore", systemImage: "checkmark.shield.fill")
                .font(.title2.weight(.bold))
                .foregroundStyle(PaperkeepTheme.forestPrimary)

            VStack(alignment: .leading, spacing: 10) {
                summaryLine(icon: "plus.circle.fill", text: "\(plan.willAddCount) scan\(plan.willAddCount == 1 ? "" : "s") will be added")
                if plan.alreadyHereCount > 0 {
                    summaryLine(icon: "checkmark.circle", text: "\(plan.alreadyHereCount) scan\(plan.alreadyHereCount == 1 ? "" : "s") already on this iPhone")
                }
                if plan.conflictCopiesCount > 0 {
                    summaryLine(icon: "doc.on.doc", text: "\(plan.conflictCopiesCount) different version\(plan.conflictCopiesCount == 1 ? "" : "s") will be kept alongside yours")
                }
                if plan.previouslyTrashedCount > 0 {
                    summaryLine(icon: "trash", text: "\(plan.previouslyTrashedCount) scan\(plan.previouslyTrashedCount == 1 ? "" : "s") skipped because they are in your Trash")
                }
                if plan.manifest.folderCount > 0 || plan.manifest.tagCount > 0 {
                    summaryLine(icon: "folder.fill", text: "\(plan.manifest.folderCount) folder\(plan.manifest.folderCount == 1 ? "" : "s") & \(plan.manifest.tagCount) tag\(plan.manifest.tagCount == 1 ? "" : "s") merged cleanly")
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))

            Text("Your existing scans will stay on this iPhone.")
                .font(.callout.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)

            Button {
                Task { await commitPlan(plan) }
            } label: {
                Text("Restore Scans")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                    .frame(maxWidth: .infinity, minHeight: 58)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
            }
            .buttonStyle(PaperkeepTactileButtonStyle())
        }
    }

    private func finishedView(outcome: RestoreOutcome) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(PaperkeepTheme.forestPrimary)
            Text("Restore Complete")
                .font(.title2.weight(.bold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
            Text("Added \(outcome.addedCount + outcome.conflictCopiesAddedCount) scan\(outcome.addedCount + outcome.conflictCopiesAddedCount == 1 ? "" : "s"). All of your existing scans were kept safe.")
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .multilineTextAlignment(.center)
            Button {
                onDismiss()
            } label: {
                Text("Done")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
    }

    private func failedView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .foregroundStyle(PaperkeepTheme.warmGold)
            Text("Could Not Restore Backup")
                .font(.title3.weight(.bold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
            Text(message)
                .font(.callout)
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .multilineTextAlignment(.center)
            Text("Nothing on this iPhone was changed.")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(PaperkeepTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
    }

    private func summaryLine(icon: String, text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(PaperkeepTheme.forestPrimary)
                .frame(width: 24)
            Text(text)
                .font(.callout.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func beginAcquisition() async {
        do {
            let localCopy = try await store.acquireLocalCopyOfIncomingBackup(from: sourceURL)
            if isDismissed || Task.isCancelled {
                try? FileManager.default.removeItem(at: localCopy)
                return
            }
            localCopyURL = localCopy
            let info = try store.inspectBackupArchive(at: localCopy)
            if info.isEncrypted {
                phase = .needsPassword(info)
            } else {
                await verifyAndPlan(password: nil)
            }
        } catch is CancellationError {
            return
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func verifyAndPlan(password: String?) async {
        guard let localCopyURL else { return }
        passwordError = nil
        progress = 0.1
        phase = .verifying
        do {
            let plan = try await store.stageBackupRestore(from: localCopyURL, password: password) { pct in
                Task { @MainActor in self.progress = pct }
            }
            if isDismissed || Task.isCancelled {
                store.cancelBackupRestore(plan)
                return
            }
            activePlan = plan
            phase = .readyToConfirm(plan)
        } catch is CancellationError {
            return
        } catch let err as BackupContainerError where err == .incorrectPasswordOrTampered {
            if let info = try? store.inspectBackupArchive(at: localCopyURL), info.isEncrypted {
                passwordError = "The password is incorrect, or this backup file is damaged."
                phase = .needsPassword(info)
            } else {
                phase = .failed(err.localizedDescription)
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func commitPlan(_ plan: RestorePlan) async {
        progress = 0.1
        phase = .committing
        // Transfer ownership away from view's cancel handler immediately before committing!
        activePlan = nil
        do {
            let outcome = try await store.commitBackupRestore(plan) { pct in
                Task { @MainActor in self.progress = pct }
            }
            phase = .finished(outcome)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func cleanupAndDismiss() {
        guard !isCommittingPhase else { return }
        isDismissed = true
        verifyTask?.cancel()
        verifyTask = nil
        if let plan = activePlan {
            store.cancelBackupRestore(plan)
            activePlan = nil
        }
        if let localCopyURL {
            try? FileManager.default.removeItem(at: localCopyURL)
            self.localCopyURL = nil
        }
        onDismiss()
    }
}

// MARK: - Native Files Picker for `.paperkeep` Archives (iCloud Drive, Google Drive, Dropbox, OneDrive, USB)

public struct BackupFilePicker: UIViewControllerRepresentable {
    public var onPickedURL: (URL) -> Void
    public var onCancel: () -> Void

    public init(onPickedURL: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
        self.onPickedURL = onPickedURL
        self.onCancel = onCancel
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onPickedURL: onPickedURL, onCancel: onCancel)
    }

    public func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.paperkeepBackup], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    public func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    public final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPickedURL: (URL) -> Void
        private let onCancel: () -> Void

        init(onPickedURL: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPickedURL = onPickedURL
            self.onCancel = onCancel
        }

        public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first {
                onPickedURL(first)
            } else {
                onCancel()
            }
        }

        public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
