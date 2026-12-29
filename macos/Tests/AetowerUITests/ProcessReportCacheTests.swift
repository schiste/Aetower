import Foundation
import XCTest
@testable import AetowerUI

final class ProcessReportCacheTests: XCTestCase {
    func testDuplicateRowsAgreeButConflictingLaunchesFailClosed() {
        var start = ProcessReportStart.absent
        start.include(0)
        XCTAssertEqual(start, .unknown)
        start.include(42_000)
        start.include(0)
        start.include(42_000)
        XCTAssertEqual(start, .known(42_000))
        start.include(43_000)
        start.include(42_000)
        XCTAssertEqual(start, .conflicting)
        XCTAssertNil(ProcessReportIdentity(start: start, nativeMicros: 42_100_000))
        XCTAssertNil(ProcessReportIdentity(start: start, nativeMicros: nil))
    }

    func testDelayedResultsRejectSameSecondReuseAndChangedStart() throws {
        let current = try XCTUnwrap(ProcessReportIdentity(start: .known(42_000), nativeMicros: 42_123_456))
        XCTAssertTrue(current.matches(start: .known(42_000), nativeMicros: 42_123_456))
        XCTAssertFalse(current.matches(start: .known(42_000), nativeMicros: 42_123_457))
        XCTAssertFalse(current.matches(start: .known(43_000), nativeMicros: 42_123_456))
        XCTAssertFalse(current.matches(start: .known(42_000), nativeMicros: nil))
        XCTAssertFalse(current.matches(.conflicting))
        XCTAssertNil(ProcessReportIdentity(start: .known(41_000), nativeMicros: 42_123_456))
    }

    func testNativeLaunchWithoutSnapshotStillRequiresMatchingReportPIDAndStart() throws {
        let current = try XCTUnwrap(ProcessReportIdentity(start: .absent, nativeMicros: 42_123_456))
        XCTAssertTrue(current.matches(start: .absent, nativeMicros: 42_123_456))
        XCTAssertTrue(current.accepts(7, for: 7))
        XCTAssertTrue(current.accepts(7, for: 7, startMillis: 42_000))
        XCTAssertTrue(current.accepts(7, for: 7, startMillis: 42_123))
        XCTAssertFalse(current.accepts(7, for: 7, startMillis: 42_124))
        XCTAssertFalse(current.accepts(8, for: 7))
    }

    func testSnapshotFallbackRequiresPositiveStableStart() throws {
        XCTAssertNil(ProcessReportIdentity(start: .absent, nativeMicros: nil))
        XCTAssertNil(ProcessReportIdentity(start: .unknown, nativeMicros: 0))
        XCTAssertNil(ProcessReportIdentity(start: .known(0), nativeMicros: nil))
        let current = try XCTUnwrap(ProcessReportIdentity(start: .known(500), nativeMicros: nil))
        XCTAssertTrue(current.matches(start: .known(500), nativeMicros: nil))
        XCTAssertFalse(current.matches(start: .known(501), nativeMicros: nil))
        XCTAssertFalse(current.matches(start: .absent, nativeMicros: nil))
        XCTAssertFalse(current.matches(start: .unknown, nativeMicros: nil))
        XCTAssertFalse(current.accepts(42, for: 42, startMillis: 501))
    }

    func testCooldownSweepKeepsEveryActiveKeyAndDropsExpiredBoundary() {
        let now = Date(timeIntervalSince1970: 1_000)
        var dates = Dictionary(uniqueKeysWithValues: (0..<1_000).map {
            ("key-\($0)", now.addingTimeInterval(-Double($0)))
        })
        dates["future"] = now.addingTimeInterval(30)
        pruneExpiredCooldowns(&dates, now: now, interval: 300)
        XCTAssertEqual(dates.count, 301)
        XCTAssertEqual(dates["key-299"], now.addingTimeInterval(-299))
        XCTAssertNil(dates["key-300"])
        pruneExpiredCooldowns(&dates, now: now.addingTimeInterval(300), interval: 300)
        XCTAssertEqual(dates, ["future": now.addingTimeInterval(30)])
    }
}
