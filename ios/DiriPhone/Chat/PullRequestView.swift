import SwiftUI

/// A pull request, its review, and what was asked of the Mac about it.
@MainActor @Observable
final class PullStore {
    let sessionID: String
    let url: String
    let client: DiriClient
    private(set) var pull: PullRequest?
    private(set) var loaded = false
    private(set) var threads: [ReviewThread]?
    private(set) var threadsProblem: String?
    /// The thread, "review" or "merge" being sent.
    private(set) var working: String?
    private(set) var queued = false
    var problem: ShipProblem?
    private var ids = OnceIDs()

    init(sessionID: String, url: String, client: DiriClient) {
        self.sessionID = sessionID
        self.url = url
        self.client = client
    }

    func load() async {
        async let found = client.pullRequest(url: url, sessionID: sessionID)
        async let said = client.reviewThreads(url: url, sessionID: sessionID)
        do { pull = try await found } catch { if problem == nil { problem = ShipProblem(error) } }
        loaded = true
        do {
            threads = try await said
            threadsProblem = nil
        } catch {
            threadsProblem = ShipProblem(error).message
        }
    }

    func reply(_ words: String, to thread: ReviewThread) async -> Bool {
        await run(thread.id, "reply \(thread.id) \(words)") { [client, sessionID, url] in
            try await client.reply(words, thread: thread.id, url: url, id: $0, sessionID: sessionID)
        }
    }

    func resolve(_ thread: ReviewThread) async {
        _ = await run(thread.id, "resolve") { [client, sessionID, url] _ in
            try await client.resolve(!thread.resolved, thread: thread.id, url: url, sessionID: sessionID)
        }
    }

    func review(approve: Bool, words: String) async -> Bool {
        guard let pull else { return false }
        return await run("review", "review \(approve) \(pull.headOid) \(words)") { [client, sessionID] in
            try await client.review(approve: approve, body: words, of: pull, id: $0, sessionID: sessionID)
        }
    }

    /// Merges what is on the screen: that commit, into that branch.
    func merge(_ pull: PullRequest, _ method: PullRequest.Method) async {
        var waits = false
        let done = await run("merge", "merge \(method.rawValue) \(pull.headOid) \(pull.base)") { [client, sessionID] in
            waits = try await client.merge(pull, method: method, id: $0, sessionID: sessionID)
        }
        if done { queued = waits }
    }

    private func run(_ what: String, _ thing: String, _ ask: (String) async throws -> Void) async -> Bool {
        guard working == nil else { return false }
        working = what
        problem = nil
        defer { working = nil }
        do {
            try await ask(ids.id(for: thing))
            ids.done(thing)
            Haptics.play(.light)
            await load()
            return true
        } catch {
            let problem = ShipProblem(error)
            self.problem = problem
            Haptics.play(.refused)
            if problem.stale { await load() }
            return false
        }
    }
}

