@testable import AetowerUI
import XCTest

final class HistoryValueTests: XCTestCase {
    func testInvalidMeasurementsAreUnavailable() {
        for value in [Double.nan, .infinity, -.infinity, -1, Double(UInt64.max)] {
            XCTAssertNil(historyUnsignedValue(value))
        }
        XCTAssertEqual(historyUnsignedValue(0), 0)
        XCTAssertEqual(historyUnsignedValue(1024.75), 1024)
    }

    func testByteFormattersRespectSignedFormatterLimit() {
        let largest = UInt64(Int64.max)
        XCTAssertEqual(formatBytes(.max), formatBytes(largest))
        XCTAssertEqual(formatRate(.max), formatRate(largest))
        XCTAssertEqual(formatBytesCompact(.max), formatBytesCompact(largest))
    }
}
