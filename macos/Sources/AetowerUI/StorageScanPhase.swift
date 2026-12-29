enum StorageScanPhase: Equatable, Sendable {
    enum Active: String, Sendable {
        case queued, running, paused
    }

    enum InvalidStateTransitionError: Error {
        case staleReply
        case unknownStatus
    }

    case starting
    case active(jobId: String, status: Active, updatedAtMillis: UInt64)
    case finalizing
    case finished
    case failed(String)
    case cancelled

    func receiving(_ job: StorageScanJobResponseModel) throws(InvalidStateTransitionError) -> Self {
        switch self {
        case .starting:
            break
        case let .active(jobId, status, updatedAtMillis):
            guard job.jobId == jobId else { throw .staleReply }
            // Both a paused queue entry and a paused worker serialize as "paused".
            // Only the former may return to queued. Terminal replies always win
            // over progress, even after the system clock moves backwards.
            if let next = Active(rawValue: job.status),
               job.updatedAtMillis < updatedAtMillis || (status == .running && next == .queued) {
                throw .staleReply
            }
        case .finalizing, .finished, .failed, .cancelled:
            throw .staleReply
        }

        switch job.status {
        case "complete":
            return .finalizing
        case "failed":
            return .failed(job.errorMessage ?? "Storage scan failed.")
        case "cancelled":
            return .cancelled
        default:
            guard let status = Active(rawValue: job.status) else { throw .unknownStatus }
            return .active(jobId: job.jobId, status: status, updatedAtMillis: job.updatedAtMillis)
        }
    }
}
