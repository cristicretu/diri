import XCTest
@testable import DiriPhone

final class DictatedDraftTests: XCTestCase {
    func testWordsFollowWhatWasThere() {
        var draft = DictatedDraft("Fix the build")
        draft.hear("and")
        draft.hear("and run the tests")
        XCTAssertEqual(draft.text, "Fix the build and run the tests")
        XCTAssertEqual(draft.before, "Fix the build")
        var empty = DictatedDraft("")
        empty.hear("Hello")
        XCTAssertEqual(empty.text, "Hello")
        var line = DictatedDraft("First line\n")
        line.hear("second")
        XCTAssertEqual(line.text, "First line\nsecond")
    }

    func testAnEditByHandIsKept() {
        var draft = DictatedDraft("")
        draft.hear("send it to Sam")
        draft.edited("Send it to Sam,")
        draft.hear("send it to Sam tomorrow")
        XCTAssertEqual(draft.text, "Send it to Sam, tomorrow")
        // Setting the same text back is not an edit.
        draft.edited("Send it to Sam, tomorrow")
        draft.hear("send it to Sam tomorrow morning")
        XCTAssertEqual(draft.text, "Send it to Sam, tomorrow morning")
        // Cleared while speaking: only what comes after is written.
        draft.edited("")
        draft.hear("send it to Sam tomorrow morning at nine")
        XCTAssertEqual(draft.text, "at nine")
    }
}
