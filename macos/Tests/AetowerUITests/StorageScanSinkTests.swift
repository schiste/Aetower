import AetowerBridge
import XCTest
@testable import AetowerUI

@MainActor
private final class RecordingScanSink: StorageScanSink {
    var events: [String] = []

    func publishStorageScanJob(_ job: StorageScanJobResponseModel) {
        events.append("job \(job.jobId) \(job.status)")
    }

    func publishPreparedStorageHygieneResult(_ prepared: PreparedStorageHygieneResult) {
        events.append("prepared \(prepared.payloadBytes)")
    }

    func publishStorageScanFailure(_ message: String) {
        events.append("failure \(message)")
    }
}

final class StorageScanSinkTests: XCTestCase {
    private func job(
        _ status: String,
        id: String = "scan",
        updated: UInt64 = 10
    ) -> StorageScanJobResponseModel {
        StorageScanJobResponseModel(
            jobId: id, status: status, coalesced: false, resultAvailable: status == "complete",
            errorMessage: nil, startedAtMillis: 0, updatedAtMillis: updated, completedAtMillis: nil,
            roots: [], maxDepth: 5, limit: 80, mode: "fast_changed_only", throttleHint: "normal",
            volumeKey: "", resumedFromPartial: nil, partialStateAvailable: nil, persistedAtMillis: nil,
            recoveredFiles: nil, recoveredDirectories: nil, recoveredBytes: nil, progress: .empty
        )
    }

    private var prepared: PreparedStorageHygieneResult {
        PreparedStorageHygieneResult(
            report: nil, baseline: nil, rawJSON: "{}", errorMessage: nil,
            payloadBytes: 2, decodeMillis: 0, cacheSaveMillis: 0
        )
    }

    func testScanTransitionMatrix() throws {
        let starting = StorageScanPhase.starting
        let active: [StorageScanPhase] = [
            .active(jobId: "scan", status: .queued, updatedAtMillis: 10),
            .active(jobId: "scan", status: .running, updatedAtMillis: 10),
            .active(jobId: "scan", status: .paused, updatedAtMillis: 10),
        ]
        let statuses = ["queued", "running", "paused", "complete", "failed", "cancelled"]
        let terminal: [StorageScanPhase] = [.finalizing, .failed("Storage scan failed."), .cancelled]
        for from in [starting] + active {
            for (status, target) in zip(statuses, active + terminal) {
                if from == active[1] && status == "queued" {
                    XCTAssertThrowsError(try from.receiving(job(status)))
                } else {
                    XCTAssertEqual(try from.receiving(job(status)), target)
                }
            }
            XCTAssertThrowsError(try from.receiving(job("unknown")))
        }
        for from in terminal + [.finished] {
            for status in statuses {
                XCTAssertThrowsError(try from.receiving(job(status)))
            }
        }
    }

    @MainActor
    func testCancellationLosingToCompletionStillPublishesOneResult() async throws {
        let sink = RecordingScanSink()
        let publisher = StorageScanMainActorPublisher(sink)
        publisher.publishJob(job("running"))
        publisher.publishPrepared(prepared)
        let pending = try XCTUnwrap(publisher.begin(.poll, jobId: "scan"))
        let cancel = try XCTUnwrap(publisher.begin(.cancel, jobId: "scan"))
        XCTAssertNil(publisher.begin(.resume, jobId: "scan"))
        XCTAssertNil(publisher.begin(.cancel, jobId: "scan"))
        publisher.publishJob(job("complete", updated: 1), for: cancel)
        XCTAssertEqual(publisher.phase, .finalizing)
        publisher.publishJob(job("running", updated: 20), for: pending)
        publisher.publishFailure("late failure", for: pending)
        publisher.publishPrepared(prepared)
        publisher.publishPrepared(prepared)
        XCTAssertEqual(publisher.phase, .finished)
        XCTAssertNil(publisher.begin(.poll, jobId: "scan"))
        XCTAssertEqual(sink.events, ["job scan running", "job scan complete", "prepared 2"])
    }

