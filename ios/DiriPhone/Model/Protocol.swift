import Foundation

/// The daemon's wire types.
///
/// The control protocol was designed against a Swift client, so its enums are
/// still encoded the way `Codable` encoded them: a single-key object whose key
/// is the case name and whose value carries the payload (`{"working":{}}`,
/// `{"needsInput":{"_0":"permission"}}`). Nothing here is a plain string, and
/// decoding it as one is the mistake that produces a list of blank rows.

// MARK: - Agent kind

/// `AgentKind`. Five legacy cases encode under their old Swift names, manifest
/// agents under `{"agent":{"id":…}}`, and `generic` carries its command line.
struct AgentKind: Codable, Hashable, Sendable {
    let id: String
    let command: String?

    static let claudeCode = AgentKind(id: "claude-code", command: nil)
    static let codex = AgentKind(id: "codex", command: nil)
    static let cursor = AgentKind(id: "cursor", command: nil)
    static let gemini = AgentKind(id: "gemini", command: nil)
    static let shell = AgentKind(id: "shell", command: nil)
    static let note = AgentKind(id: "note", command: nil)
    static let unknown = AgentKind(id: "unknown", command: nil)

    /// Legacy Swift case name ⇄ manifest id. Frozen: a state file written by
    /// any build must decode in any other.
    private static let legacy: [String: String] = [
        "claudeCode": "claude-code",
        "codex": "codex",
        "cursor": "cursor",
        "gemini": "gemini",
        "shell": "shell",
    ]
    private static let legacyReversed: [String: String] = [
        "claude-code": "claudeCode",
        "codex": "codex",
        "cursor": "cursor",
        "gemini": "gemini",
        "shell": "shell",
    ]

    init(id: String, command: String? = nil) {
        self.id = id
        self.command = command
    }

    init(from decoder: Decoder) throws {
        // Readiness catalogs use compact manifest IDs; session records use
        // the keyed enum below. Both are authoritative Engine wire shapes.
        if let id = try? decoder.singleValueContainer().decode(String.self) {
            self.init(id: id)
            return
        }
        let container = try decoder.container(keyedBy: AnyKey.self)
        guard let key = container.allKeys.first else {
            self = .unknown
            return
        }
        let payload = try? container.decode(Payload.self, forKey: key)
        switch key.stringValue {
        case let name where Self.legacy[name] != nil:
            self.init(id: Self.legacy[name]!)
        case "generic":
            self.init(id: "generic", command: payload?.command)
        case "agent":
            self.init(id: payload?.id ?? "unknown")
        default:
            // An unrecognised case is still a real agent on a newer daemon;
            // keeping its key beats collapsing every one of them to "unknown".
            self.init(id: key.stringValue)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        if let legacyName = Self.legacyReversed[id] {
            try container.encode(Payload(), forKey: AnyKey(legacyName))
        } else if id == "generic" {
            try container.encode(Payload(command: command), forKey: AnyKey("generic"))
        } else {
            try container.encode(Payload(id: id), forKey: AnyKey("agent"))
        }
    }

    private struct Payload: Codable {
        var id: String?
        var command: String?
    }

    /// Which brand mark, if any, stands for this kind.
    var brandMark: BrandMarkKind? {
        switch id {
        case "claude-code": .claude
        case "codex": .openAI
        case "cursor": .cursor
        case "gemini": .gemini
        default: nil
        }
    }

    /// A short human label for chips.
    var displayName: String {
        switch id {
        case "claude-code": "claude"
        case "generic": command.map { String($0.prefix(24)) } ?? "generic"
        default: id
        }
    }
}

// MARK: - Status

enum RiskHint: String, Codable, Sendable {
    case destructive
    case network
    case fileWrite
    case neutral

    /// A hint a newer daemon invents reads as neutral rather than failing the
    /// whole session record.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .neutral
    }
}

/// Open set: a newer daemon may add kinds, and one unknown value must not
/// make every session it appears on fail to decode.
enum NeedsInputKind: Codable, Hashable, Sendable {
    case permission
    case question
    case other(String)

