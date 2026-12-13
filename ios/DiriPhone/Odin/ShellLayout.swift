import SwiftUI
import UIKit

/// How the frame is arranged in the room the window has: the sidebar as a
/// drawer behind the chat, or the two side by side as on the Mac.
///
/// Decided from the window's usable width alone, never from the kind of
/// device, so a phone on its side, an unfolded iPhone, an iPad in Split View
/// or a freely resized window each get what fits, and change as they resize.
struct ShellLayout: Equatable {
    enum Mode: Equatable { case drawer, split }

    var mode: Mode
    var sidebarWidth: CGFloat

    /// Side by side needs a sidebar at its narrowest plus a chat as wide as a
    /// phone's: 540 desktop points, 648 pt at the standard text size.
    static let splitMinimum: CGFloat = 540
    static let sidebarNarrowest: CGFloat = 220
    static let sidebarWidest: CGFloat = 260

    /// `width` is the window's, `insets` its safe area, `scale` `Odin.scale`.
    init(width: CGFloat, insets: UIEdgeInsets = .zero, scale: CGFloat) {
        let room = max(0, width - insets.left - insets.right)
        func pt(_ value: CGFloat) -> CGFloat { (value * scale * 3).rounded() / 3 }
        if room >= pt(Self.splitMinimum) {
            mode = .split
            sidebarWidth = min(pt(Self.sidebarWidest), max(pt(Self.sidebarNarrowest), (room * 0.3).rounded()))
        } else {
            mode = .drawer
            // Enough of the chat stays in sight to tap it shut.
            sidebarWidth = max(0, min(room - 56, 340))
        }
    }
}

/// What to call this device in a sentence: "iPhone" or "iPad".
enum Device {
    /// Read from the model identifier ("iPad16,3"), which any thread may ask.
    static let name: String = {
        var machine = utsname()
        uname(&machine)
        let hardware = withUnsafeBytes(of: &machine.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let identifier: String = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? hardware
        return identifier.hasPrefix("iPad") ? "iPad" : "iPhone"
    }()
}

/// Esc on a hardware keyboard closes a page shown over the chat.
@MainActor
enum EscapeKey {
    static func command(_ action: Selector) -> UIKeyCommand {
        let command = UIKeyCommand(title: "Close", action: action, input: UIKeyCommand.inputEscape, modifierFlags: [])
        command.wantsPriorityOverSystemBehavior = true
        return command
    }
}

/// A SwiftUI page over the chat (the changes, the folder picker) that Esc
/// closes, and that hands the keyboard back once it has gone.
final class SheetHost<Content: View>: UIHostingController<Content> {
    var onClosed: () -> Void = {}

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onClosed() }
    }
}
