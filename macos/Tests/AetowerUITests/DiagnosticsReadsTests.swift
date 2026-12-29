import XCTest
@testable import AetowerUI

final class DiagnosticsReadsTests: XCTestCase {
    @MainActor
    func testIndependentReadsOverlapAndReturnInDeclaredOrder() async {
        let barrier = ReadBarrier()
        let values = await DiagnosticsReads.load(
            bridge: { await barrier.meet(12) },
            logs: { await barrier.meet(34) }
        )
        XCTAssertEqual(values?.0, 12)
        XCTAssertEqual(values?.1, 34)
    }

    @MainActor
    func testCancellationBetweenReadAndPublicationDiscardsSnapshot() async {
        let task = Task {
            await DiagnosticsReads.load(bridge: { 3 }, logs: { 4 })
        }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
    }
}

private actor ReadBarrier {
    private var arrived = 0

    func meet(_ value: Int) async -> Int {
        arrived += 1
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while arrived < 2 {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return -1 }
            await Task.yield()
        }
        return value
    }
}
