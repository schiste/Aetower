import AetowerBridge
import XCTest
@testable import AetowerUI

@MainActor
final class TimelineHistoryTests: XCTestCase {
    private func snapshot(_ time: UInt64, _ pid: UInt32, name: String = "test") -> SystemSnapshot {
        var snapshot = AppState.emptySnapshot()
        snapshot.capturedAtMillis = time
        let process = ComponentSnapshot(
            kind: .process, title: name, detail: "", adapterContext: nil, provenance: nil,
            processId: pid, startTimeMillis: 10, executablePath: nil, commandLine: nil,
            parentSummary: nil, launchedBy: nil, cpuPercent: 3, memoryBytes: time,
            memoryPhysicalFootprintBytes: 0, cwd: nil, user: "user", threadCount: 1
        )
        snapshot.entities = [EntitySnapshot(
            entityId: name, displayName: "Example", primaryProvenance: nil, launcherSummary: nil,
            attributionNotes: [], bundleId: nil, executablePath: nil, oldestProcessStartMillis: 0,
            newestProcessStartMillis: 0, entityKind: .app,
            metrics: AggregateMetrics(
                cpuPercent: 0, memoryResidentBytes: 0, memoryPhysicalFootprintBytes: 0,
                diskReadBps: 0, diskWriteBps: 0, networkReceiveBps: 0, networkSendBps: 0,
                wakeupsPerSecond: 0, energyNjPerS: 0, estimatedGpuPercent: 0,
                processCount: 1, threadCount: 1, isForeground: false
            ),
            friction: FrictionBreakdown(
                totalScore: 0, cpuScore: 0, memoryScore: 0, diskScore: 0, networkScore: 0,
                wakeupsScore: 0, pressureScore: 0, foregroundBonus: 0, energyImpactScore: 0,
                reasons: [], contributors: []
            ),
            components: [process], processLineage: [],
            trend: MetricTrend(
                friction: [], cpuPercent: [], memoryResidentBytes: [], diskActivityBps: [],
                networkActivityBps: [], wakeupsPerSecond: []
            ),
            badges: [], activeWindowTitle: nil, recentChangeSummary: nil, anomalyDetected: false,
            thermalContribution: nil, groupingSuggestion: nil, agentCost: nil, sessionMarkers: [],
            recommendations: [], networkConnections: [], signingClassification: "unknown",
            isAdhoc: false, binaryReputation: nil, appVersion: nil
        )]
        return snapshot
    }

    private func read(_ rows: [SystemSnapshot], alive: Set<UInt32> = []) -> (
        processes: [FinishedProcessModel], limits: [UInt32], cursors: [UInt64?]
    ) {
        var limits: [UInt32] = []
        var cursors: [UInt64?] = []
        func eligible(_ before: UInt64?) -> [SystemSnapshot] {
            guard let before else { return rows }
            return rows.filter { $0.capturedAtMillis < before }
        }
        let result = TimelineHistory.collect(alivePIDs: alive, loadPage: { before, limit in
            limits.append(limit)
            cursors.append(before)
            let page = eligible(before).suffix(Int(limit))
            return HistoryPageLoadResult(snapshots: Array(page), errorMessage: nil)
        }, countRows: { UInt64(eligible($0).count) })
        return (result, limits, cursors)
    }

    func testStopsAfterFirstPageWith25DistinctFinishedPIDs() async {
        let rows = (1...250).map { snapshot(UInt64($0), UInt32($0)) }
        let result = read(rows, alive: [250, 247])
        XCTAssertEqual(result.limits, [32])
        XCTAssertEqual(result.processes.map(\.pid), [249, 248] + Array((224...246).reversed()))
    }

