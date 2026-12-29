import AetowerBridge

struct StorageBacklogDrainDecision: Sendable {
    let shouldDrain: Bool
    let reason: String
    let retryDelayNanos: UInt64
}

enum StorageEstimateConfidence: String, Sendable {
    case verified
    case partial
    case estimated
    case stale
    case refreshing
    case needsFullScan
}

struct StorageEstimateStatus: Sendable {
    let confidence: StorageEstimateConfidence
    let title: String
    let detail: String

    static let verified = StorageEstimateStatus(
        confidence: .verified,
        title: "Verified",
        detail: "Latest storage totals come from a completed scan."
    )
}

/// Decisions are independent of polling, journal flushes and UI publication.
enum StorageEstimatePolicy {
    struct Activity: Sendable {
        let progress: StorageScanJobProgressModel?
        let loading: Bool
        let verifying: Bool

        var isBusy: Bool { progress != nil || loading || verifying }
    }

    struct Report: Sendable {
        let capturedAtMillis: UInt64
        let partial: Bool
        let scanMode: String
        let cacheMessage: String
    }

    struct Host: Sendable {
        let sequence: UInt64
        let capturedAtMillis: UInt64
        let selfCpuPercent: Float
        let cpuPercent: Float
        let thermalState: ThermalState
        let onBattery: Bool
        let lowPowerMode: Bool
    }

    private static let quietMillis: UInt64 = 45_000
    private static let normalDelay: UInt64 = 30_000_000_000
    private static let slowDelay: UInt64 = 75_000_000_000
    private static let pressureDelay: UInt64 = 120_000_000_000

    static func refreshing(_ progress: StorageScanJobProgressModel) -> StorageEstimateStatus {
        StorageEstimateStatus(
            confidence: .refreshing,
            title: "Refreshing",
            detail: "\(progress.phase) · \(progress.currentPathHint ?? "checking changed storage paths")"
        )
    }

    /// The report already accounts for journal entries at or before its capture.
    static func report(
        _ report: Report?, changes: StorageDirtyPathSummary, nowMillis: UInt64
    ) -> StorageEstimateStatus {
        if changes.hasChanges, let lastChange = changes.lastChangeMillis,
           report.map({ lastChange > $0.capturedAtMillis }) ?? true {
            let quiet = nowMillis >= lastChange && nowMillis - lastChange >= quietMillis
            return StorageEstimateStatus(
                confidence: quiet ? .estimated : .stale,
                title: quiet ? "Refresh Ready" : "Watching",
                detail: quiet
                    ? "\(changes.dirtyPathCount) changed paths are ready for a bounded changed-only refresh."
                    : "\(changes.dirtyPathCount) changed paths recorded; waiting for filesystem activity to quiet."
            )
        }
        if let report, report.partial {
            return StorageEstimateStatus(confidence: .partial, title: "Partial", detail: partialDetail(report))
        }
        guard changes.hasChanges else { return .verified }
        return StorageEstimateStatus(
            confidence: .verified,
            title: "Verified",
            detail: "Latest storage totals include the recorded filesystem changes."
        )
    }

    private static func partialDetail(_ report: Report) -> String {
        if !report.cacheMessage.isEmpty { return report.cacheMessage }
        if report.scanMode == "forensic_partial" || report.scanMode == "forensic_verified" {
            return "Forensic scan is partial; at least one cap or budget stopped full verification."
        }
        return "Latest storage totals are incomplete; rerun when the machine is idle."
    }

    /// A nil decision leaves the current estimate visible during an in-flight load.
    static func situation(
        activity: Activity, hasCachedFacts: Bool, cache: StorageCacheStatusModel, dirtyPathCount: UInt64
    ) -> StorageEstimateStatus? {
        if let progress = activity.progress { return refreshing(progress) }
        guard !activity.isBusy else { return nil }
        let dirtyPathCount = Int(clamping: dirtyPathCount)
        if !hasCachedFacts {
            return StorageEstimateStatus(
                confidence: .needsFullScan,
                title: "Scan Needed",
                detail: "No cached storage situation is available. Run a scan to build one."
            )
        }

        if cache.partial {
            return StorageEstimateStatus(
                confidence: .partial,
                title: "Partial",
                detail: cache.message.isEmpty
                    ? "Loaded partial storage index facts without scanning."
                    : cache.message
            )
        }

        if cache.stale || dirtyPathCount > 0 {
            return StorageEstimateStatus(
                confidence: .stale,
                title: "Stale",
                detail: dirtyPathCount > 0
                    ? "\(dirtyPathCount) changed paths are queued for incremental refresh."
                    : cache.message
            )
        }

        return StorageEstimateStatus(
            confidence: .estimated,
            title: "Cached",
            detail: "Loaded last known storage situation without scanning."
        )
    }

    static func drain(activity: Activity, host: Host) -> StorageBacklogDrainDecision {
        if host.sequence == 0 || host.capturedAtMillis == 0 {
            return StorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "snapshot-warming-up",
                retryDelayNanos: normalDelay
            )
        }
        if activity.isBusy {
            return StorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "storage-scan-active",
                retryDelayNanos: slowDelay
            )
        }
        if host.selfCpuPercent >= 35 {
            return StorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "self-cpu",
                retryDelayNanos: pressureDelay
            )
        }

        if host.thermalState == .serious || host.thermalState == .critical {
            return StorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "thermal-pressure",
                retryDelayNanos: pressureDelay
            )
        }
        if host.cpuPercent >= 85 {
            return StorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "host-cpu",
                retryDelayNanos: slowDelay
            )
        }

        let shouldSlowDown = host.thermalState == .fair
            || host.onBattery
            || host.lowPowerMode

        return StorageBacklogDrainDecision(
            shouldDrain: true,
            reason: shouldSlowDown ? "host-elevated" : "normal",
            retryDelayNanos: shouldSlowDown ? slowDelay : normalDelay
        )
    }
}
