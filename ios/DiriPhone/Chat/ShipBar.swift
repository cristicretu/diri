import SwiftUI

/// What a session's branch allows, and doing it once.
@MainActor @Observable
final class ShipStore {
    let sessionID: String
    let client: DiriClient
    private(set) var git: GitState?
    private(set) var working: GitState.Action?
    var problem: ShipProblem?
    private var ids = OnceIDs()

    init(sessionID: String, client: DiriClient) {
        self.sessionID = sessionID
        self.client = client
    }

    /// A session outside a repository or on a host has none, and no bar.
    func load() async {
        if let found = try? await client.gitState(sessionID: sessionID) { git = found }
    }

    func commit(_ message: String, push: Bool) async -> Bool {
        await run(.commit, "commit \(push) \(message)") { [client, sessionID] in
            try await client.commit(message, push: push, toDefault: $0.isDefault, state: $0, id: $1, sessionID: sessionID)
        }
    }

    func push() async -> Bool {
        await run(.push, "push") { [client, sessionID] in
            try await client.push(toDefault: $0.isDefault, state: $0, id: $1, sessionID: sessionID)
        }
    }

    func open(title: String, body: String) async -> Bool {
        await run(.openPR, "open") { [client, sessionID] in
            try await client.openPullRequest(title: title, body: body, state: $0, id: $1, sessionID: sessionID)
        }
    }

    private func run(_ action: GitState.Action, _ what: String, _ ask: (GitState, String) async throws -> Void) async -> Bool {
        guard working == nil, let git else { return false }
        working = action
        problem = nil
        defer { working = nil }
        let thing = git.head + " " + what
        do {
            try await ask(git, ids.id(for: thing))
            ids.done(thing)
            Haptics.play(.light)
            await load()
            return true
        } catch {
            let problem = ShipProblem(error)
            self.problem = problem
            Haptics.play(.refused)
            if problem.stale || problem.committed { await load() }
            return false
        }
    }
}

/// Under a session's changes: its branch, and only what applies to it right now.
struct ShipBar: View {
    let sessionID: String
    /// The files changed: something was committed.
    var onCommit: () -> Void

    private enum Form: String, Identifiable {
        case commit, open
        var id: String { rawValue }
    }

    private struct Page: Identifiable {
        let url: String
        var id: String { url }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var store: ShipStore?
    @State private var hasPages = false
    @State private var form: Form?
    @State private var page: Page?
    @State private var confirmsPush = false