    init(rawValue: String) {
        switch rawValue {
        case "permission": self = .permission
        case "question": self = .question
        default: self = .other(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .permission: "permission"
        case .question: "question"
        case let .other(value): value
        }
    }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct NeedsInputDetail: Codable, Hashable, Sendable {
    var kind: NeedsInputKind?
    var summary: String?
    var promptExcerpt: String?
    var options: [String]?
    var riskHint: RiskHint?
    var occurredAt: Double?
}

struct ExitInfo: Codable, Hashable, Sendable {
    var code: Int?
    var reason: String?
}

/// `SessionStatus`, in the same single-key encoding.
enum SessionStatus: Codable, Hashable, Sendable {
    case starting
    case idle
    case working
    case needsInput(NeedsInputKind)
    case exited(ExitInfo)
    case unknown

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        guard let key = container.allKeys.first else {
            self = .unknown
            return
        }
        switch key.stringValue {
        case "starting": self = .starting
        case "idle": self = .idle
        case "working": self = .working
        case "needsInput":
            let payload = try? container.decode(Unnamed<NeedsInputKind>.self, forKey: key)
            self = .needsInput(payload?._0 ?? .question)
        case "exited":
            let payload = try? container.decode(Unnamed<ExitInfo>.self, forKey: key)
            self = .exited(payload?._0 ?? ExitInfo())
        default: self = .unknown
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        switch self {
        case .starting: try container.encode(Empty(), forKey: AnyKey("starting"))
        case .idle: try container.encode(Empty(), forKey: AnyKey("idle"))
        case .working: try container.encode(Empty(), forKey: AnyKey("working"))
        case let .needsInput(kind):
            try container.encode(Unnamed(_0: kind), forKey: AnyKey("needsInput"))
        case let .exited(info):
            try container.encode(Unnamed(_0: info), forKey: AnyKey("exited"))
        case .unknown: try container.encode(Empty(), forKey: AnyKey("unknown"))
        }
    }

    /// Swift's `Codable` spells an enum's unlabelled payload `_0`.
    private struct Unnamed<Value: Codable>: Codable {
        let _0: Value
    }

    private struct Empty: Codable {}
}

/// `AttentionLevel` — how loudly a session is asking for a human.
enum AttentionLevel: Int, Comparable, Sendable {
    case needsInput = 0
    case doneUnseen = 1
    case working = 2
    case idleSeen = 3
    case none = 4

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

// MARK: - Session

/// One session, as its Mac sends it. What a Diri 1.0 Mac leaves out is worked
/// out once, in `init(from:)`, so nothing past it asks which Diri answered to
/// know what to show.
struct SessionRecord: Identifiable, Hashable, Sendable {
    /// What a session opens as.
    enum Surface: Hashable, Sendable {
        case chat, terminal, note

        /// 1.0 does not say: its agents open as chats, its shells as terminals.
        init(wire: String?, kind: AgentKind) {
            switch wire {
            case "chat": self = .chat
            case "note": self = .note
            // One a newer Mac has a name for still has a screen to show.
            case .some: self = .terminal
            case nil: self = kind.id == AgentKind.shell.id ? .terminal : kind.id == AgentKind.note.id ? .note : .chat
            }
        }
    }

    /// Whose row this is, and so what can be asked about it.
    enum Origin: Hashable, Sendable {
        /// Sends whole rows with its events, and settles and snoozes them.
        case odin
        case diri1
        /// A note written here that no Mac lists yet.
        case phone
    }

    var id: String
    var kind: AgentKind
    var foregroundAgent: AgentKind?
    var cwd: String
    var projectID: String
    var spaceID: String? = nil
    var worktreePath: String?
    var gitBranch: String?
    var title: String
    var status: SessionStatus
    var needsInput: NeedsInputDetail?
    var parent: String?
    /// Odin's name for `parent`; also there for shells, which the old app hid.
    var parentID: String?
    var createdAt: Double
    var updatedAt: Double
    var lastSeenAt: Double?
    var pinned: Bool
    var archivedAt: Double?
    var host: String?
    var hibernation: Hibernation?
    /// For a note (`kind` = note): its Markdown file in the Mac's notes store.
    var noteId: String?
    /// Which paired gateway this record came from. Set by the phone, never on
    /// the wire; shown only when more than one gateway is reachable.
    var gateway: String?

    var surface: Surface
    var origin: Origin

    // Sent by Macs that list `messages` among their features; absent before.
    var model: ModelName?
    /// The agent's last words, plain.
    var preview: String?
    /// What it is doing right now.
    var activity: String?
    var turnStartedAt: Double?
    var changes: ChangeCount?
    var settled: Bool?
    var error: String?
    var approval: ApprovalRequest?
    var approvalCount: Int?
    var ask: AgentAsk?
    var permMode: String?
    var snoozedUntil: Double?
    var steerOk: Bool?
    var queueHeld: Bool?
    /// The pull request the Mac's sidebar marks this row with.
    var pr: PullRequestMark?
    /// It can be asked on the side.
    var sideChat: Bool?

    var isSnoozed: Bool {
        guard let snoozedUntil else { return false }
        return snoozedUntil > Date().timeIntervalSince1970 * 1000
    }

    struct Hibernation: Codable, Hashable, Sendable {
        var reason: String?
    }

    /// The kind actually running, which is what the row's mark shows.
    var effectiveKind: AgentKind { foregroundAgent ?? kind }

    var isArchived: Bool { archivedAt != nil }
    /// A note has no process: it opens in the editor, not a terminal.
    var isNote: Bool { kind.id == AgentKind.note.id }

    /// `is_auxiliary_terminal`: a shell an agent's workbench opened. The Mac
    /// shows it inside that agent's workbench, never as a sidebar row.
    var isAuxiliaryTerminal: Bool { kind.id == AgentKind.shell.id && parent != nil }
    /// One of Odin's own chats, which can be stopped, pinned and renamed here.
    var isOdinChat: Bool { origin == .odin && surface == .chat }
    /// A 1.0 agent runs in a terminal, which can be shown instead of its chat.
    var hasAgentTerminal: Bool { origin == .diri1 && surface == .chat }
    var isHibernated: Bool { hibernation != nil }

    var hasEnded: Bool {
        if case .exited = status { return !isArchived }
        return false
    }

    /// Mirrors the desktop's `SessionRecord::attention`.
    var attention: AttentionLevel {
        if case .needsInput = status { return .needsInput }
        if case .working = status { return .working }
        if case .starting = status { return .working }
        if case .exited = status { return .none }
        // Idle: whether it has been seen since it last finished is what
        // separates "done, look at me" from "done, you already looked".
        let seen = lastSeenAt ?? 0
        return seen >= updatedAt ? .idleSeen : .doneUnseen
    }

    /// `status_state` — what the glyph should show.
    var statusState: StatusState {
        if isHibernated { return .hibernated }
        switch attention {
        case .needsInput:
            return .needsInput(destructive: needsInput?.riskHint == .destructive)
        case .doneUnseen: return .doneUnseen
        case .working: return .working
        case .idleSeen: return .idleSeen
        case .none: return .none
        }
    }
}

extension SessionRecord: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, kind, foregroundAgent, cwd, projectID, spaceID, worktreePath, gitBranch, title, status, needsInput, parent, parentID
        case createdAt, updatedAt, lastSeenAt, pinned, archivedAt, host, hibernation, noteId
        case surface, model, preview, activity, turnStartedAt, changes, settled, error, approval, approvalCount, ask, permMode, snoozedUntil, steerOk, queueHeld, pr, sideChat
    }

    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        func optional<Value: Decodable>(_ key: CodingKeys) throws -> Value? { try row.decodeIfPresent(Value.self, forKey: key) }

        id = try row.decode(String.self, forKey: .id)
        kind = try row.decode(AgentKind.self, forKey: .kind)
        foregroundAgent = try optional(.foregroundAgent)
        cwd = try row.decode(String.self, forKey: .cwd)
        projectID = try row.decode(String.self, forKey: .projectID)
        spaceID = try optional(.spaceID)
        worktreePath = try optional(.worktreePath)
        gitBranch = try optional(.gitBranch)
        title = try row.decode(String.self, forKey: .title)
        status = try row.decode(SessionStatus.self, forKey: .status)
        needsInput = try optional(.needsInput)
        parent = try optional(.parent)
        parentID = try optional(.parentID)
        createdAt = try row.decode(Double.self, forKey: .createdAt)
        updatedAt = try row.decode(Double.self, forKey: .updatedAt)
        lastSeenAt = try optional(.lastSeenAt)
        pinned = try row.decode(Bool.self, forKey: .pinned)
        archivedAt = try optional(.archivedAt)
        host = try optional(.host)
        hibernation = try optional(.hibernation)
        noteId = try optional(.noteId)
        gateway = nil

        // On every row Odin sends and on none from Diri 1.0.
        let shows: String? = try optional(.surface)
        origin = shows == nil ? .diri1 : .odin
        surface = Surface(wire: shows, kind: kind)

        model = try optional(.model)
        preview = try optional(.preview)
        activity = try optional(.activity)
        turnStartedAt = try optional(.turnStartedAt)
        changes = try optional(.changes)
        settled = try optional(.settled)
        error = try optional(.error)
        approval = try optional(.approval)
        approvalCount = try optional(.approvalCount)
        ask = try optional(.ask)
        permMode = try optional(.permMode)
        snoozedUntil = try optional(.snoozedUntil)
        steerOk = try optional(.steerOk)
        queueHeld = try optional(.queueHeld)
        // A state only a newer Mac knows costs the mark, not the row.
        pr = (try? optional(.pr)) ?? nil
        sideChat = try optional(.sideChat)
        if ask == nil, approval == nil, case .needsInput = status { ask = needsInput.flatMap(AgentAsk.init(menu:)) }
    }
}

