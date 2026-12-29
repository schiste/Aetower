/// Shared by the automatic display refresh and the fallback after an
/// unverified cleanup. A cleanup supersedes every pre-cleanup waiter.
@MainActor
final class RuntimeInventoryReads<Value: Sendable> {
    private var generation: UInt64 = 0
    private var inFlight: Task<Value, Never>?

    func invalidate() {
        generation &+= 1
        inFlight?.cancel()
        inFlight = nil
    }

    func read(using probe: @escaping @Sendable () async -> Value) async -> Value? {
        guard !Task.isCancelled else { return nil }
        if inFlight == nil {
            generation &+= 1
            inFlight = Task { await probe() }
        }
        let ticket = generation
        guard let request = inFlight else { return nil }
        let value = await request.value
        guard generation == ticket else { return nil }
        inFlight = nil
        return Task.isCancelled ? nil : value
    }
}
