import AetowerBridge
import Foundation

@MainActor
protocol StorageScanSink: AnyObject {
    func publishStorageScanJob(_ job: StorageScanJobResponseModel)
    func publishPreparedStorageHygieneResult(_ prepared: PreparedStorageHygieneResult)
    func publishStorageScanFailure(_ message: String)
}

@MainActor
final class StorageScanMainActorPublisher {
    private weak var sink: (any StorageScanSink)?

    init(_ sink: (any StorageScanSink)?) {
        self.sink = sink
    }

    func publishJob(_ job: StorageScanJobResponseModel) {
        sink?.publishStorageScanJob(job)
    }

    func publishPrepared(_ prepared: PreparedStorageHygieneResult) {
        sink?.publishPreparedStorageHygieneResult(prepared)
    }

    func publishFailure(_ message: String) {
        sink?.publishStorageScanFailure(message)
    }
}

@MainActor
final class StorageScanController {
    private let bridge: EngineBridge
    private weak var sink: (any StorageScanSink)?
    private var pollTask: Task<Void, Never>?
    private var activeJobId: String?

    init(bridge: EngineBridge) {
        self.bridge = bridge
    }

    func attach(_ sink: any StorageScanSink) {
        self.sink = sink
    }

    func start(
        roots: [String],
        maxDepth: UInt32,
        limit: UInt32,
        mode: String,
        throttleHint: String,
        dirtyPaths: [String]
    ) {
        if let activeJobId {
            _ = bridge.storageScanCancelJSON(jobId: activeJobId)
        }
        pollTask?.cancel()
        let bridge = self.bridge
        let publisher = StorageScanMainActorPublisher(sink)
        pollTask = Task.detached(priority: .background) {
            let startResult = bridge.storageScanStartJSON(
                roots: roots,
                maxDepth: maxDepth,
                limit: limit,
                mode: mode,
                throttleHint: throttleHint,
                dirtyPaths: dirtyPaths
            )
            guard let startJob = Self.decodeJob(startResult) else {
                await publisher.publishFailure(
                    startResult.errorMessage ?? "Storage scan job could not be started."
                )
                return
            }
            await publisher.publishJob(startJob)
            await StorageScanController.selfPoll(
                bridge: bridge,
                publisher: publisher,
                jobId: startJob.jobId,
                roots: roots,
                maxDepth: maxDepth,
                limit: limit,
                mode: mode,
                lastPublishedJob: startJob
            )
        }
    }

    func pause() {
        guard let activeJobId else { return }
        let bridge = self.bridge
        let publisher = StorageScanMainActorPublisher(sink)
        Task.detached(priority: .utility) {
            guard let job = Self.decodeJob(bridge.storageScanPauseJSON(jobId: activeJobId)) else {
                await publisher.publishFailure("Storage scan could not be paused.")
                return
            }
            await publisher.publishJob(job)
        }
    }

    func resume() {
        guard let activeJobId else { return }
        let bridge = self.bridge
        let publisher = StorageScanMainActorPublisher(sink)
        Task.detached(priority: .utility) {
            guard let job = Self.decodeJob(bridge.storageScanResumeJSON(jobId: activeJobId)) else {
                await publisher.publishFailure("Storage scan could not be resumed.")
                return
            }
            await publisher.publishJob(job)
        }
    }

    func cancel() {
        guard let activeJobId else { return }
        pollTask?.cancel()
        let bridge = self.bridge
        let publisher = StorageScanMainActorPublisher(sink)
        Task.detached(priority: .utility) {
            guard let job = Self.decodeJob(bridge.storageScanCancelJSON(jobId: activeJobId)) else {
                await publisher.publishFailure("Storage scan could not be cancelled.")
                return
            }
            await publisher.publishJob(job)
        }
    }

    func stop() {
        pollTask?.cancel()
        if let activeJobId {
            _ = bridge.storageScanCancelJSON(jobId: activeJobId)
        }
        activeJobId = nil
    }

    func setActiveJobId(_ jobId: String?) {
        activeJobId = jobId
    }

    nonisolated private static func selfPoll(
        bridge: EngineBridge,
        publisher: StorageScanMainActorPublisher,
        jobId: String,
        roots: [String],
        maxDepth: UInt32,
        limit: UInt32,
        mode: String,
        lastPublishedJob: StorageScanJobResponseModel
    ) async {
        var lastPublishedJob = lastPublishedJob
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            let statusResult = bridge.storageScanStatusJSON(jobId: jobId)
            guard let job = decodeJob(statusResult) else {
                await publisher.publishFailure(
                    statusResult.errorMessage ?? "Storage scan status could not be decoded."
                )
                return
            }
            if shouldPublishJob(job, after: lastPublishedJob) {
                await publisher.publishJob(job)
                lastPublishedJob = job
            }
            if job.status == "complete" {
                if lastPublishedJob.status != "complete" {
                    await publisher.publishJob(job)
                }
                let result = bridge.storageScanResultJSON(jobId: jobId)
                let prepared = StorageHygieneDecodePipeline.prepare(
                    result,
                    roots: roots,
                    maxDepth: maxDepth,
                    limit: limit,
                    mode: mode,
                    saveCache: true
                )
                await publisher.publishPrepared(prepared)
                return
            }
            if job.status == "failed" {
                if lastPublishedJob.status != "failed" {
                    await publisher.publishJob(job)
                }
                await publisher.publishFailure(job.errorMessage ?? "Storage scan failed.")
                return
            }
            if job.status == "cancelled" {
                if lastPublishedJob.status != "cancelled" {
                    await publisher.publishJob(job)
                }
                await publisher.publishFailure("Storage scan cancelled.")
                return
            }
        }
    }

    nonisolated private static func shouldPublishJob(
        _ job: StorageScanJobResponseModel,
        after previous: StorageScanJobResponseModel
    ) -> Bool {
        if job.status != previous.status
            || job.resultAvailable != previous.resultAvailable
            || job.errorMessage != previous.errorMessage
        {
            return true
        }
        if job.status == "complete" || job.status == "failed" || job.status == "cancelled" {
            return true
        }
        if job.progress.phase != previous.progress.phase {
            return true
        }
        if job.progress.scannedFiles >= addingClamped(previous.progress.scannedFiles, 2_000) {
            return true
        }
        if job.progress.scannedDirectories >= addingClamped(previous.progress.scannedDirectories, 500) {
            return true
        }
        if job.progress.scannedBytes >= addingClamped(previous.progress.scannedBytes, 256 * 1_024 * 1_024) {
            return true
        }
        return job.updatedAtMillis >= addingClamped(previous.updatedAtMillis, 2_000)
    }

    nonisolated private static func addingClamped(_ value: UInt64, _ delta: UInt64) -> UInt64 {
        let result = value.addingReportingOverflow(delta)
        return result.overflow ? UInt64.max : result.partialValue
    }

    nonisolated private static func decodeJob(_ result: JsonQueryResult) -> StorageScanJobResponseModel? {
        guard let json = result.json, let data = json.data(using: .utf8) else {
            return nil
        }
        return try? AetowerJSON.snakeCaseDecoder().decode(StorageScanJobResponseModel.self, from: data)
    }
}
