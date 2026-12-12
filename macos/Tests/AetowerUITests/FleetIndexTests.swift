import XCTest
@testable import AetowerUI

final class FleetIndexTests: XCTestCase {
    @MainActor
    func testIndexPreservesFirstPeerMetrics() {
        var peers = (0..<1000).map { FleetService.FleetPeer(id: String($0), name: "Peer") }
        peers[500].entityCount = 42
        peers.append(FleetService.FleetPeer(id: "500", name: "Duplicate"))
        let index = FleetService.indexPeers(peers)
        XCTAssertEqual(index.count, 1000)
        XCTAssertEqual(index["500"]?.entityCount, 42)
        XCTAssertNil(index["missing"])
    }
}
