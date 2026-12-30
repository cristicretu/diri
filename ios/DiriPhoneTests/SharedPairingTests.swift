@testable import DiriPhone
import XCTest

/// The copy of the pairings the widgets and the share sheet read.
final class SharedPairingTests: XCTestCase {
    private func gateway(_ id: String, token: String = "secret") -> Gateway {
        Gateway(id: id, name: id, endpoint: .init(baseURL: URL(string: "http://\(id):7380")!, token: token))
    }

    /// Updating the app: what it had stays as it was, byte for byte, so an
    /// older build put back on finds it.
    @MainActor
    func testTheAppsOwnItemIsNotTouched() {
        let own = MemoryStore(), copy = MemoryStore()
        GatewayStore.save([gateway("studio")], to: own)
        let before = own.items
        SharedPairing.publish(GatewayStore.load(from: own), to: copy)
        XCTAssertEqual(own.items, before)
        XCTAssertEqual(SharedPairing.gateways(from: copy), [gateway("studio")])
    }

    /// An older build changes only its own item. The next launch of this one
    /// copies that, whatever the copy said.
    func testTheCopyFollowsWhatAnOlderBuildDid() {
        let own = MemoryStore(), copy = MemoryStore()
        SharedPairing.publish([gateway("studio")], to: copy)
        GatewayStore.save([gateway("laptop"), gateway("studio", token: "new")], to: own)
        SharedPairing.publish(GatewayStore.load(from: own), to: copy)
        XCTAssertEqual(SharedPairing.gateways(from: copy).map(\.id), ["laptop", "studio"])
        XCTAssertEqual(SharedPairing.gateways(from: copy).last?.endpoint.token, "new")
    }

    func testUnpairingTheLastMacEmptiesTheCopy() {
        let copy = MemoryStore()
        SharedPairing.publish([gateway("studio")], to: copy)
        SharedPairing.publish([], to: copy)
        XCTAssertEqual(SharedPairing.gateways(from: copy), [])
        XCTAssertFalse(copy.items.values.contains { String(decoding: $0, as: UTF8.self).contains("secret") })
    }

    /// Written by a newer build: the extensions leave it as it is.
    func testAListThisBuildCantReadIsLeftAlone() {
        let copy = MemoryStore()
        let newer = Data(#"{"schemaVersion":9,"gateways":[]}"#.utf8)
        copy.items[GatewayStore.listAccount] = newer
        XCTAssertEqual(SharedPairing.gateways(from: copy), [])
        XCTAssertEqual(copy.items, [GatewayStore.listAccount: newer])
    }

    /// Without a group the copy would land beside the app's own item.
    func testWithoutAGroupNothingIsWritten() {
        XCTAssertFalse(SharedPairing.publish([gateway("studio")], to: SharedKeychain(group: nil)))
    }
}
