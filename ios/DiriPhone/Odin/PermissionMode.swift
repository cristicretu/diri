import UIKit

/// How far an agent goes on its own, in the Mac's words
/// (`perm_mode_label` in `diri-odin/src/approvals.odin`).
enum PermissionMode: String, CaseIterable {
    case full, auto, ask, plan
    /// Only a chat that already has it: the Mac no longer offers it.
    case edits = "auto_edit"

    static let offered: [PermissionMode] = [.full, .auto, .ask, .plan]

    var title: String {
        switch self {
        case .full: "Full access"
        case .auto: "Auto"
        case .ask: "Ask first"
        case .plan: "Plan"
        case .edits: "Auto-accept edits"
        }
    }

    /// Where the row under the message box is short of room.
    var short: String {
        switch self {
        case .full: "Full"
        case .ask: "Ask"
        case .edits: "Edit"
        case .auto, .plan: title
        }
    }

    private var detail: String {
        switch self {
        case .full: "Runs everything without asking"
        case .auto: "Asks only before risky actions"
        case .ask: "Asks before edits and commands"
        case .plan: "Reads and plans, changes nothing"
        case .edits: "Edits run, commands ask"
        }
    }

    @MainActor static func menu(_ current: PermissionMode, pick: @escaping (PermissionMode) -> Void) -> UIMenu {
        UIMenu(children: (offered.contains(current) ? offered : [current] + offered).map { choice in
            UIAction(title: choice.title, subtitle: choice.detail, state: choice == current ? .on : .off) { _ in
                if choice != current { pick(choice) }
            }
        })
    }
}
