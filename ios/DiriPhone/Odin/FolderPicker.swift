import SwiftUI

/// A folder on the Mac: tap to go in, the button takes the one you are in.
struct FolderPicker: View {
    let host: String?
    let initialPath: String
    let onSelect: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var path: String?
    @State private var listing: DiriClient.DirectoryListing?
    @State private var problem: String?
    @State private var loading = false

    private var name: String { ((listing?.path ?? initialPath) as NSString).lastPathComponent }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if let parent = listing?.parent {
                    icon(.arrowUp, 15, "Parent folder") { path = parent }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(Font(Odin.font(13.5))).foregroundStyle(Tokens.Ink.primary)
                    Text(listing?.path ?? initialPath).font(Font(Odin.font(11.5))).foregroundStyle(Tokens.Ink.tertiary).truncationMode(.head)
                }
                .lineLimit(1)
                .padding(.leading, listing?.parent == nil ? 20 : 4)
                Spacer(minLength: 8)
                icon(.close, 15, "Close") { dismiss() }.padding(.trailing, 8)
            }
            .padding(.leading, listing?.parent == nil ? 0 : 8)
            .frame(minHeight: 58)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(listing?.entries ?? []) { entry in
                        Button { path = entry.path } label: {
                            HStack(spacing: Odin.pt(10)) {
                                Image(uiImage: OdinIcon.folder.image(15)).foregroundStyle(Tokens.Ink.tertiary)
                                Text(entry.name).font(Font(Odin.font(Odin.row))).foregroundStyle(Tokens.Ink.primary).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 20)
                            .frame(minHeight: Odin.pt(37))
                            .contentShape(.rect)
                        }
                        .buttonStyle(FolderRowStyle())
                        .accessibilityIdentifier("folder-\(entry.name)")
                    }
                    if listing?.truncated == true {
                        Text("Only the first 512 folders are shown.")
                            .font(Font(Odin.font(Odin.caption))).foregroundStyle(Tokens.Ink.tertiary).padding(20)
                    }
                }
                .padding(.vertical, 6)
            }
            .overlay {
                if let problem {
                    Text("Can’t open this folder. \(problem)")
                        .multilineTextAlignment(.center).foregroundStyle(Tokens.Ink.tertiary).padding(32)
                } else if listing == nil {
                    ProgressView()
                } else if listing?.entries.isEmpty == true {
                    Text("No folders inside").foregroundStyle(Tokens.Ink.tertiary)
                }
            }
            .font(Font(Odin.font(Odin.body)))
            Button {
                guard let listing else { return }
                onSelect(listing.path)
                dismiss()
            } label: {
                Text("Use \(name)")
                    .font(Font(Odin.font(Odin.body, .medium)))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color(uiColor: Odin.Ink.onPrimary))
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, minHeight: Odin.pt(38))
                    .background(Color(uiColor: Odin.Ink.primary), in: .capsule)
            }
            .buttonStyle(.plain)
            .disabled(loading || listing == nil || problem != nil)
            .accessibilityIdentifier("folder-use")
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .task(id: path ?? initialPath) {
            loading = true
            problem = nil
            do {
                let result = try await model.directories(host: host, path: path ?? initialPath)
                try Task.checkCancellation()
                listing = result
                loading = false
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                loading = false
            }
        }
    }

    private func icon(_ icon: OdinIcon, _ size: CGFloat, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(uiImage: icon.image(size)).foregroundStyle(Tokens.Ink.secondary).frame(width: 44, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct FolderRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? Color(uiColor: Odin.Ink.hover) : .clear)
    }
}