struct PullRequestView: View {
    let sessionID: String
    let url: String

    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.askAgent) private var askAgent
    @State private var store: PullStore?
    @State private var showsAll = false
    @State private var showsPassed = false
    @State private var showsResolved = false
    @State private var replying: ReviewThread?
    @State private var reviewing = false
    @State private var method: PullRequest.Method?
    /// What the person is asked about, as it was when they tapped.
    @State private var merging: (pull: PullRequest, method: PullRequest.Method)?

    /// Only github.com's have a page here; others open in the browser, as on the Mac.
    static func shows(_ url: String) -> Bool { url.hasPrefix("https://github.com/") }

    var body: some View {
        VStack(spacing: 0) {
            ShipHeader(title: number.map { "Pull request #\($0)" } ?? "Pull request") {
                Button { open(url) } label: {
                    Image(uiImage: OdinIcon.globe.image(15))
                        .foregroundStyle(Tokens.Ink.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open on GitHub")
            }
            if let store, let pull = store.pull {
                page(store, pull)
            } else if let store, store.loaded {
                VStack(spacing: 14) {
                    Text(store.problem.map { "Can’t load the pull request. \($0.message)" } ?? "No pull request")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Tokens.Ink.tertiary)
                    ShipButton(title: "Try again") { store.problem = nil; Task { await store.load() } }
                }
                .padding(32)
                .frame(maxHeight: .infinity)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
        .task {
            guard store == nil, let client = model.client(for: sessionID) else { return }
            let made = PullStore(sessionID: sessionID, url: url, client: client)
            store = made
            await made.load()
        }
        .sheet(item: $replying) { thread in
            if let store { ReplyForm(store: store, thread: thread) }
        }
        .sheet(isPresented: $reviewing) {
            if let store { ReviewForm(store: store) }
        }
        .alert(merging.map(Self.question) ?? "", isPresented: Binding(get: { merging != nil }, set: { if !$0 { merging = nil } }), presenting: merging) { asked in
            Button("Cancel", role: .cancel) {}
            Button(asked.method.title) { Task { await store?.merge(asked.pull, asked.method) } }
        } message: { asked in
            Text(Self.caution(asked.pull))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pull-request")
    }

    static func question(_ asked: (pull: PullRequest, method: PullRequest.Method)) -> String {
        "\(asked.method.title) #\(asked.pull.number) into \(asked.pull.base)?"
    }

    /// Its title, and what someone would want to know before saying yes.
    static func caution(_ pull: PullRequest) -> String {
        var lines = [pull.title]
        let failed = pull.checks.count { $0.state == "failed" }, running = pull.checks.count { $0.state == "running" }
        if failed > 0 { lines.append(failed == 1 ? "1 check is failing." : "\(failed) checks are failing.") }
        if running > 0 { lines.append(running == 1 ? "1 check is still running." : "\(running) checks are still running.") }
        return lines.joined(separator: "\n")
    }

    private var number: Int? { store?.pull?.number ?? Int((url as NSString).lastPathComponent) }

    private func open(_ address: String) {
        if let url = URL(string: address), url.scheme == "https" { openURL(url) }
    }

    // MARK: - Page

    private func page(_ store: PullStore, _ pull: PullRequest) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(pull.title)
                        .font(Font(Odin.font(17.5, .semibold)))
                        .foregroundStyle(Tokens.Ink.primary)
                        .textSelection(.enabled)
                    facts(pull)
                }
                description(pull)
                if !pull.checks.isEmpty { checks(pull) }
                if !pull.reviews.isEmpty { reviews(pull) }
                threads(store)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .refreshable { await store.load() }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer(store, pull) }
    }

    private func facts(_ pull: PullRequest) -> some View {
        let state = PullRequestMark.State(rawValue: pull.state) ?? .open
        let word: (String, UIColor) = switch state {
        case .open: ("Open", Odin.Ink.running)
        case .draft: ("Draft", Odin.Ink.muted)
        case .merged: ("Merged", PullRequestMark.merged)
        case .closed: ("Closed", Odin.Ink.failed)
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(Color(uiColor: word.1)).frame(width: 7, height: 7)
                Text(word.0).foregroundStyle(Tokens.Ink.primary)
                Text("by \(pull.author)").foregroundStyle(Tokens.Ink.tertiary)
                Text("+\(pull.additions)").foregroundStyle(Tokens.Ink.added)
                Text("−\(pull.deletions)").foregroundStyle(Tokens.Ink.removed)
            }
            .monospacedDigit()
            .accessibilityElement(children: .combine)
            Text("\(pull.head) into \(pull.base)").foregroundStyle(Tokens.Ink.tertiary)
        }
        .font(Font(Odin.font(12.5)))
    }

    @ViewBuilder
    private func description(_ pull: PullRequest) -> some View {
        let text = PullText.clean(pull.body)
        if !text.isEmpty {
            // A long one must not push the checks out of reach.
            let long = text.count > 700 || text.count { $0 == "\n" } > 14
            VStack(alignment: .leading, spacing: 8) {
                MarkdownPage(blocks: MarkdownBlock.parse(text))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: long && !showsAll ? 240 : nil, alignment: .top)
                    .clipped()
                    .allowsHitTesting(!long || showsAll) // links below the cut would take the checks' taps
                if long {
                    quiet(showsAll ? "Show less" : "Show all") { showsAll.toggle() }
                }
            }
        }
    }

    // MARK: - Checks

    private func checks(_ pull: PullRequest) -> some View {
        let open = pull.checks.filter { $0.state == "failed" || $0.state == "running" }
        let rest = pull.checks.filter { $0.state != "failed" && $0.state != "running" }
        return section("Checks") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(open, id: \.self) { check($0) }
                if !rest.isEmpty {
                    fold(Self.settled(rest), open: showsPassed) { showsPassed.toggle() }
                    if showsPassed { ForEach(rest, id: \.self) { check($0) } }
                }
            }
        }
    }

    static func settled(_ checks: [PullRequest.Check]) -> String {
        let skipped = checks.count { $0.state == "skipped" }, passed = checks.count - skipped
        return [passed > 0 ? "\(passed) passed" : nil, skipped > 0 ? "\(skipped) skipped" : nil].compactMap(\.self).joined(separator: ", ")
    }

    private func check(_ check: PullRequest.Check) -> some View {
        let look: (OdinIcon, UIColor, String) = switch check.state {
        case "failed": (.close, Odin.Ink.failed, "Failed")
        case "running": (.clock, Odin.Ink.waiting, "Running")
        case "skipped": (.check, Odin.Ink.muted, "Skipped")
        default: (.check, Odin.Ink.running, "Passed")
        }
        return Button { open(check.url) } label: {
            HStack(spacing: 10) {
                Image(uiImage: look.0.image(13)).foregroundStyle(Color(uiColor: look.1)).frame(width: 18)
                Text(check.name).foregroundStyle(Tokens.Ink.primary).multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Text(check.workflow).foregroundStyle(Tokens.Ink.tertiary).lineLimit(1)
            }
            .font(Font(Odin.font(13.5)))
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(check.url.isEmpty)
        .accessibilityElement(children: .combine)
        .accessibilityValue(look.2)
    }

    // MARK: - Review

    private func reviews(_ pull: PullRequest) -> some View {
        section("Reviews") {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(pull.reviews.enumerated()), id: \.offset) { _, review in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(review.author).fontWeight(.medium).foregroundStyle(Tokens.Ink.primary)
                            switch review.state {
                            case "approved": Text("approved").foregroundStyle(Tokens.Ink.added)
                            case "changes_requested": Text("requested changes").foregroundStyle(Color(uiColor: Odin.Ink.failed))
                            case "dismissed": Text("dismissed").foregroundStyle(Tokens.Ink.tertiary)
                            default: Text("commented").foregroundStyle(Tokens.Ink.tertiary)
                            }
                            Spacer(minLength: 8)
                            Text(PullText.age(review.at)).foregroundStyle(Tokens.Ink.tertiary)
                        }
                        .font(Font(Odin.font(13)))
                        words(review.body)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func threads(_ store: PullStore) -> some View {
        if let all = store.threads {
            let open = all.filter { !$0.resolved }, done = all.filter(\.resolved)
            if !all.isEmpty {
                section("Review threads") {
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(open) { thread($0, store) }
                        if !done.isEmpty {
                            fold("\(done.count) resolved", open: showsResolved) { showsResolved.toggle() }
                            if showsResolved { ForEach(done) { thread($0, store) } }
                        }
                    }
                }
            }
        } else if let problem = store.threadsProblem {
            Text("Can’t load the review threads. \(problem)").font(Font(Odin.font(13))).foregroundStyle(Tokens.Ink.tertiary)
        }
    }

    private func thread(_ thread: ReviewThread, _ store: PullStore) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(thread.place).foregroundStyle(Tokens.Ink.secondary).lineLimit(1).truncationMode(.middle)
                if thread.outdated { Text("Outdated").foregroundStyle(Tokens.Ink.tertiary) }
            }
            .font(Font(Odin.font(12.5, .medium)))
            .accessibilityLabel(thread.path + (thread.line > 0 ? ", line \(thread.line)" : "") + (thread.outdated ? ", outdated" : ""))
            let lines = DiffLine.parse(thread.hunk)
            if !lines.isEmpty {
                VStack(spacing: 0) { ForEach(Array(lines.enumerated()), id: \.offset) { _, line in DiffLineView(line: line) } }
                    .padding(.vertical, 4)
                    .background(Color(uiColor: Odin.Ink.surface2))
                    .clipShape(.rect(cornerRadius: 8))
            }
            ForEach(thread.comments) { comment in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(comment.author).fontWeight(.medium).foregroundStyle(Tokens.Ink.primary)
                        Text(PullText.age(comment.at)).foregroundStyle(Tokens.Ink.tertiary)
                    }
                    .font(Font(Odin.font(13)))
                    words(comment.body)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { threadActions(thread, store) }
                VStack(alignment: .leading, spacing: 0) { threadActions(thread, store) }
            }
            .disabled(store.working != nil)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread-\(thread.id)")
    }

    @ViewBuilder
    private func threadActions(_ thread: ReviewThread, _ store: PullStore) -> some View {
        if !thread.resolved, let askAgent {
            ShipButton(title: "Fix with agent") { askAgent(thread.prompt) }
        }
        ShipButton(title: "Reply") { store.problem = nil; replying = thread }
        ShipButton(title: thread.resolved ? "Unresolve" : "Resolve") { Task { await store.resolve(thread) } }
    }

    // MARK: - Merge

    @ViewBuilder
    private func footer(_ store: PullStore, _ pull: PullRequest) -> some View {
        if pull.isOpen || store.problem != nil {
            VStack(alignment: .leading, spacing: 10) {
                if let problem = store.problem, replying == nil, !reviewing { ProblemView(problem: problem) { store.problem = nil } }
                if pull.isOpen {
                    if store.queued {
                        note("In the merge queue for \(pull.base)")
                    } else if let reason = pull.blocked {
                        note(reason)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { Spacer(minLength: 0); decisions(store, pull) }
                        VStack(alignment: .trailing, spacing: 0) { decisions(store, pull) }.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(uiColor: Odin.Ink.surface1).ignoresSafeArea())
            .overlay(alignment: .top) { Tokens.Ink.hairline.frame(height: 1) }
        }
    }

    @ViewBuilder
    private func decisions(_ store: PullStore, _ pull: PullRequest) -> some View {
        if pull.canReview {
            ShipButton(title: store.working == "review" ? "Sending…" : pull.approved ? "Review again" : "Review") { store.problem = nil; reviewing = true }
                .disabled(store.working != nil)
                .accessibilityIdentifier("pr-review")
        }
        if pull.blocked == nil, !store.queued, let first = pull.ways.first {
            let way = method.flatMap { pull.ways.contains($0) ? $0 : nil } ?? first
            HStack(spacing: 0) {
                ShipButton(title: store.working == "merge" ? "Merging…" : way.title, filled: true) { merging = (pull, way) }
                    .accessibilityIdentifier("pr-merge")
                if pull.ways.count > 1 {
                    Menu {
                        Picker("Merge method", selection: Binding(get: { way }, set: { method = $0 })) {
                            ForEach(pull.ways, id: \.self) { Text($0.title).tag($0) }
                        }
                    } label: {
                        Image(uiImage: OdinIcon.chevronDown.image(12))
                            .foregroundStyle(Tokens.Ink.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(.rect)
                    }
                    .accessibilityLabel("Merge method")
                    .padding(.trailing, -8)
                }
            }
            .disabled(store.working != nil)
        }
    }

    // MARK: - Pieces

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(Font(Odin.font(14, .semibold))).foregroundStyle(Tokens.Ink.primary).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Font(Odin.font(13))).foregroundStyle(Tokens.Ink.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func words(_ text: String) -> some View {
        let clean = PullText.clean(text)
        if !clean.isEmpty { MarkdownPage(blocks: MarkdownBlock.parse(clean)) }
    }

    private func quiet(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Font(Odin.font(13, .medium))).foregroundStyle(Tokens.Ink.secondary).frame(minHeight: 36).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func fold(_ title: String, open: Bool, _ action: @escaping () -> Void) -> some View {
        Button { withAnimation(.smooth(duration: 0.2), action) } label: {
            HStack(spacing: 10) {
                Image(uiImage: OdinIcon.chevronRight.image(11))
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 18)
                Text(title)
                Spacer()
            }
            .font(Font(Odin.font(13.5)))
            .foregroundStyle(Tokens.Ink.tertiary)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }
}

private struct ReplyForm: View {
    let store: PullStore
    let thread: ReviewThread
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        WordsForm(title: "Reply on \(thread.place)", label: "Reply", text: $text, problem: store.problem, busy: store.working != nil) {
            ShipButton(title: store.working != nil ? "Sending…" : "Reply", filled: true) {
                Task { if await store.reply(words, to: thread) { dismiss() } }
            }
            .disabled(store.working != nil || words.isEmpty)
            .accessibilityIdentifier("reply-send")
        }
    }
}

private struct ReviewForm: View {
    let store: PullStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        WordsForm(title: "Review", label: "Comment", text: $text, problem: store.problem, busy: store.working != nil) {
            ShipButton(title: "Request changes") { send(approve: false) }
                .disabled(store.working != nil || words.isEmpty)
                .accessibilityIdentifier("review-changes")
            ShipButton(title: store.working != nil ? "Sending…" : "Approve", filled: true) { send(approve: true) }
                .disabled(store.working != nil)
                .accessibilityIdentifier("review-approve")
        }
    }

    private func send(approve: Bool) {
        Task { if await store.review(approve: approve, words: words) { dismiss() } }
    }
}

