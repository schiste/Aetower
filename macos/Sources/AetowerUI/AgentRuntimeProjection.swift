import AetowerBridge
import Foundation

private func addingResidentMemory(of entity: EntitySnapshot, to bytes: UInt64) -> UInt64 {
    let (total, overflow) = bytes.addingReportingOverflow(entity.metrics.memoryResidentBytes)
    return overflow ? .max : total
}

struct AgentRuntimeKey: Hashable {
    let provider: String
    let workspace: String?

    var id: String { "\(provider)|\(workspace ?? "-")" }
}

struct AgentRuntimeGroup: Identifiable {
    let key: AgentRuntimeKey
    var id: String { key.id }
    private(set) var agents: [EntitySnapshot] = []
    private(set) var totalCpuPercent: Float = 0
    private(set) var totalMemoryBytes: UInt64 = 0
    private(set) var totalEnergyNjPerS: Double = 0
    private(set) var totalCostUsd: Float = 0
    private(set) var approvalCount = 0
    private(set) var delegatingCount = 0

    /// Members arrive ranked by friction, energy, CPU and name. Append in
    /// that order and keep first appearance as the tiebreaker between groups.
    static func grouped(_ rankedAgents: [EntitySnapshot]) -> [Self] {
        var groups: [Self] = []
        var positions: [String: Int] = [:]
        for agent in rankedAgents {
            let key = AgentRuntimeKey(
                provider: agentProviderLabel(for: agent) ?? "Unknown Provider",
                workspace: agentProjectContext(for: agent)
            )
            let id = key.id
            let position = positions[id] ?? groups.count
            if position == groups.count {
                positions[id] = position
                groups.append(Self(key: key))
            }
            groups[position].include(agent)
        }
        groups.sort {
            if $0.totalEnergyNjPerS != $1.totalEnergyNjPerS {
                return $0.totalEnergyNjPerS > $1.totalEnergyNjPerS
            }
            if $0.totalCpuPercent != $1.totalCpuPercent {
                return $0.totalCpuPercent > $1.totalCpuPercent
            }
            return $0.key.provider.localizedCaseInsensitiveCompare($1.key.provider) == .orderedAscending
        }
        return groups
    }

    private mutating func include(_ agent: EntitySnapshot) {
        agents.append(agent)
        totalCpuPercent += agent.metrics.cpuPercent
        totalMemoryBytes = addingResidentMemory(of: agent, to: totalMemoryBytes)
        totalEnergyNjPerS += agent.metrics.energyNjPerS
        totalCostUsd += agent.agentCost?.costUsd ?? 0
        if agent.badges.contains("approval-needed") { approvalCount += 1 }
        if agent.badges.contains("delegating") { delegatingCount += 1 }
    }
}

struct AgentGroupTrend: Identifiable {
    let key: AgentRuntimeKey
    var id: String { key.id }
    let latestCpuPercent: Double
    let latestMemoryBytes: UInt64
    let cpuSamples: [Double]
    let memorySamples: [Double]
}

/// Retain only per-group totals for one owner's current history window.
/// Live rankings may change independently of the persisted samples.
@MainActor
final class AgentRuntimeHistory {
    private struct Sample {
        var cpu = 0.0
        var memory: UInt64 = 0

        mutating func include(_ entity: EntitySnapshot) {
            cpu += Double(entity.metrics.cpuPercent)
            memory = addingResidentMemory(of: entity, to: memory)
        }
    }

    private weak var owner: AnyObject?
    private var revision: UInt64?
    private var samples: [[AgentRuntimeKey: Sample]]?
    private var visibleKeys: [AgentRuntimeKey] = []
    private var visibleTrends: [AgentGroupTrend] = []

    func trends(
        owner: AnyObject,
        revision: UInt64,
        groups: [AgentRuntimeGroup],
        history: () -> [SystemSnapshot]
    ) -> [AgentGroupTrend] {
        if self.owner !== owner || self.revision != revision {
            self.owner = owner
            self.revision = revision
            samples = nil
            visibleKeys = []
            visibleTrends = []
        }
        guard !groups.isEmpty else { return [] }
        let keys = groups.prefix(4).map(\.key)
        guard keys != visibleKeys else { return visibleTrends }

        // History is already chronological. Keep one slot even for snapshots
        // with no matching agents so all charts share the same time axis.
        let window = samples ?? history().suffix(24).map { snapshot in
            var totals: [AgentRuntimeKey: Sample] = [:]
            for entity in snapshot.entities where entity.entityKind == .aiAgent {
                // Only live groups substitute the "Unknown Provider" label.
                guard let provider = agentProviderLabel(for: entity) else { continue }
                let key = AgentRuntimeKey(provider: provider, workspace: agentProjectContext(for: entity))
                totals[key, default: Sample()].include(entity)
            }
            return totals
        }
        samples = window
        visibleKeys = keys
        visibleTrends = keys.compactMap { key in
            let points = window.map { $0[key] ?? Sample() }
            guard let latest = points.last,
                  points.contains(where: { $0.cpu != 0 || $0.memory != 0 }) else { return nil }
            return AgentGroupTrend(
                key: key,
                latestCpuPercent: latest.cpu,
                latestMemoryBytes: latest.memory,
                cpuSamples: points.map(\.cpu),
                memorySamples: points.map { Double($0.memory) }
            )
        }
        return visibleTrends
    }
}