    var body: some View {
        VStack(spacing: 0) {
            if let store, let git = store.git, store.problem != nil || Self.shows(git) {
                VStack(alignment: .leading, spacing: 10) {
                    if let problem = store.problem, form == nil { ProblemView(problem: problem) { store.problem = nil } }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            branch(git)
                            Spacer(minLength: 8)
                            actions(store, git)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            branch(git)
                            HStack(spacing: 8) { actions(store, git) }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
                .overlay(alignment: .top) { Tokens.Ink.hairline.frame(height: 1) }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("ship-bar")
            }
        }
        .task {
            let features = await model.features(for: sessionID)
            guard features.contains("gitActions"), let client = model.client(for: sessionID) else { return }
            hasPages = features.contains("pullRequest")
            let made = store ?? ShipStore(sessionID: sessionID, client: client)
            store = made
            await made.load()
        }
        .sheet(item: $form) { form in
            if let store {
                switch form {
                case .commit: CommitForm(store: store, onCommit: onCommit)
                case .open: OpenPullForm(store: store)
                }
            }
        }
        .sheet(item: $page, onDismiss: { Task { await store?.load() } }) { PullRequestView(sessionID: sessionID, url: $0.url) }
        .alert("Push to \(store?.git?.branch ?? "")?", isPresented: $confirmsPush) {
            Button("Cancel", role: .cancel) {}
            Button("Push") { push() }
        } message: {
            Text("This is the default branch.")
        }
    }

    static func shows(_ git: GitState) -> Bool {
        [.commit, .push, .openPR, .pullRequest].contains { git.can($0) }
    }

    private func branch(_ git: GitState) -> some View {
        Label {
            Text(git.branch.isEmpty ? "No branch" : git.branch).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(uiImage: OdinIcon.branch.image(13))
        }
        .font(Font(Odin.font(12.5)))
        .foregroundStyle(Tokens.Ink.secondary)
    }

    @ViewBuilder
    private func actions(_ store: ShipStore, _ git: GitState) -> some View {
        // One filled button: the next step. The rest stay quiet.
        let first: GitState.Action? = [.commit, .push, .openPR].first { git.can($0) }
        if let link = git.pullRequest, git.can(.pullRequest) {
            ShipButton(title: git.name(link.number), filled: first == nil) { show(link) }
                .accessibilityIdentifier("ship-pr")
        }
        if git.can(.push) {
            ShipButton(title: store.working == .push ? "Pushing…" : git.pushTitle, filled: first == .push) {
                if git.isDefault { confirmsPush = true } else { push() }
            }
            .disabled(store.working != nil)
            .accessibilityIdentifier("ship-push")
        }
        if git.can(.openPR) {
            ShipButton(title: "Open \(git.short)", filled: first == .openPR) {
                if let page = git.openURL.flatMap(URL.init), page.scheme == "https" { openURL(page) } else { store.problem = nil; form = .open }
            }
            .disabled(store.working != nil)
            .accessibilityIdentifier("ship-open")
        }
        if git.can(.commit) {
            ShipButton(title: store.working == .commit ? "Committing…" : git.commitTitle, filled: first == .commit) { store.problem = nil; form = .commit }
                .disabled(store.working != nil)
                .accessibilityIdentifier("ship-commit")
        }
    }

    private func push() { Task { await store?.push() } }

    private func show(_ link: GitState.Link) {
        if hasPages, PullRequestView.shows(link.url) {
            page = Page(url: link.url)
        } else if let url = URL(string: link.url), url.scheme == "https" {
            openURL(url)
        }
    }
}

struct ShipButton: View {
    let title: String
    var filled = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Font(Odin.font(13, .medium)))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(filled ? Tokens.Ink.onPrimary : Tokens.Ink.primary)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(filled ? Tokens.Ink.primary : Color(uiColor: Odin.Ink.hover), in: Capsule())
                .padding(.vertical, 4)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.5)
    }
}