/// `StatusState`.
enum StatusState: Hashable, Sendable {
    case working
    case needsInput(destructive: Bool)
    case doneUnseen
    case idleSeen
    case none
    case hibernated

    var label: String {
        switch self {
        case .working: "Working"
        case let .needsInput(destructive): destructive ? "Needs input · destructive" : "Needs input"
        case .doneUnseen: "Done · unseen"
        case .idleSeen: "Idle · seen"
        case .none: "Ended"
        case .hibernated: "Hibernated"
        }
    }
}

struct Project: Codable, Hashable, Sendable {
    var id: String
    var name: String?
    var root: String?
    var host: String?
    /// The look picked for its tile on the Mac, by name.
    var style: Style?
    /// It has an icon of its own; the value changes with the picture.
    var icon: String?
    /// The paired Mac it is on. Set by the phone.
    var gateway: String?

    struct Style: Codable, Hashable, Sendable {
        var icon: String?
        var color: String?
    }

    var displayName: String {
        name ?? root.map { ($0 as NSString).lastPathComponent } ?? id
    }
}

/// A command or edit the agent wants allowed.
struct ApprovalRequest: Codable, Hashable, Sendable {
    var id: String
    var title: String
    /// The exact command, or what an edit changes.
    var detail: String?
    var reason: String?
    /// What "always" would cover; absent when no rule is possible.
    var ruleLabel: String?
    /// Bounded unified diff (Edit/Write) or full command preview.
    var preview: String?
    var previewPath: String?
}

