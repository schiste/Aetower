import AetowerBridge
import Testing
@testable import AetowerUI

struct StorageEstimatePolicyTests {
    private typealias Policy = StorageEstimatePolicy
    private let idle = Policy.Activity(progress: nil, loading: false, verifying: false)
    private let scanning = Policy.Activity(progress: .empty, loading: true, verifying: true)
    private let loading = Policy.Activity(progress: nil, loading: true, verifying: false)
    private let verifying = Policy.Activity(progress: nil, loading: false, verifying: true)

    private func cache(partial: Bool = false, stale: Bool = false, message: String = "") -> StorageCacheStatusModel {
        StorageCacheStatusModel(
            source: "fixture", stale: stale, partial: partial, confidence: "unknown", confidenceScore: 0,
            latestScanMillis: nil, ageMillis: nil, message: message
        )
    }

    @Test
    func situationPrecedenceAndRetention() {
        let overlap = cache(partial: true, stale: true)
        let cases: [(Policy.Activity, Bool, StorageCacheStatusModel, UInt64, StorageEstimateConfidence?, String?)] = [
            (scanning, false, overlap, 7, .refreshing, "Refreshing"),
            (loading, false, overlap, 7, nil, nil),
            (verifying, true, overlap, 7, nil, nil),
            (idle, false, overlap, 7, .needsFullScan, "Scan Needed"),
            (idle, true, overlap, 7, .partial, "Partial"),
            (idle, true, cache(stale: true), 0, .stale, "Stale"),
            (idle, true, cache(), 1, .stale, "Stale"),
            (idle, true, cache(), 0, .estimated, "Cached")
        ]
        for (activity, facts, status, count, confidence, title) in cases {
            let result = Policy.situation(activity: activity, hasCachedFacts: facts, cache: status, dirtyPathCount: count)
            #expect(result?.confidence == confidence)
            #expect(result?.title == title)
        }
    }

    @Test
    func estimateDetailsPreserveSourceMessagesAndBoundCounts() {
        func detail(_ status: StorageCacheStatusModel, _ dirty: UInt64) -> String? {
            Policy.situation(activity: idle, hasCachedFacts: true, cache: status, dirtyPathCount: dirty)?.detail
        }
        #expect(detail(cache(partial: true, message: "partial reason"), 2) == "partial reason")
        #expect(detail(cache(stale: true, message: "stale reason"), 0) == "stale reason")
        #expect(detail(cache(stale: true, message: "old"), .max) ==
                "\(Int.max) changed paths are queued for incremental refresh.")
        #expect(Policy.refreshing(.empty).detail == "idle · checking changed storage paths")
    }

    @Test
    func reportQuietWindowIsIndependentOfSituationFreshness() {
        let report = Policy.Report(capturedAtMillis: 100, partial: true, scanMode: "deep_partial", cacheMessage: "cap")
        let complete = Policy.Report(capturedAtMillis: 100, partial: false, scanMode: "deep_native", cacheMessage: "")
        func read(_ report: Policy.Report?, _ last: UInt64?, _ now: UInt64, count: Int = 2) -> StorageEstimateStatus {
            let changes = StorageDirtyPathSummary(lastChangeMillis: last, dirtyPathCount: count, samplePaths: [])
            return Policy.report(report, changes: changes, nowMillis: now)
        }
        #expect(read(nil, nil, 1).confidence == .verified)
        #expect(read(complete, 101, 200, count: 0).detail == StorageEstimateStatus.verified.detail)
        #expect(read(complete, 100, 200).detail == "Latest storage totals include the recorded filesystem changes.")
        #expect(read(report, 100, 200).detail == "cap")
        #expect(read(report, 101, 45_100).title == "Watching")
        #expect(read(report, 101, 45_101).title == "Refresh Ready")
        #expect(read(nil, 101, 45_101).confidence == .estimated)
        #expect(read(nil, .max, 0).confidence == .stale)
        for mode in ["forensic_partial", "forensic_verified"] {
            let partial = Policy.Report(capturedAtMillis: 100, partial: true, scanMode: mode, cacheMessage: "")
            #expect(read(partial, nil, 200).detail.hasPrefix("Forensic scan is partial"))
        }
    }

    @Test
    func drainReasonsAndRetryDelaysRespectOverlappingPressure() {
        func host(sequence: UInt64 = 1, stamp: UInt64 = 1, own: Float = 0, cpu: Float = 0,
                  thermal: ThermalState = .nominal, battery: Bool = false, low: Bool = false) -> Policy.Host {
            Policy.Host(sequence: sequence, capturedAtMillis: stamp, selfCpuPercent: own,
                        cpuPercent: cpu, thermalState: thermal, onBattery: battery, lowPowerMode: low)
        }
        let pressure = host(own: 35, cpu: 85, thermal: .critical, battery: true)
        let cases: [(Policy.Host, Policy.Activity, Bool, String, UInt64)] = [
            (host(sequence: 0), scanning, false, "snapshot-warming-up", 30),
            (host(stamp: 0, own: 35), loading, false, "snapshot-warming-up", 30),
            (pressure, scanning, false, "storage-scan-active", 75),
            (pressure, loading, false, "storage-scan-active", 75),
            (pressure, verifying, false, "storage-scan-active", 75),
            (pressure, idle, false, "self-cpu", 120),
            (host(cpu: 85, thermal: .serious), idle, false, "thermal-pressure", 120),
            (host(thermal: .critical, low: true), idle, false, "thermal-pressure", 120),
            (host(cpu: 85, thermal: .fair), idle, false, "host-cpu", 75),
            (host(thermal: .fair), idle, true, "host-elevated", 75),
            (host(battery: true), idle, true, "host-elevated", 75),
            (host(low: true), idle, true, "host-elevated", 75),
            (host(own: 34.99, cpu: 84.99), idle, true, "normal", 30)
        ]
        for (input, activity, drain, reason, seconds) in cases {
            let decision = Policy.drain(activity: activity, host: input)
            #expect(decision.shouldDrain == drain)
            #expect(decision.reason == reason)
            #expect(decision.retryDelayNanos == seconds * 1_000_000_000)
        }
    }
}
