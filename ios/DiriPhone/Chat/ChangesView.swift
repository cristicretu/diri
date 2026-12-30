import SwiftUI

/// Parsed unified diff of one file.
struct DiffLine: Hashable, Sendable {
    enum Kind: Sendable { case context, added, removed, gap }
    var kind: Kind
    var text: String
    /// Its numbers in the file before and after the change.
    var old: Int?
    var new: Int?
    var number: Int? { kind == .removed ? old : new }

    static func parse(_ patch: String) -> [DiffLine] {
        let rawLines = patch.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let hasHunk = rawLines.contains { $0.hasPrefix("@@") }
        var lines: [DiffLine] = []
        var old = 0, new = 0, inHunk = !hasHunk
        for raw in rawLines {
            if raw.hasPrefix("@@") {
                let parts = raw.split(separator: " ")
                func start(_ part: Substring) -> Int { Int(part.dropFirst().split(separator: ",").first ?? "") ?? 1 }
                if parts.count > 2 { old = start(parts[1]); new = start(parts[2]) }
                if inHunk { lines.append(DiffLine(kind: .gap, text: "")) }
                inHunk = true
                continue
            }
            if !hasHunk && (raw.hasPrefix("diff --git ") || raw.hasPrefix("index ") || raw.hasPrefix("--- ") || raw.hasPrefix("+++ ")) {
                continue
            }
            // By scalars: an accent that starts a line would hide the mark before it.
            guard inHunk, let mark = raw.unicodeScalars.first else { continue }
            let text = String(raw.unicodeScalars.dropFirst())
            switch mark {
            case "+": lines.append(DiffLine(kind: .added, text: text, new: hasHunk ? new : nil)); new += 1
            case "-": lines.append(DiffLine(kind: .removed, text: text, old: hasHunk ? old : nil)); old += 1
            case " ": lines.append(DiffLine(kind: .context, text: text, old: hasHunk ? old : nil, new: hasHunk ? new : nil)); old += 1; new += 1
            default: break
            }
        }
        return lines
    }

    /// Splits `git diff` output into files, for a Mac that only sends one patch.
    static func files(in patch: String) -> [(FileChange, String)] {
        var sections: [[String]] = []
        for line in patch.components(separatedBy: "\n") {
            if line.hasPrefix("diff --git ") { sections.append([line]) } else if !sections.isEmpty { sections[sections.count - 1].append(line) }
        }
        return sections.map { lines in
            let head = lines.prefix { !$0.hasPrefix("@@") }
            let body = lines.drop { !$0.hasPrefix("@@") }
            func path(_ prefix: String) -> String? {
                head.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
            }
            let new = path("+++ b/"), old = path("--- a/")
            let fallback = lines[0].components(separatedBy: " b/").last ?? lines[0]
            let status = new == nil && old != nil ? "deleted" : old == nil && new != nil ? "added" : "modified"
            let change = FileChange(
                path: new ?? old ?? fallback, status: status,
                added: body.count { $0.hasPrefix("+") }, removed: body.count { $0.hasPrefix("-") },
                binary: head.contains { $0.hasPrefix("Binary files") }
            )
            return (change, body.joined(separator: "\n"))
        }
    }
}

struct ChangesView: View {
    enum Tab: String, CaseIterable {
        case changes = "Changes"
        case files = "Files"
    }

