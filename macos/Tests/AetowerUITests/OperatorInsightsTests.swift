import AetowerBridge
import XCTest
@testable import AetowerUI

final class OperatorInsightsTests: XCTestCase {
    func testRankingBoundsStorageAndComparisonsEvenWhenEveryEntryWins() {
        let count = 4_096
        for limit in [3, 5] {
            var comparisons = 0
            var ranking = OperatorRanking<Int>(limit: limit) { left, right in
                comparisons += 1
                return left > right
            }
            for value in 0..<count {
                ranking.insert(value)
                XCTAssertLessThanOrEqual(ranking.values.count, limit)
            }
            XCTAssertEqual(comparisons, limit * count - limit * (limit + 1) / 2)
            XCTAssertEqual(ranking.values, Array((count - limit..<count).reversed()))
        }
    }

    func testRankingMatchesStableSortAcrossBoundaryTies() {
        let rows = Array(0..<4_096)
        let precedes = { (left: Int, right: Int) in left % 11 > right % 11 }
        for limit in [0, 3, 5] {
            var ranking = OperatorRanking<Int>(limit: limit, by: precedes)
            for row in rows { ranking.insert(row) }
            XCTAssertEqual(ranking.values, Array(rows.sorted(by: precedes).prefix(limit)))
        }
    }

    func testLeadersEvaluateEachMetricOnceAndRespectOriginalOrder() {
        let rows = (0..<1_024).map(entity)
        var evaluations = 0
        let names = topEntityNames(rows) { row in
            evaluations += 1
            return row.metrics.memoryResidentBytes % 8
        }
        XCTAssertEqual(evaluations, rows.count)
        XCTAssertEqual(names, "App 7, App 15, App 23")
        XCTAssertEqual(topEntityNames([], metric: entityEffectiveMemoryBytes),
                       "No dominant group is currently identified.")
    }

    @MainActor
    func testEqualHostAndEntityWarningsKeepFirstFiveInSourceOrder() async {
        var host = AppState.emptySnapshot().host
        host.wakeupsPerSecond = 1_500
        let title = "Reduce wakeup-heavy workloads"
        var rows = (0..<10).map(entity)
        for index in rows.indices {
            rows[index].anomalyDetected = index != 0
            rows[index].recommendations = [
                recommendation(index == 9 ? "Earlier" : title),
                recommendation("A second recommendation")
            ]
        }
        let items = buildOperatorRecommendations(
            host: host, entities: rows, diagnostics: diagnostics, history: nil, runtime: runtime
        )
        XCTAssertEqual(items.map(\.id), [
            "entity-9-Earlier", "host-wakeups", "entity-1-\(title)",
            "entity-2-\(title)", "entity-3-\(title)"
        ])
        XCTAssertTrue(items.allSatisfy { $0.severity == .warning })
        XCTAssertEqual(items.first { $0.id == "host-wakeups" }?.action, "App 9, App 8, App 7")
    }

    @MainActor
    func testSystemRecommendationsAndEntityLeaderActions() async {
        var host = AppState.emptySnapshot().host
        XCTAssertTrue(buildOperatorRecommendations(
            host: host, entities: [], diagnostics: diagnostics, history: nil, runtime: runtime
        ).isEmpty)
        host.memoryPageinBps = .max
        host.memoryPageoutBps = .max
        host.memorySwapinBps = .max
        host.memorySwapoutBps = .max
        host.memoryCompressionBps = .max
        host.memoryDecompressionBps = .max
        host.wakeupsPerSecond = 3_000
        var rows = (0..<6).map(entity)
        rows[0].metrics.memoryPhysicalFootprintBytes = .max
        rows[0].recommendations = [recommendation("An entity recommendation")]
        diagnostics.errorCount = 1
        runtime.engineTickMillis = 100
        let history = HistoryRangeSummary(
            storeBytes: 0, walBytes: 0, snapshotCount: 0, quarantineCount: 128,
            rangeCount: 0, oldestMillis: nil, newestMillis: nil, pendingWrites: 0
        )
        let items = buildOperatorRecommendations(
            host: host, entities: rows, diagnostics: diagnostics, history: history, runtime: runtime
        )
        XCTAssertEqual(items.map(\.id), ["runtime", "history-store", "diagnostics", "host-memory", "host-wakeups"])
        XCTAssertTrue(items.allSatisfy { $0.severity == .critical })
        XCTAssertEqual(items.first { $0.id == "host-memory" }?.action, "App 0, App 5, App 4")
        XCTAssertEqual(items.first { $0.id == "host-wakeups" }?.action, "App 5, App 4, App 3")
    }

