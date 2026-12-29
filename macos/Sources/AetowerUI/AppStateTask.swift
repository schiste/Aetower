/// AppState owns each long-lived task, including while its consumer is suspended
/// waiting for an event. Replacing the task and publishing run on the main actor.
@MainActor
final class AppStateTask {
    private(set) var current: Task<Void, Never>?

    deinit {
        current?.cancel()
    }

    func replace(_ task: Task<Void, Never>) {
        current?.cancel()
        current = task
    }

    func cancel() {
        current?.cancel()
        current = nil
    }

    func schedule<Owner: AnyObject>(
        owner: Owner,
        interval: @escaping @MainActor (Owner) -> UInt64,
        tick: @escaping @MainActor (Owner) -> Void
    ) {
        replace(Task { [weak owner] in
            while !Task.isCancelled, let delay = owner.map(interval) {
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, let owner else { return }
                tick(owner)
            }
        })
    }

    func fetch<Owner: AnyObject, Value>(
        owner: Owner,
        operation: @escaping @MainActor () async throws -> Value,
        publish: @escaping @MainActor (Owner, Result<Value, Error>) -> Void
    ) {
        replace(Task(priority: .utility) { [weak self, weak owner] in
            guard !Task.isCancelled else { return }
            let result: Result<Value, Error>
            do {
                result = .success(try await operation())
            } catch {
                result = .failure(error)
            }
            // A stopped fetch can finish after a replacement has started. Check
            // here, without suspending between the check and the slot update.
            guard !Task.isCancelled, let self, let owner else { return }
            self.current = nil
            publish(owner, result)
        })
    }
}