    let sessionID: String
    /// The comment to go on with, when one was tapped in the message box.
    var comment: UUID?
    /// Leaves for the message box.
    var onWrite: () -> Void = {}
    @Environment(AppModel.self) private var model
    @State private var review: DiffReview?
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .changes
    @State private var supportsFiles = false
    @State private var files: [FileChange]?
    @State private var patches: [String: [DiffLine]] = [:]
    @State private var open: Set<String> = []
    @State private var problem: String?
    @State private var workspaceFiles: [SessionFileItem]?
    @State private var workspaceProblem: String?
    @State private var filter = ""
    @State private var previewPath: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if supportsFiles {
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                    .accessibilityIdentifier("changes-files-picker")
                } else {
                    Text("Changes").foregroundStyle(Tokens.Ink.primary)
                }
                if tab == .changes, let files, !files.isEmpty {
                    Text(files.count == 1 ? "1 file" : "\(files.count) files").foregroundStyle(Tokens.Ink.tertiary)
                } else if tab == .files, let workspaceFiles, !workspaceFiles.isEmpty {
                    Text("\(filteredWorkspaceFiles.count)").foregroundStyle(Tokens.Ink.tertiary).monospacedDigit()
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(uiImage: OdinIcon.close.image(15))
                        .foregroundStyle(Tokens.Ink.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .font(Font(Odin.font(13.5)))
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .frame(height: 54)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }

            if tab == .changes {
                changesBody
            } else {
                filesBody
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { ShipBar(sessionID: sessionID) { patches = [:]; Task { await load() } } }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .task { await load() }
        .onChange(of: tab) { _, next in
            if next == .files, workspaceFiles == nil {
                Task { await loadWorkspaceFiles() }
            }
        }
        .fullScreenCover(item: Binding(
            get: { previewPath.map(PreviewTarget.init(path:)) },
            set: { previewPath = $0?.path }
        )) { target in
            FilePreviewPresenter(client: model.client(for: sessionID), sessionID: sessionID, path: target.path)
                .ignoresSafeArea()
        }
    }

    private struct PreviewTarget: Identifiable {
        let path: String
        var id: String { path }
    }

    private var changesBody: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                if let review { LostComments(review: review, comments: review.unlisted) }
                ForEach(files ?? []) { file in
                    Section {
                        if open.contains(file.path) { content(file) }
                    } header: { header(file) }
                }
            }
        }
        .commenting(review, onWrite: onWrite)
        .overlay {
            if let problem {
                Text("Can’t load the changes. \(problem)")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Tokens.Ink.tertiary)
                    .padding(32)
            } else if files == nil {
                ProgressView()
            } else if files?.isEmpty == true {
                Text("No changes").foregroundStyle(Tokens.Ink.tertiary)
            }
        }
    }

    private var filteredWorkspaceFiles: [SessionFileItem] {
        let all = workspaceFiles ?? []
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }

    private var filesBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(uiImage: OdinIcon.search.image(14))
                    .foregroundStyle(Tokens.Ink.tertiary)
                TextField("Filter files", text: $filter)
                    .font(Font(Odin.font(13.5)))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("files-filter-field")
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(uiImage: OdinIcon.close.image(12))
                            .foregroundStyle(Tokens.Ink.tertiary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 42)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filteredWorkspaceFiles) { item in
                        Button {
                            Haptics.play(.light)
                            previewPath = item.path
                        } label: {
                            HStack(spacing: 10) {
                                Image(uiImage: icon(for: item).image(14))
                                    .foregroundStyle(Tokens.Ink.secondary)
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(Tokens.Ink.primary)
                                    let folder = (item.path as NSString).deletingLastPathComponent
                                    if !folder.isEmpty {
                                        Text(folder).font(.caption).foregroundStyle(Tokens.Ink.tertiary).truncationMode(.head)
                                    }
                                }
                                .lineLimit(1)
                                Spacer(minLength: 10)
                                if let status = item.status, !status.isEmpty {
                                    Circle()
                                        .fill(statusColor(status))
                                        .frame(width: 6, height: 6)
                                }
                                if item.size > 0 {
                                    Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Tokens.Ink.tertiary)
                                }
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 50)
                            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("workspace-file-\(item.name)")
                    }
                }
            }
            .overlay {
                if let workspaceProblem {
                    Text("Can’t load files. \(workspaceProblem)")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Tokens.Ink.tertiary)
                        .padding(32)
                } else if workspaceFiles == nil {
                    ProgressView()
                } else if filteredWorkspaceFiles.isEmpty {
                    Text(filter.isEmpty ? "No files" : "No matching files").foregroundStyle(Tokens.Ink.tertiary)
                }
            }
        }
    }

    private func icon(for item: SessionFileItem) -> OdinIcon {
        switch item.kind {
        case "html": .globe
        default: .file
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "added", "untracked": Tokens.Ink.added
        case "deleted": Tokens.Ink.removed
        default: Color(uiColor: Odin.Ink.waiting)
        }
    }

    private func header(_ file: FileChange) -> some View {
        HStack(spacing: 0) {
            Button { toggle(file) } label: {
                HStack(spacing: 8) {
                    Image(uiImage: OdinIcon.chevronRight.image(11))
                        .foregroundStyle(Tokens.Ink.tertiary)
                        .rotationEffect(.degrees(open.contains(file.path) ? 90 : 0))
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text((file.path as NSString).lastPathComponent)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Tokens.Ink.primary)
                            .strikethrough(file.status == "deleted")
                        let folder = (file.path as NSString).deletingLastPathComponent
                        if !folder.isEmpty {
                            Text(folder).font(.caption).foregroundStyle(Tokens.Ink.tertiary).truncationMode(.head)
                        }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        if file.added > 0 { Text("+\(file.added)").foregroundStyle(Tokens.Ink.added) }
                        if file.removed > 0 { Text("−\(file.removed)").foregroundStyle(Tokens.Ink.removed) }
                    }
                    .font(.subheadline)
                    .monospacedDigit()
                }
                .padding(.leading, 16)
                .padding(.trailing, supportsFiles && file.status != "deleted" ? 6 : 16)
                .frame(minHeight: 56)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if supportsFiles, file.status != "deleted" {
                Button {
                    Haptics.play(.light)
                    previewPath = file.path
                } label: {
                    Image(uiImage: OdinIcon.file.image(14))
                        .foregroundStyle(Tokens.Ink.secondary)
                        .frame(width: 40, height: 56)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \((file.path as NSString).lastPathComponent)")
            }
        }
        .background(Color(uiColor: Odin.Ink.surface1))
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }

    @ViewBuilder
    private func content(_ file: FileChange) -> some View {
        if let review { LostComments(review: review, comments: review.lost(in: file.path)) }
        if file.binary == true {
            if supportsFiles, file.status != "deleted" {
                Button {
                    Haptics.play(.light)
                    previewPath = file.path
                } label: {
                    HStack(spacing: 8) {
                        Text("Preview \((file.path as NSString).lastPathComponent)")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(uiColor: Odin.Ink.link))
                        Spacer()
                        Image(uiImage: OdinIcon.chevronRight.image(11))
                            .foregroundStyle(Tokens.Ink.tertiary)
                    }
                    .padding(16)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            } else {
                Text("Not a text file").font(.subheadline).foregroundStyle(Tokens.Ink.tertiary).padding(16)
            }
        } else if let lines = patches[file.path] {
            DiffRows(path: file.path, lines: lines, review: review)
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(24)
        }
    }

    private func toggle(_ file: FileChange) {
        withAnimation(.smooth(duration: 0.2)) {
            if open.remove(file.path) == nil { open.insert(file.path) }
        }
        Task { await loadPatch(file) }
    }

    private func load() async {
        guard let client = model.client(for: sessionID) else { return }
        let features = await model.features(for: sessionID)
        supportsFiles = features.contains("files")
        do {
            if features.contains("diffFiles") {
                files = try await client.changedFiles(sessionID: sessionID)
            } else {
                let parsed = DiffLine.files(in: try await client.diff(sessionID: sessionID).patch)
                for (file, patch) in parsed { patches[file.path] = DiffLine.parse(patch) }
                files = parsed.map(\.0)
            }
            // Open what fits a glance; a big change starts as its file list.
            let list = files ?? []
            if list.reduce(0, { $0 + $1.added + $1.removed }) <= 400 { open = Set(list.map(\.path)) }
            if features.contains("diffComments"), let session = model.session(sessionID), DiffReview.isFor(session) {
                let review = DiffReview(ChatRegistry.shared.store(for: sessionID, model: model))
                open.formUnion(review.listed(list))
                self.review = review
            }
            for file in list where open.contains(file.path) { await loadPatch(file) }
            if let comment { review?.edit(comment) }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func loadWorkspaceFiles() async {
        guard let client = model.client(for: sessionID) else { return }
        do {
            workspaceFiles = try await client.sessionFiles(sessionID: sessionID).files
        } catch {
            workspaceProblem = error.localizedDescription
        }
    }

    private func loadPatch(_ file: FileChange) async {
        guard patches[file.path] == nil, file.binary != true, let client = model.client(for: sessionID) else { return }
        if let patch = try? await client.patch(sessionID: sessionID, path: file.path, oldPath: file.oldPath) {
            let lines = DiffLine.parse(patch)
            patches[file.path] = lines
            review?.show(lines, of: file.path)
        }
    }
}

private struct FilePreviewPresenter: UIViewControllerRepresentable {
    let client: DiriClient?
    let sessionID: String
    let path: String

    func makeUIViewController(context: Context) -> FilePreviewController {
        FilePreviewController(client: client, sessionID: sessionID, source: .sessionFile(path: path))
    }

    func updateUIViewController(_ uiViewController: FilePreviewController, context: Context) {}
}

/// Long lines wrap, hanging under their own start, so nothing scrolls sideways.
struct DiffLineView: View {
    let line: DiffLine

    var body: some View {
        if line.kind == .gap {
            Text("⋯").font(.footnote).foregroundStyle(Tokens.Ink.tertiary).frame(maxWidth: .infinity).padding(.vertical, 6)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(line.number.map(String.init) ?? "")
                    .foregroundStyle(tint ?? Tokens.Ink.tertiary)
                    .opacity(0.8)
                    .frame(width: 30, alignment: .trailing)
                Text(body(of: line.text))
                    .padding(.leading, CGFloat(indent) * 7.2)
                    .foregroundStyle(Tokens.Ink.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(.caption, design: .monospaced))
            .padding(.trailing, 12)
            .padding(.vertical, 2)
            .background(tint?.opacity(0.13) ?? .clear)
            .accessibilityElement(children: .combine)
        }
    }

    /// Deep indents are halved: on this width they cost more than they say.
    private var indent: Int { line.text.prefix { $0 == " " }.count / 2 }
    private func body(of text: String) -> String { String(text.drop { $0 == " " }).replacingOccurrences(of: "\t", with: " ") }

    private var tint: Color? {
        switch line.kind {
        case .added: Tokens.Ink.added
        case .removed: Tokens.Ink.removed
        default: nil
        }
    }
}
