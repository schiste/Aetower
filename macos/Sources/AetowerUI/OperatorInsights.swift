import Foundation
import SwiftUI
import AetowerBridge

enum OperatorSeverity: Int, Comparable {
    case info = 0
    case warning = 1
    case critical = 2

    static func < (lhs: OperatorSeverity, rhs: OperatorSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        switch self {
        case .info:
            return "Stable"
        case .warning:
            return "Watch"
        case .critical:
            return "Critical"
        }
    }

    var color: Color {
        switch self {
        case .info:
            return AetowerDesign.Status.ready
        case .warning:
            return AetowerDesign.Status.warning
        case .critical:
            return AetowerDesign.Status.error
        }
    }
}

struct BurdenLeaderSummary: Identifiable {
    let id: String
    let title: String
    let entityId: String
    let entityName: String
    let metricValue: String
    let detail: String
    let severity: OperatorSeverity
}

struct OperatorRecommendationSummary: Identifiable {
    let id: String
    let title: String
    let detail: String
    let action: String
    let severity: OperatorSeverity
}

/// Keep the visible prefix in order. New entries pass only strictly lower
/// ranked entries, so ties retain their original order even at the cutoff.
struct OperatorRanking<Entry> {
    private let limit: Int
    private let precedes: (Entry, Entry) -> Bool
    private(set) var values: [Entry] = []

    init(limit: Int, by precedes: @escaping (Entry, Entry) -> Bool) {
        self.limit = limit
        self.precedes = precedes
    }

    mutating func insert(_ entry: Entry) {
        var index = values.count
        while index > 0 && precedes(entry, values[index - 1]) {
            index -= 1
        }
        guard index < limit else { return }
        if values.count == limit {
            values.removeLast()
        }
        values.insert(entry, at: index)
    }
}

func buildBurdenLeaders(entities: [EntitySnapshot], host: HostSnapshot) -> [BurdenLeaderSummary] {
    var leaders: [BurdenLeaderSummary] = []

    if let memoryLeader = entities.max(by: { entityEffectiveMemoryBytes($0) < entityEffectiveMemoryBytes($1) }),
       entityEffectiveMemoryBytes(memoryLeader) > 0
    {
        leaders.append(
            BurdenLeaderSummary(
                id: "memory",
                title: "Memory leader",
                entityId: memoryLeader.entityId,
                entityName: memoryLeader.displayName,
                metricValue: formatBytes(entityEffectiveMemoryBytes(memoryLeader)),
                detail: "Largest charged memory footprint in the current snapshot.",
                severity: operatorHostPressureBand(host)
            )
        )
    }

    if let wakeupLeader = entities.max(by: { $0.metrics.wakeupsPerSecond < $1.metrics.wakeupsPerSecond }),
       wakeupLeader.metrics.wakeupsPerSecond >= 100
    {
        leaders.append(
            BurdenLeaderSummary(
                id: "wakeups",
                title: "Wakeup leader",
                entityId: wakeupLeader.entityId,
                entityName: wakeupLeader.displayName,
                metricValue: formatWakeups(wakeupLeader.metrics.wakeupsPerSecond),
                detail: "Top timer and interrupt churn source right now.",
                severity: operatorWakeupBand(host.wakeupsPerSecond)
            )
        )
    }

    if let diskLeader = entities.max(by: {
        ($0.metrics.diskReadBps + $0.metrics.diskWriteBps) < ($1.metrics.diskReadBps + $1.metrics.diskWriteBps)
    }) {
        let throughput = diskLeader.metrics.diskReadBps + diskLeader.metrics.diskWriteBps
        if throughput > 0 {
            leaders.append(
                BurdenLeaderSummary(
                    id: "disk",
                    title: "Disk leader",
                    entityId: diskLeader.entityId,
                    entityName: diskLeader.displayName,
                    metricValue: formatRate(throughput),
                    detail: "Highest read/write throughput among attributed groups.",
                    severity: throughput >= 50 * 1024 * 1024 ? .warning : .info
                )
            )
        }
    }

    if let networkLeader = entities.max(by: {
        ($0.metrics.networkReceiveBps + $0.metrics.networkSendBps) < ($1.metrics.networkReceiveBps + $1.metrics.networkSendBps)
    }) {
        let throughput = networkLeader.metrics.networkReceiveBps + networkLeader.metrics.networkSendBps
        if throughput > 0 {
            leaders.append(
                BurdenLeaderSummary(
                    id: "network",
                    title: "Network leader",
                    entityId: networkLeader.entityId,
                    entityName: networkLeader.displayName,
                    metricValue: formatRate(throughput),
                    detail: "Largest current network mover among attributed groups.",
                    severity: throughput >= 20 * 1024 * 1024 ? .warning : .info
                )
            )
        }
    }

    return leaders
}

