import XCTest
@testable import AetowerUI

final class AppWindowLifetimeTests: XCTestCase {
    @MainActor
    func testSurvivingWindowKeepsDelayedStartAndUsesLatestInterval() async {
        let windows = AppWindowLifetime(delay: .zero)
        let first = UUID()
        let other = UUID()
        var preparations = 0
        var starts: [Double] = []
        for id in [first, first, other] {
            windows.appear(id, interval: 3, prepare: { preparations += 1 }, start: { starts.append($0) })
        }
        XCTAssertFalse(windows.disappear(first))
        windows.updateInterval(4) { starts.append($0) }
        await windows.pendingStart?.value
        for _ in 0..<2 {
            windows.updateInterval(5) { starts.append($0) }
        }
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(starts, [4, 5])
        XCTAssertTrue(windows.disappear(other))
        XCTAssertFalse(windows.disappear(other))
    }

    @MainActor
    func testCloseThenReopenCannotPublishPriorStart() async {
        let windows = AppWindowLifetime(delay: .zero)
        let id = UUID()
        var starts: [Double] = []
        windows.appear(id, interval: 1, prepare: {}, start: { starts.append($0) })
        let obsolete = windows.pendingStart
        XCTAssertTrue(windows.disappear(id))
        windows.appear(id, interval: 2, prepare: {}, start: { starts.append($0) })
        await obsolete?.value
        await windows.pendingStart?.value
        XCTAssertEqual(starts, [2])
    }

    @MainActor
    func testTerminationCancelsStartupAndRejectsLateSceneEvents() async {
        let windows = AppWindowLifetime(delay: .zero)
        let id = UUID()
        windows.appear(id, interval: 1, prepare: {}, start: { _ in XCTFail("late start") })
        let pending = windows.pendingStart
        XCTAssertTrue(windows.terminate())
        XCTAssertFalse(windows.terminate())
        XCTAssertFalse(windows.disappear(id))
        await pending?.value
        windows.appear(id, interval: 2, prepare: { XCTFail("restart") }, start: { _ in XCTFail("late start") })
        XCTAssertNil(windows.pendingStart)
    }
}
