import Foundation
import SwiftUI
import AetowerBridge

enum MonitorRowTrendDirection: Equatable {
    case up
    case down
    case flat

    var symbol: String {
        switch self {
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .flat: return "minus"
        }
    }

    var color: Color {
        switch self {
        case .up: return .red
        case .down: return .green
        case .flat: return .secondary
        }
    }
}

enum MonitorRowReputationTone: Equatable {
    case error
    case warning
    case success

    var color: Color {
        switch self {
        case .error: return AetowerDesign.Status.error
        case .warning: return AetowerDesign.Status.warning
        case .success: return AetowerDesign.Status.success
        }
    }
}

struct MonitorEntityRowModel: Identifiable, Equatable {
    let id: String
    let entity: EntitySnapshot
    let origin: ProcessOriginSummary
    let iconName: String
    let displayName: String
    let cpuText: String
    let memoryText: String
    let wakeupsText: String
    let processCountText: String
    let frictionText: String
    let frictionScore: Float
    let trendDirection: MonitorRowTrendDirection
    let isNewlyLaunched: Bool
    let isForeground: Bool
    let anomalyDetected: Bool
    let remoteHostCount: Int
    let remoteHostsHelp: String?
    let reputationLabel: String?
    let reputationTone: MonitorRowReputationTone?
    let helpText: String

    init(entity: EntitySnapshot, origin: ProcessOriginSummary, nowMillis: UInt64) {
        self.id = entity.entityId
        self.entity = entity
        self.origin = origin
        self.iconName = Self.iconName(for: entity.entityKind)
        self.displayName = entity.displayName
        self.cpuText = String(format: "%.1f%%", entity.metrics.cpuPercent)
        self.memoryText = formatBytes(entityEffectiveMemoryBytes(entity))
        self.wakeupsText = formatWakeups(entity.metrics.wakeupsPerSecond)
        self.processCountText = "\(visibleProcessComponentCount(entity))"
        self.frictionText = String(format: "%.1f", entity.friction.totalScore)
        self.frictionScore = entity.friction.totalScore
        self.trendDirection = Self.trendDirection(for: entity.trend.friction)
        self.isNewlyLaunched = Self.isNewlyLaunched(entity: entity, nowMillis: nowMillis)
        self.isForeground = entity.metrics.isForeground
        self.anomalyDetected = entity.anomalyDetected

        let remoteHosts = Self.distinctRemoteHosts(for: entity)
        self.remoteHostCount = remoteHosts.count
        self.remoteHostsHelp = remoteHosts.isEmpty
            ? nil
            : "Talking to \(remoteHosts.prefix(5).joined(separator: ", "))"

        let reputation = Self.reputationChip(for: entity)
        self.reputationLabel = reputation?.label
        self.reputationTone = reputation?.tone
        self.helpText = Self.helpText(for: entity, origin: origin)
    }

    private static func isNewlyLaunched(entity: EntitySnapshot, nowMillis: UInt64) -> Bool {
        let start = entity.newestProcessStartMillis
        guard start > 0 else { return false }
        return nowMillis >= start && nowMillis - start <= 30_000
    }

    private static func distinctRemoteHosts(for entity: EntitySnapshot) -> [String] {
        var seen = Set<String>()
        var hosts: [String] = []
        for connection in entity.networkConnections {
            guard let remote = connection.remote else { continue }
            let host = String(remote.split(separator: ":").first ?? Substring(remote))
            if host.isEmpty || host == "*" { continue }
            if seen.insert(host).inserted { hosts.append(host) }
        }
        return hosts
    }

