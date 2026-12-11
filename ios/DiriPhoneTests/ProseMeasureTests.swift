import UIKit
import XCTest
@testable import DiriPhone

/// The chat measures replies without text views; the text views that show
/// them must come out the same height, or turns overlap or leave gaps.
@MainActor
final class ProseMeasureTests: XCTestCase {
    private let reply = """
    The duplicate receipts came from the retry, not the webhook. `sendReceipt` now passes the order id as the key.

    - **One key per receipt.** A second attempt is the same message.
    - **Retry only on refusal.** A timeout is checked 30 seconds later.

    ### What I left alone

    The 212 customers who already got two copies, a very long word: supercalifragilisticexpialidocious_and_then_some.
    """

    private func viewHeight(_ text: NSAttributedString, _ width: CGFloat) -> CGFloat {
        let view = ProseText()
        view.attributedText = text
        return ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    func testMeasuredHeightsMatchTheTextView() {
        let blocks = MarkdownBlock.parse(reply)
        for part in ProsePart.split(blocks) {
            let set = SetPart.of(part)
            for width in [180, 320, 361, 610] as [CGFloat] {
                switch part {
                case .text: XCTAssertEqual(set.height(width), viewHeight(set.text, width), "text at \(width)")
                case .quote: XCTAssertEqual(set.height(width), viewHeight(set.text, width - Odin.pt(14)), "quote at \(width)")
                default: break
                }
            }
        }
    }

    func testAPartIsSetOnce() {
        let part = ProsePart.split(MarkdownBlock.parse("Hello `there`")).first!
        XCTAssertTrue(SetPart.of(part) === SetPart.of(part))
    }

    func testCodeKeepsItsNaturalSize() {
        let part = ProsePart.code(language: "swift", "let page = rows.prefix(40)\nreturn page")
        let set = SetPart.of(part)
        let view = ProseText()
        view.attributedText = set.text
        let size = view.sizeThatFits(CGSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        XCTAssertEqual(set.natural.height, ceil(size.height))
        XCTAssertEqual(set.natural.width, ceil(size.width))
    }
}
