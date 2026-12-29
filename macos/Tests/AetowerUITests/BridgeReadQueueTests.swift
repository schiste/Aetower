import Dispatch
import XCTest
@testable import AetowerUI

@MainActor
final class BridgeReadQueueTests: XCTestCase {
    private final class Pause: Sendable {
        let started = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)

        func read() -> String {
            dispatchPrecondition(condition: .notOnQueue(.main))
            started.continuation.yield()
            started.continuation.finish()
            return resume.wait(timeout: .now() + 5) == .success ? "finished" : "timed out"
        }
    }

    private func waitForStart(_ pause: Pause) async {
        for await _ in pause.started.stream { break }
    }

    func testReplacedAndQueuedJobsCannotPublishOrRetireTheNewOwner() async {
        let requests = BridgeRequests()
        let worker = BridgeReadQueue("samples")
        let current = Pause()
        let next = Pause()
        var values: [String] = []
        let first = requests.replace(.holders) {
            guard let value = await worker.read({ current.read() }), !Task.isCancelled else { return }
            values.append(value)
        }
        await waitForStart(current)
        // The slow lane is blocked. Both the main actor and history must progress.
        let other = await BridgeReadQueue("history").read { 42 }
        XCTAssertEqual(other, 42)
        let skipped = requests.replace(.holders) {
            _ = await worker.read { XCTFail("Cancelled work started") }
        }
        let last = requests.replace(.holders) {
            guard let value = await worker.read({ next.read() }), !Task.isCancelled else { return }
            values.append(value)
        }
        current.resume.signal()
        await first.value
        await skipped.value
        await waitForStart(next)
        requests.cancelAll()
        next.resume.signal()
        await last.value
        XCTAssertTrue(last.isCancelled)
        XCTAssertTrue(values.isEmpty)
    }

    func testOtherDestinationsRemainUsableAndOptionalSuccessIsPreserved() async {
        let requests = BridgeRequests()
        let worker = BridgeReadQueue("quick")
        var verified = false
        let job = requests.replace(.telemetry) {
            guard let response = await worker.read({ Optional<String>.none }), !Task.isCancelled else { return }
            verified = response == nil
        }
        requests.cancel(.analysis("pid:41"))
        await job.value
        requests.cancelAll()
        XCTAssertTrue(verified)
        XCTAssertFalse(job.isCancelled)
    }
}
