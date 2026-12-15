import SwiftUI

/// Parsed unified diff of one file.
struct DiffLine: Hashable, Sendable {
    enum Kind: Sendable { case context, added, removed, gap }
    var kind: Kind
    var text: String
    var number: Int?

    static func parse(_ patch: String) -> [DiffLine] {
        let rawLines = patch.components(separatedBy: "\n")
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
            guard inHunk, let mark = raw.first else { continue }
            let text = String(raw.dropFirst())
            switch mark {
            case "+": lines.append(DiffLine(kind: .added, text: text, number: hasHunk ? new : nil)); new += 1
            case "-": lines.append(DiffLine(kind: .removed, text: text, number: hasHunk ? old : nil)); old += 1
            case " ": lines.append(DiffLine(kind: .context, text: text, number: hasHunk ? new : nil)); old += 1; new += 1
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
    let sessionID: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var files: [FileChange]?
    @State private var patches: [String: [DiffLine]] = [:]
    @State private var open: Set<String> = []
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Changes").foregroundStyle(Tokens.Ink.primary)
                if let files, !files.isEmpty {
                    Text(files.count == 1 ? "1 file" : "\(files.count) files").foregroundStyle(Tokens.Ink.tertiary)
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
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .frame(height: 54)
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(files ?? []) { file in
                        Section {
                            if open.contains(file.path) { content(file) }
                        } header: { header(file) }
                    }
                }
            }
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
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .task { await load() }
    }

    private func header(_ file: FileChange) -> some View {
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
                Spacer(minLength: 12)
                HStack(spacing: 6) {
                    if file.added > 0 { Text("+\(file.added)").foregroundStyle(Tokens.Ink.added) }
                    if file.removed > 0 { Text("−\(file.removed)").foregroundStyle(Tokens.Ink.removed) }
                }
                .font(.subheadline)
                .monospacedDigit()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 56)
            .background(Color(uiColor: Odin.Ink.surface1))
            .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func content(_ file: FileChange) -> some View {
        if file.binary == true {
            Text("Not a text file").font(.subheadline).foregroundStyle(Tokens.Ink.tertiary).padding(16)
        } else if let lines = patches[file.path] {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in DiffLineView(line: line) }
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
        do {
            if await model.features(for: sessionID).contains("diffFiles") {
                files = try await client.changedFiles(sessionID: sessionID)
            } else {
                let parsed = DiffLine.files(in: try await client.diff(sessionID: sessionID).patch)
                for (file, patch) in parsed { patches[file.path] = DiffLine.parse(patch) }
                files = parsed.map(\.0)
            }
            // Open what fits a glance; a big change starts as its file list.
            let list = files ?? []
            if list.reduce(0, { $0 + $1.added + $1.removed }) <= 400 { open = Set(list.map(\.path)) }
            for file in list where open.contains(file.path) { await loadPatch(file) }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func loadPatch(_ file: FileChange) async {
        guard patches[file.path] == nil, file.binary != true, let client = model.client(for: sessionID) else { return }
        if let patch = try? await client.patch(sessionID: sessionID, path: file.path, oldPath: file.oldPath) {
            patches[file.path] = DiffLine.parse(patch)
        }
    }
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
