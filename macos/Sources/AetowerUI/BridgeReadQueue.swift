import Dispatch

/// Blocking bridge calls must not occupy the main actor or a cooperative
/// pool thread. Keep each kind of work serial, including after cancellation.
actor BridgeReadQueue {
    private final class Executor: SerialExecutor {
        let queue: DispatchQueue

        init(_ label: String) {
            queue = DispatchQueue(label: "Aetower.bridge.\(label)", qos: .utility)
        }

        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            queue.async {
                job.runSynchronously(on: self.asUnownedSerialExecutor())
            }
        }
    }

    private nonisolated let executor: Executor

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    init(_ label: String) {
        executor = Executor(label)
    }

    func read<Value: Sendable>(_ operation: @Sendable () -> Value) -> Value? {
        guard !Task.isCancelled else { return nil }
        return operation()
    }
}

/// Run only the newest queued request per UI destination. A native call
/// already in progress may finish. Its caller checks cancellation on return.
@MainActor
final class BridgeRequests {
    enum Key: Hashable {
        case analysis(String)
        case holders
        case telemetry
    }

    private var jobs: [Key: Task<Void, Never>] = [:]

    deinit {
        for job in jobs.values { job.cancel() }
    }

    @discardableResult
    func replace(_ key: Key, operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        cancel(key)
        let task = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            await operation()
            guard !Task.isCancelled else { return }
            self?.jobs.removeValue(forKey: key)
        }
        jobs[key] = task
        return task
    }

    func cancel(_ key: Key) {
        jobs.removeValue(forKey: key)?.cancel()
    }

    func cancelAll() {
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
    }
}
