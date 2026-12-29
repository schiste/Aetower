import XCTest
@testable import AetowerUI

final class StorageByteGrowthTests: XCTestCase {
    func testReportedThenPreviousThenBaseline() {
        func unexpectedRead() -> UInt64? {
            XCTFail("Should not evaluate fallback")
            return nil
        }
        XCTAssertEqual(StorageByteGrowth.resolve(
            current: 21, reported: 0, previous: unexpectedRead(), baseline: unexpectedRead()
        ), 0)
        XCTAssertEqual(StorageByteGrowth.resolve(
            current: 21, reported: nil, previous: 30, baseline: unexpectedRead()
        ), -9)
        XCTAssertEqual(StorageByteGrowth.resolve(current: 21, reported: nil, previous: nil, baseline: 1), 20)
        XCTAssertNil(StorageByteGrowth.resolve(current: 21, reported: nil, previous: nil, baseline: nil))
    }

    func testUnsignedInputsClampOnlyTheDifference() {
        XCTAssertEqual(StorageByteGrowth.difference(current: .max, previous: .max - 7), 7)
        XCTAssertEqual(StorageByteGrowth.difference(current: .max - 7, previous: .max), -7)
        XCTAssertEqual(StorageByteGrowth.difference(current: .max, previous: 0), .max)
        XCTAssertEqual(StorageByteGrowth.difference(current: 0, previous: .max), .min)
        XCTAssertEqual(StorageByteGrowth.difference(current: 0, previous: UInt64(Int64.max) + 1), .min)
    }

    func testLabelsUseRequestedUnitsAndUnsignedMagnitude() {
        XCTAssertEqual(StorageByteGrowth.label(0, format: String.init), "Flat")
        XCTAssertEqual(StorageByteGrowth.label(.min, format: String.init), "-9223372036854775808")
        XCTAssertEqual(StorageByteGrowth.label(123) { "\($0) B" }, "+123 B")
    }
}
