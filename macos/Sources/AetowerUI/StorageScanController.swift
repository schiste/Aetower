import AetowerBridge
import Foundation

@MainActor
protocol StorageScanSink: AnyObject {
    func publishStorageScanJob(_ job: StorageScanJobResponseModel)
    func publishPreparedStorageHygieneResult(_ prepared: PreparedStorageHygieneResult)
    func publishStorageScanFailure(_ message: String)
}

/// One publisher per run, even when the backend coalesces two starts onto the same job.
@MainActor
final class StorageScanMainActorPublisher {
    enum Request: Sendable {
        case poll, pause, resume, cancel

        var failureMessage: String {
            switch self {
            case .poll: "Storage scan status could not be decoded."
            case .pause: "Storage scan could not be paused."
            case .resume: "Storage scan could not be resumed."
            case .cancel: "Storage scan could not be cancelled."
            }
        }
    }

    struct Ticket: Sendable {
        fileprivate let id = UUID()
        let request: Request
        let jobId: String
    }

    private weak var sink: (any StorageScanSink)?
    private(set) var phase: StorageScanPhase = .starting
    private var pending: Ticket?
    private var lastPublished: StorageScanJobResponseModel?

    init(_ sink: (any StorageScanSink)?) {
        self.sink = sink
    }

    func invalidate() {
        phase = .finished
        pending = nil
    }

    func begin(_ request: Request, jobId: String) -> Ticket? {
        guard case let .active(currentId, _, _) = phase, jobId == currentId else { return nil }
        // A control request supersedes a poll. Only the worker settles cancellation.
        if let pending, request == .poll || pending.request == .cancel || pending.request == request {
            return nil
        }
        let ticket = Ticket(request: request, jobId: jobId)
        pending = ticket
        return ticket
    }

    func isCurrent(_ ticket: Ticket?) -> Bool {
        if let ticket { return pending?.id == ticket.id }
        return phase == .starting
    }

    func publishJob(_ job: StorageScanJobResponseModel, for ticket: Ticket? = nil) {
        guard isCurrent(ticket) else { return }
        pending = nil
        do {
            phase = try phase.receiving(job)
        } catch {
            switch error {
            case .staleReply: return
            case .unknownStatus: phase = .failed(Request.poll.failureMessage)
            }
        }
        switch phase {
        case .active, .finalizing:
            if ticket?.request == .poll, let lastPublished,
               !Self.shouldPublishJob(job, after: lastPublished) { return }
            lastPublished = job
            sink?.publishStorageScanJob(job)
        case .failed(let message):
            sink?.publishStorageScanFailure(message)
        case .cancelled:
            sink?.publishStorageScanFailure("Storage scan cancelled.")
        case .starting, .finished:
            return
        }
    }

    private static func shouldPublishJob(
        _ job: StorageScanJobResponseModel,
        after previous: StorageScanJobResponseModel
    ) -> Bool {
        if job.status != previous.status
            || job.resultAvailable != previous.resultAvailable
            || job.errorMessage != previous.errorMessage
        {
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

    private static func addingClamped(_ value: UInt64, _ delta: UInt64) -> UInt64 {
        let result = value.addingReportingOverflow(delta)
        return result.overflow ? UInt64.max : result.partialValue
    }

    func publishPrepared(_ prepared: PreparedStorageHygieneResult) {
        guard phase == .finalizing else { return }
        phase = prepared.errorMessage.map(StorageScanPhase.failed) ?? .finished
        sink?.publishPreparedStorageHygieneResult(prepared)
    }

    func publishFailure(_ message: String, for ticket: Ticket? = nil) {
        guard isCurrent(ticket) else { return }
        pending = nil
        phase = .failed(message)
        sink?.publishStorageScanFailure(message)
    }
}

@MainActor
final class StorageScanController {
    private let bridge: EngineBridge
    private weak var sink: (any StorageScanSink)?
    private var publisher: StorageScanMainActorPublisher?
    private var pollTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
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
        stop()
        let bridge = self.bridge
        let publisher = StorageScanMainActorPublisher(sink)
        self.publisher = publisher
        pollTask = Task.detached(priority: .background) {
            guard !Task.isCancelled else { return }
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
                mode: mode
            )
        }
    }

    func pause() {
        send(.pause)
    }

    func resume() {
        send(.resume)
    }

    func cancel() {
        // The worker may already have completed. Keep the result owner alive.
        send(.cancel)
    }

    private func send(_ request: StorageScanMainActorPublisher.Request) {
        guard let activeJobId, let publisher,
              let ticket = publisher.begin(request, jobId: activeJobId) else { return }
        let bridge = self.bridge
        let previous = commandTask
        commandTask = Task.detached(priority: .utility) {
            await previous?.value
            await Self.execute(ticket, bridge: bridge, publisher: publisher)
        }
    }

    func stop() {
        publisher?.invalidate()
        publisher = nil
        pollTask?.cancel()
        pollTask = nil
        commandTask?.cancel()
        commandTask = nil
        if let activeJobId {
            _ = bridge.storageScanCancelJSON(jobId: activeJobId)
        }
        activeJobId = nil
    }

    func setActiveJobId(_ jobId: String?) {
        activeJobId = jobId
    }

    nonisolated private static func execute(
        _ ticket: StorageScanMainActorPublisher.Ticket,
        bridge: EngineBridge,
        publisher: StorageScanMainActorPublisher
    ) async {
        guard !Task.isCancelled, await publisher.isCurrent(ticket) else { return }
        let response = switch ticket.request {
        case .poll: bridge.storageScanStatusJSON(jobId: ticket.jobId)
        case .pause: bridge.storageScanPauseJSON(jobId: ticket.jobId)
        case .resume: bridge.storageScanResumeJSON(jobId: ticket.jobId)
        case .cancel: bridge.storageScanCancelJSON(jobId: ticket.jobId)
        }
        guard let job = decodeJob(response) else {
            await publisher.publishFailure(ticket.request.failureMessage, for: ticket)
            return
        }
        await publisher.publishJob(job, for: ticket)
    }

    nonisolated private static func selfPoll(
        bridge: EngineBridge,
        publisher: StorageScanMainActorPublisher,
        jobId: String,
        roots: [String],
        maxDepth: UInt32,
        limit: UInt32,
        mode: String
    ) async {
        while !Task.isCancelled {
            switch await publisher.phase {
            case .active:
                do {
                    try await Task.sleep(nanoseconds: 900_000_000)
                } catch {
                    return
                }
                guard let ticket = await publisher.begin(.poll, jobId: jobId) else { continue }
                await execute(ticket, bridge: bridge, publisher: publisher)
            case .finalizing:
                let result = bridge.storageScanResultJSON(jobId: jobId)
                guard !Task.isCancelled, await publisher.phase == .finalizing else { return }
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
            case .starting, .finished, .failed, .cancelled:
                return
            }
        }
    }

    nonisolated private static func decodeJob(_ result: JsonQueryResult) -> StorageScanJobResponseModel? {
        guard let json = result.json, let data = json.data(using: .utf8) else {
            return nil
        }
        return try? AetowerJSON.snakeCaseDecoder().decode(StorageScanJobResponseModel.self, from: data)
    }
}
