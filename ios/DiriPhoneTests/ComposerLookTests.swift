@testable import DiriPhone
import UIKit
import XCTest

/// The message box and the cards over it, laid out as on the Mac.
@MainActor
final class ComposerLookTests: XCTestCase {
    private func find<V: UIView>(_ type: V.Type, in view: UIView) -> [V] {
        view.subviews.flatMap { ($0 as? V).map { [$0] } ?? find(type, in: $0) }
    }

    private func button(_ id: String, in view: UIView) throws -> OdinButton {
        try XCTUnwrap(find(OdinButton.self, in: view).first { $0.accessibilityIdentifier == id }, id)
    }

    private func composer(_ width: CGFloat = 340, name: String = "Neon", level: [String] = ["High"], mode: PermissionMode = .full) -> ComposerView {
        let composer = ComposerView(kind: .chat)
        composer.modelButton.isHidden = false
        composer.modelButton.set(ModelTitle(name: name, version: "4"), level: level, image: nil, tint: .black)
        composer.permissionButton.isHidden = false
        composer.permissionButton.set(mode)
        lay(composer, width)
        return composer
    }

    private func lay(_ composer: ComposerView, _ width: CGFloat) {
        composer.frame = CGRect(x: 0, y: 0, width: width, height: composer.height(width))
        composer.setNeedsLayout()
        composer.layoutIfNeeded()
    }

    func testTheSettingsStandUnderTheBox() throws {
        let composer = composer()
        let send = try button("composer-send", in: composer), box = try XCTUnwrap(send.superview)
        for view in [composer.modelButton, composer.permissionButton, try button("dictate", in: composer)] as [UIView] {
            XCTAssertGreaterThanOrEqual(view.frame.minY, box.frame.maxY)
        }
        XCTAssertEqual(try button("dictate", in: composer).frame.midX, box.convert(send.frame, to: composer).midX, accuracy: 0.5, "the microphone is under Send")
    }

    func testTheRowGivesWayInOrder() {
        let wide = composer(600)
        XCTAssertEqual(wide.permissionButton.frame.width, wide.permissionButton.fit)
        XCTAssertEqual(wide.modelButton.frame.width, wide.modelButton.fit)

        let need = wide.modelButton.least + wide.permissionButton.least
        var states: [String] = []
        for width in stride(from: CGFloat(600), through: 150, by: -5) {
            lay(wide, width)
            let model = wide.modelButton, permission = wide.permissionButton
            XCTAssertLessThanOrEqual(model.frame.maxX, permission.frame.width > 0 ? permission.frame.minX : width)
            let state = "\(model.frame.width + 0.5 >= model.fit ? "level" : "name") \(permission.frame.width + 0.5 >= permission.fit ? "words" : permission.frame.width > 0 ? "word" : "none")"
            if states.last != state { states.append(state) }
        }
        XCTAssertGreaterThan(need, 0)
        XCTAssertEqual(states, ["level words", "level word", "name word", "name none"])
    }

    /// With no room for its word, the permission is in the model's menu.
    func testPermissionsStayInReach() {
        let permissions = PermissionMode.menu(.ask) { _ in }, models = UIMenu(children: [UIAction(title: "Neon 4") { _ in }])
        XCTAssertEqual(composer(600, mode: .ask).modelMenu(models, permissions: permissions).children.count, 1)
        let narrow = composer(150, mode: .ask).modelMenu(models, permissions: permissions)
        XCTAssertEqual(narrow.children.count, 2)
        let more = (narrow.children.last as? UIMenu)?.children.first as? UIMenu
        XCTAssertEqual(more?.title, "Permissions")
        XCTAssertEqual(more?.children.count, PermissionMode.offered.count)
    }

    func testOneButtonStopsAndSends() throws {
        let composer = composer()
        composer.canStop = true
        composer.canSteer = true
        composer.working = true
        let send = try button("composer-send", in: composer), stop = try button("composer-stop", in: composer)
        XCTAssertFalse(stop.isHidden)
        XCTAssertTrue(send.isHidden)
        XCTAssertFalse(send.isContextMenuInteractionEnabled)
        composer.text = "One more thing"
        XCTAssertTrue(stop.isHidden, "what is typed is sent, not stopped")
        XCTAssertFalse(send.isHidden)
        XCTAssertTrue(send.isContextMenuInteractionEnabled, "holding it offers to steer")
    }

    // MARK: - The approval card

    private func approval(preview: String? = nil, detail: String = "pnpm db:migrate --env staging") -> ApprovalCard {
        ApprovalCard(ApprovalRequest(id: "a", title: "Run a command", detail: detail, reason: "Adds the addresses table so I can test the form against real rows.",
                                     ruleLabel: "Always allow pnpm db:migrate …", preview: preview, previewPath: preview == nil ? nil : "migration.sql"),
                     waiting: 1) { _ in }
    }

    func testTheChoicesAreInTheMacsOrder() throws {
        let card = approval()
        card.frame = CGRect(x: 0, y: 0, width: 340, height: card.height(340))
        card.layoutIfNeeded()
        let rows = try ["allow", "always", "deny"].map { try button($0, in: card) }
        XCTAssertEqual(rows.map(\.frame.minY), rows.map(\.frame.minY).sorted())
        for row in rows { XCTAssertGreaterThanOrEqual(row.frame.height, 44, "tall enough for a thumb") }
    }

    func testTheCardStaysInTheRoomItHas() throws {
        let change = (1 ... 40).map { "+ line \($0)" }.joined(separator: "\n"), command = (1 ... 30).map { "echo \($0)" }.joined(separator: " && ")
        for room in stride(from: CGFloat(700), through: 320, by: -20) {
            let card = approval(preview: change, detail: command)
            card.room = room
            let height = card.height(340)
            XCTAssertLessThanOrEqual(height, room, "\(room)")
            card.frame = CGRect(x: 0, y: 0, width: 340, height: height)
            card.layoutIfNeeded()
            for id in ["allow", "always", "deny"] { XCTAssertLessThanOrEqual(try button(id, in: card).frame.maxY, height, "\(id) at \(room)") }
        }
    }
}