func buildOperatorRecommendations(
    host: HostSnapshot,
    entities: [EntitySnapshot],
    diagnostics: DiagnosticsOverview,
    history: HistoryRangeSummary?,
    runtime: RuntimeLagMetrics
) -> [OperatorRecommendationSummary] {
    var recommendations = OperatorRanking<OperatorRecommendationSummary>(limit: 5) {
        if $0.severity != $1.severity {
            return $0.severity > $1.severity
        }
        return $0.title < $1.title
    }

    let memorySeverity = operatorHostPressureBand(host)
    if memorySeverity != .info {
        recommendations.insert(
            OperatorRecommendationSummary(
                id: "host-memory",
                title: "Reduce memory pressure",
                detail: "Compression and swap are already active. Work the biggest resident groups down first.",
                action: topEntityNames(entities, metric: entityEffectiveMemoryBytes),
                severity: memorySeverity
            )
        )
    }

    let wakeupSeverity = operatorWakeupBand(host.wakeupsPerSecond)
    if wakeupSeverity != .info {
        recommendations.insert(
            OperatorRecommendationSummary(
                id: "host-wakeups",
                title: "Reduce wakeup-heavy workloads",
                detail: "Wakeups are high enough to hurt battery life and foreground responsiveness.",
                action: topEntityNames(entities) { $0.metrics.wakeupsPerSecond },
                severity: wakeupSeverity
            )
        )
    }

    let historySeverity = history.map(operatorHistorySeverity) ?? .info
    if let history, historySeverity != .info {
        recommendations.insert(
            OperatorRecommendationSummary(
                id: "history-store",
                title: "Keep the history store bounded",
                detail: "\(formatBytes(history.storeBytes)) DB, \(formatBytes(history.walBytes)) WAL, \(history.quarantineCount) quarantined rows.",
                action: "Trim retention or let Aetower compact the store before History becomes slow again.",
                severity: historySeverity
            )
        )
    }

    let diagnosticsSeverity = operatorDiagnosticsSeverity(diagnostics)
    if diagnosticsSeverity != .info {
        recommendations.insert(
            OperatorRecommendationSummary(
                id: "diagnostics",
                title: "Reduce diagnostics noise",
                detail: "\(diagnostics.warnCount) warnings and \(diagnostics.errorCount) errors are currently retained.",
                action: "Collapse repeated warnings into counters or health state so the retained stream stays operator-grade.",
                severity: diagnosticsSeverity
            )
        )
    }

    let runtimeSeverity = operatorRuntimeSeverity(runtime)
    if runtimeSeverity != .info {
        recommendations.insert(
            OperatorRecommendationSummary(
                id: "runtime",
                title: "Investigate Aetower self-overhead",
                detail: String(
                    format: "tick %.1f ms · collect %.1f ms · history %.1f ms",
                    runtime.engineTickMillis,
                    runtime.collectMillis,
                    runtime.historyMillis
                ),
                action: "Keep history maintenance and collection work under the current target cadence.",
                severity: runtimeSeverity
            )
        )
    }

    for entity in entities {
        guard let recommendation = entity.recommendations.first else { continue }
        recommendations.insert(
            OperatorRecommendationSummary(
                id: "entity-\(entity.entityId)-\(recommendation.title)",
                title: recommendation.title,
                detail: recommendation.detail,
                action: entity.displayName,
                severity: entity.anomalyDetected ? .warning : .info
            )
        )
    }

    return recommendations.values
}

