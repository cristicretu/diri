import SwiftUI

struct ShareSheet: View {
    @Bindable var model: ShareModel
    /// True throws away what was shared.
    let close: (Bool) -> Void
    @FocusState private var typing: Bool
    @State private var choosing = false

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .reading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .unusable(words), let .kept(words): message(words)
                default: form
                }
            }
            .background(Tokens.Ink.background)
            .navigationTitle("diri")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { bar }
            .navigationDestination(isPresented: $choosing) { TargetList(model: model, isShown: $choosing) }
        }
        .tint(Tokens.Ink.primary)
        .onChange(of: model.phase) { _, phase in
            if phase == .done { close(false) }
            if phase == .editing, model.target != nil { typing = true }
        }
    }

    private func message(_ words: String) -> some View {
        Text(words)
            .multilineTextAlignment(.center)
            .foregroundStyle(Tokens.Ink.secondary)
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("share-message")
    }

    @ToolbarContentBuilder private var bar: some ToolbarContent {
        switch model.phase {
        case .kept, .unusable, .done:
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { if case .unusable = model.phase { close(true) } else { close(false) } }
            }
        case .sending:
            ToolbarItem(placement: .cancellationAction) { Button("Send later") { close(false) } }
            ToolbarItem(placement: .confirmationAction) { ProgressView().accessibilityLabel("Sending") }
        case .reading, .editing:
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { close(true) } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Send") { typing = false; Task { await model.send() } }
                    .fontWeight(.semibold)
                    .disabled(!model.canSend)
                    .accessibilityIdentifier("share-send")
            }
        }
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Button { typing = false; choosing = true } label: { targetRow }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("share-target")
                rule
                TextField("Add a message", text: $model.line, axis: .vertical)
                    .focused($typing)
                    .foregroundStyle(Tokens.Ink.primary)
                    .lineLimit(2 ... 8)
                    .padding(.vertical, 14)
                    .accessibilityIdentifier("share-line")
                SharedPreview(content: model.content, folder: model.folderOnDisk)
                if let note = model.note {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(model.refusal == nil ? Tokens.Ink.secondary : Tokens.Ink.attention)
                        .padding(.top, 14)
                        .accessibilityIdentifier("share-note")
                }
                Button("Save as draft") { model.saveDraft() }
                    .foregroundStyle(model.canSave ? Tokens.Ink.primary : Tokens.Ink.tertiary)
                    .disabled(!model.canSave)
                    .frame(minHeight: 44)
                    .padding(.top, 10)
                    .accessibilityIdentifier("share-draft")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .scrollDismissesKeyboard(.interactively)
        .disabled(model.phase == .sending)
    }

    private var rule: some View { Tokens.Ink.hairline.frame(height: 1) }

    private var targetRow: some View {
        HStack(spacing: 10) {
            if let chat = model.chat {
                AgentMark(kind: chat.kind, size: 18)
                TargetWords(title: chat.title, detail: chat.project)
            } else if let folder = model.folder {
                OdinGlyph(icon: .edit, size: 18)
                TargetWords(title: "New chat in \(folder.name)", detail: model.startsWith)
            } else {
                Text("Choose a chat").foregroundStyle(Tokens.Ink.primary)
            }
            Spacer(minLength: 8)
            OdinGlyph(icon: .chevronRight, size: 14, color: Tokens.Ink.tertiary)
        }
        .padding(.vertical, 12)
        .frame(minHeight: 52)
        .contentShape(.rect)
    }
}

struct TargetWords: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).lineLimit(1).foregroundStyle(Tokens.Ink.primary)
            if let detail, !detail.isEmpty { Text(detail).font(.footnote).lineLimit(1).foregroundStyle(Tokens.Ink.tertiary) }
        }
    }
}

/// What will be under the message.
private struct SharedPreview: View {
    let content: SharedContent
    let folder: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !content.words.isEmpty {
                Text(content.words)
                    .font(.subheadline)
                    .foregroundStyle(Tokens.Ink.secondary)
                    .lineLimit(6)
                    .accessibilityIdentifier("share-words")
            }
            let pictures = content.files.filter(\.isPicture)
            if !pictures.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) { ForEach(pictures, id: \.stored) { SharedPicture(file: $0, folder: folder) } }
                }
            }
            ForEach(content.files.filter { !$0.isPicture }, id: \.stored) { file in
                HStack(spacing: 8) {
                    OdinGlyph(icon: .file, size: 16, color: Tokens.Ink.tertiary)
                    Text(file.name).font(.subheadline).lineLimit(1).truncationMode(.middle).foregroundStyle(Tokens.Ink.secondary)
                }
            }
        }
    }
}

private struct SharedPicture: View {
    let file: ShareItem.File
    let folder: URL?
    @State private var image: UIImage?

    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Tokens.Ink.surface)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
            .frame(width: 84, height: 84)
            .accessibilityElement()
            .accessibilityLabel(file.name)
            .task {
                guard let folder, let whole = UIImage(contentsOfFile: folder.appendingPathComponent(file.stored).path) else { return }
                image = await whole.byPreparingThumbnail(ofSize: CGSize(width: 84 * 3 * whole.size.width / max(1, min(whole.size.width, whole.size.height)),
                                                                        height: 84 * 3 * whole.size.height / max(1, min(whole.size.width, whole.size.height))))
            }
    }
}

/// New chats first, then the open ones, the newest on top.
struct TargetList: View {
    @Bindable var model: ShareModel
    @Binding var isShown: Bool
    @State private var query = ""

    var body: some View {
        List {
            ForEach(model.macs) { mac in
                let folders = mac.folders.filter { matches($0.name) }, chats = mac.chats.filter { matches($0.title) || matches($0.project) }
                if !folders.isEmpty {
                    Section(model.macs.count > 1 ? "New chat on \(mac.name)" : "New chat") {
                        ForEach(folders.prefix(query.isEmpty ? 4 : 20), id: \.path) { folder in
                            row(.init(gateway: mac.id, folder: folder.path)) {
                                OdinGlyph(icon: .folder, size: 18)
                                TargetWords(title: folder.name)
                            }
                        }
                    }
                }
                if !chats.isEmpty {
                    Section(model.macs.count > 1 ? "Chats on \(mac.name)" : "Chats") {
                        ForEach(chats) { chat in
                            row(.init(gateway: mac.id, chat: chat.id)) {
                                AgentMark(kind: chat.kind, size: 18)
                                TargetWords(title: chat.title, detail: chat.project)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if model.macs.isEmpty {
                Text(model.silent.isEmpty ? "Update diri on your Mac to share to it." : "Your Mac isn’t answering.")
                    .foregroundStyle(Tokens.Ink.secondary)
                    .padding(32)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        .navigationTitle("Send to")
    }

    private func matches(_ words: String) -> Bool { query.isEmpty || words.localizedCaseInsensitiveContains(query) }

    private func row(_ target: ShareCatalog.Target, @ViewBuilder _ content: () -> some View) -> some View {
        Button {
            model.target = target
            isShown = false
        } label: {
            HStack(spacing: 10) {
                content()
                Spacer(minLength: 8)
                if model.target == target { OdinGlyph(icon: .check, size: 16, color: Tokens.Ink.primary) }
            }
            .frame(minHeight: 40)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(model.target == target ? .isSelected : [])
    }
}