    @MainActor
    func testNewerCommandWinsAndOlderOrMismatchedProgressIsIgnored() async throws {
        let sink = RecordingScanSink()
        let publisher = StorageScanMainActorPublisher(sink)
        publisher.publishJob(job("running"))
        XCTAssertNil(publisher.begin(.resume, jobId: "other"))
        let pause = try XCTUnwrap(publisher.begin(.pause, jobId: "scan"))
        let resume = try XCTUnwrap(publisher.begin(.resume, jobId: "scan"))
        publisher.publishJob(job("running"), for: resume)
        publisher.publishJob(job("paused"), for: pause)
        publisher.publishFailure("late failure", for: pause)
        for stale in [job("paused", updated: 1), job("complete", id: "other")] {
            let poll = try XCTUnwrap(publisher.begin(.poll, jobId: "scan"))
            publisher.publishJob(stale, for: poll)
        }
        let current = try XCTUnwrap(publisher.begin(.poll, jobId: "scan"))
        publisher.publishJob(job("paused"), for: current)
        XCTAssertEqual(sink.events, ["job scan running", "job scan running", "job scan paused"])
    }

    @MainActor
    func testProgressThrottlingAndMalformedStatus() async throws {
        let sink = RecordingScanSink()
        let publisher = StorageScanMainActorPublisher(sink)
        publisher.publishJob(job("running"))
        for updated: UInt64 in [11, 2_009, 2_010] {
            let poll = try XCTUnwrap(publisher.begin(.poll, jobId: "scan"))
            publisher.publishJob(job("running", updated: updated), for: poll)
        }
        XCTAssertEqual(sink.events, ["job scan running", "job scan running"])
        let poll = try XCTUnwrap(publisher.begin(.poll, jobId: "scan"))
        publisher.publishJob(job("unknown"), for: poll)
        XCTAssertEqual(sink.events.last, "failure Storage scan status could not be decoded.")
        XCTAssertNil(publisher.begin(.poll, jobId: "scan"))
    }

    @MainActor
    func testStopRejectsPreviousRunEvenWhenJobIdIsReused() async throws {
        let sink = RecordingScanSink()
        let old = StorageScanMainActorPublisher(sink)
        old.publishJob(job("queued"))
        let poll = try XCTUnwrap(old.begin(.poll, jobId: "scan"))
        old.invalidate()
        let current = StorageScanMainActorPublisher(sink)
        current.publishJob(job("running"))
        old.publishJob(job("complete"), for: poll)
        old.publishPrepared(prepared)
        old.publishFailure("stopped", for: poll)
        let cancel = try XCTUnwrap(current.begin(.cancel, jobId: "scan"))
        current.publishJob(job("cancelled"), for: cancel)
        current.publishFailure("duplicate", for: cancel)
        XCTAssertEqual(sink.events, ["job scan queued", "job scan running", "failure Storage scan cancelled."])
    }

    @MainActor
    func testBackgroundPublicationDoesNotRetainSink() async throws {
        let controller = StorageScanController(bridge: EngineBridge())
        var sink: RecordingScanSink? = RecordingScanSink()
        weak var observer = sink
        controller.attach(try XCTUnwrap(sink))
        let publisher = StorageScanMainActorPublisher(sink)
        let failed = StorageScanMainActorPublisher(sink)
        let job = job("complete")
        let result = prepared

        await Task.detached {
            await publisher.publishJob(job)
            await publisher.publishPrepared(result)
            await failed.publishFailure("offline")
        }.value
        XCTAssertEqual(sink?.events, ["job scan complete", "prepared 2", "failure offline"])

        let waiting = StorageScanMainActorPublisher(sink)
        sink = nil
        withExtendedLifetime(controller) {
            waiting.publishFailure("late")
            XCTAssertNil(observer)
        }
    }
}