func capabilityConsequenceText(_ capability: CapabilitySnapshot) -> String {
    switch capability.kind {
    case .accessibility:
        switch capability.state {
        case .granted:
            return "Focused app and window context can be attributed directly."
        case .denied:
            return "Frontmost app and window-title attribution stay degraded."
        case .requested:
            return "Aetower is waiting for macOS to grant Accessibility access."
        case .unknown, .unavailable:
            return "Without Accessibility, active window context and deeper UI attribution remain weaker."
        }
    case .fullDiskAccess:
        switch capability.state {
        case .granted:
            return "Disk-backed inspection and richer local context can work without sandboxed blind spots."
        case .denied:
            return "Some persisted files and local developer context may remain partially opaque."
        case .requested:
            return "Aetower is waiting for Full Disk Access so persisted context can be read consistently."
        case .unknown, .unavailable:
            return "Without Full Disk Access, some repo, browser, and local-state inspection paths stay limited."
        }
    case .appleAutomation:
        switch capability.state {
        case .granted:
            return "Automation-backed app context and richer browser/app detail are available."
        case .denied:
            return "Automation-driven app context will stay unavailable until macOS grants access."
        case .requested:
            return "Aetower is waiting for Apple Automation consent."
        case .unknown, .unavailable:
            return "Without Apple Automation, some app-specific context remains shallow."
        }
    case .chromiumDebug:
        return capability.state == .granted
            ? "Chromium pages and tabs can be attributed directly."
            : "Browser tab and DOM attribution will stay coarse until Chromium debug access is available."
    case .dockerSocket:
        return capability.state == .granted
            ? "Container workloads can be grouped and attributed more precisely."
            : "Container attribution will stay best-effort until the Docker socket is reachable."
    case .privilegedHelper:
        return capability.state == .granted
            ? "Privileged helper metrics are available."
            : "Kernel-adjacent and privileged metrics stay reduced without the helper."
    case .chau7:
        return capability.state == .granted
            ? "AI session grouping and agent-runtime overlays are live."
            : "Agentic development sessions will be grouped heuristically until Chau7 is reachable."
    case .endpointSecurity:
        return capability.state == .granted
            ? "Process lifecycle and short-lived helper lineage are backed by ESF."
            : "Short-lived process lineage and exec/fork/exit attribution will stay weaker without ESF."
    }
}

func capabilityRemediationText(_ capability: CapabilitySnapshot) -> String {
    switch capability.state {
    case .granted:
        return "No action needed."
    case .requested:
        return "Finish the pending macOS prompt, then refresh this capability."
    case .denied:
        return "Grant this permission in macOS Settings, then refresh it here."
    case .unknown:
        return "Request or refresh this capability so Aetower can determine whether richer attribution is available."
    case .unavailable:
        if capability.detail.localizedLowercase.contains("configure") || capability.detail.localizedLowercase.contains("set ") {
            return "Configure the local integration endpoint or helper path, then refresh."
        }
        if capability.detail.localizedLowercase.contains("not found") || capability.detail.localizedLowercase.contains("not detected") {
            return "Install or launch the backing integration, then refresh."
        }
        return "This capability is not available on the current system or configuration."
    }
}

func topEntityNames<T: Comparable>(_ entities: [EntitySnapshot], metric: (EntitySnapshot) -> T) -> String {
    var leaders = OperatorRanking<(value: T, name: String)>(limit: 3) { $0.value > $1.value }
    for entity in entities {
        leaders.insert((metric(entity), entity.displayName))
    }
    if leaders.values.isEmpty {
        return "No dominant group is currently identified."
    }
    return leaders.values.map(\.name).joined(separator: ", ")
}

private func operatorHostPressureBand(_ host: HostSnapshot) -> OperatorSeverity {
    switch hostPressureBand(host) {
    case .severe:
        return .critical
    case .elevated:
        return .warning
    case .nominal:
        return .info
    }
}

private func operatorWakeupBand(_ wakeupsPerSecond: Float) -> OperatorSeverity {
    if wakeupsPerSecond >= 3_000 {
        return .critical
    }
    if wakeupsPerSecond >= 1_500 {
        return .warning
    }
    return .info
}

private func operatorHistorySeverity(_ history: HistoryRangeSummary) -> OperatorSeverity {
    if history.storeBytes >= 1024 * 1024 * 1024
        || history.walBytes >= 128 * 1024 * 1024
        || history.quarantineCount >= 128
    {
        return .critical
    }
    if history.storeBytes >= 512 * 1024 * 1024
        || history.walBytes >= 32 * 1024 * 1024
        || history.quarantineCount >= 64
    {
        return .warning
    }
    return .info
}

private func operatorDiagnosticsSeverity(_ diagnostics: DiagnosticsOverview) -> OperatorSeverity {
    if diagnostics.errorCount > 0 {
        if let lastErrorMillis = diagnostics.lastErrorMillis,
           Date().timeIntervalSince1970 * 1000 - Double(lastErrorMillis) > 30 * 60 * 1000
        {
            return .warning
        }
        return .critical
    }
    if diagnostics.warnCount >= 100 {
        return .warning
    }
    return .info
}

private func operatorRuntimeSeverity(_ runtime: RuntimeLagMetrics) -> OperatorSeverity {
    if runtime.engineTickMillis >= 100
        || runtime.snapshotToRenderMillis >= 120
        || runtime.staleMcpHelperCount > 0
    {
        return .critical
    }
    if runtime.engineTickMillis >= 40
        || runtime.snapshotToRenderMillis >= 60
        || runtime.mcpHelperCount >= 4
    {
        return .warning
    }
    return .info
}

// operatorFormatBytes/Rate/Wakeups removed — use the shared
// formatBytes/formatRate/formatWakeups from MonitorFormatters.swift
// which cache the ByteCountFormatter instead of allocating per call.
