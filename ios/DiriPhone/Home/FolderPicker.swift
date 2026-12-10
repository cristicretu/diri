import SwiftUI

struct FolderPicker: View {
    let host: String?
    let initialPath: String
    let onSelect: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var path: String?
    @State private var listing: DiriClient.DirectoryListing?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
                if loading { ProgressView("Opening folder…") }
                if let listing {
                    Section {
                        Text(listing.path).font(.caption.monospaced())
                        if let parent = listing.parent {
                            Button { path = parent } label: { Label("Parent folder", systemImage: "arrow.up") }
                        }
                    }
                    ForEach(listing.entries) { entry in
                        Button { path = entry.path } label: { Label(entry.name, systemImage: "folder") }
                    }
                    if listing.truncated { Text("Showing the first 512 folders.").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Choose a folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use folder") { if let listing { onSelect(listing.path); dismiss() } }
                        .disabled(loading || listing == nil || error != nil)
                }
            }
            .task(id: path ?? initialPath) {
                loading = true
                error = nil
                do {
                    let result = try await model.directories(host: host, path: path ?? initialPath)
                    try Task.checkCancellation()
                    listing = result
                    loading = false
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                    loading = false
                }
            }
        }
    }
}
