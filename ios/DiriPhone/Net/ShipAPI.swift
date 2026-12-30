import Foundation

/// A chat's pull request as its sidebar row shows it (`row_pr.odin`).
struct PullRequestMark: Decodable, Hashable, Sendable {
    enum State: String, Decodable, Sendable { case open, draft, merged, closed }
    enum Checks: String, Decodable, Sendable { case passing, failing, pending }
    enum Review: String, Decodable, Sendable { case approved, changesRequested = "changes_requested" }

    var number: Int
    var state: State
    var url: String
    var checks: Checks?
    var review: Review?

    var isActive: Bool { state == .open || state == .draft }

    /// The words of the Mac's tooltip.
    var spoken: String {
        var said: [String] = []
        switch checks {
        case .failing: said.append("Checks failing")
        case .pending: said.append("Checks running")
        case .passing: said.append("Checks passing")
        case nil: break
        }
        switch review {
        case .changesRequested: said.append("Changes requested")
        case .approved: said.append("Approved")
        case nil: break
        }
        let detail = switch state {
        case .merged: "Merged"
        case .closed: "Closed"
        case .open, .draft: said.isEmpty ? (state == .draft ? "Draft" : "Open") : said.joined(separator: ", ")
        }
        return "PR #\(number), \(detail)"
    }
}

/// What can be done with a session's branch right now. The Mac decides.
struct GitState: Decodable, Hashable, Sendable {
    enum Action: String, Sendable { case commit, push, openPR, pullRequest }
    struct Link: Decodable, Hashable, Sendable { var number: Int; var url: String }
    struct Fill: Decodable, Hashable, Sendable { var title: String; var body: String }

    var branch: String
    var head: String
    var defaultBranch: String
    var forge: String
    var isDefault: Bool
    var remote: Bool
    var dirty: Int
    var staged: Int
    var ahead: Int
    /// By name, so that one only a newer Mac knows is left out.
    private var actions: [String]
    var pullRequest: Link?
    /// GitHub's own page for a new pull request, when the Mac has no `gh`.
    var openURL: String?
    var fill: Fill?

    func can(_ action: Action) -> Bool { actions.contains(action.rawValue) }

    /// The Mac's words, for GitLab too.
    var short: String { forge == "gitlab" ? "MR" : "PR" }
    var long: String { forge == "gitlab" ? "merge request" : "pull request" }
    func name(_ number: Int) -> String { forge == "gitlab" ? "MR !\(number)" : "PR #\(number)" }

    var commitTitle: String { staged > 0 ? "Commit \(staged) staged" : "Commit" }
    var pushTitle: String { ahead > 0 ? "Push ↑\(ahead)" : "Push" }
}

struct PullRequest: Decodable, Hashable, Sendable {
    struct Check: Decodable, Hashable, Sendable {
        var name: String
        var workflow: String
        /// failed, running, passed or skipped; failed ones come first.
        var state: String
        var url: String
    }

    struct Review: Decodable, Hashable, Sendable {
        var author: String
        var state: String
        var body: String
        var at: String
    }

    enum Method: String, Sendable {
        case squash, merge, rebase

        /// GitHub's names for them.
        var title: String {
            switch self {
            case .squash: "Squash and merge"
            case .merge: "Merge"
            case .rebase: "Rebase and merge"
            }
        }
    }

    var number: Int
    var url: String
    var title: String
    var state: String
    var body: String
    var author: String
    var head: String
    var headOid: String
    var base: String
    var mergeable: String
    var mergeState: String
    var additions: Int
    var deletions: Int
    var canMerge: Bool
    var canReview: Bool
    var approved: Bool
    private var methods: [String]
    var checks: [Check]
    var reviews: [Review]

    var isOpen: Bool { state == "open" || state == "draft" }
    /// Those the repository allows, the usual one first.
    var ways: [Method] { methods.compactMap(Method.init) }

    /// Why an open pull request has no merge button. Nil: it can be merged.
    var blocked: String? {
        if state == "draft" { return "This is a draft" }
        if !canMerge { return "You can’t merge in this repository" }
        if mergeable == "conflicting" || mergeState == "dirty" { return "Conflicts with \(base)" }
        if mergeState == "behind" { return "Behind \(base). Update the branch first." }
        if mergeState == "blocked" { return "A required check or review is missing" }
        return ways.isEmpty ? "This repository allows no way to merge" : nil
    }
}

struct ReviewThread: Decodable, Hashable, Identifiable, Sendable {
    struct Comment: Decodable, Hashable, Identifiable, Sendable {
        var id: String
        var author: String
        var body: String
        var at: String
        var mine: Bool
    }

    var id: String
    var path: String
    var line: Int
    var startLine: Int
    var outdated: Bool
    var resolved: Bool
    /// The lines it was left on, with a header of their own.
    var hunk: String
    /// What the Mac's "Fix with agent" writes.
    var prompt: String
    var comments: [Comment]

    var place: String {
        let name = (path as NSString).lastPathComponent
        guard line > 0 else { return name }
        return startLine > 0 && startLine < line ? "\(name):\(startLine)–\(line)" : "\(name):\(line)"
    }
}

/// Something asked for that didn't happen, in the Mac's words.
struct ShipProblem: Error, Equatable {
    var message: String
    /// What git, a hook or gh printed.
    var detail: String?
    /// The page is out of date; nothing was done.
    var stale = false
    /// The commit is in; only the push after it failed.
    var committed = false

