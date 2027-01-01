import PaperkeepCore
import SwiftUI
import UIKit

@main
struct PaperkeepApp: App {
    @State private var store: PaperkeepStore?
    @State private var initError: String?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        do {
            _store = State(initialValue: try PaperkeepStore())
        } catch {
            _initError = State(initialValue: error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                if let store {
                    HomeLibraryView(store: store)
                        .id(store.uiResetGeneration)
                        .task {
                            await store.bootstrap()
                            #if DEBUG
                            if ProcessInfo.processInfo.arguments.contains("--seed-demo") && store.documents.isEmpty {
                                await Self.seedDemoScans(in: store)
                            }
                            #endif
                        }
                        .onOpenURL { incomingURL in
                            // M8.1 P1.9: Serialize incoming backup opens safely & never auto-modify the library!
                            store.handleIncomingBackupURL(incomingURL)
                        }
                        .sheet(item: Bindable(store).pendingIncomingBackupSession) { session in
                            IncomingBackupRestoreSheet(store: store, sourceURL: session.url) {
                                store.pendingIncomingBackupSession = nil
                            }
                        }
                } else {
                    ContentUnavailableView(
                        "Unable to Open Paperkeep",
                        systemImage: "exclamationmark.triangle",
                        description: Text(initError ?? "Storage could not be initialized.")
                    )
                }

                // M4 Privacy Cover: obscure sensitive documents/cards in the iOS App Switcher snapshot
                if scenePhase != .active {
                    ZStack {
                        PaperkeepTheme.canvas.ignoresSafeArea()
                        VStack(spacing: 14) {
                            Image(systemName: "lock.doc.fill")
                                .font(.system(size: 48))
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                            Text("Paperkeep")
                                .font(.title.weight(.bold))
                                .foregroundStyle(PaperkeepTheme.inkPrimary)
                            Text("Your documents are hidden while in the background.")
                                .font(.callout)
                                .foregroundStyle(PaperkeepTheme.inkSecondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 36)
                        }
                    }
                    .transition(.opacity)
                    .zIndex(999)
                }
            }
        }
    }

    #if DEBUG
    @MainActor
    private static func seedDemoScans(in store: PaperkeepStore) async {
        func makePage(title: String, lines: [String]) -> Data? {
            let size = CGSize(width: 1200, height: 1550)
            let renderer = UIGraphicsImageRenderer(size: size)
            let img = renderer.image { ctx in
                UIColor(red: 0.99, green: 0.985, blue: 0.97, alpha: 1).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let headAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 52, weight: .bold),
                    .foregroundColor: UIColor(white: 0.08, alpha: 1),
                ]
                let bodyAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 34, weight: .regular),
                    .foregroundColor: UIColor(white: 0.20, alpha: 1),
                ]
                NSString(string: title).draw(at: CGPoint(x: 90, y: 110), withAttributes: headAttrs)
                for (i, line) in lines.enumerated() {
                    NSString(string: line).draw(at: CGPoint(x: 90, y: 230 + i * 72), withAttributes: bodyAttrs)
                }
            }
            return img.jpegData(compressionQuality: 0.88)
        }

        if let doc = try? await store.createDocument(title: "Community Pharmacy Receipt", kind: .receipt),
           let data = makePage(title: "COMMUNITY PHARMACY", lines: ["01/01/2027", "Prescription Refill   $14.50", "Vitamin D3 2000 IU    $12.25", "TOTAL $26.75"]) {
            _ = try? await store.appendCapturedPage(to: doc.id, jpegData: data, autoDetectStillQuad: false)
        }
        if let card = try? await store.createDocument(title: "Medicare Insurance Card", kind: .cardDualSided),
           let front = makePage(title: "MEDICARE HEALTH INSURANCE", lines: ["Sample Member Card (Front)", "Part A (Hospital) · Part B (Medical)"]),
           let back = makePage(title: "MEMBER SERVICES (BACK)", lines: ["1-800-555-0199", "Present front & back at appointments"]) {
            _ = try? await store.appendCapturedPage(to: card.id, jpegData: front, autoDetectStillQuad: false, looksLikeCard: true)
            _ = try? await store.appendCapturedPage(to: card.id, jpegData: back, autoDetectStillQuad: false, isCardBackSide: true)
        }
        if let letter = try? await store.createDocument(title: "Dr. Morales Visit Summary", kind: .document),
           let p1 = makePage(title: "Boerne Family Clinic", lines: ["Annual Wellness Visit Summary", "Blood Pressure: 118/74", "Follow-up in 6 months"]) {
            _ = try? await store.appendCapturedPage(to: letter.id, jpegData: p1, autoDetectStillQuad: false)
        }
    }
    #endif
}
