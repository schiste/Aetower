import AetowerBridge
import XCTest
@testable import AetowerUI

@MainActor
final class AgentRuntimeProjectionTests: XCTestCase {
    private func agent(
        _ index: Int,
        provider: String? = "codex",
        workspace: String? = nil,
        cpu: Float = 0,
        memory: UInt64 = 0,
        energy: Double = 0
    ) -> EntitySnapshot {
        var entity = operatorFixtureEntity(index)
        entity.entityKind = .aiAgent
        entity.badges = provider.map { [$0] } ?? []
        entity.metrics.cpuPercent = cpu
        entity.metrics.memoryResidentBytes = memory
        entity.metrics.energyNjPerS = energy
        if let workspace {
            entity.components = [ComponentSnapshot(
                kind: .process, title: "", detail: "", adapterContext: nil, provenance: nil,
                processId: nil, startTimeMillis: 0, executablePath: nil, commandLine: nil,
                parentSummary: nil, launchedBy: nil, cpuPercent: 0, memoryBytes: 0,
                memoryPhysicalFootprintBytes: 0, cwd: workspace, user: nil, threadCount: 0
            )]
        }
        return entity
    }

    private func snapshot(_ entities: [EntitySnapshot], time: UInt64 = 0) -> SystemSnapshot {
        var snapshot = AppState.emptySnapshot()
        snapshot.entities = entities
        snapshot.capturedAtMillis = time
        return snapshot
    }

    func testMembersRetainRankAndTiedGroupsRetainFirstAppearance() async throws {
        var first = agent(1, workspace: "/z", cpu: 3, memory: 7, energy: 7)
        first.badges += ["approval-needed", "delegating"]
        first.agentCost = AgentCostSummary(
            totalInputTokens: 0, totalOutputTokens: 0, costUsd: 1.25, totalRuns: 1, sessionEnergyNj: 0
        )
        let groups = AgentRuntimeGroup.grouped([
            first,
            agent(2, workspace: "/a", cpu: 5, energy: 10),
            agent(3, workspace: "/z", cpu: 2, memory: 9, energy: 3),
            agent(4, provider: "claude", cpu: 5, energy: 10),
            agent(5, provider: "ollama", energy: 20)
        ])
        XCTAssertEqual(groups.map(\.id), ["Ollama|-", "Claude|-", "Codex|/z", "Codex|/a"])
        let group = try XCTUnwrap(groups.first { $0.key.workspace == "/z" })
        XCTAssertEqual(group.agents.map(\.entityId), ["1", "3"])
        XCTAssertEqual(group.totalCpuPercent, 5)
        XCTAssertEqual(group.totalEnergyNjPerS, 10)
        XCTAssertEqual(group.totalMemoryBytes, 16)
        XCTAssertEqual(group.totalCostUsd, 1.25)
        XCTAssertEqual(group.approvalCount, 1)
        XCTAssertEqual(group.delegatingCount, 1)
    }

    func testLast24KeepChronologicalSlotsIncludingTiesAndLatestMissingGroup() async throws {
        let cache = AgentRuntimeHistory()
        let groups = AgentRuntimeGroup.grouped([agent(0)])
        var history: [SystemSnapshot] = []
        for index in 0..<25 {
            let entities = [
                agent(0, cpu: Float(index), memory: UInt64(index)),
                agent(1, cpu: 0.25, memory: 1),
                agent(2, workspace: "/other", cpu: 100, memory: 100),
                operatorFixtureEntity(999)
            ]
            history.append(snapshot(entities, time: UInt64(index / 2)))
        }
        history.append(snapshot([], time: 12))
        let rows = cache.trends(owner: self, revision: 1, groups: groups) { history }
        let trend = try XCTUnwrap(rows.first)
        XCTAssertEqual(trend.cpuSamples, (2...24).map { Double($0) + 0.25 } + [0])
        XCTAssertEqual(trend.memorySamples, (2...24).map { Double($0 + 1) } + [0])
        XCTAssertEqual(trend.latestCpuPercent, 0)
        XCTAssertEqual(trend.latestMemoryBytes, 0)
    }

    func testNilProviderDoesNotMatchLiteralUnknownOrWrongWorkspace() async throws {
        let cache = AgentRuntimeHistory()
        let groups = AgentRuntimeGroup.grouped([agent(0, provider: nil)])
        let missing = agent(1, provider: nil, cpu: 9, memory: 9)
        let literal = agent(2, provider: "unknown-provider", cpu: 2, memory: 4)
        let differentWorkspace = agent(3, provider: "unknown-provider", workspace: "-", memory: 100)
        var ordinary = literal
        ordinary.entityKind = .app
        let rows = cache.trends(owner: self, revision: 1, groups: groups) {
            [snapshot([missing]), snapshot([missing, literal, differentWorkspace, ordinary])]
        }
        let trend = try XCTUnwrap(rows.first)
        XCTAssertEqual(trend.cpuSamples, [0, 2])
        XCTAssertEqual(trend.memorySamples, [0, 4])
        XCTAssertEqual(trend.latestMemoryBytes, 4)
    }

    func testOneHistoryReadPerOwnerAndRevisionAcrossRenderAndRankingChanges() async {
        let cache = AgentRuntimeHistory()
        let agents = (0..<5).map { agent($0, workspace: "/\($0)") }
        let groups = AgentRuntimeGroup.grouped(agents)
        let promoted = AgentRuntimeGroup.grouped([agents[4]])
        var reads = 0
        func load() -> [SystemSnapshot] {
            reads += 1
            return [snapshot([agents[0], agent(4, workspace: "/4", memory: UInt64(reads))])]
        }
        XCTAssertTrue(cache.trends(owner: self, revision: 7, groups: [], history: load).isEmpty)
        XCTAssertEqual(reads, 0)
        for _ in 0..<100 {
            // The all-zero first group and the absent next three are omitted.
            // The nonzero fifth group cannot fill a slot until it is promoted.
            XCTAssertTrue(cache.trends(owner: self, revision: 7, groups: groups, history: load).isEmpty)
            let rows = cache.trends(owner: self, revision: 7, groups: promoted, history: load)
            XCTAssertEqual(rows.first?.latestMemoryBytes, 1)
        }
        XCTAssertEqual(reads, 1)
        let changed = cache.trends(owner: self, revision: 8, groups: promoted, history: load)
        XCTAssertEqual(changed.first?.latestMemoryBytes, 2)
        let other = NSObject()
        let replaced = cache.trends(owner: other, revision: 8, groups: promoted, history: load)
        XCTAssertEqual(replaced.first?.latestMemoryBytes, 3)
        XCTAssertEqual(reads, 3)
        XCTAssertTrue(cache.trends(owner: other, revision: 9, groups: promoted) { [] }.isEmpty)
    }

    func testResidentBytesClampOnOverflow() async {
        let agents = [agent(1, memory: .max), agent(2, memory: 1)]
        let groups = AgentRuntimeGroup.grouped(agents)
        let rows = AgentRuntimeHistory().trends(owner: self, revision: 0, groups: groups) {
            [snapshot(agents)]
        }
        XCTAssertEqual(groups.first?.totalMemoryBytes, UInt64.max)
        XCTAssertEqual(rows.first?.latestMemoryBytes, UInt64.max)
    }
}
