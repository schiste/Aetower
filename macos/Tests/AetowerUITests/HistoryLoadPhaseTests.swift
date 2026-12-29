import XCTest
@testable import AetowerUI

final class HistoryLoadPhaseTests: XCTestCase {
    func testRefreshOwnsPublicationAndSupersedesBothKindsOfRequest() throws {
        var phase = HistoryLoadPhase.idle
        let first = phase.refresh()
        XCTAssertTrue(phase.isRefreshing)
        XCTAssertFalse(phase.isPaging)
        XCTAssertThrowsError(try phase.older().get())
        let second = phase.refresh()
        phase.finish(first, status: "obsolete")
        XCTAssertTrue(phase.owns(second))
        phase.finish(second, status: "partial", error: "some samples unavailable")
        XCTAssertEqual(phase.status, "partial")
        XCTAssertEqual(phase.error, "some samples unavailable")

        let page = try phase.older().get()
        XCTAssertNil(phase.error)
        XCTAssertFalse(phase.isRefreshing)
        XCTAssertTrue(phase.isPaging)
        XCTAssertThrowsError(try phase.older().get())
        let replacement = phase.refresh()
        phase.finish(page, status: "stale", error: "stale error")
        XCTAssertTrue(phase.owns(replacement))
        XCTAssertNil(phase.error)
    }

    func testCancellationAndRepeatedCompletionCannotChangeTheSettledState() throws {
        var phase = HistoryLoadPhase.idle
        let loading = phase.refresh()
        phase.cancel()
        phase.finish(loading, status: "late")
        XCTAssertEqual(phase, .idle)
        let page = try phase.older().get()
        phase.cancel()
        phase.finish(page, status: "late")
        XCTAssertEqual(phase, .idle)
        let retry = try phase.older().get()
        phase.finish(retry, status: "ok")
        phase.finish(retry, status: nil, error: "duplicate")
        phase.cancel()
        XCTAssertEqual(phase, .settled(status: "ok", error: nil))
    }
}
