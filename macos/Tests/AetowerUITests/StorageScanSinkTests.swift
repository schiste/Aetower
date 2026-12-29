import AetowerBridge
import XCTest
@testable import AetowerUI

@MainActor
private final class RecordingScanSink: StorageScanSink {
    var events: [String] = []

    func publishStorageScanJob(_ job: StorageScanJobResponseModel) {
        events.append("job \(job.jobId)")
    }

    func publishPreparedStorageHygieneResult(_ prepared: PreparedStorageHygieneResult) {
        events.append("prepared \(prepared.payloadBytes)")
    }

    func publishStorageScanFailure(_ message: String) {
        events.append("failure \(message)")
    }
}

final class StorageScanSinkTests: XCTestCase {
    @MainActor
    func testBackgroundPublicationDoesNotRetainSink() async throws {
        let controller = StorageScanController(bridge: EngineBridge())
        var sink: RecordingScanSink? = RecordingScanSink()
        weak var observer = sink
        controller.attach(try XCTUnwrap(sink))
        let publisher = StorageScanMainActorPublisher(sink)
        let job = StorageScanJobResponseModel(
            jobId: "scan", status: "running", coalesced: false, resultAvailable: false,
            errorMessage: nil, startedAtMillis: 0, updatedAtMillis: 0, completedAtMillis: nil,
            roots: [], maxDepth: 5, limit: 80, mode: "fast_changed_only", throttleHint: "normal",
            volumeKey: "", resumedFromPartial: nil, partialStateAvailable: nil, persistedAtMillis: nil,
            recoveredFiles: nil, recoveredDirectories: nil, recoveredBytes: nil, progress: .empty
        )
        let prepared = PreparedStorageHygieneResult(
            report: nil, baseline: nil, rawJSON: "{}", errorMessage: nil,
            payloadBytes: 2, decodeMillis: 0, cacheSaveMillis: 0
        )

        await Task.detached {
            await publisher.publishJob(job)
            await publisher.publishPrepared(prepared)
            await publisher.publishFailure("offline")
        }.value
        XCTAssertEqual(sink?.events, ["job scan", "prepared 2", "failure offline"])

        sink = nil
        withExtendedLifetime(controller) {
            publisher.publishFailure("late")
            XCTAssertNil(observer)
        }
    }
}
