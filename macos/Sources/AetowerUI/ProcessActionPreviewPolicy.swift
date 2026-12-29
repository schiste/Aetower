import Foundation

/// A dry-run authorizes only the action and identities it covered. The engine
/// still revalidates the live process tree immediately before execution.
enum ProcessActionPreviewPolicy {
    case ready([ProcessActionTargetIdentityModel])
    case blocked(String)

    var blocker: String? {
        switch self {
        case .ready: nil
        case let .blocked(message): message
        }
    }

    static func validate(
        _ preview: ProcessActionReportModel,
        pid: UInt32,
        action: ProcessActionKind,
        actionID: String
    ) -> Self {
        guard !actionID.isEmpty, preview.actionId == actionID else {
            return .blocked("Execution blocked: this preview does not match the current action UUID.")
        }
        guard preview.pid == pid, preview.action == action.rawValue else {
            return .blocked("Execution blocked: this preview targets another process or action.")
        }
        guard preview.success, preview.dryRun, !preview.executed else {
            return .blocked("Execution blocked: expected a successful dry-run preview before executing.")
        }
        guard let identities = preview.targetIdentities, !identities.isEmpty else {
            return .blocked("Execution blocked: preview did not include target identities. Refresh and preview again.")
        }
        let targets = preview.targetPids.isEmpty ? [pid] : preview.targetPids
        let planned = Set(targets)
        guard planned.contains(pid), !planned.contains(0),
              planned.count == targets.count, planned.count == identities.count,
              planned == Set(identities.map(\.pid))
        else {
            return .blocked("Execution blocked: target identities must cover each planned PID exactly once.")
        }
        guard haveStableIdentity(identities) else {
            return .blocked("Execution blocked: at least one target lacks a stable start time or executable path for PID-reuse protection.")
        }
        if preview.targetOutcomes?.contains(where: { !$0.visibleBefore }) == true {
            return .blocked("Execution blocked: preview says at least one target is not visible right now.")
        }
        return .ready(identities)
    }

    static func haveStableIdentity(_ identities: [ProcessActionTargetIdentityModel]) -> Bool {
        !identities.isEmpty && identities.allSatisfy {
            ($0.startTimeMillis ?? 0) > 0
                && $0.executablePath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }
}
