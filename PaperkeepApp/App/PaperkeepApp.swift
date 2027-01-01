import PaperkeepCore
import SwiftUI

@main
struct PaperkeepApp: App {
    @State private var store: PaperkeepStore?
    @State private var initError: String?

    init() {
        do {
            _store = State(initialValue: try PaperkeepStore())
        } catch {
            _initError = State(initialValue: error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup {
            if let store {
                PaperkeepRootPlaceholderView(store: store)
                    .task {
                        await store.bootstrap()
                    }
            } else {
                ContentUnavailableView(
                    "Unable to Open Paperkeep",
                    systemImage: "exclamationmark.triangle",
                    description: Text(initError ?? "Storage could not be initialized.")
                )
            }
        }
    }
}

/// Temporary Milestone 2 root view (replaced in Milestone 3 with the full elderly-first 3-screen experience).
struct PaperkeepRootPlaceholderView: View {
    let store: PaperkeepStore

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Text("Paperkeep")
                    .font(.largeTitle.bold())
                Text("Recent scans: \(store.documents.count)")
                    .font(.title3)
            }
            .padding()
        }
    }
}