    private func recommendation(_ title: String) -> Recommendation {
        Recommendation(title: title, detail: title, severity: .info, suggestedAction: nil,
                       targetPid: nil, targetLabel: nil)
    }

    private func entity(_ index: Int) -> EntitySnapshot {
        EntitySnapshot(
            entityId: String(index), displayName: "App \(index)", primaryProvenance: nil,
            launcherSummary: nil, attributionNotes: [], bundleId: nil, executablePath: nil,
            oldestProcessStartMillis: 0, newestProcessStartMillis: 0, entityKind: .app,
            metrics: AggregateMetrics(
                cpuPercent: 0, memoryResidentBytes: UInt64(index), memoryPhysicalFootprintBytes: 0,
                diskReadBps: 0, diskWriteBps: 0, networkReceiveBps: 0, networkSendBps: 0,
                wakeupsPerSecond: Float(index), energyNjPerS: 0, estimatedGpuPercent: 0,
                processCount: 1, threadCount: 1, isForeground: false
            ),
            friction: FrictionBreakdown(
                totalScore: 0, cpuScore: 0, memoryScore: 0, diskScore: 0, networkScore: 0,
                wakeupsScore: 0, pressureScore: 0, foregroundBonus: 0, energyImpactScore: 0,
                reasons: [], contributors: []
            ),
            components: [], processLineage: [],
            trend: MetricTrend(
                friction: [], cpuPercent: [], memoryResidentBytes: [], diskActivityBps: [],
                networkActivityBps: [], wakeupsPerSecond: []
            ),
            badges: [], activeWindowTitle: nil, recentChangeSummary: nil, anomalyDetected: false,
            thermalContribution: nil, groupingSuggestion: nil, agentCost: nil, sessionMarkers: [],
            recommendations: [], networkConnections: [], signingClassification: "unknown",
            isAdhoc: false, binaryReputation: nil, appVersion: nil
        )
    }

    private var diagnostics = DiagnosticsOverview(
        ringCapacity: 0, currentSize: 0, droppedEvents: 0, errorCount: 0, warnCount: 0,
        lastEventMillis: nil, lastErrorMillis: nil, lastErrorMessage: nil,
        persistedEvents: 0, persistedPath: nil, persistedBytes: 0, persistenceError: nil
    )
    private var runtime = RuntimeLagMetrics(
        updatedAtMillis: 0, engineTickMillis: 0, collectMillis: 0, identityMillis: 0,
        attributionMillis: 0, frictionMillis: 0, enrichMillis: 0, historyMillis: 0, persistMillis: 0,
        gpuSampleMillis: 0, targetTickMillis: 0, historyQueueDepth: 0, diagnosticsQueueDepth: 0,
        mcpHelperCount: 0, staleMcpHelperCount: 0, oldestMcpHelperAgeMillis: 0, selfCpuPercent: 0,
        selfMemoryBytes: 0, selfMemoryPhysicalFootprintBytes: 0, selfWakeupsPerSecond: 0, selfEnergyNjPerS: 0,
        mcpTotalConnections: 0, mcpActiveClientCount: 0, mcpTotalRequests: 0, mcpRequestsPerSecond: 0,
        mcpObservedAtMillis: 0, bridgeFetchMillis: 0, uiRefreshMillis: 0, snapshotToUiMillis: 0,
        snapshotToRenderMillis: 0, renderCommitMillis: 0, displayFrameIntervalMillis: 0, displayRefreshHz: 0,
        displayDroppedFrames: 0, inputAvgLatencyMillis: 0, inputMaxLatencyMillis: 0, inputSampleCount: 0
    )
}
