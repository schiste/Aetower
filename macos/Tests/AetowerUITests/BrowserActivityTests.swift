import XCTest
@testable import AetowerUI

final class BrowserActivityTests: XCTestCase {
    @MainActor
    func testPrecancelledReadinessNeverProbes() async {
        let task = Task {
            try await BrowserAttributionSetup.waitForEndpoint("unused") { _ in
                XCTFail("Cancelled launch issued a probe")
                throw CancellationError()
            }
        }
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result else { return XCTFail("Unexpected success") }
        XCTAssertTrue(error is CancellationError)
    }

    @MainActor
    func testCancellationDuringProbeDiscardsSuccessAndDoesNotRetryFailures() async {
        for succeeds in [true, false] {
            let task = Task {
                try await BrowserAttributionSetup.waitForEndpoint("local") { endpoint in
                    withUnsafeCurrentTask { $0?.cancel() }
                    if succeeds {
                        return BrowserAttributionEndpointSummary(endpoint: endpoint, pageTargetCount: 1, totalTargetCount: 1)
                    }
                    throw BrowserAttributionSetupError.endpointUnavailable("cancelled transport")
                }
            }
            let result = await task.result
            guard case .failure(let error) = result else { return XCTFail("Cancelled probe published a result") }
            XCTAssertTrue(error is CancellationError)
        }
    }
}
