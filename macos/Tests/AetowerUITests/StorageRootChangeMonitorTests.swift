@testable import AetowerUI
import XCTest

final class StorageRootChangeMonitorTests: XCTestCase {
    func testFailedStartCanRetryTheSameRoots() {
        let monitor = StorageRootChangeMonitor()
        let root = FileManager.default.temporaryDirectory.path
        var attempts = 0
        for _ in 0 ..< 2 {
            monitor.startWatching(roots: [root]) { _ in
                attempts += 1
                return false
            }
        }
        XCTAssertEqual(attempts, 2)
    }

    func testEmptyRootsSkipStartup() {
        let monitor = StorageRootChangeMonitor()
        monitor.startWatching(roots: ["", "  "]) { _ in
            XCTFail("Empty paths should not start a stream")
            return false
        }
    }
}
