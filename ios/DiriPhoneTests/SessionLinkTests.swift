import XCTest
@testable import DiriPhone

final class SessionLinkTests: XCTestCase {
    private func id(_ raw: String) -> String? { URL(string: raw).flatMap(SessionLink.id(from:)) }

    func testOpensASession() {
        XCTAssertEqual(id("diri://session/dt46b406a1725f4860"), "dt46b406a1725f4860")
        XCTAssertEqual(id("DIRI://Session/dt46b406a1725f4860"), "dt46b406a1725f4860")
    }

    func testIgnoresOtherLinks() {
        XCTAssertNil(id("diri://stream?host=100.64.0.2&port=8765"))
        XCTAssertNil(id("diri://session"))
        XCTAssertNil(id("diri://session/"))
        XCTAssertNil(id("diri://session/a/b"))
        XCTAssertNil(id("diri://session/a%20b"))
        XCTAssertNil(id("https://session/dt46b406a1725f4860"))
    }
}
