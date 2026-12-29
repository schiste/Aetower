import Foundation

/// Monitoring belongs to the group of open windows. In particular, closing
/// the first window must not cancel a delayed start needed by a second one.
@MainActor
package final class AppWindowLifetime {
    private var visible = Set<UUID>()
    private var terminating = false
    private var interval: Double?
    private let delay: Duration
    private(set) var pendingStart: Task<Void, Never>?

    package init(delay: Duration = .seconds(1)) {
        self.delay = delay
    }

    package func appear(
        _ id: UUID,
        interval: Double,
        prepare: () -> Void,
        start: @escaping @MainActor (Double) -> Void
    ) {
        guard !terminating, visible.insert(id).inserted, visible.count == 1 else { return }
        self.interval = interval
        prepare()
        guard !visible.isEmpty, !terminating else { return }
        pendingStart = Task { [weak self, delay] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return // Sleep throws when the last window cancels startup.
            }
            guard !Task.isCancelled, let self, let interval = self.interval else { return }
            self.pendingStart = nil
            start(interval)
        }
    }

    package func updateInterval(_ value: Double, start: (Double) -> Void) {
        guard !visible.isEmpty, interval != value else { return }
        interval = value
        if pendingStart == nil {
            start(value)
        }
    }

    package func disappear(_ id: UUID) -> Bool {
        guard visible.remove(id) != nil, visible.isEmpty else { return false }
        cancelStart()
        return true
    }

    package func terminate() -> Bool {
        terminating = true
        let needsStop = !visible.isEmpty
        visible.removeAll()
        cancelStart()
        return needsStop
    }

    private func cancelStart() {
        pendingStart?.cancel()
        pendingStart = nil
        interval = nil
    }
}
