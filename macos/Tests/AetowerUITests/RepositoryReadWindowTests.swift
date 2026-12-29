import XCTest
@testable import AetowerUI

final class RepositoryReadWindowTests: XCTestCase {
    @MainActor
    func testTrashRetiresPendingScorecardAndRejectsLateFailure() async {
        let state = AppState()
        let root = "/tmp/Target"
        let run = state.beginRepositoryScorecardRun(key: root)
        state.beginRepositoryScorecardRun(key: root + "2")
        state.markStoragePathsMovedToTrash([root + "/build"], refresh: false)
        XCTAssertEqual(state.repositoryScorecardLoadingRoots, [root + "2"])

        state.publishRepositoryScorecardJSONResult(
            key: root, runID: run, requestedMode: "auto", json: nil, errorMessage: "old failure"
        )
        XCTAssertNil(state.repositoryScorecardErrorsByRoot[root])
        XCTAssertNil(state.repositoryScorecardReportsByRoot[root])
    }

    func testModeAgeAndFailureBoundaries() {
        var window = RepositoryReadWindow()
        let key = RepositoryReadWindow.Key.detail("/a")
        let start = ContinuousClock.now
        window.begin(key, mode: "instant")
        XCTAssertTrue(window.reusable(key, mode: "instant"))
        XCTAssertFalse(window.reusable(key, mode: "deep"))
        XCTAssertTrue(window.finish(key, success: true, now: start).isEmpty)
        XCTAssertTrue(window.reusable(key, mode: "instant", now: start.advanced(by: .seconds(299))))
        XCTAssertEqual(window.expired(now: start.advanced(by: .seconds(300))), [key])
        window.begin(key, mode: "deep")
        XCTAssertTrue(window.finish(key, success: false, now: start).isEmpty)
        XCTAssertFalse(window.reusable(key, mode: "deep", now: start))
        XCTAssertEqual(window.expired(now: start.advanced(by: .seconds(60))), [key])
    }

    func testBoundOnlySettledRowsAndRetireLateCompletions() {
        var window = RepositoryReadWindow()
        let pending = RepositoryReadWindow.Key.detail("/open")
        window.begin(pending, mode: "deep")
        let start = ContinuousClock.now
        for index in 0...RepositoryReadWindow.capacity {
            let key = RepositoryReadWindow.Key.scorecard("/\(index)")
            window.begin(key, mode: "auto")
            let evicted = window.finish(key, success: true, now: start.advanced(by: .seconds(index)))
            XCTAssertEqual(evicted, index == RepositoryReadWindow.capacity ? [.scorecard("/0")] : [])
        }
        XCTAssertEqual(window.roots.count, RepositoryReadWindow.capacity + 1)
        XCTAssertEqual(window.invalidate(roots: ["/1"], allDetails: true), [pending, .scorecard("/1")])
        XCTAssertTrue(window.finish(pending, success: true).isEmpty)
        XCTAssertFalse(window.reusable(pending, mode: "deep"))
        XCTAssertTrue(window.reusable(.scorecard("/2"), mode: "auto", now: start.advanced(by: .seconds(3601))))
        XCTAssertFalse(window.reusable(.scorecard("/2"), mode: "auto", now: start.advanced(by: .seconds(3602))))
    }

    func testBulkScorecardsPreserveOnlyTheSelectedDetailUntilItsOriginalExpiry() {
        var window = RepositoryReadWindow()
        let start = ContinuousClock.now
        let selected = RepositoryReadWindow.Key.detail("/a")
        for root in ["/a", "/b"] {
            XCTAssertTrue(window.requestDetail(root, mode: "instant", force: false))
            _ = window.finish(.detail(root), success: true, now: start)
        }
        XCTAssertFalse(window.requestDetail("/a", mode: "instant", force: false))
        for index in 1...(3 * RepositoryReadWindow.capacity) {
            let key = RepositoryReadWindow.Key.scorecard("/score-\(index)")
            window.begin(key, mode: "auto")
            let evicted = window.finish(key, success: true, now: start.advanced(by: .milliseconds(index)))
            XCTAssertFalse(evicted.contains(selected))
        }
        XCTAssertEqual(window.roots.count, RepositoryReadWindow.capacity)
        XCTAssertFalse(window.roots.contains("/b"))
        XCTAssertFalse(window.requestDetail("/a", mode: "instant", force: false))
        XCTAssertEqual(window.expired(now: start.advanced(by: .seconds(300))), [selected])
    }

    func testFailedDetailRefreshCannotPinAnOldModeOrTheError() {
        var window = RepositoryReadWindow()
        let start = ContinuousClock.now
        let key = RepositoryReadWindow.Key.detail("/a")
        XCTAssertTrue(window.requestDetail("/a", mode: "instant", force: false))
        _ = window.finish(key, success: true, now: start)
        XCTAssertTrue(window.requestDetail("/a", mode: "deep", force: true))
        _ = window.finish(key, success: false, now: start)
        XCTAssertFalse(window.reusable(key, mode: "instant", now: start))
        XCTAssertFalse(window.reusable(key, mode: "deep", now: start))
        for index in 1...RepositoryReadWindow.capacity {
            let score = RepositoryReadWindow.Key.scorecard("/score-\(index)")
            window.begin(score, mode: "auto")
            _ = window.finish(score, success: true, now: start.advanced(by: .milliseconds(index)))
        }
        XCTAssertFalse(window.roots.contains("/a"))
    }

    func testTrashInvalidatesDescendantsAndAncestorsAtDirectoryBoundaries() {
        var window = RepositoryReadWindow()
        window.begin(.detail("/src/app"), mode: "instant")
        window.begin(.scorecard("/src/apple"), mode: "auto")
        XCTAssertEqual(window.rootsAffected(by: ["/src/app/build"]), ["/src/app"])
        XCTAssertEqual(window.rootsAffected(by: ["/src"]), ["/src/app", "/src/apple"])
        XCTAssertEqual(window.cancelPending(), [.detail("/src/app"), .scorecard("/src/apple")])
        XCTAssertTrue(window.roots.isEmpty)
    }

    func testCancellationClearsOnlyActiveRequests() {
        var window = RepositoryReadWindow()
        window.begin(.detail("/a"), mode: "fast")
        _ = window.finish(.detail("/a"), success: true)
        window.begin(.scorecard("/b"), mode: "auto")
        window.cancelPending()
        XCTAssertEqual(window.roots, ["/a"])
    }
}
