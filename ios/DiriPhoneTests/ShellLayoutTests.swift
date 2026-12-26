import SwiftUI
import UIKit
import XCTest
@testable import DiriPhone

/// Which arrangement each window size gets, and that changing size between
/// them keeps the open chat.
@MainActor
final class ShellLayoutTests: XCTestCase {
    /// `Odin.scale` at the standard text size.
    private let standard: CGFloat = 1.2

    private func layout(_ width: CGFloat, left: CGFloat = 0, right: CGFloat = 0, scale: CGFloat? = nil) -> ShellLayout {
        ShellLayout(width: width, insets: UIEdgeInsets(top: 0, left: left, bottom: 0, right: right), scale: scale ?? standard)
    }

    // MARK: - Which layout at which width

    func testPhonesUprightKeepTheDrawer() {
        XCTAssertEqual(layout(402).mode, .drawer, "iPhone 17 Pro")
        XCTAssertEqual(layout(440).mode, .drawer, "iPhone 17 Pro Max")
        XCTAssertEqual(layout(466, right: 84).mode, .drawer, "iPhone Duo folded, status bar at the side")
    }

    func testAPhoneOnItsSideSitsSideBySide() {
        XCTAssertEqual(layout(874, left: 62, right: 62).mode, .split, "iPhone 17 Pro on its side")
    }

    func testAnUnfoldedDuoSitsSideBySide() {
        let unfolded = layout(669)
        XCTAssertEqual(unfolded.mode, .split)
        XCTAssertEqual(unfolded.sidebarWidth, 264, "the narrowest sidebar, leaving a phone-wide chat")
        XCTAssertGreaterThanOrEqual(669 - unfolded.sidebarWidth, 402)
    }

    func testIPadSizes() {
        XCTAssertEqual(layout(1032).mode, .split, "13-inch upright")
        XCTAssertEqual(layout(1376).mode, .split, "13-inch on its side")
        XCTAssertEqual(layout(1376).sidebarWidth, 312, "the widest sidebar")
        XCTAssertEqual(layout(834).mode, .split, "11-inch upright")
        XCTAssertEqual(layout(678).mode, .split, "half of a 13-inch on its side")
        XCTAssertEqual(layout(590).mode, .drawer, "half of an 11-inch on its side")
        XCTAssertEqual(layout(507).mode, .drawer, "half of a 13-inch upright")
        XCTAssertEqual(layout(320).mode, .drawer, "Slide Over")
    }

    func testTheBreakpointIsTheWidthAlone() {
        XCTAssertEqual(layout(647).mode, .drawer)
        XCTAssertEqual(layout(648).mode, .split)
        // What the safe area takes is not room for the chat.
        XCTAssertEqual(layout(700, left: 30, right: 30).mode, .drawer)
    }

    func testLargerTextNeedsMoreRoom() {
        let largest = standard * 1.45
        XCTAssertEqual(layout(669, scale: largest).mode, .drawer, "an unfolded Duo with the largest text")
        XCTAssertEqual(layout(1032, scale: largest).mode, .split)
    }

    func testTheDrawerLeavesTheChatInSight() {
        XCTAssertEqual(layout(402).sidebarWidth, 340)
        XCTAssertEqual(layout(320).sidebarWidth, 264)
        XCTAssertEqual(layout(466, right: 84).sidebarWidth, 326)
    }

    // MARK: - Keeping the place in a chat

    func testTheTopTurnIsKept() {
        let rows: [(y: CGFloat, height: CGFloat)] = [(20, 100), (130, 400), (540, 50)]
        XCTAssertEqual(ChatAnchor.find(rows, top: 330), ChatAnchor(index: 1, fraction: 0.5))
        XCTAssertEqual(ChatAnchor.find(rows, top: 0), ChatAnchor(index: 0, fraction: 0))
        XCTAssertNil(ChatAnchor.find(rows, top: 600))
    }

    // MARK: - A hardware keyboard

    func testReturnSendsAndShiftReturnStartsALine() throws {
        let keys = try XCTUnwrap(ComposerField().keyCommands)
        let send = try XCTUnwrap(keys.first { $0.input == "\r" && $0.modifierFlags.isEmpty })
        let line = try XCTUnwrap(keys.first { $0.input == "\r" && $0.modifierFlags == .shift })
        XCTAssertEqual(send.title, "Send")
        XCTAssertEqual(line.title, "New line")
        XCTAssertTrue(keys.allSatisfy(\.wantsPriorityOverSystemBehavior), "before the text field types a new line")
    }

    func testTheReturnKeysDoWhatTheySay() throws {
        let field = ComposerField()
        var sent = 0
        field.onReturn = { _ in sent += 1 }
        field.text = "first line"
        let keys = try XCTUnwrap(field.keyCommands)
        for flags: UIKeyModifierFlags in [.shift, []] {
            let command = try XCTUnwrap(keys.first { $0.input == "\r" && $0.modifierFlags == flags })
            field.perform(try XCTUnwrap(command.action))
        }
        XCTAssertEqual(field.text, "first line\n", "Shift-Return starts a line")
        XCTAssertEqual(sent, 1, "Return sends once")
    }

