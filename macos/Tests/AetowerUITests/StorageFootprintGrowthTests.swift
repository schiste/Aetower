import XCTest
@testable import AetowerUI

final class StorageFootprintGrowthTests: XCTestCase {
    func testEachHistoryRowIsReadOnceAndEachCardFormattedOnce() {
        var previousRows = 0
        var baselineRows = 0
        let previous = StorageFootprintGrowth.index((0..<1_000).lazy.map { id in
            previousRows += 1
            return (String(id), UInt64(10))
        })
        let baseline = StorageFootprintGrowth.index((0..<2_000).lazy.map { id in
            baselineRows += 1
            return (String(id), UInt64(30))
        })
        var previousLookups = 0
        var baselineLookups = 0
        var formatted = 0
        func lookup(_ sizes: [String: UInt64], _ root: String, _ visits: inout Int) -> UInt64? {
            visits += 1
            return sizes[root]
        }
        for id in 0..<2_000 {
            let root = String(id)
            let delta = StorageByteGrowth.resolve(
                current: 20,
                reported: id == 0 ? 0 : nil,
                previous: lookup(previous, root, &previousLookups),
                baseline: lookup(baseline, root, &baselineLookups)
            )
            let card = StorageFootprintGrowth(delta: delta, hasPreviousReport: true, fallbackWindow: "") {
                formatted += 1
                return StorageByteGrowth.label($0, format: String.init)
            }
            XCTAssertEqual(card.delta, id == 0 ? 0 : (id < 1_000 ? 10 : -10))
            XCTAssertEqual(card.window, "since previous scan")
        }
        XCTAssertEqual(previousRows, 1_000)
        XCTAssertEqual(baselineRows, 2_000)
        XCTAssertEqual(previousLookups, 1_999)
        XCTAssertEqual(baselineLookups, 1_000)
        XCTAssertEqual(formatted, 2_000)
    }

    func testDuplicateRootsKeepFirstSizeIncludingZeroAndClampOnlyTheDifference() {
        let previous = StorageFootprintGrowth.index([("a", 0), ("a", 100), ("b", UInt64.max - 1)])
        let baseline = StorageFootprintGrowth.index([("a", 4), ("c", UInt64.max), ("c", 1)])
        func delta(_ root: String, _ current: UInt64) -> Int64? {
            StorageByteGrowth.resolve(
                current: current, reported: nil, previous: previous[root], baseline: baseline[root]
            )
        }
        XCTAssertEqual(delta("a", 0), 0)
        XCTAssertEqual(delta("a", .max), .max)
        XCTAssertEqual(delta("b", .max), 1)
        XCTAssertEqual(delta("c", 0), .min)
        XCTAssertEqual(delta("c", .max - 2), -2)
        XCTAssertNil(delta("missing", 0))
    }

    func testCardLabelsDistinguishMissingFlatAndSignedGrowth() {
        let pending = StorageFootprintGrowth(
            delta: nil, hasPreviousReport: true, fallbackWindow: "custom"
        ) { _ in
            XCTFail("Missing growth must not be formatted")
            return ""
        }
        XCTAssertEqual(pending.label, "baseline pending")
        XCTAssertEqual(pending.compactValue, "Pending")
        XCTAssertEqual(pending.window, "custom")
        for (delta, text) in [(Int64(0), "Flat"), (5, "+5"), (.min, "-9223372036854775808")] {
            let card = StorageFootprintGrowth(delta: delta, hasPreviousReport: false, fallbackWindow: "") {
                StorageByteGrowth.label($0, format: String.init)
            }
            XCTAssertEqual(card.compactValue, text)
            XCTAssertEqual(card.label, delta == 0 ? "no growth since last scan" : "\(text) since last scan")
            XCTAssertEqual(card.window, "since saved baseline")
        }
    }
}
