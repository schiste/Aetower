enum DiagnosticsReads {
    /// Keep engine calls ordered on one child. OSLog is independent of the engine.
    static func load<Snapshot: Sendable, Summary: Sendable>(
        bridge: @Sendable () async -> Snapshot,
        logs: @Sendable () async -> Summary?
    ) async -> (Snapshot, Summary?)? {
        guard !Task.isCancelled else { return nil }
        async let snapshot = bridge()
        async let summary = logs()
        let result = await (snapshot, summary)
        return Task.isCancelled ? nil : result
    }
}