    func testEscClosesWhatIsOverTheChat() throws {
        let (shell, _) = shell(width: 402, height: 874)
        XCTAssertFalse(shell.keyCommands?.contains { $0.input == UIKeyCommand.inputEscape } ?? true, "nothing to close: Esc is left to the fields")
        let page = SheetHost(rootView: EmptyView())
        XCTAssertTrue(page.keyCommands?.contains { $0.input == UIKeyCommand.inputEscape } ?? false)
        let titles = Set(shell.keyCommands?.filter { !$0.attributes.contains(.hidden) }.map(\.title) ?? [])
        XCTAssertEqual(titles, ["New session", "Search", "Previous session", "Next session", "Show sidebar"], "what holding ⌘ lists")
    }

    func testHistoryAndFoldersPaletteKeyCommands() throws {
        let model = AppModel(store: Store(), transport: FakeMac.configuration())
        models.append(model)
        let history = HistoryController(model: model)
        let historyKeys = try XCTUnwrap(history.keyCommands)
        XCTAssertTrue(historyKeys.contains { $0.input == UIKeyCommand.inputEscape })
        XCTAssertTrue(historyKeys.contains { $0.input == "y" && $0.modifierFlags == .command })
        XCTAssertTrue(historyKeys.contains { $0.input == "\r" && $0.modifierFlags == .alternate })

        let folders = SearchController(model: model, mode: .folders)
        let folderKeys = try XCTUnwrap(folders.keyCommands)
        XCTAssertTrue(folderKeys.contains { $0.input == UIKeyCommand.inputEscape })
        XCTAssertTrue(folderKeys.contains { $0.input == "p" && $0.modifierFlags == .command })
        XCTAssertTrue(folderKeys.contains { $0.input == "k" && $0.modifierFlags == .command })
    }

    // MARK: - Changing size

    private var models: [AppModel] = []
    private var windows: [UIWindow] = []

    override func setUp() {
        super.setUp()
        FakeMac.reset()
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            windows.forEach { $0.isHidden = true }
            windows = []
            models.forEach { $0.setActive(false) }
            models = []
        }
        FakeMac.reset()
        super.tearDown()
    }

    private func shell(width: CGFloat, height: CGFloat) -> (ShellController, UIWindow) {
        let store = Store()
        GatewayStore.save([Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint)], to: store)
        let model = AppModel(store: store, transport: FakeMac.configuration())
        models.append(model)
        model.selectedSessionID = "s_a"
        let shell = ShellController(model: model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
        windows.append(window)
        window.rootViewController = shell
        window.isHidden = false
        window.layoutIfNeeded()
        return (shell, window)
    }

    private func resize(_ window: UIWindow, _ width: CGFloat, _ height: CGFloat) {
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.layoutIfNeeded()
    }

    func testFoldingAndUnfoldingKeepsTheChat() throws {
        let (shell, window) = shell(width: 402, height: 874)
        XCTAssertEqual(shell.placedMode, .drawer)
        let chat = try XCTUnwrap(shell.shownController as? ChatController)
        XCTAssertFalse(shell.isSidebarOut, "the chat is in front")

        resize(window, 669, 951)
        XCTAssertEqual(shell.placedMode, .split, "unfolded")
        XCTAssertTrue(shell.shownController === chat, "the same chat, not a new one")
        XCTAssertTrue(shell.isSidebarOut, "the sidebar beside it")

        resize(window, 466, 678)
        XCTAssertEqual(shell.placedMode, .drawer, "folded")
        XCTAssertTrue(shell.shownController === chat)
        XCTAssertFalse(shell.isSidebarOut, "the chat stays in front")
        XCTAssertTrue(shell.children.contains(chat), "and stays embedded")
    }

    func testResizingAnIPadWindowKeepsTheChat() throws {
        let (shell, window) = shell(width: 1376, height: 1032)
        let chat = try XCTUnwrap(shell.shownController as? ChatController)
        for width: CGFloat in [1032, 678, 507, 320, 834, 1376] {
            resize(window, width, 1032)
            XCTAssertEqual(shell.placedMode, shell.layout.mode, "\(width) pt")
            XCTAssertEqual(shell.placedMode, width >= 648 ? .split : .drawer, "\(width) pt")
            XCTAssertTrue(shell.shownController === chat, "\(width) pt: the same chat")
        }
    }
}

private final class Store: SecretStore, @unchecked Sendable {
    var items: [String: Data] = [:]
    func read(_ account: String) -> Data? { items[account] }
    func write(_ account: String, _ data: Data?) -> Bool {
        items[account] = data
        return true
    }
}
