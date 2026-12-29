import AetowerBridge
import Synchronization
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

private final class ScanEvents: Sendable {
    private let history = Mutex<[String]>([])
    var values: [String] { history.withLock { $0 } }
    func append(_ event: String) { history.withLock { $0.append(event) } }
}

private final class BlockingScanBridge: StorageScanBridge {
    let releaseStart = DispatchSemaphore(value: 0)
    let releaseCancel = DispatchSemaphore(value: 0)
    private let requests = ScanEvents()
    var events: [String] { requests.values }

    func storageScanStartJSON(
        roots: [String], maxDepth: UInt32, limit: UInt32, mode: String,
        throttleHint: String, dirtyPaths: [String]
    ) -> JsonQueryResult {
        requests.append("start \(mode)")
        if mode != "replacement" {
            _ = releaseStart.wait(timeout: .now() + 5)
        }
        if mode == "failure" { return JsonQueryResult(json: nil, errorMessage: "engine unavailable") }
        return reply(mode, status: mode == "finished" ? "complete" : "running")
    }

    func storageScanCancelJSON(jobId: String) -> JsonQueryResult {
        requests.append("cancel \(jobId)")
        if jobId == "blockedCancel" {
            _ = releaseCancel.wait(timeout: .now() + 5)
        }
        return reply(jobId, status: "cancelled")
    }

    func storageScanStatusJSON(jobId: String) -> JsonQueryResult { reply(jobId, status: "running") }
    func storageScanPauseJSON(jobId: String) -> JsonQueryResult { reply(jobId, status: "paused") }
    func storageScanResumeJSON(jobId: String) -> JsonQueryResult { reply(jobId, status: "running") }
    func storageScanResultJSON(jobId: String) -> JsonQueryResult {
        JsonQueryResult(json: nil, errorMessage: "no report")
    }

    private func reply(_ id: String, status: String) -> JsonQueryResult {
        let json = """
        {"job_id":"\(id)","status":"\(status)","coalesced":\(id == "joined"),"result_available":false,
         "started_at_millis":0,"updated_at_millis":1,"roots":[],"max_depth":5,"limit":80,
         "mode":"fast_changed_only","throttle_hint":"normal","volume_key":"",
         "progress":{"phase":"\(status)","scanned_files":0,"scanned_directories":0,"scanned_bytes":0,
                     "updated_at_millis":1}}
        """
        return JsonQueryResult(json: json, errorMessage: nil)
    }
}

final class StorageScanSinkTests: XCTestCase {
    @MainActor
    private func start(_ mode: String, on controller: StorageScanController) {
        controller.start(roots: [], maxDepth: 5, limit: 80, mode: mode, throttleHint: "normal", dirtyPaths: [])
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition())
    }

    @MainActor
    func testStopDuringStartDisposesOnlyOwnedActiveJobBeforeReplacement() async throws {
        for mode in ["owned", "joined", "finished", "failure"] {
            let bridge = BlockingScanBridge()
            let controller = StorageScanController(bridge: bridge)
            let sink = RecordingScanSink()
            controller.attach(sink)
            start(mode, on: controller)
            try await waitUntil { bridge.events == ["start \(mode)"] }
            controller.stop()
            start("abandoned", on: controller)
            start("replacement", on: controller)
            bridge.releaseStart.signal()
            try await waitUntil { !sink.events.isEmpty }
            let cleanup = mode == "owned" ? ["cancel owned"] : []
            XCTAssertEqual(bridge.events, ["start \(mode)"] + cleanup + ["start replacement"])
            XCTAssertEqual(sink.events, ["job replacement running"])
            controller.stop()
        }
    }

    @MainActor
    func testImmediateCancelWaitsForStartAndReportsRealOutcome() async throws {
        for mode in ["owned", "failure"] {
            let bridge = BlockingScanBridge()
            let controller = StorageScanController(bridge: bridge)
            let sink = RecordingScanSink()
            controller.attach(sink)
            start(mode, on: controller)
            controller.cancel()
            controller.cancel()
            bridge.releaseStart.signal()
            try await waitUntil { sink.events.last?.hasPrefix("failure ") == true }
            if mode == "failure" {
                XCTAssertEqual(sink.events, ["failure engine unavailable"])
                XCTAssertEqual(bridge.events, ["start failure"])
            } else {
                XCTAssertEqual(sink.events, ["job owned running", "failure Storage scan cancelled."])
                XCTAssertEqual(bridge.events, ["start owned", "cancel owned"])
            }
            controller.stop()
        }
    }

    @MainActor
    func testRestartDrainsInFlightCancellationExactlyOnce() async throws {
        let bridge = BlockingScanBridge()
        let controller = StorageScanController(bridge: bridge)
        let sink = RecordingScanSink()
        controller.attach(sink)
        start("blockedCancel", on: controller)
        bridge.releaseStart.signal()
        try await waitUntil { !sink.events.isEmpty }
        controller.cancel()
        try await waitUntil { bridge.events.count == 2 }
        start("replacement", on: controller)
        bridge.releaseCancel.signal()
        try await waitUntil { sink.events.count == 2 }
        XCTAssertEqual(bridge.events, ["start blockedCancel", "cancel blockedCancel", "start replacement"])
        XCTAssertEqual(sink.events, ["job blockedCancel running", "job replacement running"])
        controller.stop()
    }

    @MainActor
    func testSupersededCacheWriteIsSkippedAndAcceptedSavesStayTogether() async throws {
        let writer = StorageScanCacheWriter()
        let saves = ScanEvents()
        let release = DispatchSemaphore(value: 0)
        let committing = Task.detached {
            await writer.commit {
                saves.append("old report")
                _ = release.wait(timeout: .now() + 5)
                saves.append("old baseline")
            }
        }
        try await waitUntil { !saves.values.isEmpty }
        let stale = Task { await writer.commit { saves.append("stale") } }
        let current = Task.detached { await writer.commit { saves.append("new") } }
        stale.cancel()
        committing.cancel()
        release.signal()
        await committing.value
        await stale.value
        await current.value
        XCTAssertEqual(saves.values, ["old report", "old baseline", "new"])
    }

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