    init(message: String, detail: String? = nil, stale: Bool = false, committed: Bool = false) {
        (self.message, self.detail, self.stale, self.committed) = (message, detail, stale, committed)
    }

    init(_ error: Error) {
        struct Body: Decodable { var error: String; var detail: String?; var stale: Bool?; var committed: Bool? }
        if case let DiriClient.Failure.conflict(data) = error, let body = try? JSONDecoder().decode(Body.self, from: data) {
            self.init(message: body.error, detail: body.detail, stale: body.stale ?? false, committed: body.committed ?? false)
        } else if case DiriClient.Failure.daemonUnreachable = error {
            self.init(message: "Your Mac didn’t answer. Try again: nothing is done twice.")
        } else {
            self.init(message: error.localizedDescription)
        }
    }
}

/// One id for one thing asked for, kept while that same thing is tried again, so the Mac can tell a
/// second try from a second wish. Other words, or a commit further on, is another thing.
struct OnceIDs {
    private var ids: [String: String] = [:]

    mutating func id(for thing: String) -> String {
        if let id = ids[thing] { return id }
        let id = UUID().uuidString
        ids[thing] = id
        return id
    }

    mutating func done(_ thing: String) { ids[thing] = nil }
}

extension DiriClient {
    /// The Mac gives a commit's hooks ten minutes.
    private static let gitTimeout: TimeInterval = 620
    private static let forgeTimeout: TimeInterval = 150

    func gitState(sessionID: String) async throws -> GitState {
        try decode(GitState.self, from: try await ship(sessionID, "git", timeout: 60))
    }

    /// A new `id` for each thing asked for, kept while the same thing is tried again.
    func commit(_ message: String, push: Bool, toDefault: Bool, state: GitState, id: String, sessionID: String) async throws {
        try await shipOnce(sessionID, "git/commit", [
            "id": id, "branch": state.branch, "head": state.head, "staged": state.staged > 0, "message": message, "push": push, "toDefault": toDefault,
        ], timeout: push ? Self.gitTimeout * 2 : Self.gitTimeout)
    }

    func push(toDefault: Bool, state: GitState, id: String, sessionID: String) async throws {
        try await shipOnce(sessionID, "git/push", ["id": id, "branch": state.branch, "head": state.head, "toDefault": toDefault], timeout: Self.gitTimeout)
    }

    func openPullRequest(title: String, body: String, state: GitState, id: String, sessionID: String) async throws {
        try await shipOnce(sessionID, "git/pr", ["id": id, "branch": state.branch, "head": state.head, "title": title, "body": body], timeout: Self.forgeTimeout)
    }

    /// `url` names one the Mac mentioned; without it, the session's own.
    func pullRequest(url: String?, sessionID: String) async throws -> PullRequest? {
        struct Payload: Decodable { var pullRequest: PullRequest? }
        return try decode(Payload.self, from: try await ship(sessionID, "pr" + query(url), timeout: Self.forgeTimeout)).pullRequest
    }

    func reviewThreads(url: String, sessionID: String) async throws -> [ReviewThread] {
        struct Payload: Decodable { var threads: [ReviewThread] }
        return try decode(Payload.self, from: try await ship(sessionID, "pr/threads" + query(url), timeout: Self.forgeTimeout)).threads
    }

    func reply(_ body: String, thread: String, url: String, id: String, sessionID: String) async throws {
        try await shipOnce(sessionID, "pr/reply", ["id": id, "url": url, "thread": thread, "body": body], timeout: Self.forgeTimeout)
    }

    func resolve(_ resolved: Bool, thread: String, url: String, sessionID: String) async throws {
        try await shipOnce(sessionID, "pr/resolve", ["url": url, "thread": thread, "resolved": resolved], timeout: Self.forgeTimeout)
    }

    func review(approve: Bool, body: String, of pull: PullRequest, id: String, sessionID: String) async throws {
        try await shipOnce(sessionID, "pr/review", [
            "id": id, "url": pull.url, "event": approve ? "approve" : "request_changes", "body": body, "head": pull.headOid,
        ], timeout: Self.forgeTimeout)
    }

    /// True when it went into the branch's merge queue instead.
    func merge(_ pull: PullRequest, method: PullRequest.Method, id: String, sessionID: String) async throws -> Bool {
        struct Payload: Decodable { var queued: Bool? }
        let data = try await shipOnce(sessionID, "pr/merge", [
            "id": id, "url": pull.url, "method": method.rawValue, "head": pull.headOid, "base": pull.base,
        ], timeout: Self.forgeTimeout)
        return try decode(Payload.self, from: data).queued ?? false
    }

    private func query(_ url: String?) -> String { url.map { "?url=" + escape($0) } ?? "" }

    private func ship(_ sessionID: String, _ path: String, body: [String: Any]? = nil, timeout: TimeInterval) async throws -> Data {
        var asked = try request("/api/session/\(escape(sessionID))/\(path)", method: body == nil ? "GET" : "POST", body: body)
        asked.timeoutInterval = timeout
        return try await send(asked)
    }

    /// Asks a second time when the connection drops: the Mac answers a repeat of the same id with
    /// what the first one did.
    @discardableResult
    private func shipOnce(_ sessionID: String, _ path: String, _ body: [String: Any], timeout: TimeInterval) async throws -> Data {
        do {
            return try await ship(sessionID, path, body: body, timeout: timeout)
        } catch Failure.daemonUnreachable where !Task.isCancelled {
            try await Task.sleep(for: .seconds(1))
            return try await ship(sessionID, path, body: body, timeout: timeout)
        }
    }
}
