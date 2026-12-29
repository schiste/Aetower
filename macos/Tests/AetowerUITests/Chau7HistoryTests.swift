import XCTest
@testable import AetowerUI

final class Chau7HistoryTests: XCTestCase {
    private struct Sample {
        let sequence: UInt64
        let time: UInt64
    }

    func testOneFormattingPassAndOnlyVisibleSessionCounts() {
        var formatted = 0
        var counted = 0
        let rows = (0..<4096).map { Sample(sequence: UInt64($0), time: UInt64($0 / 2)) }
        let history = Chau7History(
            rows, sequence: \.sequence, timestamp: \.time,
            label: { formatted += 1; return "t\($0)" },
            count: { counted += 1; return Int($0.sequence) }
        )
        for _ in 0..<100 {
            XCTAssertEqual(history.choices.first?.label, "0 · t0")
            XCTAssertEqual(history.choices[1].label, "1 · t0")
            XCTAssertEqual(history.choices.last?.millis, 2047)
            XCTAssertEqual(history.sessionCounts, (4072..<4096).map(Double.init))
        }
        XCTAssertEqual(formatted, 4096)
        XCTAssertEqual(counted, 24)
    }
}