/// Why it didn't happen, with what the hook, git or gh printed.
struct ProblemView: View {
    let problem: ShipProblem
    var onClose: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(problem.committed ? "Committed, not pushed. \(problem.message)" : problem.message)
                    .font(Font(Odin.font(13)))
                    .foregroundStyle(Color(uiColor: Odin.Ink.failed))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let onClose {
                    Button(action: onClose) {
                        Image(uiImage: OdinIcon.close.image(12))
                            .foregroundStyle(Tokens.Ink.tertiary)
                            .frame(width: 44, height: 28)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
            }
            if let detail = problem.detail {
                ViewThatFits(in: .vertical) {
                    printed(detail)
                    ScrollView { printed(detail) }.defaultScrollAnchor(.bottom) // what failed is said last
                }
                .frame(maxHeight: 150)
                .background(Color(uiColor: Odin.Ink.surface2), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ship-problem")
    }

    private func printed(_ text: String) -> some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(Tokens.Ink.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
    }
}

// MARK: - Forms

/// A page's bar: its name, and the way out.
struct ShipHeader<Extra: View>: View {
    let title: String
    @ViewBuilder var extra: Extra
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 0) {
            Text(title).foregroundStyle(Tokens.Ink.primary).accessibilityAddTraits(.isHeader)
            Spacer()
            extra
            Button { dismiss() } label: {
                Image(uiImage: OdinIcon.close.image(15))
                    .foregroundStyle(Tokens.Ink.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
        .font(Font(Odin.font(13.5, .medium)))
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .frame(minHeight: 54)
        .overlay(alignment: .bottom) { Tokens.Ink.hairline.frame(height: 1) }
    }
}

extension ShipHeader where Extra == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}

struct ShipField: View {
    let label: String
    @Binding var text: String
    var lines = 1 ... 6

    var body: some View {
        TextField(label, text: $text, axis: .vertical)
            .font(Font(Odin.font(14)))
            .foregroundStyle(Tokens.Ink.primary)
            .lineLimit(lines)
            .padding(12)
            .background(Color(uiColor: Odin.Ink.surface2), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityLabel(label)
    }
}

private struct CommitForm: View {
    let store: ShipStore
    let onCommit: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var asksPush = false
    @State private var asks = false
    @FocusState private var typing: Bool

    private var words: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            ShipHeader(title: "Commit")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ShipField(label: "Message", text: $message, lines: 3 ... 10)
                        .focused($typing)
                        .accessibilityIdentifier("commit-message")
                    if let git = store.git {
                        Text(what(git)).font(Font(Odin.font(12.5))).foregroundStyle(Tokens.Ink.tertiary)
                    }
                    if let problem = store.problem { ProblemView(problem: problem) }
                }
                .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { Spacer(); buttons }
                VStack(alignment: .trailing, spacing: 0) { buttons }.frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(store.working != nil)
        .onAppear { typing = true }
        .alert(asksPush ? "Commit and push to \(store.git?.branch ?? "")?" : "Commit to \(store.git?.branch ?? "")?", isPresented: $asks) {
            Button("Cancel", role: .cancel) {}
            Button(asksPush ? "Commit and push" : "Commit") { commit(push: asksPush) }
        } message: {
            Text("This is the default branch.")
        }
    }

    @ViewBuilder private var buttons: some View {
        let busy = store.working != nil
        if let git = store.git, git.remote, !git.branch.isEmpty {
            ShipButton(title: "Commit and push") { ask(push: true) }
                .disabled(busy || words.isEmpty)
                .accessibilityIdentifier("commit-and-push")
        }
        ShipButton(title: busy ? "Committing…" : "Commit", filled: true) { ask(push: false) }
            .disabled(busy || words.isEmpty)
            .accessibilityIdentifier("commit")
    }

    private func what(_ git: GitState) -> String {
        let count = git.staged > 0 ? git.staged : git.dirty
        let files = "\(count) \(git.staged > 0 ? "staged " : "")\(count == 1 ? "file" : "files")"
        return git.branch.isEmpty ? files : "\(files) on \(git.branch)"
    }

    private func ask(push: Bool) {
        asksPush = push
        // Named again, and asked: everyone builds on this branch.
        if store.git?.isDefault == true { asks = true } else { commit(push: push) }
    }

    private func commit(push: Bool) {
        typing = false
        Task {
            let done = await store.commit(words, push: push)
            if done || store.problem?.committed == true {
                onCommit()
                dismiss()
            } else if store.problem?.stale == true {
                onCommit()
            }
        }
    }
}

private struct OpenPullForm: View {
    let store: ShipStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""
    @State private var filled = false

    private var name: String { title.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }

    var body: some View {
        let git = store.git
        VStack(spacing: 0) {
            ShipHeader(title: "Open \(git?.long ?? "pull request")")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let git {
                        Text("\(git.branch) into \(git.defaultBranch)").font(Font(Odin.font(12.5))).foregroundStyle(Tokens.Ink.tertiary)
                    }
                    ShipField(label: "Title", text: $title, lines: 1 ... 3).accessibilityIdentifier("pr-title")
                    ShipField(label: "Description", text: $text, lines: 5 ... 16).accessibilityIdentifier("pr-body")
                    if let problem = store.problem { ProblemView(problem: problem) }
                }
                .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
            HStack {
                Spacer()
                ShipButton(title: store.working != nil ? "Opening \(git?.short ?? "PR")…" : "Open \(git?.long ?? "pull request")", filled: true) {
                    Task { if await store.open(title: name, body: text) { dismiss() } }
                }
                .disabled(store.working != nil || name.isEmpty)
                .accessibilityIdentifier("pr-open")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .interactiveDismissDisabled(store.working != nil)
        .onAppear {
            guard !filled, let fill = git?.fill else { return }
            filled = true
            (title, text) = (fill.title, fill.body)
        }
    }
}