/// A few words and what to do with them.
private struct WordsForm<Buttons: View>: View {
    let title: String
    let label: String
    @Binding var text: String
    let problem: ShipProblem?
    let busy: Bool
    @ViewBuilder var buttons: Buttons
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 0) {
            ShipHeader(title: title)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ShipField(label: label, text: $text, lines: 3 ... 10).focused($typing).accessibilityIdentifier("words")
                    if let problem { ProblemView(problem: problem) }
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
        .interactiveDismissDisabled(busy)
        .onAppear { typing = true }
    }
}

enum PullText {
    /// GitHub's text without the HTML its templates and bots leave in it. Code stays as written.
    static func clean(_ text: String) -> String {
        let parts = text.replacingOccurrences(of: "\r", with: "").components(separatedBy: "```")
        let kept = parts.enumerated().map { index, part in
            guard index.isMultiple(of: 2) else { return part }
            return part
                .replacingOccurrences(of: "(?s)<!--.*?-->", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?i)<br ?/?>", with: "\n", options: .regularExpression)
                .replacingOccurrences(of: "(?i)</?(details|summary|table|thead|tbody|tr|td|th|p|div|span|b|i|em|strong|sub|sup|a|img|picture|source|video|h[1-6]|kbd)( [^>]*)?/?>", with: "", options: .regularExpression)
        }
        return kept.joined(separator: "```").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func age(_ iso: String, now: Date = .now) -> String {
        guard let date = try? Date(iso, strategy: .iso8601) else { return "" }
        return SidebarOutline.age(date.timeIntervalSince1970 * 1000, now: now)
    }
}