struct AgentAsk: Decodable, Hashable, Sendable {
    struct Option: Decodable, Hashable, Sendable {
        var label: String
        var description: String?
    }

    struct Question: Decodable, Hashable, Sendable {
        var header: String?
        var question: String
        var multiSelect: Bool?
        var options: [Option]
    }

    var id: String
    var questions: [Question]
    /// A Diri 1.0 agent's numbered menu. It is answered by typing the number
    /// into that agent's terminal, so it takes none of the person's own words
    /// and cannot be dismissed from here.
    var isTerminalMenu = false

    private enum CodingKeys: String, CodingKey { case id, questions }
}

extension AgentAsk {
    /// Nil when the agent waits for something other than a choice.
    init?(menu detail: NeedsInputDetail) {
        guard let options = detail.options, !options.isEmpty else { return nil }
        let question = detail.promptExcerpt ?? detail.summary ?? "Waiting for you"
        self.init(id: "menu:" + question,
                  questions: [Question(question: question, multiSelect: false, options: options.map { Option(label: $0) })],
                  isTerminalMenu: true)
    }
}

struct ModelName: Codable, Hashable, Sendable {
    var id: String
    var label: String
    var effort: String?
    var speed: String?
}

struct ChangeCount: Codable, Hashable, Sendable {
    var files: Int
    var added: Int
    var removed: Int
}

// MARK: - Coding helpers

/// A `CodingKey` for objects whose single key is data, not schema.
struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
