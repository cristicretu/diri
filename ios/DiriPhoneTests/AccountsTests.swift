import XCTest
@testable import DiriPhone

final class AccountsTests: XCTestCase {
    static let list = #"""
    {"rotate":false,"accounts":[
      {"id":"claude","agent":"claude","name":"me@example.test","active":true,"signedIn":true,"removable":false},
      {"id":"a_work","agent":"claude","name":"work@example.test","active":false,"signedIn":true,"removable":true,"limitedUntil":1000000,"hosts":["forge"]},
      {"id":"codex","agent":"codex","name":"Codex","active":true,"signedIn":false,"removable":false}],
     "agents":[{"id":"claude","name":"Claude Code","installed":true},{"id":"codex","name":"Codex","installed":false}]}
    """#

    private func decoded() throws -> DiriClient.AccountList {
        try JSONDecoder().decode(DiriClient.AccountList.self, from: Data(Self.list.utf8))
    }

    @MainActor
    func testAStatusSaysOnlyWhatMatters() throws {
        let list = try decoded()
        let before = Date(timeIntervalSince1970: 900), after = Date(timeIntervalSince1970: 1001)
        XCTAssertEqual(AccountsSection.status(list.accounts[0], now: before), "In use")
        let limited = try XCTUnwrap(AccountsSection.status(list.accounts[1], now: before))
        XCTAssertTrue(limited.hasPrefix("Limited until ") && limited.hasSuffix(" · On forge"), limited)
        XCTAssertEqual(AccountsSection.status(list.accounts[1], now: after), "On forge")
        XCTAssertEqual(AccountsSection.status(list.accounts[2], now: before), "Not signed in")
    }

    @MainActor
    func testRemovingSaysWhichAccountTheAgentGoesOnWith() throws {
        var list = try decoded()
        XCTAssertTrue(list.canRotate)
        XCTAssertEqual(AccountsSection.consequence(of: list.accounts[1], in: list), "To use it again, you have to sign in.")
        list.accounts[0].active = false
        list.accounts[1].active = true
        XCTAssertEqual(AccountsSection.consequence(of: list.accounts[1], in: list),
                       "Claude Code goes on with me@example.test. To use it again, you have to sign in.")
        list.accounts.remove(at: 1)
        XCTAssertFalse(list.canRotate)
    }

    func testAFailedReplyNamesTheAgentToSignInTo() throws {
        let json = #"{"id":"m","role":"agent","text":"","state":"failed","error":"Not logged in","signIn":{"agent":"claude","name":"Claude"}}"#
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.signIn, SignInNeed(agent: "claude", name: "Claude"))
    }
}