    private static func reputationChip(
        for entity: EntitySnapshot
    ) -> (label: String, tone: MonitorRowReputationTone)? {
        guard let reputation = entity.binaryReputation else { return nil }
        let detections = reputation.malicious + reputation.suspicious
        switch reputation.verdict {
        case .malicious:
            return ("VT \(detections)/\(reputation.totalEngines)", .error)
        case .suspicious:
            return ("VT \(detections)/\(reputation.totalEngines)", .warning)
        case .clean:
            return ("VT clean", .success)
        case .unknown:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func helpText(for entity: EntitySnapshot, origin: ProcessOriginSummary) -> String {
        let entityUser = entity.components
            .lazy
            .compactMap(\.user)
            .first(where: { !$0.isEmpty }) ?? ""
        let entityParent = entity.components.first?.parentSummary ?? ""

        return [
            entityUser.isEmpty ? nil : "User: \(entityUser)",
            entityParent.isEmpty ? nil : "Parent: \(entityParent)",
            "Processes: \(visibleProcessComponentCount(entity))",
            "Wakeups: \(formatWakeups(entity.metrics.wakeupsPerSecond))",
            entity.recentChangeSummary,
            origin.subtitle,
            entity.launcherSummary.map { "Launch lineage: \($0)" },
            entity.attributionNotes.first,
        ]
        .compactMap { $0 }
        .joined(separator: "\n")
    }

    private static func trendDirection(for samples: [Float]) -> MonitorRowTrendDirection {
        guard samples.count >= 3 else { return .flat }
        let recent = samples.suffix(3)
        let delta = (recent.last ?? 0) - (recent.first ?? 0)
        if delta > 2 { return .up }
        if delta < -2 { return .down }
        return .flat
    }

    static func iconName(for kind: EntityKind) -> String {
        switch kind {
        case .app: return "app.fill"
        case .browser: return "globe"
        case .daemon: return "gearshape.2.fill"
        case .terminalSession: return "terminal.fill"
        case .aiAgent: return "cpu.fill"
        case .service: return "server.rack"
        case .unknown: return "questionmark.circle"
        }
    }
}

struct MonitorGroupRowModel: Identifiable, Equatable {
    let id: String
    let group: EntityGroup
    let origin: ProcessOriginSummary
    let iconName: String
    let displayName: String
    let memberOverflowText: String?
    let burdenLeaderText: String?
    let burdenLeaderHelpText: String?
    let burdenLeaderSeverity: OperatorSeverity?
    let cpuText: String
    let memoryText: String
    let wakeupsText: String
    let processCountText: String
    let frictionText: String
    let frictionScore: Float
    let helpText: String

    init(group: EntityGroup, origin: ProcessOriginSummary, burdenLeaders: [BurdenLeaderSummary] = []) {
        let leaderAnnotation = Self.burdenLeaderAnnotation(for: burdenLeaders)
        self.id = group.id
        self.group = group
        self.origin = origin
        self.iconName = MonitorEntityRowModel.iconName(for: group.root.entityKind)
        self.displayName = group.root.displayName
        self.memberOverflowText = group.members.count > 1 ? "+\(group.members.count - 1)" : nil
        self.burdenLeaderText = leaderAnnotation.text
        self.burdenLeaderHelpText = leaderAnnotation.helpText
        self.burdenLeaderSeverity = leaderAnnotation.severity
        self.cpuText = String(format: "%.1f%%", group.cpuPercent)
        self.memoryText = formatBytes(group.memoryBytes)
        self.wakeupsText = formatWakeups(group.wakeupsPerSecond)
        self.processCountText = "\(group.processCount)"
        self.frictionText = String(format: "%.1f", group.frictionScore)
        self.frictionScore = group.frictionScore
        self.helpText = Self.helpText(for: group, origin: origin)
    }

    private static func burdenLeaderAnnotation(
        for burdenLeaders: [BurdenLeaderSummary]
    ) -> (text: String?, helpText: String?, severity: OperatorSeverity?) {
        var seen = Set<String>()
        let uniqueLeaders = burdenLeaders.filter { leader in
            seen.insert(leader.id).inserted
        }
        guard !uniqueLeaders.isEmpty else {
            return (nil, nil, nil)
        }

        let sorted = uniqueLeaders.sorted {
            if $0.severity != $1.severity {
                return $0.severity > $1.severity
            }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        let severity = sorted.map(\.severity).max()
        let text: String
        if let leader = sorted.first, sorted.count == 1 {
            text = "\(leader.title.replacingOccurrences(of: " leader", with: "")): \(leader.metricValue)"
        } else {
            text = "\(sorted.count) leaders"
        }
        let helpText = sorted.map { leader in
            "\(leader.title): \(leader.entityName) \(leader.metricValue). \(leader.detail)"
        }.joined(separator: "\n")
        return (text, helpText, severity)
    }

    private static func helpText(for group: EntityGroup, origin: ProcessOriginSummary) -> String {
        let names = group.members.prefix(6).map(\.displayName).joined(separator: ", ")
        let user = group.userSummary.isEmpty ? "" : " · user \(group.userSummary)"
        let metrics = "\(formatWakeups(group.wakeupsPerSecond)) · \(formatRate(group.diskBps)) disk · \(formatRate(group.networkBps)) network · \(origin.subtitle)\(user)"
        let aggregate = "Aggregate burden: \(String(format: "%.1f", group.frictionScore))"
        if group.members.count > 6 {
            return "\(aggregate)\nCollapsed entities: \(names), +\(group.members.count - 6) more · \(group.processCount) grouped processes · \(metrics)"
        }
        if group.members.count > 1 {
            return "\(aggregate)\nCollapsed entities: \(names) · \(group.processCount) grouped processes · \(metrics)"
        }
        return "\(aggregate)\nEntity footprint: \(group.processCount) grouped processes · \(metrics)"
    }
}

struct MonitorProcessRowModel: Identifiable, Equatable {
    let id: String
    let ownerEntityID: String
    let owner: EntitySnapshot
    let commandLine: String?
    let pid: UInt32
    let startTimeMillis: UInt64
    let displayName: String
    let subtitle: String
    let cpuText: String
    let memoryText: String
    let threadsText: String
    let pidText: String
    let frictionScore: Float
    let helpText: String

    init(reference: MonitorProcessComponentRef) {
        self.id = reference.id
        self.ownerEntityID = reference.owner.entityId
        self.owner = reference.owner
        self.commandLine = reference.commandLine
        self.pid = reference.pid
        self.startTimeMillis = reference.startTimeMillis
        self.displayName = reference.title.isEmpty
            ? reference.owner.displayName
            : reference.title
        self.subtitle = Self.subtitle(for: reference)
        self.cpuText = String(format: "%.1f%%", reference.cpuPercent)
        self.memoryText = formatBytes(
            max(reference.memoryPhysicalFootprintBytes, reference.memoryBytes)
        )
        self.threadsText = "\(reference.threadCount) th"
        self.pidText = processPIDLabel(reference.pid)
        self.frictionScore = reference.owner.friction.totalScore
        self.helpText = Self.helpText(for: reference)
    }

    private static func subtitle(for reference: MonitorProcessComponentRef) -> String {
        if let cwd = reference.cwd, !cwd.isEmpty {
            return "\(reference.owner.displayName) · \(cwd)"
        }
        if let user = reference.user, !user.isEmpty {
            return "\(reference.owner.displayName) · \(user)"
        }
        return reference.owner.displayName
    }

    private static func helpText(for reference: MonitorProcessComponentRef) -> String {
        return [
            "Owner: \(reference.owner.displayName)",
            processPIDLabel(reference.pid),
            reference.parentPid.map { "Parent \(processPIDLabel($0))" },
            reference.user.map { "User: \($0)" },
            reference.cwd.map { "CWD: \($0)" },
            reference.commandLine.map { "Command: \($0)" },
            "Lineage: \(reference.source) · \(Int((reference.confidence * 100).rounded()))% confidence",
        ]
        .compactMap { $0 }
        .joined(separator: "\n")
    }
}

struct MonitorEntitySections {
    let filteredEntities: [EntitySnapshot]
    let groupingEntities: [EntitySnapshot]
    let burdenLeaderRows: [MonitorEntityRowModel]
    let burdenLeaderEntityIDs: Set<String>
    let burdenLeaderSummariesByEntityID: [String: [BurdenLeaderSummary]]
    let allProcessRows: [MonitorEntityRowModel]
    let flatVisibleEntityIDs: [String]
    let burdenLeaderProcessCount: Int
    let flatVisibleProcessCount: Int
    let rowBuildDurationMillis: Double

    static let empty = MonitorEntitySections(
        filteredEntities: [],
        groupingEntities: [],
        burdenLeaderRows: [],
        burdenLeaderEntityIDs: [],
        burdenLeaderSummariesByEntityID: [:],
        allProcessRows: [],
        flatVisibleEntityIDs: [],
        burdenLeaderProcessCount: 0,
        flatVisibleProcessCount: 0,
        rowBuildDurationMillis: 0
    )
}

struct MonitorGroupRowSection {
    let rows: [MonitorGroupRowModel]
    let rowBuildDurationMillis: Double

    static let empty = MonitorGroupRowSection(rows: [], rowBuildDurationMillis: 0)
}

@MainActor
final class MonitorEntitySectionCacheStore: ObservableObject {
    private var key: MonitorSectionCacheKey?
    private var sections = MonitorEntitySections.empty

    func sections(
        for key: MonitorSectionCacheKey,
        entities: [EntitySnapshot],
        host: HostSnapshot,
        originCache: ProcessOriginSnapshotCache,
        advancedFilterEntityIds: Set<String>?
    ) -> MonitorEntitySections {
        if self.key == key {
            return sections
        }

        let buildStartedAt = CFAbsoluteTimeGetCurrent()
        let advancedFilteredEntities: [EntitySnapshot]
        if let advancedFilterEntityIds {
            advancedFilteredEntities = entities.filter {
                advancedFilterEntityIds.contains($0.entityId)
            }
        } else {
            advancedFilteredEntities = entities
        }

        let originFilteredEntities: [EntitySnapshot]
        if key.originFilter == .all {
            originFilteredEntities = advancedFilteredEntities
        } else {
            originFilteredEntities = advancedFilteredEntities.filter {
                originCache.summary(for: $0).matches(key.originFilter)
            }
        }

        let filteredEntities = filterEntities(
            originFilteredEntities,
            query: key.query,
            originCache: originCache
        ).sorted {
            compareEntities($0, $1, by: key.sortKey)
        }
        let eligibleByID = Dictionary(
            uniqueKeysWithValues: filteredEntities.map { ($0.entityId, $0) }
        )
        var seenLeaderIDs = Set<String>()
        let burdenLeaderSummaries = buildBurdenLeaders(entities: originFilteredEntities, host: host)
        let burdenLeaderEntities = burdenLeaderSummaries
            .map(\.entityId)
            .filter { seenLeaderIDs.insert($0).inserted }
            .compactMap { eligibleByID[$0] }
        let burdenLeaderEntityIDs = Set(burdenLeaderEntities.map(\.entityId))
        let burdenLeaderSummariesByEntityID = Dictionary(grouping: burdenLeaderSummaries, by: \.entityId)
        let allProcessEntities = filteredEntities.filter {
            !burdenLeaderEntityIDs.contains($0.entityId)
        }
        let burdenLeaderProcessCount = burdenLeaderEntities.reduce(0) { total, entity in
            total + visibleProcessComponentCount(entity)
        }
        let flatVisibleProcessCount = burdenLeaderProcessCount + allProcessEntities.reduce(0) { total, entity in
            total + visibleProcessComponentCount(entity)
        }
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let burdenLeaderRows = burdenLeaderEntities.map {
            MonitorEntityRowModel(entity: $0, origin: originCache.summary(for: $0), nowMillis: nowMillis)
        }
        let allProcessRows = allProcessEntities.map {
            MonitorEntityRowModel(entity: $0, origin: originCache.summary(for: $0), nowMillis: nowMillis)
        }

        let refreshed = MonitorEntitySections(
            filteredEntities: filteredEntities,
            groupingEntities: originFilteredEntities,
            burdenLeaderRows: burdenLeaderRows,
            burdenLeaderEntityIDs: burdenLeaderEntityIDs,
            burdenLeaderSummariesByEntityID: burdenLeaderSummariesByEntityID,
            allProcessRows: allProcessRows,
            flatVisibleEntityIDs: burdenLeaderEntities.map(\.entityId)
                + allProcessEntities.map(\.entityId),
            burdenLeaderProcessCount: burdenLeaderProcessCount,
            flatVisibleProcessCount: flatVisibleProcessCount,
            rowBuildDurationMillis: (CFAbsoluteTimeGetCurrent() - buildStartedAt) * 1000.0
        )
        self.key = key
        sections = refreshed
        return refreshed
    }
}

@MainActor
final class MonitorGroupRowCacheStore: ObservableObject {
    private var key: MonitorGroupRowCacheKey?
    private var section = MonitorGroupRowSection.empty

    func section(
        for key: MonitorGroupRowCacheKey,
        groups: [EntityGroup],
        originCache: ProcessOriginSnapshotCache,
        burdenLeaderSummariesByEntityID: [String: [BurdenLeaderSummary]]
    ) -> MonitorGroupRowSection {
        if self.key == key {
            return section
        }

        let buildStartedAt = CFAbsoluteTimeGetCurrent()
        let refreshed = groups.map { group in
            let summaries = group.members.flatMap { member in
                burdenLeaderSummariesByEntityID[member.entityId] ?? []
            }
            return MonitorGroupRowModel(
                group: group,
                origin: originCache.summary(for: group.members),
                burdenLeaders: summaries
            )
        }
        self.key = key
        section = MonitorGroupRowSection(
            rows: refreshed,
            rowBuildDurationMillis: (CFAbsoluteTimeGetCurrent() - buildStartedAt) * 1000.0
        )
        return section
    }
}
