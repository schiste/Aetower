import Foundation

/// Page ownership is independent of the last readable snapshots and the diff request.
enum HistoryLoadPhase: Equatable, Sendable {
    case idle
    case refreshing(UUID)
    case paging(UUID)
    case settled(status: String?, error: String?)

    enum InvalidStateTransitionError: Error {
        case pageAlreadyInFlight
    }

    var isRefreshing: Bool {
        if case .refreshing = self { return true }
        return false
    }

    var isPaging: Bool {
        if case .paging = self { return true }
        return false
    }

    var status: String? {
        switch self {
        case .idle: return nil
        case .refreshing: return "Preparing local history…"
        case .paging: return "Loading older persisted samples…"
        case .settled(let status, _): return status
        }
    }

    var error: String? {
        if case .settled(_, let error) = self { return error }
        return nil
    }

    mutating func refresh() -> UUID {
        let request = UUID()
        self = .refreshing(request)
        return request
    }

    mutating func older() -> Result<UUID, InvalidStateTransitionError> {
        switch self {
        case .idle, .settled:
            let request = UUID()
            self = .paging(request)
            return .success(request)
        case .refreshing, .paging:
            return .failure(.pageAlreadyInFlight)
        }
    }

    func owns(_ request: UUID) -> Bool {
        switch self {
        case .refreshing(let active), .paging(let active): return active == request
        case .idle, .settled: return false
        }
    }

    mutating func finish(_ request: UUID, status: String?, error: String? = nil) {
        guard owns(request) else { return }
        self = .settled(status: status, error: error)
    }

    mutating func cancel() {
        switch self {
        case .refreshing, .paging: self = .idle
        case .idle, .settled: break
        }
    }
}
