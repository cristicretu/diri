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

    /// A table with lists in its cells: every cell measures as its view
    /// lays it out, at several text sizes, and its column fits its widest line.
    func testTableCellListsMeasureAsDrawn() {
        let saved = Odin.scale
        defer { Odin.scale = saved }
        let table = TableCellTests.sample + "| Two | a<br/>b <ol start=\"9\"><li>x</li><li>y<ul><li>deeper, and long enough to wrap in its column</li></ul></li></ol> |\n"
            + "| כלל | <ul><li>שלום עולם</li><li>עוד שורה</li></ul> |\n"
        for scale in [1.0, 1.2, 1.6] as [CGFloat] {
            Odin.scale = scale
            guard let part = ProsePart.split(MarkdownBlock.parse(table)).first, case .table = part else { return XCTFail("no table") }
            let set = SetPart.of(part)
            for row in set.cells {
                for (cell, width) in zip(row, set.columns) {
                    XCTAssertEqual(Measure.size(cell, width: width).height, viewHeight(cell, width), "\(cell.string) at \(scale)")
                }
            }
            // A column is as wide as an indented item's line, so it does not wrap.
            let short = Prose.cell(MarkdownBlock.cell("<ul><li>short</li><li>items</li></ul>"), weight: .regular)
            XCTAssertEqual(Measure.size(short, width: Prose.naturalWidth(short) + 2).height,
                           Measure.size(short, width: 10_000).height, "at \(scale)")
        }
    }

    /// A copy of a cell gives each item's text on its own line, without
    /// markers or tags; the markers are drawn.
    func testTableCellListCopiesItsText() {
        let cell = Prose.cell(TableCellTests.cells(TableCellTests.sample)[3], weight: .regular)
        XCTAssertEqual(cell.string, "Before:\nA change fires no x/update, so a sweep is needed.\nOne change fires several.\nafter")
        var markers: [String] = []
        cell.enumerateAttribute(.cellMarker, in: NSRange(location: 0, length: cell.length)) { value, _, _ in
            if let value = value as? String { markers.append(value) }
        }
        XCTAssertEqual(markers, ["•", "•"])
    }

    /// An item that starts with code is one chip, padded only after its last letter.
    func testTableCellItemStartingWithCodeIsOneChip() {
        let cell = Prose.cell(MarkdownBlock.cell("<ul><li>`charge.refunded`</li></ul>"), weight: .regular)
        var kerned: [Int] = []
        cell.enumerateAttribute(.kern, in: NSRange(location: 0, length: cell.length)) { value, range, _ in
            if value != nil { kerned.append(range.location) }
        }
        XCTAssertEqual(kerned, [cell.length - 1])
    }

    /// Markers sit in the gutter before the text: on the left, or on the
    /// right when the cell reads right to left.
    func testTableCellMarkersAreDrawnBesideTheText() {
        func ink(_ markdown: String, in side: (CGFloat) -> CGRect) -> Bool {
            let view = ProseText()
            view.attributedText = Prose.cell(MarkdownBlock.cell(markdown), weight: .regular)
            view.frame = CGRect(x: 0, y: 0, width: 200, height: viewHeight(view.attributedText, 200))
            view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { view.layer.render(in: $0.cgContext) }
            guard let data = image.cgImage?.dataProvider?.data, let bytes = CFDataGetBytePtr(data), let cg = image.cgImage else { return false }
            let rect = side(view.bounds.width).applying(CGAffineTransform(scaleX: image.scale, y: image.scale))
            for y in Int(rect.minY) ..< min(cg.height, Int(rect.maxY)) {
                for x in Int(rect.minX) ..< min(cg.width, Int(rect.maxX)) where bytes[y * cg.bytesPerRow + x * 4 + 3] > 0 { return true }
            }
            return false
        }
        let gutter = Prose.cellGutter, line = Odin.pt(18)
        XCTAssertTrue(ink("<ul><li>left</li></ul>") { _ in CGRect(x: 0, y: 0, width: gutter, height: line) })
        XCTAssertTrue(ink("<ol><li>שלום</li></ol>") { width in CGRect(x: width - gutter, y: 0, width: gutter, height: line) })
        XCTAssertFalse(ink("<ol><li>שלום</li></ol>") { _ in CGRect(x: 0, y: 0, width: gutter, height: line) })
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