    func testLatestMetricsAndPIDFilteringAcrossPages() async throws {
        var adapter = snapshot(44, 9)
        adapter.entities[0].components[0].kind = .adapterContext
        var missing = snapshot(43, 8)
        missing.entities[0].components[0].processId = nil
        let live = (5...42).map { snapshot(UInt64($0), 2) }
        let rows = [snapshot(1, 1), snapshot(2, 3), snapshot(4, 1, name: "latest")] + live
        let result = read(rows + [missing, adapter], alive: [2])
        XCTAssertEqual(result.cursors, [nil, 14])
        XCTAssertEqual(result.processes.map(\.pid), [1, 3])
        let latest = try XCTUnwrap(result.processes.first)
        XCTAssertEqual(latest.lastSeenMillis, 4)
        XCTAssertEqual(latest.lastMemoryBytes, 4)
        XCTAssertEqual(latest.name, "latest")
        XCTAssertEqual(latest.entityName, "Example")
        XCTAssertEqual(latest.user, "user")
        XCTAssertEqual(latest.lastCpuPercent, 3)
        XCTAssertEqual(latest.startTimeMillis, 10)
    }

    func testSplitTimestampKeepsFirstObservationAndAllTiedPIDs() async {
        let tied = [snapshot(1, 1, name: "first"), snapshot(1, 2), snapshot(1, 1, name: "later")]
        let newer = (2...32).map { snapshot(UInt64($0), 3) }
        let result = read(tied + newer)
        XCTAssertEqual(result.cursors, [nil, 2])
        XCTAssertEqual(result.processes.map(\.pid), [3, 1, 2])
        XCTAssertEqual(result.processes.first { $0.pid == 1 }?.name, "first")
    }

    func testAllTiedPageExpandsWithoutMovingExclusiveCursor() async {
        let rows = [snapshot(0, 1)] + Array(repeating: snapshot(0, 2), count: 32)
        let result = read(rows)
        XCTAssertEqual(result.limits, [32, 64])
        XCTAssertEqual(result.cursors, [nil, nil])
        XCTAssertEqual(result.processes.map(\.pid), [1, 2])
        let overflow = read([snapshot(0, 1)] + Array(repeating: snapshot(0, 2), count: 500))
        XCTAssertEqual(overflow.limits, [32, 64, 128, 256, 500])
        XCTAssertEqual(overflow.processes.map(\.pid), [2])
    }

    func testPreservesNewest500RowRangeAndShrinksLastRequest() async {
        let rows = (1...501).map { snapshot(UInt64($0), $0 == 1 ? 1 : 2) }
        let result = read(rows)
        XCTAssertEqual(result.processes.map(\.pid), [2])
        XCTAssertEqual(result.limits.last, 4)
        XCTAssertEqual(result.processes.first?.lastSeenMillis, 501)
    }

    func testShortDecodedPageCanStillHaveOlderRows() async {
        var limits: [UInt32] = []
        let result = TimelineHistory.collect(alivePIDs: [], loadPage: { _, limit in
            limits.append(limit)
            let decoded = limit == 32 ? [self.snapshot(2, 2)] : [self.snapshot(1, 1), self.snapshot(2, 2)]
            return HistoryPageLoadResult(snapshots: decoded, errorMessage: nil)
        }, countRows: { _ in 2 })
        XCTAssertEqual(limits, [32, 500])
        XCTAssertEqual(result.map(\.pid), [2, 1])
    }

    func testFailureOrNonProgressDoesNotPublishPartialResults() async {
        for error in [nil, "unavailable"] {
            var requests = 0
            let rows = (1...32).map { snapshot(UInt64($0), 1) }
            let result = TimelineHistory.collect(alivePIDs: [], loadPage: { _, _ in
                requests += 1
                return HistoryPageLoadResult(snapshots: rows, errorMessage: requests == 1 ? nil : error)
            }, countRows: { _ in 0 })
            XCTAssertEqual(requests, 2)
            XCTAssertTrue(result.isEmpty)
        }
    }

    func testCancellationAfterBridgeReadStopsFurtherRequests() async {
        let rows = (1...32).map { snapshot(UInt64($0), 1) }
        let task = Task {
            var calls = 0
            let result = TimelineHistory.collect(alivePIDs: [], loadPage: { _, _ in
                calls += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return HistoryPageLoadResult(snapshots: rows, errorMessage: nil)
            }, countRows: { _ in 0 })
            XCTAssertEqual(calls, 1)
            XCTAssertTrue(result.isEmpty)
        }
        await task.value
    }
}
