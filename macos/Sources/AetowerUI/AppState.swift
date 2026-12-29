import AppKit
import Foundation
import Observation
import OSLog
import UniformTypeIdentifiers
import UserNotifications
import AetowerBridge

/// Components and lineage can describe the same PID. A zero is missing
/// evidence, while two different positive starts are ambiguous.
enum ProcessReportStart: Equatable, Sendable {
    case absent, unknown, known(UInt64), conflicting

    mutating func include(_ millis: UInt64) {
        guard millis > 0 else {
            if self == .absent { self = .unknown }
            return
        }
        switch self {
        case .absent, .unknown: self = .known(millis)
        case .known(let previous) where previous != millis: self = .conflicting
        default: break
        }
    }
}

enum ProcessReportIdentity: Equatable, Sendable {
    case native(UInt64)
    case snapshot(UInt64)

    init?(start: ProcessReportStart, nativeMicros: UInt64?) {
        if let nativeMicros, nativeMicros > 0 {
            self = .native(nativeMicros)
            guard matches(start) else { return nil }
        } else if case .known(let millis) = start, millis > 0 {
            self = .snapshot(millis)
        } else {
            return nil
        }
    }

    func matches(_ start: ProcessReportStart) -> Bool {
        switch (self, start) {
        case (_, .conflicting): return false
        case (.snapshot(let expected), .known(let millis)): return expected == millis
        case (.snapshot, _): return false
        case (.native(let micros), .known(let millis)):
            // The collector currently exposes whole seconds. Keep any finer
            // precision present on an inspection or future snapshot.
            return millis % 1_000 == 0
                ? micros / 1_000_000 == millis / 1_000
                : micros / 1_000 == millis
        case (.native, _): return true
        }
    }

    func matches(start: ProcessReportStart, nativeMicros: UInt64?) -> Bool {
        self == Self(start: start, nativeMicros: nativeMicros)
    }

    func accepts(_ reportedPID: UInt32, for pid: UInt32, startMillis: UInt64? = nil) -> Bool {
        guard reportedPID == pid else { return false }
        guard let startMillis, startMillis > 0 else { return true }
        return matches(.known(startMillis))
    }
}

func pruneExpiredCooldowns(_ dates: inout [String: Date], now: Date, interval: TimeInterval) {
    dates = dates.filter { now.timeIntervalSince($0.value) < interval }
}

/// Notification categories driven by the unified timeline evaluator. `rawValue`
/// is used in cooldown keys; `notificationTitle` is the user-facing heading.
private enum NotificationCategory: String {
    case thermal
    case regression
    case restartLoop = "restart-loop"
    case network

    var notificationTitle: String {
        switch self {
        case .thermal: return "Thermal Alert"
        case .regression: return "Regression Detected"
        case .restartLoop: return "Restart Loop"
        case .network: return "Network Activity"
        }
    }
}

private struct StorageBacklogDrainDecision: Sendable {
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

struct RepositoryInventoryRefreshState: Equatable, Sendable {
    enum Phase: String, Sendable {
        case checkingFingerprints
        case refreshingChangedRepositories
        case scanningForNewRepositories
    }

    let phase: Phase
    let checkedRepositoryCount: Int
    let changedRepositoryCount: Int
    let missingRepositoryCount: Int
    let sampleRoots: [String]

    var title: String {
        switch phase {
        case .checkingFingerprints:
            return "Checking repo fingerprints"
        case .refreshingChangedRepositories:
            return "Refreshing changed repos"
        case .scanningForNewRepositories:
            return "Scanning for new repos"
        }
    }

    var detail: String {
        switch phase {
        case .checkingFingerprints:
            return "Using cached inventory while comparing \(checkedRepositoryCount) saved fingerprint\(checkedRepositoryCount == 1 ? "" : "s")."
        case .refreshingChangedRepositories:
            let changed = changedRepositoryCount + missingRepositoryCount
            let sample = sampleRoots.map(Self.shortPath).joined(separator: ", ")
            return "\(changed) repository fingerprint\(changed == 1 ? "" : "s") changed\(sample.isEmpty ? "." : ": \(sample).")"
        case .scanningForNewRepositories:
            if changedRepositoryCount > 0 {
                let sample = sampleRoots.map(Self.shortPath).joined(separator: ", ")
                return "Cached repositories are visible; scanning \(changedRepositoryCount) new repository candidate\(changedRepositoryCount == 1 ? "" : "s")\(sample.isEmpty ? "." : ": \(sample).")"
            }
            return "Cached repositories are visible; a background root walk is looking for newly added clones."
        }
    }

    var accessibilityIdentifier: String {
        "repository.inventory.refresh.\(phase.rawValue)"
    }

    private static func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

private struct PreparedStorageSituation: Sendable {
    let value: StorageSituationModel
    let signature: String

    init(_ decoded: StorageSituationModel) {
        var situation = decoded
        situation.volumeStates = StorageVolumeCapacityEnricher.enrich(situation.volumeStates)
        value = situation
        signature = AppState.storageSituationPublishSignature(situation)
    }

    static func decode(_ result: JsonQueryResult) throws -> Self? {
        guard let data = result.json?.data(using: .utf8), !Task.isCancelled else { return nil }
        let value = try AetowerJSON.snakeCaseDecoder().decode(StorageSituationModel.self, from: data)
        guard !Task.isCancelled else { return nil }
        return Self(value)
    }
}

private struct StorageDisplayRead: Sendable {
    var cache: StorageHygieneReportCacheDisplayLoadResult?
    var situation: PreparedStorageSituation?
    var errorMessage: String?
    var decodeError: Error?

    static func read(
        bridge: EngineBridge, roots: [String], loadCache: Bool, scanPreview: Bool
    ) -> Self {
        var display = Self()
        var situationRoots = roots
        if loadCache {
            display.cache = StorageHygieneReportCacheStore.loadForDisplay(roots: roots)
            if case let .hit(hit) = display.cache {
                situationRoots = hit.cache.report.roots
            } else if scanPreview {
                return display
            }
        }
        guard !Task.isCancelled else { return display }
        let result = bridge.storageSituationJSON(roots: situationRoots)
        do {
            display.situation = try PreparedStorageSituation.decode(result)
        } catch {
            display.decodeError = error
        }
        if display.situation == nil {
            if let error = result.errorMessage, !error.isEmpty {
                display.errorMessage = error
            } else if result.json?.isEmpty != false {
                display.errorMessage = "Storage situation could not be collected."
            }
        }
        return display
    }
}

private final class StorageHygieneMainActorPublisher: @unchecked Sendable {
    weak var state: AppState?

    init(_ state: AppState) {
        self.state = state
    }

    @MainActor
    func publishInventoryVerification(
        _ inventory: RepositoryInventoryReportModel,
        signalOnly: Bool = false
    ) {
        state?.publishStorageRepositoryInventoryVerification(inventory, signalOnly: signalOnly)
    }

    @MainActor
    func publishRepositoryInventoryRefreshState(_ refreshState: RepositoryInventoryRefreshState?) {
        state?.publishRepositoryInventoryRefreshState(refreshState)
    }

    @MainActor
    func publishStorageSituation(_ situation: PreparedStorageSituation, poll: StorageDisplayLoader.Poll) {
        guard !Task.isCancelled, state?.storageDisplay.accept(poll) == true else { return }
        state?.publishStorageSituation(situation, updateEstimate: true)
    }

    @MainActor
    func publishStorageOwnershipRefreshFinished(
        _ situation: PreparedStorageSituation?,
        poll: StorageDisplayLoader.Poll? = nil,
        errorMessage: String?
    ) {
        guard !Task.isCancelled else { return }
        let accepted = situation != nil && poll.map { state?.storageDisplay.accept($0) == true } == true
        state?.finishStorageOwnershipRefresh(accepted ? situation : nil, errorMessage: errorMessage)
    }

    @MainActor
    func storageSituationPollRoots() -> StorageDisplayLoader.Poll? {
        state?.storageDisplay.beginPoll()
    }

    @MainActor
    func storageBacklogDrainDecision() -> StorageBacklogDrainDecision? {
        state?.storageBacklogDrainDecision()
    }

    @MainActor
    func publishStorageBacklogDrainStatus(
        state status: String,
        reason: String,
        shouldDrain: Bool,
        retryDelayNanos: UInt64,
        detail: String
    ) {
        guard !Task.isCancelled else { return }
        state?.publishStorageBacklogDrainStatus(
            state: status,
            reason: reason,
            shouldDrain: shouldDrain,
            retryDelayNanos: retryDelayNanos,
            detail: detail
        )
    }

    @MainActor
    func publishPrepared(_ prepared: PreparedStorageHygieneResult) {
        state?.publishPreparedStorageHygieneResult(prepared)
    }

}

private final class RepositoryDetailMainActorPublisher: @unchecked Sendable {
    weak var state: AppState?

    init(_ state: AppState) {
        self.state = state
    }

    @MainActor
    func publish(key: String, runID: String, detail: StorageRepoDetailModel?, errorMessage: String?) {
        state?.publishRepositoryStorageDetail(
            key: key,
            runID: runID,
            detail: detail,
            errorMessage: errorMessage
        )
    }
}

private final class StorageItemsPageMainActorPublisher: @unchecked Sendable {
    weak var state: AppState?

    init(_ state: AppState) {
        self.state = state
    }

    @MainActor
    func publish(runID: String, page: StorageHygieneItemsPageModel?, errorMessage: String?) {
        state?.publishStorageItemsPage(
            runID: runID,
            page: page,
            errorMessage: errorMessage
        )
    }
}

private final class RepositoryScorecardMainActorPublisher: @unchecked Sendable {
    weak var state: AppState?

    init(_ state: AppState) {
        self.state = state
    }

    @MainActor
    func publishResult(
        key: String,
        runID: String,
        requestedMode: String,
        result: JsonQueryResult
    ) {
        state?.publishRepositoryScorecardResult(
            key: key,
            runID: runID,
            requestedMode: requestedMode,
            result: result
        )
    }
}

private final class RepositoryGitHubProviderMainActorPublisher: @unchecked Sendable {
    weak var state: AppState?

    init(_ state: AppState) {
        self.state = state
    }

    @MainActor
    func publishResult(
        key: String,
        runID: String,
        status: RepositoryGitHubProviderStatusModel
    ) {
        state?.publishRepositoryGitHubProviderStatus(
            key: key,
            runID: runID,
            status: status
        )
    }

    @MainActor
    func finishWorkflowRerun(
        mutation: ProviderRequestOwnership.Mutation,
        repoRoot: String,
        error: String?
    ) {
        state?.applyWorkflowRerunResult(mutation: mutation, repoRoot: repoRoot, error: error)
    }
}

private final class RepositoryCloudflareProviderMainActorPublisher: @unchecked Sendable {
    weak var state: AppState?

    init(_ state: AppState) {
        self.state = state
    }

    @MainActor
    func publishResult(
        key: String,
        linkKey: String,
        runID: String,
        status: RepositoryCloudflareProviderStatusModel
    ) {
        state?.publishRepositoryCloudflareProviderStatus(
            key: key,
            linkKey: linkKey,
            runID: runID,
            status: status
        )
    }

    @MainActor
    func finishRedeploy(
        mutation: ProviderRequestOwnership.Mutation,
        repoRoot: String,
        link: RepositoryProjectLinkModel,
        error: String?
    ) {
        state?.applyCloudflareRedeployResult(mutation: mutation, repoRoot: repoRoot, link: link, error: error)
    }
}

@MainActor
@Observable
public final class AppState {
    public private(set) var snapshot: SystemSnapshot
    // MARK: Snapshot slices
    // `snapshot` is reassigned wholesale every tick, so every reader is
    // invalidated once per tick regardless of what it looks at. Views should
    // read these stored slices instead: the hot ones (host/entities) change
    // every tick anyway, while the rare-change ones are only reassigned when
    // their content actually differs, which prunes per-tick invalidation for
    // timeline-, capability-, and agent-driven views.
    public private(set) var hostState: HostSnapshot
    public private(set) var hostTrendState: HostTrend
    public private(set) var entitiesState: [EntitySnapshot] = []
    private(set) var timelineGeneration: UInt64 = 0
    public private(set) var timelineState: [TimelineEvent] = []
    public private(set) var capabilitiesState: [CapabilitySnapshot] = []
    public private(set) var agentContextState = AgentContextSlice()
    private(set) var repositoryRuntimeContextState = RepositoryRuntimeContextSlice()
    private(set) var repositoryRuntimeContextGeneration: UInt64 = 0
    private(set) var sensorDashboardPayload: SensorDashboardPayload
    public private(set) var thermalForecastState: ThermalForecast?
    public private(set) var snapshotSequence: UInt64 = 0
    public private(set) var snapshotCapturedAtMillis: UInt64 = 0
    private(set) var monitorViewModel = MonitorViewModel.empty
    let processResponsiveness = ProcessResponsivenessMonitor()
    private(set) var historyRevision: UInt64 = 0
    public private(set) var historySnapshots: [SystemSnapshot] = [] {
        didSet { historyRevision &+= 1 }
    }
    private var historyLoadPhase = HistoryLoadPhase.idle
    public var historyLoadError: String? { historyLoadPhase.error }
    public private(set) var historyRangeSummary: HistoryRangeSummary?
    public private(set) var historyStoreSummary: HistoryRangeSummary?
    public private(set) var historyMaintenanceReport: HistoryMaintenanceReport?
    public var historyIsLoading: Bool { historyLoadPhase.isRefreshing }
    public var historyIsLoadingMore: Bool { historyLoadPhase.isPaging }
    public var historyLoadStatus: String? { historyLoadPhase.status }
    public private(set) var historyHasMore = false
    public private(set) var historyLastLoadDurationMillis = 0.0
    public private(set) var historyUiDiagnostics = HistoryUiDiagnosticsSummary.empty
    public private(set) var historySnapshotDiffIsLoading = false
    private(set) var historySnapshotDiff: SnapshotDiffReportModel?
    private(set) var historySnapshotDiffError: String?
    public private(set) var historyCompareBeforeMillis: UInt64?
    public private(set) var historyCompareAfterMillis: UInt64?
    public private(set) var monitorFocusEntityID: String?
    public private(set) var diagnosticsEvents: [DiagnosticsEvent] = []
    public private(set) var diagnosticsRecentWarningCount = 0
    public private(set) var diagnosticsRecentErrorCount = 0
    public private(set) var sessionLogSummary: SessionLogSummary?
    public private(set) var sessionLogAnalysisError: String?
    public private(set) var lastDiagnosticsQueryDate: Date?
    public private(set) var lastSessionLogAnalysisCompletedDate: Date?
    public private(set) var runtimeLagMetrics = RuntimeLagMetrics(
        updatedAtMillis: 0,
        engineTickMillis: 0,
        collectMillis: 0,
        identityMillis: 0,
        attributionMillis: 0,
        frictionMillis: 0,
        enrichMillis: 0,
        historyMillis: 0,
        persistMillis: 0,
        gpuSampleMillis: 0,
        targetTickMillis: 0,
        historyQueueDepth: 0,
        diagnosticsQueueDepth: 0,
        mcpHelperCount: 0,
        staleMcpHelperCount: 0,
        oldestMcpHelperAgeMillis: 0,
        selfCpuPercent: 0,
        selfMemoryBytes: 0,
        selfMemoryPhysicalFootprintBytes: 0,
        selfWakeupsPerSecond: 0,
        selfEnergyNjPerS: 0,
        mcpTotalConnections: 0,
        mcpActiveClientCount: 0,
        mcpTotalRequests: 0,
        mcpRequestsPerSecond: 0,
        mcpObservedAtMillis: 0,
        bridgeFetchMillis: 0,
        uiRefreshMillis: 0,
        snapshotToUiMillis: 0,
        snapshotToRenderMillis: 0,
        renderCommitMillis: 0,
        displayFrameIntervalMillis: 0,
        displayRefreshHz: 0,
        displayDroppedFrames: 0,
        inputAvgLatencyMillis: 0,
        inputMaxLatencyMillis: 0,
        inputSampleCount: 0
    )
    public private(set) var diagnosticsOverview = DiagnosticsOverview(
        ringCapacity: 0,
        currentSize: 0,
        droppedEvents: 0,
        errorCount: 0,
        warnCount: 0,
        lastEventMillis: nil,
        lastErrorMillis: nil,
        lastErrorMessage: nil,
        persistedEvents: 0,
        persistedPath: nil,
        persistedBytes: 0,
        persistenceError: nil
    )
    public private(set) var diagnosticsLoadError: String?
    public private(set) var notificationAuthorizationStatus = "unknown"
    public private(set) var telemetryEnabled = false
    public private(set) var telemetryEndpoint = "http://localhost:4318/v1/metrics"
    public private(set) var telemetryVerificationStatus: String?
    public var localMcpClientStatuses: [LocalMcpClientRegistrationStatus] {
        localMcpController.clientStatuses
    }
    public var localMcpRegistrationStatusMessage: String? {
        localMcpController.registrationStatusMessage
    }
    public var localMcpServerHealthy: Bool {
        localMcpController.serverHealthy
    }
    public var localMcpLastHealthCheckDate: Date? {
        localMcpController.lastHealthCheckDate
    }
    public var localMcpLastStartAttemptDate: Date? {
        localMcpController.lastStartAttemptDate
    }
    public var localMcpLastStartSucceededDate: Date? {
        localMcpController.lastStartSucceededDate
    }
    public var localMcpLastStartError: String? {
        localMcpController.lastStartError
    }
    public var localMcpLastProbeDetail: String? {
        localMcpController.lastProbeDetail
    }
    public var localMcpRestartCount: Int {
        localMcpController.restartCount
    }
    public var localMcpConsecutiveProbeFailures: Int {
        localMcpController.consecutiveProbeFailures
    }
    private(set) var entityAnomalyExplanations: [String: AnomalyExplanationReport] = [:]
    private(set) var entityProcessTreeReports: [String: EntityProcessTreeReportModel] = [:]
    private(set) var entityMemoryBreakdowns: [String: EntityMemoryBreakdownReportModel] = [:]
    private(set) var entityProfiles: [String: EntityProfileReportModel] = [:]
    private(set) var entityWakeupAttributions: [String: WakeupAttributionReportModel] = [:]
    private(set) var selfMemoryAttribution: SelfRuntimeMemoryAttributionReportModel?
    private(set) var selfMemoryAttributionError: String?
    public private(set) var selfMemoryAttributionIsLoading = false
    public private(set) var selfMemoryAttributionUpdatedAt: Date?
    public private(set) var timelinePayloadDiagnostics = TimelinePayloadDiagnosticsSummary.empty
    public private(set) var uiPerformanceBudgetDiagnostics = UiPerformanceBudgetDiagnosticsSummary.empty
    public private(set) var uiRefreshTelemetry = UiRefreshTelemetrySummary.empty
    private(set) var processInspections: [UInt32: ProcessInspectionReportModel] = [:]
    private(set) var persistenceScanReport: PersistenceScanReportModel?
    private(set) var persistenceScanIsLoading = false
    private(set) var persistenceScanError: String?
    private(set) var persistenceScanCompletedAt: Date?
    private(set) var persistenceChangedItemIds: Set<String> = []
    private(set) var storageSituation: StorageSituationModel?
    private(set) var storageHygieneReport: StorageHygieneReportModel?
    private(set) var previousStorageHygieneReport: StorageHygieneReportModel?
    private(set) var persistedStorageHygieneBaseline: StorageHygieneBaselineModel? = StorageHygieneBaselineStore.load()
    private(set) var storageCleanupMovedPaths: Set<String> = []
    private(set) var storageScanJob: StorageScanJobResponseModel?
    private(set) var storageEstimateStatus = StorageEstimateStatus.verified
    private(set) var storageHygieneIsLoading = false {
        didSet {
            guard storageHygieneIsLoading != oldValue else { return }
            restartStorageHygieneLoadWatchdog()
        }
    }
    /// Set by the load watchdog when an in-flight hygiene load has been
    /// running past its mode-specific budget. Re-enables the manual Rescan
    /// button so an explicit user action can supersede the stuck load —
    /// `runStorageHygieneScan` cancels the previous task, whose results are
    /// then dropped at its next cancellation checkpoint.
    private(set) var storageHygieneLoadExceededBudget = false
    @ObservationIgnored private var storageHygieneLoadWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var storageHygieneLoadWatchdogMode = "fast_changed_only"
    @ObservationIgnored private var storageHygieneLoadWatchdogBudgetSeconds: TimeInterval = 30
    private(set) var storageHygieneIsVerifyingCache = false
    @ObservationIgnored private let storageSituationLiveRefreshTask = AppStateTask()
    @ObservationIgnored private let storageSituationMaintenanceTask = AppStateTask()
    @ObservationIgnored private var storageSituationPublishSignature: String?
    @ObservationIgnored let storageDisplay = StorageDisplayLoader()
    @ObservationIgnored private var storageSituationRoots: [String]?
    @ObservationIgnored private var lastStorageVolumeCapacityRefreshDate = Date.distantPast
    @ObservationIgnored private var lastStorageBacklogDecisionDiagnosticMillis: UInt64 = 0
    @ObservationIgnored private var lastStorageBacklogDecisionDiagnosticKey: String?
    @ObservationIgnored private var storageBacklogDecisionCount: UInt64 = 0
    private(set) var storageHygieneError: String?
    private(set) var storageHygieneCompletedAt: Date?
    private(set) var repositoryInventoryRefreshState: RepositoryInventoryRefreshState?
    private(set) var storageOwnershipRefreshIsLoading = false
    private(set) var storageOwnershipRefreshError: String?
    @ObservationIgnored private var pendingForcedStorageOwnershipRoots: [String]?
    /// Server-paged Storage Explorer table state. The page is fetched on
    /// demand from `storage_hygiene_items_page_json` (index-backed, sorted
    /// server-side); the offset/sort properties record the most recent
    /// *request* so the view can render sort indicators before the reply.
    private(set) var storageItemsPage: StorageHygieneItemsPageModel?
    private(set) var storageItemsPageIsLoading = false
    private(set) var storageItemsPageError: String?
    private(set) var storageItemsPageOffset = 0
    private(set) var storageItemsPageSortKey = "size"
    private(set) var storageItemsPageSortDescending = true
    /// Bumped whenever any input of the repository summary join changes
    /// (report publish/merge, scorecard results, project links). Views key
    /// their summary caches on this instead of re-deriving per render.
    private(set) var repositorySummaryInputsGeneration: UInt64 = 0
    private(set) var repositoryScorecardReportsByRoot: [String: RepositoryScorecardReportModel] = [:]
    private(set) var repositoryScorecardLoadingRoots: Set<String> = []
    private(set) var repositoryDetailReportsByRoot: [String: StorageRepoDetailModel] = [:]
    private(set) var repositoryDetailLoadingRoots: Set<String> = []
    private(set) var repositoryDetailErrorsByRoot: [String: String] = [:]
    private(set) var repositoryScorecardErrorsByRoot: [String: String] = [:]
    private(set) var repositoryCleanupResultByRoot: [String: RepositoryArtifactCleanupResult] = [:]
    private(set) var repositoryBulkLabel: String?
    private(set) var repositoryBulkRoots: Set<String> = []
    private(set) var repositoryProjects: [RepositoryProjectModel] = []
    private var repositoryProjectStoreAvailable = true
    private(set) var repositoryProjectGitHubLoadingRoots: Set<String> = []
    private(set) var repositoryProjectGitHubErrorsByRoot: [String: String] = [:]
    private(set) var repositoryProjectCloudflareLoadingKeys: Set<String> = []
    private(set) var repositoryProjectCloudflareErrorsByKey: [String: String] = [:]
    private(set) var processOpenResources: [UInt32: ProcessOpenResourcesReportModel] = [:]
    /// Result of the most recent reverse resource-holder lookup (which process
    /// holds a given file/port). Not pid-keyed — it's a system-wide query.
    private(set) var resourceHolders: ResourceHoldersReportModel?
    private(set) var resourceHoldersIsLoading = false
    private(set) var resourceHoldersError: String?
    private(set) var processSamples: [UInt32: ProcessSampleReportModel] = [:]
    private(set) var browserTabAutomationSummary: BrowserAutomationCollectionSummary?
    private(set) var browserTabAutomationError: String?
    private(set) var recentlyFinished: [FinishedProcessModel] = []
    @ObservationIgnored private let recentlyFinishedTask = AppStateTask()
    /// Entity ids matched by the active bounded advanced filter; nil = no filter.
    private(set) var advancedFilterEntityIds: Set<String>?
    private(set) var advancedFilterError: String?
    private(set) var advancedFilterSummary: String?
    private(set) var automationRules: [AutomationRule] = AutomationStore.load()
    private var seenAutomationEventIds: Set<String> = []
    private var automationSeeded = false
    /// Two-pass grace bookkeeping for pruning the on-demand report caches: a
    /// key must be absent from the live snapshot on two consecutive passes
    /// (operator-state cadence, ~30s apart) before its cached report is dropped.
    private var stalePruneEntityIds: Set<String> = []
    @ObservationIgnored private var stalePrunePids: Set<UInt32> = []
    @ObservationIgnored private var reportPrunePending = false
    @ObservationIgnored private var processReportStarts: [UInt32: ProcessReportStart] = [:]
    @ObservationIgnored private var processReportIdentities: [UInt32: ProcessReportIdentity] = [:]
    /// Live tokens from views that need the full SystemSnapshot decode.
    /// While empty, the expensive full fetch drops to the evaluator floor
    /// cadence (every `fullSnapshotFloorTicks` refreshes) so automation,
    /// notification, and anomaly evaluators keep running on fresh data.
    @ObservationIgnored private var fullSnapshotDemandReasons: [UUID: String] = [:]
    @ObservationIgnored private var frontmostTitleProbeTask: Task<Void, Never>?
    @ObservationIgnored private var browserTabAutomationTask: Task<Void, Never>?
    @ObservationIgnored private var browserTabAutomationEnabled = false
    @ObservationIgnored private var lastBrowserTabAutomationProbeDate = Date.distantPast
    @ObservationIgnored private var lastPublishedBrowserTabAutomationSignature: String?
    @ObservationIgnored private var lastInventorySignalRefreshMillis: UInt64 = 0
    @ObservationIgnored private var lastRepositoryInventoryFingerprintAuditMillis: UInt64 = 0
    @ObservationIgnored private var lastStorageOwnershipRefreshMillis: UInt64 = 0
    @ObservationIgnored fileprivate var storageOwnershipRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var ticksSinceFullSnapshot = 0
    @ObservationIgnored private let fullSnapshotFloorTicks = 5
    var processActionPreviewReports: [String: ProcessActionReportModel] {
        processActionController.processActionPreviewReports
    }
    var processActionReports: [UInt32: ProcessActionReportModel] {
        processActionController.processActionReports
    }
    var processActionHistory: ProcessActionHistoryReportModel? {
        processActionController.processActionHistory
    }
    public var lastError: String?

    @ObservationIgnored
    private let bridge: EngineBridge
    private let bridgeRequests = BridgeRequests()
    private let historyWorker = BridgeReadQueue("history")
    private let inspectionWorker = BridgeReadQueue("inspection")
    private let processIdentityWorker = BridgeReadQueue("process-identity")
    private let samplingWorker = BridgeReadQueue("sampling")
    private let telemetryWorker = BridgeReadQueue("telemetry")
    @ObservationIgnored
    private let permissionCoordinator: PermissionCoordinator
    private let processActionController: ProcessActionController
    private let localMcpController: LocalMcpController
    private let exportController: ExportController
    private let storageScanController: StorageScanController
    @ObservationIgnored
    private let snapshotRefreshWorker: SnapshotRefreshWorker
    @ObservationIgnored
    private let lagMonitor = LagMonitor()
    @ObservationIgnored
    private let refreshTask = AppStateTask()
    @ObservationIgnored
    private let refreshFetchTask = AppStateTask()
    @ObservationIgnored
    private var processActionRefreshTask: Task<Void, Never>?
    @ObservationIgnored
    private var refreshInFlight = false
    @ObservationIgnored
    private var pendingForcedRefresh = false
    @ObservationIgnored
    private let workspaceActivationTask = AppStateTask()
    @ObservationIgnored
    private let appBecameActiveTask = AppStateTask()
    @ObservationIgnored
    private let appResignedActiveTask = AppStateTask()
    /// Whether any Aetower window is actually on screen (occlusion `.visible`).
    /// A window that is merely unfocused is still visible and must keep its
    /// rings updating — so the refresh loop throttles on occlusion, not on
    /// app-active/frontmost state. Only when every window is minimized, fully
    /// covered, hidden, or on another Space does the cadence stretch (see
    /// `currentRefreshIntervalNanos`). Internal control state, not UI-bound.
    @ObservationIgnored
    private var windowsVisible = true
    /// Base refresh cadence in nanoseconds, captured from the configured
    /// foreground interval in `start`. The background cadence is derived from
    /// this so a single source drives both.
    @ObservationIgnored
    private var baseRefreshIntervalNanos: UInt64 = 1_000_000_000
    /// How much to stretch the refresh interval while backgrounded. At the
    /// default 1 s foreground cadence this makes the occluded app pull a
    /// snapshot every 5 s instead of every second.
    @ObservationIgnored
    private let backgroundRefreshMultiplier: UInt64 = 5
    @ObservationIgnored
    private var historyLoadTask: Task<Void, Never>?
    @ObservationIgnored
    private var historyDiffTask: Task<Void, Never>?
    @ObservationIgnored
    private var selfMemoryAttributionTask: Task<Void, Never>?
    @ObservationIgnored
    private var diagnosticsLoadTask: Task<Void, Never>?
    @ObservationIgnored
    private var persistenceScanTask: Task<Void, Never>?
    @ObservationIgnored
    private let storageScheduledScanTask = AppStateTask()
    @ObservationIgnored
    private var storageScheduledScansEnabled = false
    @ObservationIgnored
    private var storageScheduledScanIntervalSeconds: TimeInterval = 86_400
    @ObservationIgnored
    private var repositoryScorecardTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var repositoryDetailTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var repositoryInventorySignalTask: Task<Void, Never>?
    @ObservationIgnored private var repositoryReads = RepositoryReadWindow()
    private(set) var repositoryDetailRevision: UInt64 = 0
    @ObservationIgnored private var repositoryDetailRunIDs: [String: String] = [:]
    @ObservationIgnored private var storageItemsPageTask: Task<Void, Never>?
    @ObservationIgnored private var storageItemsPageRunID: String?
    /// Capture stamp of the hygiene report the current page request was made
    /// against; a newer report invalidates the dedupe so the page refreshes.
    @ObservationIgnored private var storageItemsPageReportCaptureMillis: UInt64?
    @ObservationIgnored
    private var repositoryScorecardRunIDs: [String: String] = [:]
    @ObservationIgnored
    var repositoryGitHubProviderClient = RepositoryGitHubProviderClient.live
    @ObservationIgnored
    private var repositoryGitHubProviderTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private let providerRequests = ProviderRequestOwnership()
    @ObservationIgnored
    var repositoryCloudflareProviderClient = RepositoryCloudflareProviderClient.live
    @ObservationIgnored
    private var repositoryCloudflareProviderTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private let storageRootChangeMonitor = StorageRootChangeMonitor()
    @ObservationIgnored
    private var lastPublishedFrontmostBaseSignature: String?
    @ObservationIgnored
    private var lastPublishedFrontmostSignature: String?
    @ObservationIgnored
    private var lastPublishedFrontmostAppName: String?
    @ObservationIgnored
    private var lastPublishedWindowTitle: String?
    @ObservationIgnored
    private var lastFrontmostProbeDate = Date.distantPast
    @ObservationIgnored
    private var lastWindowTitleProbeDate = Date.distantPast
    @ObservationIgnored
    private var previousAnomalyStates: [String: Bool] = [:]
    @ObservationIgnored
    private var lastAnomalyNotificationDates: [String: Date] = [:]
    @ObservationIgnored
    private var lastBudgetBreachDates: [String: Date] = [:]
    @ObservationIgnored
    private var lastTimelineNotificationDates: [String: Date] = [:]
    @ObservationIgnored
    private var seenNotificationEventIds: Set<String> = []
    @ObservationIgnored
    private var notificationsSeeded = false
    /// Per-category notification enable flags, mirrored from SettingsStore.
    @ObservationIgnored
    private var notifyThermal = true
    @ObservationIgnored
    private var notifyRegression = true
    @ObservationIgnored
    private var notifyRestartLoop = true
    @ObservationIgnored
    private var notifyNetwork = false
    @ObservationIgnored
    private var notifyAgentBudget = true
    /// Active per-bundle notification snoozes, loaded from NotificationSnoozeStore.
    @ObservationIgnored
    private var notificationSnoozes: [NotificationSnooze] = NotificationSnoozeStore.load()
    @ObservationIgnored
    private var suppressedAnomalyNotificationCount = 0
    @ObservationIgnored
    private var suppressedAnomalyEntityKeys = Set<String>()
    @ObservationIgnored
    private var notificationsEnabled = false
    @ObservationIgnored
    private var frictionNotificationThreshold = 60.0
    @ObservationIgnored
    private var mirroredDiagnosticsSignatures = Set<String>()
    @ObservationIgnored
    private var localMcpOperatorActionsEnabled = true
    @ObservationIgnored
    private var historyWindowSeconds: TimeInterval = 3600
    @ObservationIgnored
    private var lastHistoryLoadDate = Date.distantPast
    @ObservationIgnored
    private var lastDiagnosticsLoadDate = Date.distantPast
    @ObservationIgnored
    private var lastSessionLogAnalysisDate = Date.distantPast
    @ObservationIgnored
    private var lastSessionLogFingerprint: String?
    @ObservationIgnored
    private var lastSuppressedAnomalySummaryDate = Date.distantPast
    @ObservationIgnored
    private var historyVisible = false
    @ObservationIgnored
    private var diagnosticsVisible = false
    @ObservationIgnored
    private var lagMonitoringActive = false
    @ObservationIgnored
    private var historyRangeStartMillis: UInt64 = 0
    @ObservationIgnored
    private var historyRangeEndMillis: UInt64 = 0
    @ObservationIgnored
    private var historyRangeEndOverrideMillis: UInt64?
    private var lastOperatorStateRefreshDate = Date.distantPast
    @ObservationIgnored
    private var entityAnalysisLoadingKeys = Set<String>()
    private var entityAnalysisErrorMessages: [String: String] = [:]
    @ObservationIgnored
    private var entityAnalysisUpdatedAtByKey: [String: Date] = [:]

    @ObservationIgnored
    private let frontmostProbeInterval: TimeInterval = 1.0
    @ObservationIgnored
    private let windowTitleProbeInterval: TimeInterval = 5.0
    @ObservationIgnored
    private let browserTabAutomationProbeInterval: TimeInterval = 5.0
    @ObservationIgnored
    private let historyReloadInterval: TimeInterval = 20.0
    @ObservationIgnored
    private let diagnosticsReloadInterval: TimeInterval = 2.0
    @ObservationIgnored
    private let sessionLogAnalysisInterval: TimeInterval = 45.0
    @ObservationIgnored
    private let diagnosticsHealthWindowSeconds: TimeInterval = 600.0
    @ObservationIgnored
    private let anomalyNotificationCooldown: TimeInterval = 300.0
    @ObservationIgnored
    private let suppressedAnomalySummaryInterval: TimeInterval = 300.0
    @ObservationIgnored
    private let suppressedAnomalySummaryMinimumCount = 10
    @ObservationIgnored
    private let historyInitialPageSize: UInt32 = 48
    @ObservationIgnored
    private let historyLoadMorePageSize: UInt32 = 96
    @ObservationIgnored
    private let diagnosticsMaxRetainedEvents: UInt32 = 500
    @ObservationIgnored
    private let operatorStateRefreshInterval: TimeInterval = 30.0
    @ObservationIgnored
    private let entityStaticAnalysisReloadInterval: TimeInterval = 15.0
    @ObservationIgnored
    private var lastPublishedHotSliceSignature: SnapshotHotSliceSignature?
    @ObservationIgnored
    private var lastUiRefreshTelemetryEventMillis: UInt64 = 0
    @ObservationIgnored
    private var uiRefreshTelemetryWindow = UiRefreshTelemetryWindow()
    @ObservationIgnored
    private let uiRefreshTelemetryEventIntervalMillis: UInt64 = 120_000

    public init(
        bridge: EngineBridge = EngineBridge(),
        permissionCoordinator: PermissionCoordinator = PermissionCoordinator()
    ) {
        let initialSnapshot = Self.emptySnapshot()
        self.bridge = bridge
        self.permissionCoordinator = permissionCoordinator
        self.processActionController = ProcessActionController(bridge: bridge)
        self.localMcpController = LocalMcpController(bridge: bridge)
        self.exportController = ExportController(bridge: bridge)
        self.storageScanController = StorageScanController(bridge: bridge)
        self.snapshotRefreshWorker = SnapshotRefreshWorker(
            bridge: bridge,
            initialSequence: initialSnapshot.sequence
        )
        self.snapshot = initialSnapshot
        self.hostState = initialSnapshot.host
        self.hostTrendState = initialSnapshot.hostTrend
        self.sensorDashboardPayload = SensorDashboardPayload(snapshot: initialSnapshot)
        ProviderCredentialAuthority.github.observe(self) { $0.retireProvider(.github) }
        ProviderCredentialAuthority.cloudflare.observe(self) { $0.retireProvider(.cloudflare) }
        self.storageScanController.attach(self)
        do {
            repositoryProjects = try RepositoryProjectStore.load()
        } catch {
            repositoryProjectStoreAvailable = false
            lastError = "Could not open project links. Changes will stay in memory until you restart Aetower."
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "repository-projects-open-failed",
                message: "Project link storage is unavailable or uses an unsupported format."
            )
        }
    }

    static func emptySnapshot() -> SystemSnapshot {
        SystemSnapshot(
            sequence: 0,
            capturedAtMillis: 0,
            host: HostSnapshot(
                cpuPercent: 0,
                memoryUsedBytes: 0,
                memoryTotalBytes: 0,
                swapUsedBytes: 0,
                compressedMemoryBytes: 0,
                memoryPageinBps: 0,
                memoryPageoutBps: 0,
                memorySwapinBps: 0,
                memorySwapoutBps: 0,
                memoryCompressionBps: 0,
                memoryDecompressionBps: 0,
                diskReadBps: 0,
                diskWriteBps: 0,
                networkReceiveBps: 0,
                networkSendBps: 0,
                wakeupsPerSecond: 0,
                thermalState: .nominal,
                onBattery: false,
                batteryChargePercent: nil,
                lowPowerMode: false,
                frontmostAppName: nil,
                frontmostWindowTitle: nil,
                aiAgentFriction: 0,
                aiAgentCount: 0,
                gpuPercent: 0,
                anePercent: 0,
                gpuMemoryBytes: 0,
                gpuTemperatureCelsius: nil,
                fans: [],
                cpuTemperatures: [],
                powerReadings: [],
                batteryHealth: nil,
                bootSession: nil,
                networkInterfaces: [],
                disks: [],
                bluetoothDevices: [],
                perCoreCpu: []
            ),
            hostTrend: HostTrend(
                machineFriction: [],
                cpuPercent: [],
                memoryUsedBytes: [],
                memoryPressureScore: [],
                diskActivityBps: [],
                networkActivityBps: [],
                wakeupsPerSecond: [],
                compressedMemoryBytes: [],
                aiAgentFriction: [],
                gpuPercent: [],
                gpuMemoryBytes: [],
                maxCpuTemperature: []
            ),
            capabilities: [],
            entities: [],
            timeline: [],
            aiRepoSummaries: [],
            chau7Sessions: [],
            resourceCostRollups: [],
            thermalForecast: nil
        )
    }

    public func start() {
        start(refreshInterval: 1.0)
    }

    public var localMcpSocketPathDisplay: String {
        localMcpController.socketPathDisplay
    }

    public var compactMachineFriction: Float {
        monitorViewModel.host?.machineFriction
            ?? Float(monitorViewModel.hostTrend?.machineFriction.last ?? Double(hostTrendState.machineFriction.last ?? 0))
    }

    public func startLocalMcpServer(
        autoRegisterClients: Bool = false,
        operatorActionsEnabled: Bool = true
    ) {
        localMcpOperatorActionsEnabled = operatorActionsEnabled
        localMcpController.start(
            autoRegisterClients: autoRegisterClients,
            operatorActionsEnabled: operatorActionsEnabled
        )
        consumeLocalMcpError()
    }

    /// Tear down the in-process MCP server explicitly so the Unix socket
    /// file at `localMcpSocketPath` is unlinked before the process exits.
    /// Safe to call multiple times; subsequent calls are no-ops.
    public func stopLocalMcpServer() {
        localMcpController.stop()
    }

    public func start(refreshInterval: Double) {
        let starting = refreshTask.current == nil
        baseRefreshIntervalNanos = UInt64(max(1.0, refreshInterval) * 1_000_000_000)
        refreshTask.schedule(owner: self, interval: { $0.currentRefreshIntervalNanos() }) { state in
            state.publishFrontmostState()
            state.refreshBrowserTabAutomation()
            state.refresh()
        }
        // A cadence change replaces only the timer. Existing subscriptions,
        // in-flight work and the independent storage schedule stay in place.
        guard starting else { return }
        ensureLocalMcpServer()
        refreshLocalPermissionCapabilities()
        observeWorkspaceActivation()
        observeAppActivation()
        publishFrontmostState(force: true)
        refresh(force: true)
        updateLagMonitoringState()
        startStorageSituationLiveRefresh()
        startStorageSituationMaintenance()
        restartStorageScheduledScan()
    }

    /// Sleep interval for the refresh loop: the foreground cadence whenever any
    /// window is visible on screen, stretched by `backgroundRefreshMultiplier`
    /// only when every window is off screen. Becoming visible again forces an
    /// immediate refresh (see `observeAppActivation`), so the longer off-screen
    /// sleep never delays what the user sees when a window returns.
    private func currentRefreshIntervalNanos() -> UInt64 {
        windowsVisible
            ? baseRefreshIntervalNanos
            : baseRefreshIntervalNanos * backgroundRefreshMultiplier
    }

    public func stop() {
        processResponsiveness.stop()
        refreshTask.cancel()
        refreshFetchTask.cancel()
        processActionController.stop()
        processActionRefreshTask?.cancel()
        processActionRefreshTask = nil
        browserTabAutomationTask?.cancel()
        browserTabAutomationTask = nil
        frontmostTitleProbeTask?.cancel()
        frontmostTitleProbeTask = nil
        refreshInFlight = false
        pendingForcedRefresh = false
        workspaceActivationTask.cancel()
        appBecameActiveTask.cancel()
        appResignedActiveTask.cancel()
        recentlyFinishedTask.cancel()
        cancelHistoryRequests()
        bridgeRequests.cancelAll()
        entityAnalysisLoadingKeys.removeAll()
        resourceHoldersIsLoading = false
        if telemetryVerificationStatus == "Verifying..." { telemetryVerificationStatus = nil }
        selfMemoryAttributionTask?.cancel()
        selfMemoryAttributionTask = nil
        selfMemoryAttributionIsLoading = false
        diagnosticsLoadTask?.cancel()
        diagnosticsLoadTask = nil
        persistenceScanTask?.cancel()
        persistenceScanTask = nil
        persistenceScanIsLoading = false
        storageItemsPageTask?.cancel()
        storageItemsPageTask = nil
        storageItemsPageRunID = nil
        storageItemsPageIsLoading = false
        storageDisplay.cancel()
        storageSituationLiveRefreshTask.cancel()
        storageSituationMaintenanceTask.cancel()
        storageHygieneIsVerifyingCache = false
        storageScheduledScanTask.cancel()
        // Retire publishers before cancellation. A reply can already be queued on the main actor.
        providerRequests.stop()
        repositoryScorecardRunIDs.removeAll()
        repositoryScorecardLoadingRoots.removeAll()
        for key in repositoryReads.cancelPending() { discardRepositoryRead(key) }
        repositoryDetailRunIDs.removeAll()
        repositoryDetailLoadingRoots.removeAll()
        repositoryProjectGitHubLoadingRoots.removeAll()
        repositoryProjectCloudflareLoadingKeys.removeAll()
        repositoryScorecardTasks.values.forEach { $0.cancel() }
        repositoryScorecardTasks.removeAll()
        repositoryDetailTasks.values.forEach { $0.cancel() }
        repositoryDetailTasks.removeAll()
        repositoryGitHubProviderTasks.values.forEach { $0.cancel() }
        repositoryGitHubProviderTasks.removeAll()
        repositoryCloudflareProviderTasks.values.forEach { $0.cancel() }
        repositoryCloudflareProviderTasks.removeAll()
        repositoryInventorySignalTask?.cancel()
        repositoryInventorySignalTask = nil
        if storageOwnershipRefreshIsLoading { lastStorageOwnershipRefreshMillis = 0 }
        storageOwnershipRefreshTask?.cancel()
        storageOwnershipRefreshTask = nil
        storageOwnershipRefreshIsLoading = false
        storageOwnershipRefreshError = nil
        pendingForcedStorageOwnershipRoots = nil
        repositoryInventoryRefreshState = nil
        storageScanController.stop()
        storageHygieneIsLoading = false
        storageScanJob = nil
        storageRootChangeMonitor.stop()
        lagMonitor.stop()
        lagMonitoringActive = false
    }

    public func requestCapability(_ capability: CapabilitySnapshot) {
        let result = permissionCoordinator.request(capability.kind)
        bridge.setCapability(capability.kind, state: result.state, detail: result.detail)
        refresh(force: true)
    }

    public func performCapabilityAction(_ capability: CapabilitySnapshot, settings: SettingsStore) {
        switch capability.kind {
        case .accessibility, .fullDiskAccess, .appleAutomation:
            requestCapability(capability)
        case .chromiumDebug, .dockerSocket, .privilegedHelper, .endpointSecurity, .chau7:
            applyIntegrationSettings(settings)
        }
    }

    private func refreshLocalPermissionCapabilities() {
        for kind in [CapabilityKind.accessibility, .fullDiskAccess, .appleAutomation] {
            let result = permissionCoordinator.currentStatus(kind)
            bridge.setCapability(kind, state: result.state, detail: result.detail)
        }
    }

    public func stopAgentSession(sessionId: String, force: Bool) {
        if let error = bridge.stopAgentSession(sessionId: sessionId, force: force) {
            lastError = error
        }
        refresh(force: true)
    }

    public func exportSnapshotJSON() -> String {
        exportController.exportSnapshotJSON()
    }

    public func exportSnapshot() {
        exportController.exportSnapshot(privacyTier: exportPrivacyTier)
    }

    /// Export the current snapshot as a per-process CSV (one row per process
    /// component). Mirrors `exportSnapshot` but emits spreadsheet-friendly rows.
    public func exportSnapshotCSV() {
        exportController.exportSnapshotCSV(snapshot: snapshot)
    }

    func snapshotCSV() -> String {
        exportController.snapshotCSV(snapshot: snapshot)
    }

    /// Reconstruct recently-finished processes by diffing the live snapshot
    /// against the last `windowMinutes` of history: a PID seen in history but
    /// not alive now is "finished", carrying its most recent observed metrics.
    public func refreshRecentlyFinished(windowMinutes: UInt64 = 5) {
        let bridge = self.bridge
        let endMillis = snapshot.capturedAtMillis
        let startMillis = windowMinutes > endMillis / 60_000 ? 0 : endMillis - windowMinutes * 60_000
        let alivePIDs = Set(snapshot.entities.lazy.flatMap { $0.components }.compactMap(\.processId))
        recentlyFinishedTask.fetch(owner: self, operation: {
            return await TimelineHistory.recentlyFinished(
                bridge: bridge, startMillis: startMillis, endMillis: endMillis, alivePIDs: alivePIDs
            )
        }) { state, result in
            switch result {
            case .success(let processes):
                state.recentlyFinished = processes
            case .failure:
                NSLog("Aetower could not refresh the recently finished process list")
                state.recentlyFinished = []
            }
        }
    }

    /// Evaluate a bounded filter expression in the engine and retain the
    /// matched entity ids so the list view can intersect against them.
    public func applyAdvancedFilter(_ expression: String) {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearAdvancedFilter()
            return
        }
        let result = bridge.filterEntitiesJSON(expression: trimmed)
        guard let report = decodeJsonQueryResult(result, as: EntityFilterReportModel.self) else {
            advancedFilterEntityIds = []
            advancedFilterError = jsonQueryErrorMessage(result, fallback: "Filter could not be evaluated.")
            advancedFilterSummary = nil
            return
        }
        advancedFilterEntityIds = Set(report.matchedEntityIds)
        advancedFilterError = report.error
        advancedFilterSummary = "\(report.matchedCount) of \(report.evaluatedEntities) match"
    }

    public func clearAdvancedFilter() {
        advancedFilterEntityIds = nil
        advancedFilterError = nil
        advancedFilterSummary = nil
    }

    public func updateAutomationRules(_ rules: [AutomationRule]) {
        automationRules = rules
        AutomationStore.save(rules)
    }

    /// Fire automation rules for timeline events that appeared since the last
    /// snapshot. On the first snapshot we only seed the seen-set so we don't
    /// fire on the historical backlog at launch. Rules run only while the app
    /// is running (documented in the Automation settings UI).
    private func evaluateAutomationRules(snapshot: SystemSnapshot) {
        let activeRules = automationRules.filter(\.enabled)
        // With no active rules, skip the per-tick seen-set rebuild entirely and
        // drop the seed so re-enabling reseeds (never fires on the backlog).
        guard !activeRules.isEmpty else {
            automationSeeded = false
            seenAutomationEventIds.removeAll()
            return
        }
        let events = snapshot.timeline
        guard automationSeeded else {
            seenAutomationEventIds = Set(events.map(\.id))
            automationSeeded = true
            return
        }
        for event in events where !seenAutomationEventIds.contains(event.id) {
            for rule in activeRules where automationRuleMatches(rule, event, in: snapshot) {
                executeAutomationAction(rule, event: event)
            }
        }
        // Reset to the current (bounded) window so the set never grows without bound.
        seenAutomationEventIds = Set(events.map(\.id))
    }

    /// Unified timeline-driven notification evaluator: posts a user
    /// notification for each newly-observed timeline event whose category is
    /// enabled, severity is high enough, and whose app is not snoozed — gated by
    /// the master toggle and the existing per-key cooldown. Friction and
    /// agent-budget alerts are threshold/rate-driven and handled separately.
    private func evaluateTimelineNotifications(snapshot: SystemSnapshot) {
        // While notifications are off, skip the per-tick seen-set rebuild and
        // drop the seed so re-enabling reseeds (never alerts on the backlog).
        guard notificationsEnabled else {
            notificationsSeeded = false
            seenNotificationEventIds.removeAll()
            return
        }
        let events = snapshot.timeline
        // Seed-guard: ignore the backlog present on the first snapshot so we
        // don't alert for events that predate this session.
        guard notificationsSeeded else {
            seenNotificationEventIds = Set(events.map(\.id))
            notificationsSeeded = true
            return
        }
        for event in events where !seenNotificationEventIds.contains(event.id) {
            considerTimelineNotification(event, in: snapshot)
        }
        seenNotificationEventIds = Set(events.map(\.id))
    }

    private func considerTimelineNotification(_ event: TimelineEvent, in snapshot: SystemSnapshot) {
        guard let category = notificationCategory(for: event) else { return }
        // Severity floor: only Warning/Critical events notify.
        guard event.severity == .warning || event.severity == .critical else { return }

        let bundleId = event.entityId
            .flatMap { id in snapshot.entities.first { $0.entityId == id } }
            .flatMap { $0.bundleId }
        if let bundleId, isSnoozed(bundleId: bundleId) { return }

        let cooldownKey = "\(category.rawValue):\(bundleId ?? event.entityId ?? "system")"
        let now = Date()
        if let last = lastTimelineNotificationDates[cooldownKey],
            now.timeIntervalSince(last) < anomalyNotificationCooldown
        {
            return
        }
        lastTimelineNotificationDates[cooldownKey] = now
        postUserNotification(
            identifier: "timeline-\(cooldownKey)-\(event.timestampMillis)",
            title: category.notificationTitle,
            body: event.detail.isEmpty ? event.title : event.detail
        )
    }

    /// Map a timeline event to its notification category, honoring the
    /// per-category enable toggles. Returns nil when the category is off or not
    /// a notifiable kind. Restart loops are Lifecycle events distinguished by
    /// title (the engine emits "restart loop" lifecycle events).
    private func notificationCategory(for event: TimelineEvent) -> NotificationCategory? {
        switch event.category {
        case .thermal: return notifyThermal ? .thermal : nil
        case .regression: return notifyRegression ? .regression : nil
        case .network: return notifyNetwork ? .network : nil
        case .lifecycle:
            let isRestartLoop = event.title.lowercased().contains("restart")
                || event.detail.lowercased().contains("restart loop")
            return (isRestartLoop && notifyRestartLoop) ? .restartLoop : nil
        default:
            return nil
        }
    }

    private func isSnoozed(bundleId: String) -> Bool {
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        return notificationSnoozes.contains { $0.bundleId == bundleId && $0.untilMillis > nowMillis }
    }

    /// Snooze all notifications for an app (by bundle id) for `hours`. Replaces
    /// any existing entry for the same bundle and persists.
    public func snoozeNotifications(bundleId: String, displayName: String, hours: Double) {
        let untilMillis = UInt64((Date().timeIntervalSince1970 + hours * 3600) * 1000)
        notificationSnoozes.removeAll { $0.bundleId == bundleId }
        notificationSnoozes.append(
            NotificationSnooze(
                bundleId: bundleId, displayName: displayName, untilMillis: untilMillis))
        persistSnoozes()
    }

    /// Active (non-expired) snoozes, for the settings list.
    public var activeNotificationSnoozes: [NotificationSnooze] {
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        return notificationSnoozes.filter { $0.untilMillis > nowMillis }
    }

    public func clearSnooze(bundleId: String) {
        notificationSnoozes.removeAll { $0.bundleId == bundleId }
        persistSnoozes()
    }

    private func persistSnoozes() {
        // Drop expired entries opportunistically so the store stays bounded.
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        notificationSnoozes.removeAll { $0.untilMillis <= nowMillis }
        NotificationSnoozeStore.save(notificationSnoozes)
    }

    /// Post a user notification, reusing the master-toggle + bundle-id guards.
    private func postUserNotification(identifier: String, title: String, body: String) {
        guard notificationsEnabled, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    /// Per-agent FinOps guardrail: derive each AI agent's cost/token rate from
    /// recent persisted history and fire the rule's action (+ a notification)
    /// when it exceeds the budget threshold. Rates can't be metered per call, so
    /// they're computed by diffing the cumulative agent_cost totals over time.
    private func evaluateAgentBudgetRules(snapshot: SystemSnapshot) {
        let budgetRules = automationRules.filter {
            $0.enabled && $0.event == .agentBudget && $0.budgetThreshold > 0
        }
        guard !budgetRules.isEmpty else { return }
        let nowMillis = snapshot.capturedAtMillis
        // Baseline window: the last hour of persisted samples.
        let windowStartMillis = nowMillis >= 3_600_000 ? nowMillis - 3_600_000 : 0
        let now = Date()

        for rule in budgetRules {
            let metric = AgentBudgetMetric(rawValue: rule.budgetMetric) ?? .costPerHour
            let scope = rule.titleContains
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for entity in snapshot.entities {
                guard entity.entityKind == .aiAgent, let cost = entity.agentCost else { continue }
                if !scope.isEmpty, !entity.displayName.lowercased().contains(scope) { continue }
                guard
                    let baseline = agentBudgetBaseline(
                        entityId: entity.entityId,
                        metric: metric,
                        sinceMillis: windowStartMillis
                    )
                else { continue }
                let elapsedSeconds = Double(nowMillis - baseline.millis) / 1000.0
                // Need a meaningful window before a rate is trustworthy.
                guard elapsedSeconds >= 300 else { continue }
                let delta = agentMetricValue(cost, metric) - baseline.value
                guard delta > 0 else { continue }
                let ratePerHour = delta / (elapsedSeconds / 3600.0)
                guard ratePerHour > rule.budgetThreshold else { continue }

                let cooldownKey = "\(rule.id.uuidString):\(entity.entityId)"
                if let last = lastBudgetBreachDates[cooldownKey],
                    now.timeIntervalSince(last) < anomalyNotificationCooldown
                {
                    continue
                }
                lastBudgetBreachDates[cooldownKey] = now

                fireBudgetNotification(
                    entity: entity, rule: rule, metric: metric, rate: ratePerHour)
                // The configured action runs regardless of notification settings.
                let event = TimelineEvent(
                    id: "agent-budget:\(cooldownKey):\(nowMillis)",
                    timestampMillis: nowMillis,
                    category: .anomaly,
                    severity: .warning,
                    entityId: entity.entityId,
                    title: "AI agent budget exceeded: \(entity.displayName)",
                    detail: budgetBreachDetail(
                        metric: metric, rate: ratePerHour, threshold: rule.budgetThreshold)
                )
                executeAutomationAction(rule, event: event)
            }
        }
    }

    /// The cumulative value of the watched metric on an agent-cost summary.
    private func agentMetricValue(_ cost: AgentCostSummary, _ metric: AgentBudgetMetric) -> Double {
        switch metric {
        case .costPerHour: return Double(cost.costUsd)
        case .tokensPerHour: return Double(cost.totalInputTokens + cost.totalOutputTokens)
        }
    }

    /// Oldest persisted sample of this agent within the window that carries an
    /// agent_cost, used as the rate baseline. `historySnapshots` is ascending,
    /// so the first match is the oldest.
    private func agentBudgetBaseline(
        entityId: String,
        metric: AgentBudgetMetric,
        sinceMillis: UInt64
    ) -> (millis: UInt64, value: Double)? {
        for snapshot in historySnapshots where snapshot.capturedAtMillis >= sinceMillis {
            if let entity = snapshot.entities.first(where: { $0.entityId == entityId }),
                let cost = entity.agentCost
            {
                return (snapshot.capturedAtMillis, agentMetricValue(cost, metric))
            }
        }
        return nil
    }

    private func budgetRateLabel(metric: AgentBudgetMetric, rate: Double) -> String {
        switch metric {
        case .costPerHour: return String(format: "$%.2f/hr", rate)
        case .tokensPerHour: return String(format: "%.0f tokens/hr", rate)
        }
    }

    private func budgetBreachDetail(metric: AgentBudgetMetric, rate: Double, threshold: Double)
        -> String
    {
        "Rate \(budgetRateLabel(metric: metric, rate: rate)) exceeds the \(budgetRateLabel(metric: metric, rate: threshold)) limit (derived from recent history)."
    }

    private func fireBudgetNotification(
        entity: EntitySnapshot,
        rule: AutomationRule,
        metric: AgentBudgetMetric,
        rate: Double
    ) {
        recordLocalDiagnosticsEvent(
            level: .warn,
            subsystem: .ui,
            eventType: "agent-budget-breach",
            message: "An AI agent exceeded its budget.",
            entityId: entity.entityId,
            fields: [
                DiagnosticsField(key: "rule", value: rule.id.uuidString),
                DiagnosticsField(key: "metric", value: metric.rawValue),
                DiagnosticsField(key: "rate", value: budgetRateLabel(metric: metric, rate: rate)),
                DiagnosticsField(
                    key: "threshold",
                    value: budgetRateLabel(metric: metric, rate: rule.budgetThreshold)),
            ]
        )
        guard notifyAgentBudget else { return }
        if let bundleId = entity.bundleId, isSnoozed(bundleId: bundleId) { return }
        postUserNotification(
            identifier: "agent-budget-\(rule.id.uuidString)-\(entity.entityId)",
            title: "AI Agent Budget Alert",
            body:
                "\(entity.displayName) is at \(budgetRateLabel(metric: metric, rate: rate)) — over the \(budgetRateLabel(metric: metric, rate: rule.budgetThreshold)) limit."
        )
    }

    private func automationRuleMatches(
        _ rule: AutomationRule,
        _ event: TimelineEvent,
        in snapshot: SystemSnapshot
    ) -> Bool {
        // Category gate. `.networkConnection` targets the `.network` category;
        // every other concrete event matches a category whose key equals its
        // raw value.
        if let requiredCategory = requiredCategoryKey(for: rule.event),
            requiredCategory != timelineCategoryKey(event.category)
        {
            return false
        }

        // Title/detail substring gate (shared by all rules).
        let needle = rule.titleContains.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !needle.isEmpty,
            !(event.title.lowercased().contains(needle)
                || event.detail.lowercased().contains(needle))
        {
            return false
        }

        // Connection-specific predicates (signing class + remote host) resolve
        // against the connecting entity in the snapshot — a pure lookup, no
        // codesign at match time.
        if rule.event == .networkConnection {
            return connectionPredicatesMatch(rule, event, in: snapshot)
        }
        return true
    }

    /// The timeline-category key a rule's event must match, or `nil` for `.any`
    /// (no category constraint).
    private func requiredCategoryKey(for event: AutomationEvent) -> String? {
        switch event {
        case .any: return nil
        case .networkConnection: return "network"
        default: return event.rawValue
        }
    }

    /// Evaluate the signing-class and remote-host predicates for a
    /// network-connection rule against the event's entity. An empty predicate
    /// means "any"; a rule with neither predicate matches every connection
    /// event that passed the category/title gates.
    private func connectionPredicatesMatch(
        _ rule: AutomationRule,
        _ event: TimelineEvent,
        in snapshot: SystemSnapshot
    ) -> Bool {
        if rule.signingClasses.isEmpty, rule.remoteHostContains.isEmpty {
            return true
        }
        // Both predicates require the entity; if it's gone from the snapshot we
        // can't verify, so don't fire (avoids false positives on stale events).
        guard let entityId = event.entityId,
            let entity = snapshot.entities.first(where: { $0.entityId == entityId })
        else {
            return false
        }
        if !rule.signingClasses.isEmpty,
            !rule.signingClasses.contains(entity.signingClassification)
        {
            return false
        }
        if !rule.remoteHostContains.isEmpty {
            let host = rule.remoteHostContains
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hit = entity.networkConnections.contains { connection in
                connection.remote?.lowercased().contains(host) ?? false
            }
            if !hit { return false }
        }
        return true
    }

    private func timelineCategoryKey(_ category: TimelineCategory) -> String {
        switch category {
        case .lifecycle: return "lifecycle"
        case .friction: return "friction"
        case .host: return "host"
        case .thermal: return "thermal"
        case .anomaly: return "anomaly"
        case .network: return "network"
        case .regression: return "regression"
        @unknown default: return "any"
        }
    }

    private func executeAutomationAction(_ rule: AutomationRule, event: TimelineEvent) {
        let value = rule.actionValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let process = Process()
        switch rule.actionKind {
        case .shortcut:
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = ["run", value]
        case .shell:
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", value]
        }
        let launchErrorCode: Int?
        do {
            try process.run()
            launchErrorCode = nil
        } catch {
            launchErrorCode = (error as NSError).code
        }
        // Keep identifiers and outcome, never the command, shortcut name or event title.
        recordLocalDiagnosticsEvent(
            level: launchErrorCode == nil ? .info : .warn,
            subsystem: .ui,
            eventType: "automation-rule",
            message: launchErrorCode.map { "Automation failed to launch (code \($0))." }
                ?? "Automation triggered \(rule.actionKind.label.lowercased()).",
            entityId: event.entityId,
            fields: [
                DiagnosticsField(key: "rule", value: rule.id.uuidString),
                DiagnosticsField(key: "action_kind", value: rule.actionKind.rawValue),
                DiagnosticsField(key: "action_value", value: "<redacted>"),
                DiagnosticsField(key: "event", value: timelineCategoryKey(event.category)),
            ]
        )
    }

    public func exportDiagnostics(limit: UInt32 = 1000) {
        exportController.exportDiagnostics(privacyTier: exportPrivacyTier, limit: limit)
    }

    public func clearDiagnostics() {
        _ = clearDiagnosticsChecked()
    }

    func clearDiagnosticsChecked() -> Bool {
        if let error = bridge.clearDiagnostics() {
            lastError = error
            return false
        }
        diagnosticsEvents = []
        diagnosticsRecentWarningCount = 0
        diagnosticsRecentErrorCount = 0
        diagnosticsOverview = bridge.diagnosticsOverview()
        diagnosticsLoadError = nil
        sessionLogAnalysisError = nil
        uiPerformanceBudgetDiagnostics = .empty
        return true
    }

    private func cancelHistoryRequests() {
        if historyLoadPhase.isRefreshing { lastHistoryLoadDate = .distantPast }
        historyLoadPhase.cancel()
        historyLoadTask?.cancel()
        historyLoadTask = nil
        historyDiffTask?.cancel()
        historyDiffTask = nil
        historySnapshotDiffIsLoading = false
    }

    public func clearHistory() {
        _ = clearHistoryChecked()
    }

    func clearHistoryChecked() -> Bool {
        if let error = bridge.clearHistory() {
            lastError = error
            return false
        }
        cancelHistoryRequests()
        recentlyFinishedTask.cancel()
        recentlyFinished = []
        historySnapshots = []
        historyLoadPhase = .settled(status: nil, error: "Persisted history was cleared.")
        historyRangeSummary = nil
        historyStoreSummary = nil
        historyMaintenanceReport = nil
        historyHasMore = false
        historyLastLoadDurationMillis = 0
        historyUiDiagnostics = .empty
        historySnapshotDiff = nil
        historySnapshotDiffError = nil
        historyCompareBeforeMillis = nil
        historyCompareAfterMillis = nil
        timelinePayloadDiagnostics = .empty
        uiPerformanceBudgetDiagnostics = .empty
        loadDiagnostics(force: true)
        return true
    }

    public func setHistoryVisible(_ visible: Bool) {
        historyVisible = visible
        if visible {
            ensureHistoryLoaded()
        } else {
            cancelHistoryRequests()
        }
    }

    public func ensureHistoryLoaded() {
        let needsInitialLoad = historySnapshots.isEmpty && historyRangeSummary == nil
        loadHistory(force: needsInitialLoad)
    }

    public func setDiagnosticsVisible(_ visible: Bool) {
        diagnosticsVisible = visible
        updateLagMonitoringState()
    }

    public func exportSupportBundle(_ settings: SettingsStore, diagnosticsLimit: UInt32 = 1_500) {
        let context = ExportSupportBundleContext(
            diagnosticsOverview: diagnosticsOverview,
            diagnosticsRecentWarningCount: diagnosticsRecentWarningCount,
            diagnosticsRecentErrorCount: diagnosticsRecentErrorCount,
            runtimeLagMetrics: runtimeLagMetrics,
            uiPerformanceBudgetDiagnostics: uiPerformanceBudgetDiagnostics,
            notificationAuthorizationStatus: notificationAuthorizationStatus,
            lastDiagnosticsQueryDate: lastDiagnosticsQueryDate,
            lastSessionLogAnalysisCompletedDate: lastSessionLogAnalysisCompletedDate,
            sessionLogAnalysisError: sessionLogAnalysisError,
            sessionLogSummary: sessionLogSummary,
            historyWindowSeconds: historyWindowSeconds,
            historySnapshots: historySnapshots,
            historyLoadError: historyLoadError,
            historyRangeSummary: historyRangeSummary,
            historyMaintenanceReport: historyMaintenanceReport,
            telemetryVerificationStatus: telemetryVerificationStatus
        )
        switch exportController.exportSupportBundle(
            settings,
            diagnosticsLimit: diagnosticsLimit,
            context: context
        ) {
        case .success(let packageURL):
            recordLocalDiagnosticsEvent(
                level: .info,
                subsystem: .ui,
                eventType: "support-bundle-exported",
                message: "Exported a support bundle.",
                fields: [
                    DiagnosticsField(key: "path", value: packageURL.path),
                    DiagnosticsField(key: "history_snapshot_count", value: String(historySnapshots.count)),
                    DiagnosticsField(key: "diagnostics_event_count", value: String(diagnosticsEvents.count)),
                ]
                ,
                sensitive: true
            )
        case .cancelled:
            return
        case .failure(let message):
            lastError = message
            recordLocalDiagnosticsEvent(
                level: .error,
                subsystem: .ui,
                eventType: "support-bundle-export-failed",
                message: "Failed to export a support bundle.",
                fields: [
                    DiagnosticsField(key: "error", value: message),
                ]
            )
        }
    }

    public func applyNotificationSettings(_ settings: SettingsStore) {
        notificationsEnabled = settings.notificationsEnabled
        frictionNotificationThreshold = settings.frictionNotificationThreshold
        notifyThermal = settings.notifyThermal
        notifyRegression = settings.notifyRegression
        notifyRestartLoop = settings.notifyRestartLoop
        notifyNetwork = settings.notifyNetwork
        notifyAgentBudget = settings.notifyAgentBudget
        if settings.notificationsEnabled {
            flushSuppressedAnomalySummaryIfNeeded(force: true)
            requestNotificationPermissionIfNeeded(trigger: "notifications-enabled")
        } else {
            notificationAuthorizationStatus = "disabled"
            recordLocalDiagnosticsEvent(
                level: .info,
                subsystem: .ui,
                eventType: "notification-settings-disabled",
                message: "Notifications are disabled in settings."
            )
        }
    }

    public func applyRuntimeCollectionSettings(_ settings: SettingsStore) {
        configureRuntimeCollection(settings)
        updateLagMonitoringState()
        refresh(force: true)
    }

    public func applyStoragePolicySettings(_ settings: SettingsStore) {
        storageScheduledScansEnabled = settings.storageScheduledScansEnabled
        storageScheduledScanIntervalSeconds =
            SettingsStore.normalizedStorageScheduledScanIntervalHours(
                settings.storageScheduledScanIntervalHours
            ) * 3600

        restartStorageScheduledScan()
    }

    private func restartStorageScheduledScan() {
        guard storageScheduledScansEnabled, refreshTask.current != nil else {
            storageScheduledScanTask.cancel()
            return
        }

        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-scheduled-scans-enabled",
            message: "Storage scheduled scans are enabled.",
            fields: [
                DiagnosticsField(
                    key: "interval_hours",
                    value: String(format: "%.1f", storageScheduledScanIntervalSeconds / 3600)
                )
            ]
        )
        storageScheduledScanTask.schedule(owner: self, interval: { $0.storageScheduledScanSleepNanos() }) {
            $0.runScheduledStorageHygieneScanIfDue()
        }
    }

    public func applyIntegrationSettings(_ settings: SettingsStore) {
        let chromiumEndpoint = settings.chromiumEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let privilegedHelperPath = settings.privilegedHelperPath.trimmingCharacters(in: .whitespacesAndNewlines)

        browserTabAutomationEnabled = settings.browserTabAutomationEnabled
        if !browserTabAutomationEnabled {
            browserTabAutomationTask?.cancel()
            browserTabAutomationTask = nil
            browserTabAutomationSummary = nil
            browserTabAutomationError = nil
            lastPublishedBrowserTabAutomationSignature = nil
            bridge.updateBrowserTabContext([])
        } else {
            refreshBrowserTabAutomation(force: true)
        }

        bridge.configureChromiumEndpoint(chromiumEndpoint.isEmpty ? nil : chromiumEndpoint)
        bridge.configureDockerSocketPath(SettingsStore.normalizedDockerSocketPath(settings.dockerSocketPath))
        bridge.configurePrivilegedHelper(
            path: privilegedHelperPath.isEmpty ? nil : privilegedHelperPath,
            enabled: settings.privilegedHelperEnabled
        )

        let chau7Endpoint = settings.chau7Endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        bridge.configureChau7Endpoint(chau7Endpoint.isEmpty ? nil : chau7Endpoint)

        // Binary reputation: only forward the key when the feature is enabled,
        // and read it from the Keychain (never UserDefaults). An empty key
        // disables lookups engine-side.
        let virusTotalKey =
            settings.binaryReputationEnabled
            ? (KeychainHelper.retrieve(account: KeychainHelper.binaryReputationAccount) ?? "")
            : ""
        bridge.setBinaryReputationConfig(
            enabled: settings.binaryReputationEnabled,
            apiKey: virusTotalKey
        )
        let telemetryEndpoint = SettingsStore.normalizedTelemetryEndpoint(settings.telemetryEndpoint)
        self.telemetryEnabled = settings.telemetryEnabled
        self.telemetryEndpoint = telemetryEndpoint
        bridgeRequests.cancel(.telemetry)
        telemetryVerificationStatus = nil
        bridge.configureTelemetry(
            endpoint: telemetryEndpoint,
            enabled: settings.telemetryEnabled,
            exportIntervalSeconds: SettingsStore.normalizedTelemetryExportIntervalSeconds(
                settings.telemetryExportIntervalSeconds
            )
        )

        updateLagMonitoringState()
        refresh(force: true)
    }

    public func verifyTelemetryExport(_ settings: SettingsStore) {
        applyIntegrationSettings(settings)
        telemetryVerificationStatus = "Verifying..."
        let worker = telemetryWorker
        let bridge = self.bridge
        bridgeRequests.replace(.telemetry) { [weak self] in
            guard let result = await worker.read({
                bridge.verifyTelemetryExport()
            }), !Task.isCancelled else { return }
            guard let self else { return }
            if let result, !result.isEmpty {
                self.telemetryVerificationStatus = "Verification failed: \(result)"
                self.lastError = result
            } else {
                self.telemetryVerificationStatus = "Verification succeeded."
            }
            self.loadDiagnostics(force: true)
        }
    }

    private func configureRuntimeCollection(_ settings: SettingsStore) {
        bridge.configureRuntimeCollection(
            fullCollection: settings.collectionProfile == .full,
            adaptiveCadence: settings.adaptiveCadenceEnabled,
            activeTickMillis: SettingsStore.milliseconds(
                from: settings.engineActiveIntervalSeconds,
                minimumSeconds: SettingsStore.minimumEngineTickSeconds
            ),
            idleTickMillis: SettingsStore.milliseconds(
                from: settings.engineIdleIntervalSeconds,
                minimumSeconds: SettingsStore.minimumEngineTickSeconds
            ),
            lowPowerTickMillis: SettingsStore.milliseconds(
                from: settings.engineLowPowerIntervalSeconds,
                minimumSeconds: SettingsStore.minimumEngineTickSeconds
            ),
            gpuSampleIntervalMillis: SettingsStore.milliseconds(
                from: settings.gpuSampleIntervalSeconds,
                minimumSeconds: SettingsStore.minimumGPUSampleIntervalSeconds
            ),
            gpuSampleLowPowerIntervalMillis: SettingsStore.milliseconds(
                from: settings.gpuSampleLowPowerIntervalSeconds,
                minimumSeconds: SettingsStore.minimumGPUSampleIntervalSeconds
            )
        )
    }

    public func refreshLocalMcpClientStatuses() {
        localMcpController.refreshClientStatuses()
    }

    public func registerSupportedLocalMcpClients() {
        localMcpController.registerSupportedClients()
        consumeLocalMcpError()
    }

    public func applyLocalMcpClientRegistrationSettings(_ settings: SettingsStore) {
        let modeChanged = localMcpOperatorActionsEnabled != settings.localMcpOperatorActionsEnabled
        localMcpOperatorActionsEnabled = settings.localMcpOperatorActionsEnabled
        if modeChanged {
            ensureLocalMcpServer(force: true)
        }
        localMcpController.applyClientRegistrationSettings(settings)
        consumeLocalMcpError()
    }

    public func copyLocalMcpConfigSnippet(providerId: String) {
        localMcpController.copyConfigSnippet(providerId: providerId)
        consumeLocalMcpError()
    }

    public func refresh(force: Bool = false) {
        if windowsVisible { processResponsiveness.refresh() }
        ensureLocalMcpServer()
        let refreshStartedAt = CFAbsoluteTimeGetCurrent()
        if refreshInFlight {
            if force {
                pendingForcedRefresh = true
            }
            return
        }

        refreshInFlight = true
        let includeOperatorState = shouldRefreshOperatorState(force: force)
        // The per-payload byte-count walk only feeds the Diagnostics tab and
        // telemetry mirror; skip it when neither is watching.
        let collectPayloadDiagnostics = diagnosticsVisible || telemetryEnabled
        let publishFullSnapshot = force
            || !fullSnapshotDemandReasons.isEmpty
        let fetchEvaluatorSnapshot = force
            || ticksSinceFullSnapshot >= fullSnapshotFloorTicks
        let worker = snapshotRefreshWorker
        refreshFetchTask.fetch(owner: self, operation: {
            try await worker.refresh(
                force: force,
                includeOperatorState: includeOperatorState,
                collectPayloadDiagnostics: collectPayloadDiagnostics,
                publishFullSnapshot: publishFullSnapshot,
                fetchEvaluatorSnapshot: fetchEvaluatorSnapshot
            )
        }) { state, result in
            switch result {
            case .success(let snapshot):
                state.applySnapshotRefreshResult(snapshot, refreshStartedAt: refreshStartedAt, force: force)
            case .failure(let error):
                let failure = error as? SnapshotRefreshFailure
                state.recordUiRefreshTelemetry(
                    outcome: .failed,
                    timings: failure?.timings ?? .zero,
                    payload: nil,
                    monitorFetchDiagnostics: nil,
                    publishMillis: 0,
                    uiRefreshMillis: (CFAbsoluteTimeGetCurrent() - refreshStartedAt) * 1_000,
                    hotSlicesPublished: false
                )
                state.lastError = failure?.message ?? error.localizedDescription
                state.completeSnapshotRefresh()
            }
        }
    }

    private func ensureLocalMcpServer(force: Bool = false) {
        localMcpController.ensureServer(
            force: force,
            operatorActionsEnabled: localMcpOperatorActionsEnabled
        )
        consumeLocalMcpError()
    }

    private func consumeLocalMcpError() {
        if let error = localMcpController.consumeLastError() {
            lastError = error
        }
    }

    private func shouldRefreshOperatorState(force: Bool) -> Bool {
        force || Date().timeIntervalSince(lastOperatorStateRefreshDate) >= operatorStateRefreshInterval
    }

    private func applySnapshotRefreshResult(
        _ result: SnapshotRefreshResult,
        refreshStartedAt: CFAbsoluteTime,
        force: Bool
    ) {
        expireRepositoryReads()
        refreshLiveStorageVolumeCapacityIfNeeded(force: force)
        switch result {
        case let .noChange(timings, monitorPayload, updatedRuntimeLagMetrics):
            let monitorFetchDiagnostics = monitorPayload.map(applyMonitorUiPayload)
            if runtimeLagMetrics != updatedRuntimeLagMetrics {
                runtimeLagMetrics = updatedRuntimeLagMetrics
            }
            recordUiRefreshTelemetry(
                outcome: .noChange,
                timings: timings,
                payload: nil,
                monitorFetchDiagnostics: monitorFetchDiagnostics,
                publishMillis: 0,
                uiRefreshMillis: (CFAbsoluteTimeGetCurrent() - refreshStartedAt) * 1_000,
                hotSlicesPublished: false
            )
            completeSnapshotRefresh()
            return
        case let .updated(payload):
            let decodeStartedAt = CFAbsoluteTimeGetCurrent()
            var monitorFetchDiagnostics: MonitorUiPayloadFetchDiagnostics?
            if let monitorPayload = payload.monitorPayload {
                monitorFetchDiagnostics = applyMonitorUiPayload(monitorPayload)
            }
            let monitorDecodeMillis = (CFAbsoluteTimeGetCurrent() - decodeStartedAt) * 1000.0
            let publishStartedAt = CFAbsoluteTimeGetCurrent()
            var didPublishHotSlices = false
            if let refreshedSnapshot = payload.snapshot {
                didPublishHotSlices = publishSnapshotSlices(
                    refreshedSnapshot,
                    publishHotSlices: true,
                    forceHotPublication: force
                )
                if didPublishHotSlices {
                    snapshot = refreshedSnapshot
                }
                ticksSinceFullSnapshot = 0
                if didPublishHotSlices {
                    applyLocalFrontmostState(
                        appName: lastPublishedFrontmostAppName,
                        windowTitle: lastPublishedWindowTitle
                    )
                }
            } else if let evaluatorSnapshot = payload.evaluatorSnapshot {
                publishSnapshotSlices(evaluatorSnapshot, publishHotSlices: false)
                ticksSinceFullSnapshot = 0
            } else {
                ticksSinceFullSnapshot += 1
            }
            runtimeLagMetrics = payload.runtimeLagMetrics
            if let operatorState = payload.operatorState {
                diagnosticsOverview = operatorState.diagnosticsOverview
                historyStoreSummary = operatorState.historyStoreSummary
                lastOperatorStateRefreshDate = Date()
                let now = lastOperatorStateRefreshDate
                pruneExpiredCooldowns(&lastAnomalyNotificationDates, now: now, interval: anomalyNotificationCooldown)
                pruneExpiredCooldowns(&lastBudgetBreachDates, now: now, interval: anomalyNotificationCooldown)
                pruneExpiredCooldowns(&lastTimelineNotificationDates, now: now, interval: anomalyNotificationCooldown)
                localMcpController.refreshHealthSnapshot()
                refreshRepositoryInventorySignalsIfQuiescent()
                refreshStorageEstimateIfQuiescent()
                // Operator and evaluator ticks can stay out of phase. Use the
                // next fresh snapshot without forcing another bridge read.
                reportPrunePending = true
            }

            if let evaluatorInput = payload.snapshot ?? payload.evaluatorSnapshot {
                if reportPrunePending {
                    reportPrunePending = false
                    pruneOnDemandReportCaches(snapshot: evaluatorInput)
                }
                evaluateAutomationRules(snapshot: evaluatorInput)
                evaluateAgentBudgetRules(snapshot: evaluatorInput)
                evaluateTimelineNotifications(snapshot: evaluatorInput)
            }

            if lagMonitoringActive,
               let refreshedSnapshot = payload.snapshot,
               let bridgeFetchMillis = payload.timings.fullSnapshotFetchMillis {
                publishUiLagMetrics(
                    snapshot: refreshedSnapshot,
                    bridgeFetchMillis: bridgeFetchMillis,
                    uiRefreshMillis: (CFAbsoluteTimeGetCurrent() - refreshStartedAt) * 1000.0,
                    refreshStartedAt: refreshStartedAt
                )
            }
            if let monitorFetchDiagnostics {
                let renderPublishMillis = (CFAbsoluteTimeGetCurrent() - publishStartedAt) * 1000.0
                recordUiPerformancePayloadDiagnostics(
                    fetchDiagnostics: monitorFetchDiagnostics,
                    decodeMillis: monitorDecodeMillis,
                    renderPublishMillis: renderPublishMillis
                )
            }
            if let evaluatorInput = payload.snapshot ?? payload.evaluatorSnapshot {
                diffAnomalyStates(snapshot: evaluatorInput)
                flushSuppressedAnomalySummaryIfNeeded()
            }
            let publishMillis = (CFAbsoluteTimeGetCurrent() - publishStartedAt) * 1000.0
            let uiRefreshMillis = (CFAbsoluteTimeGetCurrent() - refreshStartedAt) * 1000.0
            recordUiRefreshTelemetry(
                outcome: .updated,
                timings: payload.timings,
                payload: payload,
                monitorFetchDiagnostics: monitorFetchDiagnostics,
                publishMillis: publishMillis,
                uiRefreshMillis: uiRefreshMillis,
                hotSlicesPublished: didPublishHotSlices
            )
            lastError = nil
            completeSnapshotRefresh()
        }
    }

    private func applyMonitorUiPayload(_ payload: MonitorUiRefreshPayload) -> MonitorUiPayloadFetchDiagnostics {
        switch payload {
        case let .snapshot(snapshot, diagnostics):
            monitorViewModel = MonitorViewModel(snapshot: snapshot)
            return diagnostics
        case let .delta(delta, diagnostics):
            monitorViewModel.apply(delta: delta)
            return diagnostics
        }
    }

    /// Register a view's need for the full SystemSnapshot decode. The first
    /// live token forces an immediate refresh so a newly-shown tab never
    /// waits out the floor cadence on stale data.
    public func beginFullSnapshotDemand(reason: String = "unspecified") -> UUID {
        let token = UUID()
        let wasEmpty = fullSnapshotDemandReasons.isEmpty
        fullSnapshotDemandReasons[token] = reason
        if wasEmpty {
            refresh(force: true)
        }
        return token
    }

    public func endFullSnapshotDemand(_ token: UUID) {
        fullSnapshotDemandReasons.removeValue(forKey: token)
    }

    private func completeSnapshotRefresh() {
        refreshInFlight = false
        if pendingForcedRefresh {
            pendingForcedRefresh = false
            refresh(force: true)
        }
    }

    /// Event-driven git-signal refresh: when FSEvents recorded changes under
    /// watched roots and the filesystem has been quiet for a beat, re-derive
    /// the lightweight repository inventory (branch/dirty/fingerprints) and
    /// merge it into the displayed report — without a full storage scan.
    /// Checked on the operator-state cadence (~30s), so worst-case freshness
    /// is quiescence window + one cadence tick.
    private func refreshRepositoryInventorySignalsIfQuiescent() {
        guard let report = storageHygieneReport else { return }
        guard !storageHygieneIsLoading, !storageHygieneIsVerifyingCache, storageScanJob == nil else { return }
        guard let lastChange = StorageRootChangeJournal.lastChangeMillis() else { return }
        guard lastChange > lastInventorySignalRefreshMillis else { return }
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        // Require quiescence, not just an event: builds fire FSEvents storms.
        guard nowMillis >= lastChange + 45_000 else { return }
        lastInventorySignalRefreshMillis = nowMillis

        let roots = report.roots
        // Same bounded depth the scheduled verification pass uses.
        let maxDepth: UInt32 = 5
        let bridge = self.bridge
        let publisher = StorageHygieneMainActorPublisher(self)
        repositoryInventorySignalTask?.cancel()
        repositoryInventorySignalTask = Task.detached(priority: .utility) { [bridge, publisher] in
            await publisher.publishRepositoryInventoryRefreshState(
                RepositoryInventoryRefreshState(
                    phase: .refreshingChangedRepositories,
                    checkedRepositoryCount: 0,
                    changedRepositoryCount: 0,
                    missingRepositoryCount: 0,
                    sampleRoots: []
                )
            )
            let inventory = bridge.repositoryInventoryJSON(roots: roots, maxDepth: maxDepth)
            guard !Task.isCancelled else { return }
            guard let decoded = Self.decodeRepositoryInventoryReport(inventory) else {
                await publisher.publishRepositoryInventoryRefreshState(nil)
                return
            }
            await publisher.publishInventoryVerification(decoded, signalOnly: true)
            await publisher.publishRepositoryInventoryRefreshState(nil)
        }
    }

    private static let storageEstimateQuietMillis: UInt64 = 45_000
    private static let storageSituationLiveRefreshIntervalNanos: UInt64 = 10_000_000_000
    private static let storageSituationMaintenanceInitialDelayNanos: UInt64 = 5_000_000_000
    private static let storageSituationBacklogNormalRetryNanos: UInt64 = 30_000_000_000
    private static let storageSituationBacklogSlowRetryNanos: UInt64 = 75_000_000_000
    private static let storageSituationBacklogPressureRetryNanos: UInt64 = 120_000_000_000
    private static let storageSituationMaintenanceIdleNanos: UInt64 = 45_000_000_000
    private static let storageBacklogDecisionDiagnosticCooldownMillis: UInt64 = 120_000
    private static let storageVolumeCapacityRefreshInterval: TimeInterval = 5

    /// Low-impact storage freshness loop. FSEvents only marks roots dirty; this
    /// keeps the displayed status honest without launching a storage report.
    /// Complete, fast, and forensic report scans are explicit operator actions
    /// unless scheduled scans are enabled.
    private func refreshStorageEstimateIfQuiescent() {
        guard let report = storageHygieneReport else { return }
        updateStorageEstimateStatus(report: report)
    }

    private func updateStorageEstimateStatus(report: StorageHygieneReportModel? = nil) {
        if let job = storageScanJob, job.isActive {
            // Both journal reads synchronously flush pending filesystem events.
            _ = StorageRootChangeJournal.summary()
            _ = StorageRootChangeJournal.lastChangeMillis()
            storageEstimateStatus = StorageEstimateStatus(
                confidence: .refreshing,
                title: "Refreshing",
                detail: "\(job.progress.phase) · \(job.progress.currentPathHint ?? "checking changed storage paths")"
            )
            return
        }

        let currentReport = report ?? storageHygieneReport
        let summary = StorageRootChangeJournal.summary(sampleLimit: 3)
        let partialReport = currentReport?.isPartialResult == true

        guard summary.hasChanges, let lastChange = summary.lastChangeMillis else {
            storageEstimateStatus = StorageEstimateStatus(
                confidence: partialReport ? .partial : .verified,
                title: partialReport ? "Partial" : "Verified",
                detail: partialReport
                    ? storagePartialEstimateDetail(currentReport)
                    : "Latest storage totals come from a completed scan."
            )
            return
        }

        if let currentReport, lastChange <= currentReport.capturedAtMillis {
            storageEstimateStatus = StorageEstimateStatus(
                confidence: partialReport ? .partial : .verified,
                title: partialReport ? "Partial" : "Verified",
                detail: partialReport
                    ? storagePartialEstimateDetail(currentReport)
                    : "Latest storage totals include the recorded filesystem changes."
            )
            return
        }

        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let isQuiet = nowMillis >= lastChange + Self.storageEstimateQuietMillis
        storageEstimateStatus = StorageEstimateStatus(
            confidence: isQuiet ? .estimated : .stale,
            title: isQuiet ? "Refresh Ready" : "Watching",
            detail: isQuiet
                ? "\(summary.dirtyPathCount) changed paths are ready for a bounded changed-only refresh."
                : "\(summary.dirtyPathCount) changed paths recorded; waiting for filesystem activity to quiet."
        )
    }

    private func storagePartialEstimateDetail(_ report: StorageHygieneReportModel?) -> String {
        guard let report else {
            return "Latest storage totals are incomplete; rerun when the machine is idle."
        }
        if !report.cacheStatus.message.isEmpty {
            return report.cacheStatus.message
        }
        if report.scanMode == "forensic_partial" || report.scanMode == "forensic_verified" {
            return "Forensic scan is partial; at least one cap or budget stopped full verification."
        }
        return "Latest storage totals are incomplete; rerun when the machine is idle."
    }

    private func loadStorageSituationForDisplay(
        roots: [String], reportRoots: [String]? = nil, loadCache: Bool = false,
        scanPreview: Bool = false, inventory: Bool = false
    ) {
        let bridge = self.bridge
        // The repository fingerprint cache is keyed by the original request.
        // Situation reads and polls follow the report's resolved roots.
        let situationRoots = reportRoots ?? roots
        storageDisplay.load(owner: self, roots: situationRoots, inventory: inventory, read: {
            StorageDisplayRead.read(
                bridge: bridge, roots: situationRoots, loadCache: loadCache, scanPreview: scanPreview
            )
        }) { state, display, needsInventory in
            state.finishStorageDisplay(display, scanPreview: scanPreview)
            if needsInventory, state.storageHygieneReport?.roots == state.storageDisplay.roots {
                state.refreshRepositoryInventoryForVisibleCache(roots: roots)
            }
        }
    }

    private func finishStorageDisplay(_ display: StorageDisplayRead, scanPreview: Bool) {
        if let error = display.decodeError {
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "report-decode-failed",
                message: "Could not decode StorageSituationModel: \(Self.decodeErrorSummary(error))",
                fields: [DiagnosticsField(key: "model", value: "StorageSituationModel")]
            )
        }
        if let message = display.errorMessage {
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "storage-situation-load-failed",
                message: message
            )
        }
        if case let .hit(hit) = display.cache {
            storageDisplay.adoptCacheRoots(hit.cache.report.roots)
            publishStorageHygieneCacheHit(hit.cache, scanPreview: scanPreview)
            if let reason = hit.staleReason {
                publishStorageHygieneCacheStale(reason: reason)
            }
        }
        if let situation = display.situation {
            publishStorageSituation(situation, updateEstimate: !scanPreview)
        }
        if case let .miss(reason) = display.cache, !scanPreview {
            publishStorageHygieneCacheStale(reason: reason)
            publishStorageHygieneCacheMissAwaitingScan(reason: reason)
        }
    }

    fileprivate func publishStorageSituation(
        _ prepared: PreparedStorageSituation,
        updateEstimate: Bool
    ) {
        storageSituationRoots = storageDisplay.roots
        let situation = prepared.value
        let signature = prepared.signature

        // The compatibility report can arrive after the situation snapshot. Keep
        // its cheap volume facts live even when the situation itself is unchanged.
        if var report = storageHygieneReport, report.roots == storageDisplay.roots,
           Self.storageVolumePublishSignature(report.volumeStates)
               != Self.storageVolumePublishSignature(situation.volumeStates) {
            report.volumeStates = situation.volumeStates
            storageHygieneReport = report
        }

        if storageSituationPublishSignature == signature, storageSituation != nil {
            return
        }
        storageSituationPublishSignature = signature
        storageSituation = situation
        guard updateEstimate, storageHygieneReport == nil else { return }
        updateStorageEstimateStatus(situation: situation)
    }

    private func refreshLiveStorageVolumeCapacityIfNeeded(force: Bool) {
        let now = Date()
        guard force
                || now.timeIntervalSince(lastStorageVolumeCapacityRefreshDate)
                    >= Self.storageVolumeCapacityRefreshInterval
        else {
            return
        }
        lastStorageVolumeCapacityRefreshDate = now

        guard !storageHygieneIsLoading else { return }
        if let situation = storageSituation, storageSituationRoots == storageDisplay.roots {
            storageDisplay.refreshCapacity(owner: self, read: {
                PreparedStorageSituation(situation)
            }) { state, prepared in
                state.publishStorageSituation(prepared, updateEstimate: false)
            }
        } else if let volumes = storageHygieneReport?.volumeStates {
            storageDisplay.refreshCapacity(owner: self, read: {
                Self.refreshStorageVolumes(volumes)
            }) { state, refreshed in
                guard var report = state.storageHygieneReport,
                      Self.storageVolumePublishSignature(report.volumeStates)
                        != Self.storageVolumePublishSignature(refreshed)
                else { return }
                report.volumeStates = refreshed
                state.storageHygieneReport = report
            }
        }
    }

    nonisolated private static func refreshStorageVolumes(
        _ volumes: [StorageVolumeStateModel]
    ) -> [StorageVolumeStateModel] {
        StorageVolumeCapacityEnricher.enrich(volumes)
    }

    nonisolated static func storageSituationPublishSignature(
        _ situation: StorageSituationModel
    ) -> String {
        let summary = situation.summary
        let dirty = situation.dirtyPaths
        let topOffenders = situation.topOffenders.prefix(8)
            .map { "\($0.path)|\($0.physicalBytes)|\($0.stale ? 1 : 0)" }
            .joined(separator: ",")
        let volumes = storageVolumePublishSignature(situation.volumeStates)
        let ownership = storageOwnershipPublishSignature(situation.ownershipBreakdown)
        var fields: [String] = [
            String(situation.capturedAtMillis),
            String(situation.snapshotUpdatedAtMillis ?? 0),
            situation.storageIndexStatus,
            situation.cacheStatus.stale ? "stale" : "fresh",
            situation.cacheStatus.partial ? "partial" : "complete",
            situation.cacheStatus.message,
            String(situation.cacheStatus.latestScanMillis ?? 0),
            String(summary.sourceRootCount),
            String(summary.itemCount),
            String(summary.inventorySizeBytes),
            String(summary.safelyReclaimableNowBytes),
            String(summary.maybeReclaimableBytes),
            String(summary.reviewRequiredBytes),
            String(summary.dangerousUserDataBytes),
            String(dirty.dirtyPathCount),
            String(dirty.latestDirtyMillis ?? 0),
            String(dirty.latestEventId ?? 0),
            dirty.samplePaths.joined(separator: ","),
            dirty.unknownGap ? "gap" : "no-gap",
        ]
        fields.append(topOffenders)
        fields.append(volumes)
        fields.append(ownership)
        return fields.joined(separator: "|")
    }

    nonisolated private static func storageOwnershipPublishSignature(
        _ breakdown: StorageOwnershipBreakdownModel?
    ) -> String {
        guard let breakdown else { return "" }
        let buckets = breakdown.stableBuckets
            .map { bucket in
                let subBuckets = (bucket.subBuckets ?? [])
                    .map { "\($0.id):\($0.bytes)" }
                    .joined(separator: ";")
                return "\(bucket.id)|\(bucket.bytes)|\(bucket.reclaimableBytes)|\(bucket.confidence)|\(bucket.measuredAtMillis ?? 0)|\(subBuckets)"
            }
            .joined(separator: ",")
        let repositoryArtifacts = breakdown.stableRepositoryArtifacts
        let artifactBytes = repositoryArtifacts.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
        let reclaimableArtifactBytes = repositoryArtifacts
            .filter(\.cleanupAllowed)
            .reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
        let staleCandidates = repositoryArtifacts.filter(\.effectiveStaleCandidate)
        let staleCandidateBytes = staleCandidates.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
        let topReclaimPriority = staleCandidates.map(\.effectiveReclaimPriority).max() ?? 0
        return "\(breakdown.usedBytes)|\(breakdown.attributedBytes)|\(breakdown.unattributedBytes)|\(breakdown.reclaimableBytes)|\(breakdown.confidence)|\(breakdown.generationId ?? 0)|\(breakdown.classifierVersion ?? 0)|\(breakdown.generationStatus ?? "")|\(buckets)|artifacts:\(repositoryArtifacts.count):\(artifactBytes):\(reclaimableArtifactBytes):\(staleCandidates.count):\(staleCandidateBytes):\(topReclaimPriority)"
    }

    nonisolated private static func storageVolumePublishSignature(
        _ volumeStates: [StorageVolumeStateModel]
    ) -> String {
        volumeStates
            .map {
                "\($0.path)|\($0.totalBytes)|\($0.freeNowBytes)|\($0.availableBytes)|\($0.purgeableBytesEstimate)|\($0.importantUsageAvailableBytes ?? 0)|\($0.opportunisticUsageAvailableBytes ?? 0)"
            }
            .joined(separator: ",")
    }

    fileprivate func storageBacklogDrainDecision() -> StorageBacklogDrainDecision {
        let normalDelay = Self.storageSituationBacklogNormalRetryNanos
        let slowDelay = Self.storageSituationBacklogSlowRetryNanos
        let pressureDelay = Self.storageSituationBacklogPressureRetryNanos

        if snapshot.sequence == 0 || snapshot.capturedAtMillis == 0 {
            return makeStorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "snapshot-warming-up",
                retryDelayNanos: normalDelay
            )
        }
        if storageScanJob?.isActive == true || storageHygieneIsLoading || storageHygieneIsVerifyingCache {
            return makeStorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "storage-scan-active",
                retryDelayNanos: slowDelay
            )
        }
        if runtimeLagMetrics.selfCpuPercent >= 35 {
            return makeStorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "self-cpu",
                retryDelayNanos: pressureDelay
            )
        }

        let host = snapshot.host

        if host.thermalState == .serious || host.thermalState == .critical {
            return makeStorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "thermal-pressure",
                retryDelayNanos: pressureDelay
            )
        }
        if host.cpuPercent >= 85 {
            return makeStorageBacklogDrainDecision(
                shouldDrain: false,
                reason: "host-cpu",
                retryDelayNanos: slowDelay
            )
        }

        let shouldSlowDown = host.thermalState == .fair
            || host.onBattery
            || host.lowPowerMode

        return makeStorageBacklogDrainDecision(
            shouldDrain: true,
            reason: shouldSlowDown ? "host-elevated" : "normal",
            retryDelayNanos: shouldSlowDown ? slowDelay : normalDelay
        )
    }

    private func makeStorageBacklogDrainDecision(
        shouldDrain: Bool,
        reason: String,
        retryDelayNanos: UInt64
    ) -> StorageBacklogDrainDecision {
        return StorageBacklogDrainDecision(
            shouldDrain: shouldDrain,
            reason: reason,
            retryDelayNanos: retryDelayNanos
        )
    }

    fileprivate func publishStorageBacklogDrainStatus(
        state phase: String,
        reason: String,
        shouldDrain: Bool,
        retryDelayNanos: UInt64,
        detail: String
    ) {
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let host = snapshot.host
        let retryDelayMillis = retryDelayNanos / 1_000_000
        let dirtyPathCount = storageSituation?.dirtyPaths.dirtyPathCount ?? 0
        let selfCpuPercent = Double(runtimeLagMetrics.selfCpuPercent)
        let hostCpuPercent = Double(host.cpuPercent)
        let thermalState = thermalStateLabel(host.thermalState)
        storageBacklogDecisionCount &+= 1

        let diagnosticKey = "\(phase)|\(reason)|\(shouldDrain)"
        let shouldRecordDiagnostic = diagnosticKey != lastStorageBacklogDecisionDiagnosticKey
            || nowMillis >= lastStorageBacklogDecisionDiagnosticMillis
                + Self.storageBacklogDecisionDiagnosticCooldownMillis
        guard shouldRecordDiagnostic else { return }
        lastStorageBacklogDecisionDiagnosticKey = diagnosticKey
        lastStorageBacklogDecisionDiagnosticMillis = nowMillis
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-maintenance-state",
            message: "Storage maintenance state recorded.",
            fields: [
                DiagnosticsField(key: "state", value: phase),
                DiagnosticsField(key: "reason", value: reason),
                DiagnosticsField(key: "detail", value: detail),
                DiagnosticsField(key: "should_drain", value: shouldDrain ? "true" : "false"),
                DiagnosticsField(key: "retry_millis", value: String(retryDelayMillis)),
                DiagnosticsField(key: "self_cpu_percent", value: String(format: "%.1f", selfCpuPercent)),
                DiagnosticsField(key: "host_cpu_percent", value: String(format: "%.1f", hostCpuPercent)),
                DiagnosticsField(key: "swap_bytes", value: String(host.swapUsedBytes)),
                DiagnosticsField(key: "compressed_memory_bytes", value: String(host.compressedMemoryBytes)),
                DiagnosticsField(key: "thermal_state", value: thermalState),
                DiagnosticsField(key: "dirty_path_count", value: String(dirtyPathCount)),
                DiagnosticsField(key: "decision_count", value: String(storageBacklogDecisionCount)),
            ]
        )
    }

    private func startStorageSituationLiveRefresh() {
        let bridge = self.bridge
        let publisher = StorageHygieneMainActorPublisher(self)
        let intervalNanos = Self.storageSituationLiveRefreshIntervalNanos
        storageSituationLiveRefreshTask.replace(Task.detached(priority: .utility) { [weak bridge, publisher] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: intervalNanos)
                } catch {
                    break
                }
                guard let poll = await publisher.storageSituationPollRoots(), !Task.isCancelled,
                      let result = bridge?.storageSituationJSON(roots: poll.roots) else { break }
                guard !Task.isCancelled else { break }
                guard let situation = Self.decodeStorageSituationForBackground(result) else {
                    continue
                }
                await publisher.publishStorageSituation(situation, poll: poll)
            }
        })
    }

    private func startStorageSituationMaintenance() {
        let bridge = self.bridge
        let publisher = StorageHygieneMainActorPublisher(self)
        let initialDelayNanos = Self.storageSituationMaintenanceInitialDelayNanos
        let idleDelayNanos = Self.storageSituationMaintenanceIdleNanos
        storageSituationMaintenanceTask.replace(Task.detached(priority: .utility) { [weak bridge, publisher] in
            do {
                try await Task.sleep(nanoseconds: initialDelayNanos)
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let decision = await publisher.storageBacklogDrainDecision(),
                      let poll = await publisher.storageSituationPollRoots(),
                      !Task.isCancelled else { break }
                let result = decision.shouldDrain
                    ? bridge?.storageBacklogDrainJSON(roots: poll.roots)
                    : bridge?.storageSituationJSON(roots: poll.roots)
                guard let result, !Task.isCancelled else { break }
                guard let situation = Self.decodeStorageSituationForBackground(result) else {
                    await publisher.publishStorageBacklogDrainStatus(
                        state: "failed",
                        reason: "maintenance-decode-failed",
                        shouldDrain: false,
                        retryDelayNanos: decision.retryDelayNanos,
                        detail: "The storage maintenance response could not be decoded."
                    )
                    do {
                        try await Task.sleep(nanoseconds: decision.retryDelayNanos)
                    } catch {
                        break
                    }
                    continue
                }

                await publisher.publishStorageSituation(situation, poll: poll)

                let queueNeedsWork = situation.value.dirtyPaths.hasPendingMaintenance
                await publisher.publishStorageBacklogDrainStatus(
                    state: queueNeedsWork ? (decision.shouldDrain ? "published" : "paused") : "idle",
                    reason: queueNeedsWork ? decision.reason : "queue-clean",
                    shouldDrain: queueNeedsWork && decision.shouldDrain,
                    retryDelayNanos: queueNeedsWork ? decision.retryDelayNanos : idleDelayNanos,
                    detail: queueNeedsWork
                        ? "Storage changes remain queued for bounded background measurement."
                        : "No storage changes need background measurement."
                )
                do {
                    try await Task.sleep(
                        nanoseconds: queueNeedsWork ? decision.retryDelayNanos : idleDelayNanos
                    )
                } catch {
                    break
                }
            }
        })
    }

    nonisolated private static func decodeStorageSituationForBackground(
        _ result: JsonQueryResult
    ) -> PreparedStorageSituation? {
        try? PreparedStorageSituation.decode(result)
    }

    private func updateStorageEstimateStatus(situation: StorageSituationModel) {
        if storageScanJob?.isActive == true {
            updateStorageEstimateStatus()
            return
        }
        if storageHygieneIsLoading || storageHygieneIsVerifyingCache { return }

        let dirtyPathCount = Self.clampedDirtyPathCount(situation.dirtyPaths.dirtyPathCount)
        if !situation.hasCachedFacts {
            storageEstimateStatus = StorageEstimateStatus(
                confidence: .needsFullScan,
                title: "Scan Needed",
                detail: "No cached storage situation is available. Run a scan to build one."
            )
            return
        }

        if situation.cacheStatus.partial {
            storageEstimateStatus = StorageEstimateStatus(
                confidence: .partial,
                title: "Partial",
                detail: situation.cacheStatus.message.isEmpty
                    ? "Loaded partial storage index facts without scanning."
                    : situation.cacheStatus.message
            )
            return
        }

        if situation.cacheStatus.stale || dirtyPathCount > 0 {
            storageEstimateStatus = StorageEstimateStatus(
                confidence: .stale,
                title: "Stale",
                detail: dirtyPathCount > 0
                    ? "\(dirtyPathCount) changed paths are queued for incremental refresh."
                    : situation.cacheStatus.message
            )
            return
        }

        storageEstimateStatus = StorageEstimateStatus(
            confidence: .estimated,
            title: "Cached",
            detail: "Loaded last known storage situation without scanning."
        )
    }

    private static func clampedDirtyPathCount(_ count: UInt64) -> Int {
        count > UInt64(Int.max) ? Int.max : Int(count)
    }

    /// Drop cached on-demand reports whose entity/pid has left the live
    /// snapshot. Reports are refetchable, so bounding the caches to live
    /// subjects (plus one grace pass) caps long-session memory growth.
    private func pruneOnDemandReportCaches(snapshot: SystemSnapshot) {
        let liveEntityIds = Set(snapshot.entities.map(\.entityId))

        let entityKeys = Set(entityAnomalyExplanations.keys)
            .union(entityProcessTreeReports.keys)
            .union(entityMemoryBreakdowns.keys)
            .union(entityProfiles.keys)
            .union(entityWakeupAttributions.keys)
        let missingEntityIds = entityKeys.subtracting(liveEntityIds)
        for entityId in stalePruneEntityIds.intersection(missingEntityIds) {
            entityAnomalyExplanations.removeValue(forKey: entityId)
            entityProcessTreeReports.removeValue(forKey: entityId)
            entityMemoryBreakdowns.removeValue(forKey: entityId)
            entityProfiles.removeValue(forKey: entityId)
            entityWakeupAttributions.removeValue(forKey: entityId)
        }
        stalePruneEntityIds = missingEntityIds

        let missingPids = Set(processReportStarts.compactMap { $0.value == .absent ? $0.key : nil })
        for pid in stalePrunePids.intersection(missingPids) {
            retireProcessReports(pid)
        }
        stalePrunePids = missingPids.intersection(processReportStarts.keys)
        recheckNativeProcessReports()
    }

    // Two launches can share the collector's whole-second timestamp. Recheck
    // only tracked native starts on the slower operator cadence, off the UI.
    private func recheckNativeProcessReports() {
        let expected = processReportIdentities.filter { pid, identity in
            guard case .native = identity else { return false }
            return processReportStarts[pid] != .absent
        }
        guard !expected.isEmpty else { return }
        let worker = processIdentityWorker
        bridgeRequests.replace(.analysis("process-report-launches")) { [weak self] in
            guard let changed = await worker.read({
                expected.compactMap { pid, identity -> UInt32? in
                    guard !Task.isCancelled, let start = Self.nativeProcessStart(pid),
                          identity != .native(start) else { return nil }
                    return pid
                }
            }), !Task.isCancelled, let self else { return }
            for pid in changed where self.processReportIdentities[pid] == expected[pid] {
                self.retireProcessReports(pid)
            }
        }
    }

    private func processStarts(in snapshot: SystemSnapshot, for pids: Set<UInt32>) -> [UInt32: ProcessReportStart] {
        var starts: [UInt32: ProcessReportStart] = [:]
        for entity in snapshot.entities {
            for component in entity.components where component.kind != .adapterContext {
                if let pid = component.processId, pids.contains(pid) {
                    starts[pid, default: .unknown].include(component.startTimeMillis)
                }
            }
            for node in entity.processLineage where pids.contains(node.pid) {
                starts[node.pid, default: .unknown].include(node.startTimeMillis)
            }
        }
        return starts
    }

    private func pruneProcessReports(snapshot: SystemSnapshot) {
        guard !processReportStarts.isEmpty else { return }
        let tracked = Set(processReportStarts.keys)
        let starts = processStarts(in: snapshot, for: tracked)
        for pid in tracked {
            let current = starts[pid] ?? .absent
            // Absent rows retain the existing two-pass grace. Reuse never does.
            if current != .absent {
                stalePrunePids.remove(pid)
                let matches = processReportIdentities[pid]?.matches(current)
                    ?? (processReportStarts[pid] == current)
                if !matches {
                    retireProcessReports(pid)
                    continue
                }
            }
            processReportStarts[pid] = current
        }
    }

    private func retireProcessReports(_ pid: UInt32, keeping active: EntityAnalysisKind? = nil) {
        processReportIdentities[pid] = nil
        processReportStarts[pid] = nil
        stalePrunePids.remove(pid)
        processInspections[pid] = nil
        processOpenResources[pid] = nil
        processSamples[pid] = nil
        for kind in [EntityAnalysisKind.processInspect, .processResources, .processSample] {
            let key = entityAnalysisKey(processAnalysisKey(pid), kind: kind)
            if kind != active {
                bridgeRequests.cancel(.analysis(key))
                entityAnalysisLoadingKeys.remove(key)
            }
            entityAnalysisErrorMessages[key] = nil
            entityAnalysisUpdatedAtByKey[key] = nil
        }
    }

    public func setHistoryWindow(seconds: TimeInterval) {
        historyWindowSeconds = max(seconds, 300)
        if historyVisible {
            loadHistory(force: true)
        }
    }

    public func setHistoryRangeEnd(date: Date) {
        let requestedMillis = UInt64(max(0.0, date.timeIntervalSince1970) * 1000)
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        historyRangeEndOverrideMillis = min(requestedMillis, nowMillis)
        if historyVisible {
            loadHistory(force: true)
        }
    }

    public func clearHistoryRangeEndOverride() {
        historyRangeEndOverrideMillis = nil
        if historyVisible {
            loadHistory(force: true)
        }
    }

    public func focusEntityInMonitor(_ entityID: String) {
        monitorFocusEntityID = entityID
    }

    public func consumeMonitorFocusEntityID() -> String? {
        let entityID = monitorFocusEntityID
        monitorFocusEntityID = nil
        return entityID
    }

    func entityAnalysisIsLoading(_ entityID: String, kind: EntityAnalysisKind) -> Bool {
        if kind == .processAction || kind == .processActionHistory {
            return processActionController.isLoading(entityID, kind: kind)
        }
        return entityAnalysisLoadingKeys.contains(entityAnalysisKey(entityID, kind: kind))
    }

    func entityAnalysisError(_ entityID: String, kind: EntityAnalysisKind) -> String? {
        if kind == .processAction || kind == .processActionHistory {
            return processActionController.error(entityID, kind: kind)
        }
        return entityAnalysisErrorMessages[entityAnalysisKey(entityID, kind: kind)]
    }

    func entityAnalysisUpdatedAt(_ entityID: String, kind: EntityAnalysisKind) -> Date? {
        if kind == .processAction || kind == .processActionHistory {
            return processActionController.updatedAt(entityID, kind: kind)
        }
        return entityAnalysisUpdatedAtByKey[entityAnalysisKey(entityID, kind: kind)]
    }

    func loadEntityStaticAnalysis(entityID: String, force: Bool = false) {
        guard snapshot.entities.contains(where: { $0.entityId == entityID }) else {
            return
        }
        if !force,
           let processUpdatedAt = entityAnalysisUpdatedAt(entityID, kind: .processTree),
           let anomalyUpdatedAt = entityAnalysisUpdatedAt(entityID, kind: .anomalyExplanation),
           Date().timeIntervalSince(processUpdatedAt) < entityStaticAnalysisReloadInterval,
           Date().timeIntervalSince(anomalyUpdatedAt) < entityStaticAnalysisReloadInterval {
            return
        }

        setEntityAnalysisLoading(entityID, kind: .processTree, isLoading: true)
        setEntityAnalysisLoading(entityID, kind: .anomalyExplanation, isLoading: true)

        let worker = inspectionWorker
        let bridge = self.bridge
        bridgeRequests.replace(.analysis(entityAnalysisKey(entityID, kind: .processTree))) { [weak self] in
            guard let (processTreeResult, anomalyResult) = await worker.read({
                let processTreeResult = bridge.entityProcessTreeJSON(entityId: entityID)
                let anomalyResult = bridge.explainAnomaliesJSON(entityIds: [entityID], limit: 1, windowMinutes: 20)
                return (processTreeResult, anomalyResult)
            }), !Task.isCancelled else { return }
            guard let self else { return }
            self.entityProcessTreeReports[entityID] = self.decodeJsonQueryResult(
                processTreeResult,
                as: EntityProcessTreeReportModel.self
            )
            self.finishEntityAnalysis(
                entityID,
                kind: .processTree,
                result: processTreeResult,
                fallback: "Process-tree analysis is unavailable for this entity."
            )
            self.entityAnomalyExplanations[entityID] = self.decodeJsonQueryResult(
                anomalyResult,
                as: [AnomalyExplanationReport].self
            )?.first
            self.finishEntityAnalysis(
                entityID,
                kind: .anomalyExplanation,
                result: anomalyResult,
                fallback: "Anomaly explanation is unavailable for this entity."
            )
        }
    }

    func runEntityMemoryBreakdown(entityID: String, topRegions: UInt32 = 8) {
        let worker = inspectionWorker
        let bridge = self.bridge
        setEntityAnalysisLoading(entityID, kind: .memoryBreakdown, isLoading: true)
        bridgeRequests.replace(.analysis(entityAnalysisKey(entityID, kind: .memoryBreakdown))) { [weak self] in
            guard let result = await worker.read({
                bridge.memoryBreakdownJSON(entityId: entityID, topRegions: topRegions)
            }), !Task.isCancelled else { return }
            guard let self else { return }
            self.entityMemoryBreakdowns[entityID] = self.decodeJsonQueryResult(
                result,
                as: EntityMemoryBreakdownReportModel.self
            )
            self.finishEntityAnalysis(
                entityID,
                kind: .memoryBreakdown,
                result: result,
                fallback: "Memory breakdown could not be collected."
            )
        }
    }

    func runEntityProfile(
        entityID: String,
        durationSeconds: UInt32 = 5,
        topStacks: UInt32 = EntityProfileReportModel.visibleStackLimit
    ) {
        let worker = samplingWorker
        let bridge = self.bridge
        setEntityAnalysisLoading(entityID, kind: .profile, isLoading: true)
        bridgeRequests.replace(.analysis(entityAnalysisKey(entityID, kind: .profile))) { [weak self] in
            guard let result = await worker.read({
                bridge.profileEntityJSON(
                    entityId: entityID,
                    durationSeconds: durationSeconds,
                    topStacks: topStacks
                )
            }), !Task.isCancelled else { return }
            guard let self else { return }
            self.entityProfiles[entityID] = self.decodeJsonQueryResult(
                result,
                as: EntityProfileReportModel.self
            )
            self.finishEntityAnalysis(
                entityID,
                kind: .profile,
                result: result,
                fallback: "Sampled profile could not be collected."
            )
        }
    }

    func runEntityWakeupAttribution(
        entityID: String,
        durationSeconds: UInt32 = 5,
        topStacks: UInt32 = 6
    ) {
        let worker = samplingWorker
        let bridge = self.bridge
        setEntityAnalysisLoading(entityID, kind: .wakeupAttribution, isLoading: true)
        bridgeRequests.replace(.analysis(entityAnalysisKey(entityID, kind: .wakeupAttribution))) { [weak self] in
            guard let result = await worker.read({
                bridge.wakeupAttributionJSON(
                    entityId: entityID,
                    durationSeconds: durationSeconds,
                    topStacks: topStacks
                )
            }), !Task.isCancelled else { return }
            guard let self else { return }
            self.entityWakeupAttributions[entityID] = self.decodeJsonQueryResult(
                result,
                as: WakeupAttributionReportModel.self
            )
            self.finishEntityAnalysis(
                entityID,
                kind: .wakeupAttribution,
                result: result,
                fallback: "Wakeup attribution could not be collected."
            )
        }
    }

    func loadSelfMemoryAttribution(force: Bool = false, topRegions: UInt32 = 8) {
        if !force,
           let updatedAt = selfMemoryAttributionUpdatedAt,
           Date().timeIntervalSince(updatedAt) < 60
        {
            return
        }

        let worker = inspectionWorker
        let bridge = self.bridge
        selfMemoryAttributionTask?.cancel()
        selfMemoryAttributionIsLoading = true
        selfMemoryAttributionError = nil
        selfMemoryAttributionTask = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let started = CFAbsoluteTimeGetCurrent()
            guard let result = await worker.read({
                bridge.selfMemoryAttributionJSON(topRegions: topRegions)
            }), !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled, let self else { return }
                self.selfMemoryAttributionTask = nil
                let durationMillis = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
                self.selfMemoryAttribution = self.decodeJsonQueryResult(
                    result,
                    as: SelfRuntimeMemoryAttributionReportModel.self
                )
                self.selfMemoryAttributionError = self.jsonQueryErrorMessage(
                    result,
                    fallback: "Self memory attribution could not be collected."
                )
                self.selfMemoryAttributionIsLoading = false
                if self.selfMemoryAttributionError == nil {
                    self.selfMemoryAttributionUpdatedAt = Date()
                    self.recordLocalDiagnosticsEvent(
                        level: .info,
                        subsystem: .ui,
                        eventType: "self-memory-attribution-completed",
                        message: "Captured Aetower self memory attribution.",
                        fields: [
                            DiagnosticsField(key: "duration_millis", value: String(format: "%.1f", durationMillis)),
                            DiagnosticsField(key: "top_regions", value: String(topRegions)),
                            DiagnosticsField(key: "resident_bytes", value: String(self.selfMemoryAttribution?.currentResidentBytes ?? 0)),
                            DiagnosticsField(key: "footprint_bytes", value: String(self.selfMemoryAttribution?.currentPhysicalFootprintBytes ?? 0)),
                        ]
                    )
                }
            }
        }
    }

    func recordHistoryDerivedDiagnostics(
        durationMillis: Double,
        snapshotCount: Int,
        recurringEntityCount: Int,
        changeSummaryCount: Int
    ) {
        historyUiDiagnostics = HistoryUiDiagnosticsSummary(
            updatedAt: Date(),
            pageDecodeDurationMillis: historyUiDiagnostics.pageDecodeDurationMillis,
            snapshotCount: snapshotCount,
            entityCount: historyUiDiagnostics.entityCount,
            derivedSummaryBuildDurationMillis: durationMillis,
            recurringEntityCount: recurringEntityCount,
            changeSummaryCount: changeSummaryCount
        )
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "history-ui-derived-completed",
            message: "Built History tab derived summaries off the main render path.",
            fields: [
                DiagnosticsField(key: "duration_millis", value: String(format: "%.1f", durationMillis)),
                DiagnosticsField(key: "snapshot_count", value: String(snapshotCount)),
                DiagnosticsField(key: "recurring_entity_count", value: String(recurringEntityCount)),
                DiagnosticsField(key: "change_summary_count", value: String(changeSummaryCount)),
            ]
        )
    }

    func recordTimelinePayloadDiagnostics(
        totalEventCount: Int,
        filteredEventCount: Int,
        visibleEventCount: Int,
        filterDurationMillis: Double,
        safeModeEnabled: Bool
    ) {
        timelinePayloadDiagnostics = TimelinePayloadDiagnosticsSummary(
            updatedAt: Date(),
            totalEventCount: totalEventCount,
            filteredEventCount: filteredEventCount,
            visibleEventCount: visibleEventCount,
            filterDurationMillis: filterDurationMillis,
            safeModeEnabled: safeModeEnabled
        )
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "timeline-ui-filter-completed",
            message: "Computed the Timeline tab payload on a background task.",
            fields: [
                DiagnosticsField(key: "duration_millis", value: String(format: "%.1f", filterDurationMillis)),
                DiagnosticsField(key: "total_event_count", value: String(totalEventCount)),
                DiagnosticsField(key: "filtered_event_count", value: String(filteredEventCount)),
                DiagnosticsField(key: "visible_event_count", value: String(visibleEventCount)),
                DiagnosticsField(key: "safe_mode_enabled", value: safeModeEnabled ? "true" : "false"),
            ]
        )
    }

    func recordMonitorRowBuildDiagnostics(
        rowBuildMillis: Double,
        visibleRowCount: Int
    ) {
        uiPerformanceBudgetDiagnostics = UiPerformanceBudgetDiagnosticsSummary(
            updatedAt: Date(),
            ffiFetchMillis: uiPerformanceBudgetDiagnostics.ffiFetchMillis,
            decodeMillis: uiPerformanceBudgetDiagnostics.decodeMillis,
            rowBuildMillis: rowBuildMillis,
            renderPublishMillis: uiPerformanceBudgetDiagnostics.renderPublishMillis,
            visibleRowCount: visibleRowCount,
            snapshotBytes: uiPerformanceBudgetDiagnostics.snapshotBytes,
            compactPayloadKind: uiPerformanceBudgetDiagnostics.compactPayloadKind
        )
    }

    private func recordUiPerformancePayloadDiagnostics(
        fetchDiagnostics: MonitorUiPayloadFetchDiagnostics,
        decodeMillis: Double,
        renderPublishMillis: Double
    ) {
        let visibleRowCount = uiPerformanceBudgetDiagnostics.visibleRowCount == 0
            ? fetchDiagnostics.returnedRowCount
            : uiPerformanceBudgetDiagnostics.visibleRowCount
        uiPerformanceBudgetDiagnostics = UiPerformanceBudgetDiagnosticsSummary(
            updatedAt: Date(),
            ffiFetchMillis: fetchDiagnostics.ffiFetchMillis,
            decodeMillis: decodeMillis,
            rowBuildMillis: uiPerformanceBudgetDiagnostics.rowBuildMillis,
            renderPublishMillis: renderPublishMillis,
            visibleRowCount: visibleRowCount,
            snapshotBytes: fetchDiagnostics.snapshotBytes,
            compactPayloadKind: fetchDiagnostics.compactPayloadKind
        )
    }

    private func recordUiRefreshTelemetry(
        outcome: SnapshotRefreshOutcome,
        timings: SnapshotRefreshPhaseTimings,
        payload: SnapshotRefreshPayload?,
        monitorFetchDiagnostics: MonitorUiPayloadFetchDiagnostics?,
        publishMillis: Double,
        uiRefreshMillis: Double,
        hotSlicesPublished: Bool
    ) {
        let demandSummary = fullSnapshotDemandSummary()
        let monitorPayloadKind = monitorFetchDiagnostics?.compactPayloadKind ?? "none"
        let fullSnapshotPublished = payload?.snapshot != nil
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1_000)
        uiRefreshTelemetryWindow.record(
            outcome: outcome,
            timings: timings,
            fullSnapshotPublished: fullSnapshotPublished,
            monitorPayloadKind: monitorPayloadKind,
            publishMillis: publishMillis,
            uiRefreshMillis: uiRefreshMillis,
            atMillis: nowMillis
        )
        let window = uiRefreshTelemetryWindow.snapshot
        func formatMilliseconds(_ duration: Double?) -> String {
            guard let duration else { return "n/a" }
            return String(format: "%.1f", duration)
        }
        let entityCount = payload?.snapshot?.entities.count
            ?? payload?.evaluatorSnapshot?.entities.count
            ?? entitiesState.count
        uiRefreshTelemetry = UiRefreshTelemetrySummary(
            updatedAt: Date(),
            uiRefreshMillis: uiRefreshMillis,
            publishMillis: publishMillis,
            bridgeCallMillis: timings.bridgeCallMillis,
            fullSnapshotFetchMillis: timings.fullSnapshotFetchMillis,
            evaluatorSnapshotFetchMillis: timings.evaluatorSnapshotFetchMillis,
            monitorPayloadFetchMillis: timings.monitorPayloadFetchMillis,
            runtimeLagFetchMillis: timings.runtimeLagFetchMillis,
            operatorStateFetchMillis: timings.operatorStateFetchMillis,
            workerTotalMillis: timings.workerTotalMillis,
            window: window,
            fullSnapshotDemandCount: fullSnapshotDemandReasons.count,
            fullSnapshotDemandSummary: demandSummary,
            fullSnapshotPublished: fullSnapshotPublished,
            evaluatorSnapshotApplied: payload?.evaluatorSnapshot != nil && payload?.snapshot == nil,
            hotSlicesPublished: hotSlicesPublished,
            monitorPayloadKind: monitorPayloadKind,
            monitorReturnedRowCount: monitorFetchDiagnostics?.returnedRowCount ?? 0,
            entityCount: entityCount,
            repositoryRuntimeEntityCount: repositoryRuntimeContextState.entities.count
        )

        let slowUiPath = uiRefreshMillis >= 250 || publishMillis >= 120
        let elapsedSinceTelemetryEvent = nowMillis >= lastUiRefreshTelemetryEventMillis
            ? nowMillis - lastUiRefreshTelemetryEventMillis
            : 0
        let periodicSampleDue = lastUiRefreshTelemetryEventMillis == 0
            || elapsedSinceTelemetryEvent >= uiRefreshTelemetryEventIntervalMillis
        guard slowUiPath || periodicSampleDue else { return }

        let outcomeName: String
        switch outcome {
        case .updated: outcomeName = "updated"
        case .noChange: outcomeName = "no-change"
        case .failed: outcomeName = "failed"
        case .cancelled: outcomeName = "cancelled"
        }
        lastUiRefreshTelemetryEventMillis = nowMillis
        recordLocalDiagnosticsEvent(
            level: slowUiPath ? .warn : .info,
            subsystem: .ui,
            eventType: slowUiPath ? "ui-refresh-slow" : "ui-refresh-sample",
            message: slowUiPath
                ? "Applied a UI refresh slower than the local budget."
                : "Sampled every UI refresh since the previous telemetry window.",
            fields: [
                DiagnosticsField(key: "outcome", value: outcomeName),
                DiagnosticsField(key: "ui_refresh_millis", value: String(format: "%.1f", uiRefreshMillis)),
                DiagnosticsField(key: "publish_millis", value: String(format: "%.1f", publishMillis)),
                DiagnosticsField(key: "full_snapshot_fetch_attempted", value: String(timings.fullSnapshotFetchAttempted)),
                DiagnosticsField(key: "evaluator_snapshot_fetch_attempted", value: String(timings.evaluatorSnapshotFetchAttempted)),
                DiagnosticsField(key: "monitor_payload_fetch_attempted", value: String(timings.monitorPayloadFetchAttempted)),
                DiagnosticsField(key: "runtime_lag_fetch_attempted", value: String(timings.runtimeLagFetchAttempted)),
                DiagnosticsField(key: "operator_state_fetch_attempted", value: String(timings.operatorStateFetchAttempted)),
                DiagnosticsField(key: "worker_total_attempted", value: String(timings.workerTotalAttempted)),
                DiagnosticsField(key: "full_snapshot_fetch_millis", value: formatMilliseconds(timings.fullSnapshotFetchMillis)),
                DiagnosticsField(key: "evaluator_snapshot_fetch_millis", value: formatMilliseconds(timings.evaluatorSnapshotFetchMillis)),
                DiagnosticsField(key: "monitor_payload_fetch_millis", value: formatMilliseconds(timings.monitorPayloadFetchMillis)),
                DiagnosticsField(key: "runtime_lag_fetch_millis", value: formatMilliseconds(timings.runtimeLagFetchMillis)),
                DiagnosticsField(key: "operator_state_fetch_millis", value: formatMilliseconds(timings.operatorStateFetchMillis)),
                DiagnosticsField(key: "worker_total_millis", value: formatMilliseconds(timings.workerTotalMillis)),
                DiagnosticsField(key: "bridge_call_total_millis", value: formatMilliseconds(timings.bridgeCallMillis)),
                DiagnosticsField(key: "monitor_decode_millis", value: String(format: "%.1f", uiPerformanceBudgetDiagnostics.decodeMillis)),
                DiagnosticsField(key: "monitor_row_build_millis", value: String(format: "%.1f", uiPerformanceBudgetDiagnostics.rowBuildMillis)),
                DiagnosticsField(key: "full_snapshot_demands", value: String(fullSnapshotDemandReasons.count)),
                DiagnosticsField(key: "full_snapshot_demand_reasons", value: demandSummary),
                DiagnosticsField(key: "full_snapshot_published", value: fullSnapshotPublished ? "true" : "false"),
                DiagnosticsField(key: "evaluator_snapshot_applied", value: payload?.evaluatorSnapshot == nil ? "false" : "true"),
                DiagnosticsField(key: "hot_slices_published", value: hotSlicesPublished ? "true" : "false"),
                DiagnosticsField(key: "monitor_payload_kind", value: monitorPayloadKind),
                DiagnosticsField(key: "monitor_rows", value: String(monitorFetchDiagnostics?.returnedRowCount ?? 0)),
                DiagnosticsField(key: "entity_count", value: String(entityCount)),
                DiagnosticsField(key: "repo_runtime_entities", value: String(repositoryRuntimeContextState.entities.count)),
                DiagnosticsField(key: "window_duration_millis", value: String(window.windowDurationMillis)),
                DiagnosticsField(key: "window_refreshes", value: String(window.refreshCount)),
                DiagnosticsField(key: "window_updated", value: String(window.updatedCount)),
                DiagnosticsField(key: "window_no_change", value: String(window.noChangeCount)),
                DiagnosticsField(key: "window_failed", value: String(window.failedCount)),
                DiagnosticsField(key: "window_cancelled", value: String(window.cancelledCount)),
                DiagnosticsField(key: "window_slow", value: String(window.slowCount)),
                DiagnosticsField(key: "window_full_snapshot_fetches", value: String(window.fullSnapshotFetchCount)),
                DiagnosticsField(key: "window_full_snapshot_fetch_timing_samples", value: String(window.fullSnapshotFetchTimingSampleCount)),
                DiagnosticsField(key: "window_full_snapshots_published", value: String(window.fullSnapshotPublishedCount)),
                DiagnosticsField(key: "window_evaluator_snapshot_fetches", value: String(window.evaluatorSnapshotFetchCount)),
                DiagnosticsField(key: "window_evaluator_snapshot_fetch_timing_samples", value: String(window.evaluatorSnapshotFetchTimingSampleCount)),
                DiagnosticsField(key: "window_monitor_payload_fetches", value: String(window.monitorPayloadFetchCount)),
                DiagnosticsField(key: "window_monitor_payload_fetch_timing_samples", value: String(window.monitorPayloadFetchTimingSampleCount)),
                DiagnosticsField(key: "window_monitor_deltas", value: String(window.monitorDeltaCount)),
                DiagnosticsField(key: "window_monitor_snapshots", value: String(window.monitorSnapshotCount)),
                DiagnosticsField(key: "window_runtime_lag_fetches", value: String(window.runtimeLagFetchCount)),
                DiagnosticsField(key: "window_runtime_lag_fetch_timing_samples", value: String(window.runtimeLagFetchTimingSampleCount)),
                DiagnosticsField(key: "window_operator_state_fetches", value: String(window.operatorStateFetchCount)),
                DiagnosticsField(key: "window_operator_state_fetch_timing_samples", value: String(window.operatorStateFetchTimingSampleCount)),
                DiagnosticsField(key: "window_worker_total_attempts", value: String(window.workerTotalCount)),
                DiagnosticsField(key: "window_worker_samples", value: String(window.workerTotalTimingSampleCount)),
                DiagnosticsField(key: "window_mean_full_snapshot_fetch_millis", value: formatMilliseconds(window.meanFullSnapshotFetchMillis)),
                DiagnosticsField(key: "window_mean_evaluator_snapshot_fetch_millis", value: formatMilliseconds(window.meanEvaluatorSnapshotFetchMillis)),
                DiagnosticsField(key: "window_mean_monitor_payload_fetch_millis", value: formatMilliseconds(window.meanMonitorPayloadFetchMillis)),
                DiagnosticsField(key: "window_mean_runtime_lag_fetch_millis", value: formatMilliseconds(window.meanRuntimeLagFetchMillis)),
                DiagnosticsField(key: "window_mean_operator_state_fetch_millis", value: formatMilliseconds(window.meanOperatorStateFetchMillis)),
                DiagnosticsField(key: "window_mean_worker_total_millis", value: formatMilliseconds(window.meanWorkerTotalMillis)),
                DiagnosticsField(key: "window_mean_publish_millis", value: formatMilliseconds(window.meanPublishMillis)),
                DiagnosticsField(key: "window_mean_ui_refresh_millis", value: formatMilliseconds(window.meanUiRefreshMillis)),
                DiagnosticsField(key: "window_max_ui_refresh_millis", value: String(format: "%.1f", window.maxUiRefreshMillis)),
                DiagnosticsField(key: "window_ui_refresh_lt50", value: String(window.under50MillisCount)),
                DiagnosticsField(key: "window_ui_refresh_50_250", value: String(window.from50To250MillisCount)),
                DiagnosticsField(key: "window_ui_refresh_250_1000", value: String(window.from250To1000MillisCount)),
                DiagnosticsField(key: "window_ui_refresh_gte1000", value: String(window.over1000MillisCount)),
            ]
        )
        uiRefreshTelemetryWindow.reset()
    }

    private func fullSnapshotDemandSummary() -> String {
        guard !fullSnapshotDemandReasons.isEmpty else { return "none" }
        let counts = Dictionary(grouping: fullSnapshotDemandReasons.values, by: { $0 })
            .mapValues(\.count)
        return counts
            .sorted { left, right in
                if left.value != right.value {
                    return left.value > right.value
                }
                return left.key < right.key
            }
            .map { "\($0.key):\($0.value)" }
            .joined(separator: ",")
    }

    /// Load the lightweight startup/persistence inventory once. The default tab
    /// path should be fast and cached; explicit rescans/deep audits call
    /// `runPersistenceScan` directly.
    func ensurePersistenceScan() {
        guard persistenceScanReport == nil, !persistenceScanIsLoading else { return }
        runPersistenceScan(deep: false)
    }

    /// On-demand persistence/startup scan (launchd, login items, cron). The
    /// default path is a lightweight metadata inventory; deep mode explicitly
    /// enriches entries with code-signing data.
    func runPersistenceScan(deep: Bool = false) {
        let worker = inspectionWorker
        let bridge = self.bridge
        persistenceScanTask?.cancel()
        persistenceScanIsLoading = true
        persistenceScanError = nil
        persistenceScanTask = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            guard let result = await worker.read({
                deep ? bridge.persistenceDeepScanJSON() : bridge.persistenceScanJSON()
            }), !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled, let self else { return }
                self.persistenceScanTask = nil
                self.persistenceScanIsLoading = false
                if let report = self.decodeJsonQueryResult(
                    result, as: PersistenceScanReportModel.self)
                {
                    self.persistenceChangedItemIds = Self.changedPersistenceItemIds(
                        before: self.persistenceScanReport?.items ?? [],
                        after: report.items
                    )
                    self.persistenceScanReport = report
                    self.persistenceScanCompletedAt = Date()
                    self.persistenceScanError = nil
                } else {
                    self.persistenceScanError =
                        result.errorMessage ?? "Persistence scan could not be collected."
                }
            }
        }
    }

    /// Load cache-first storage facts and refresh repository inventory signals.
    /// Storage report scans are explicit operator actions.
    func ensureRepositoryInventoryResponsiveLoad(roots: [String] = []) {
        requestStorageDisplay(roots: roots, inventory: true)
    }

    /// Refresh the durable whole-volume ownership generation. The Storage view
    /// keeps painting the last atomically activated generation while this
    /// utility-priority task reuses or measures individual boundaries.
    func ensureStorageOwnership(roots: [String], force: Bool = false) {
        guard storageOwnershipRefreshTask == nil else {
            if force {
                pendingForcedStorageOwnershipRoots = roots
            }
            return
        }
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let cooldownMillis: UInt64 = 2 * 60 * 1000
        guard force || nowMillis >= lastStorageOwnershipRefreshMillis + cooldownMillis else {
            return
        }
        lastStorageOwnershipRefreshMillis = nowMillis
        storageOwnershipRefreshIsLoading = true
        storageOwnershipRefreshError = nil

        let bridge = self.bridge
        let publisher = StorageHygieneMainActorPublisher(self)
        storageOwnershipRefreshTask = Task.detached(priority: .utility) { [bridge, publisher] in
            let refreshResult = bridge.storageOwnershipRefreshJSON(
                repositoryRoots: roots,
                force: force
            )
            guard !Task.isCancelled else { return }
            if let errorMessage = refreshResult.errorMessage {
                await publisher.publishStorageOwnershipRefreshFinished(
                    nil,
                    errorMessage: errorMessage
                )
                return
            }
            guard let poll = await publisher.storageSituationPollRoots(), !Task.isCancelled else { return }
            let situationResult = bridge.storageSituationJSON(roots: poll.roots)
            let situation = Self.decodeStorageSituationForBackground(situationResult)
            await publisher.publishStorageOwnershipRefreshFinished(
                situation, poll: poll,
                errorMessage: situation == nil ? "Ownership snapshot could not be decoded." : nil
            )
        }
    }

    fileprivate func finishStorageOwnershipRefresh(
        _ situation: PreparedStorageSituation?,
        errorMessage: String?
    ) {
        guard !Task.isCancelled else { return }
        storageOwnershipRefreshTask = nil
        storageOwnershipRefreshIsLoading = false
        storageOwnershipRefreshError = errorMessage
        if let situation {
            publishStorageSituation(situation, updateEstimate: true)
        }
        if let pendingRoots = pendingForcedStorageOwnershipRoots {
            pendingForcedStorageOwnershipRoots = nil
            ensureStorageOwnership(roots: pendingRoots, force: true)
        }
    }

    func loadStorageForDisplay(roots: [String] = []) {
        requestStorageDisplay(roots: roots, inventory: false)
    }

    private func requestStorageDisplay(roots: [String], inventory: Bool) {
        guard !storageHygieneIsLoading, !storageHygieneIsVerifyingCache else { return }
        let visible = storageHygieneReport.flatMap { report in
            roots.isEmpty || Self.storageHygieneReportMatchesRequestedRoots(report, roots: roots)
                ? report : nil
        }
        if let visible {
            updateStorageEstimateStatus(report: visible)
        } else {
            repositoryInventorySignalTask?.cancel()
            repositoryInventoryRefreshState = nil
        }
        loadStorageSituationForDisplay(
            roots: roots, reportRoots: visible?.roots, loadCache: visible == nil, inventory: inventory
        )
    }

    func ensureStorageHygieneScan(roots: [String] = []) {
        loadStorageForDisplay(roots: roots)
    }

    private static let repositoryInventoryFingerprintAuditCooldownMillis: UInt64 = 15_000

    private func refreshRepositoryInventoryForVisibleCache(roots: [String]) {
        guard let report = storageHygieneReport else { return }
        guard !storageHygieneIsVerifyingCache, storageScanJob == nil else { return }
        let nowMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        guard nowMillis >= lastRepositoryInventoryFingerprintAuditMillis
            + Self.repositoryInventoryFingerprintAuditCooldownMillis
        else {
            return
        }
        lastRepositoryInventoryFingerprintAuditMillis = nowMillis

        let bridge = self.bridge
        let publisher = StorageHygieneMainActorPublisher(self)
        let discoveryRoots = roots.isEmpty ? report.roots : roots
        repositoryInventorySignalTask?.cancel()
        repositoryInventorySignalTask = Task.detached(priority: .utility) {
            [report, roots, bridge, publisher, discoveryRoots] in
            let audit = StorageHygieneReportCacheStore.auditRepositoryFingerprints(
                report: report,
                roots: roots
            )
            guard !Task.isCancelled else { return }
            await publisher.publishRepositoryInventoryRefreshState(
                RepositoryInventoryRefreshState(
                    phase: .checkingFingerprints,
                    checkedRepositoryCount: audit.checkedRepositoryCount,
                    changedRepositoryCount: audit.changedRepositoryCount,
                    missingRepositoryCount: audit.missingRepositoryCount,
                    sampleRoots: audit.sampleRoots
                )
            )

            if audit.hasChangedRepositories {
                await publisher.publishRepositoryInventoryRefreshState(
                    RepositoryInventoryRefreshState(
                        phase: .refreshingChangedRepositories,
                        checkedRepositoryCount: audit.checkedRepositoryCount,
                        changedRepositoryCount: audit.changedRepositoryCount,
                        missingRepositoryCount: audit.missingRepositoryCount,
                        sampleRoots: audit.sampleRoots
                    )
                )
                let targetRoots = audit.missingRepositoryRoots.isEmpty
                    ? audit.changedRepositoryRoots
                    : report.roots
                let maxDepth: UInt32 = audit.missingRepositoryRoots.isEmpty ? 1 : 5
                let inventory = bridge.repositoryInventoryJSON(roots: targetRoots, maxDepth: maxDepth)
                guard !Task.isCancelled else { return }
                if let decoded = Self.decodeRepositoryInventoryReport(inventory) {
                    await publisher.publishInventoryVerification(decoded, signalOnly: true)
                }
                if !audit.missingRepositoryRoots.isEmpty {
                    await publisher.publishRepositoryInventoryRefreshState(nil)
                    return
                }
            }

            let knownRoots = Set(report.repositoryInventory.map(\.repoRoot))
            let newRepositoryRoots = Self.discoverUnknownRepositoryRoots(
                roots: discoveryRoots,
                knownRoots: knownRoots,
                maxDepth: 5
            )
            if !newRepositoryRoots.isEmpty {
                await publisher.publishRepositoryInventoryRefreshState(
                    RepositoryInventoryRefreshState(
                        phase: .scanningForNewRepositories,
                        checkedRepositoryCount: audit.checkedRepositoryCount,
                        changedRepositoryCount: newRepositoryRoots.count,
                        missingRepositoryCount: 0,
                        sampleRoots: Array(newRepositoryRoots.prefix(3))
                    )
                )
                let inventory = bridge.repositoryInventoryJSON(roots: newRepositoryRoots, maxDepth: 1)
                guard !Task.isCancelled else { return }
                if let decoded = Self.decodeRepositoryInventoryReport(inventory) {
                    await publisher.publishInventoryVerification(decoded, signalOnly: true)
                }
            }

            await publisher.publishRepositoryInventoryRefreshState(nil)
        }
    }

    nonisolated private static func discoverUnknownRepositoryRoots(
        roots: [String],
        knownRoots: Set<String>,
        maxDepth: Int
    ) -> [String] {
        let fileManager = FileManager.default
        let normalizedKnownRoots = Set(
            knownRoots.flatMap { root in
                [root, RepositoryProjectModel.normalizedRepoRoot(root)]
            }
        )
        let rootURLs = roots
            .map(RepositoryProjectModel.normalizedRepoRoot)
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        let maxDepth = Swift.max(1, Swift.min(maxDepth, 12))
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        let maxScannedDirectories = 25_000
        var scannedDirectories = 0
        var discoveredRoots: [String] = []
        var discoveredSet: Set<String> = []
        var queue = rootURLs.map { ($0, 0) }
        var cursor = 0

        while cursor < queue.count,
              scannedDirectories < maxScannedDirectories,
              ProcessInfo.processInfo.systemUptime < deadline
        {
            let (url, depth) = queue[cursor]
            cursor += 1
            guard Self.repositoryDiscoveryIsReadableDirectory(url) else { continue }

            let path = url.path
            let isRepository = Self.repositoryDiscoveryIsGitRoot(url)
            if isRepository,
               !normalizedKnownRoots.contains(path),
               discoveredSet.insert(path).inserted
            {
                discoveredRoots.append(path)
            }

            guard depth < maxDepth else { continue }
            if !isRepository, depth > 0, Self.repositoryDiscoverySkipReason(url.lastPathComponent) != nil {
                continue
            }

            scannedDirectories += 1
            guard let children = try? fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else {
                continue
            }

            for child in children.sorted(by: { $0.path < $1.path }) {
                if child.lastPathComponent == ".git" { continue }
                guard Self.repositoryDiscoveryIsReadableDirectory(child) else { continue }
                queue.append((child.standardizedFileURL, depth + 1))
            }
        }

        return discoveredRoots
    }

    nonisolated private static func repositoryDiscoveryIsGitRoot(_ url: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: url.appendingPathComponent(".git", isDirectory: false).path
        )
    }

    nonisolated private static func repositoryDiscoveryIsReadableDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isSymbolicLink != true
        else {
            return false
        }
        return true
    }

    nonisolated private static func repositoryDiscoverySkipReason(_ name: String) -> String? {
        switch name {
        case ".git",
             "node_modules",
             "target",
             ".build",
             "DerivedData",
             ".cache",
             "Library",
             ".docker",
             ".colima",
             ".npm",
             ".pnpm-store",
             ".cargo",
             ".gradle",
             ".venv",
             "venv",
             ".tox",
             "__pycache__",
             ".next",
             ".turbo",
             "Pods":
            return "skipped"
        default:
            return nil
        }
    }

    nonisolated private static func decodeRepositoryInventoryReport(
        _ result: JsonQueryResult
    ) -> RepositoryInventoryReportModel? {
        guard let json = result.json, let data = json.data(using: .utf8) else {
            return nil
        }
        let decoder = AetowerJSON.snakeCaseDecoder()
        return try? decoder.decode(RepositoryInventoryReportModel.self, from: data)
    }

    private static func storageHygieneReportMatchesRequestedRoots(
        _ report: StorageHygieneReportModel,
        roots: [String]
    ) -> Bool {
        let requested = normalizedScanRootSet(roots)
        guard !requested.isEmpty else { return true }
        return normalizedScanRootSet(report.repositoryInventoryRoots) == requested
    }

    nonisolated private static func normalizedScanRootSet(_ roots: [String]) -> Set<String> {
        Set(roots.map(RepositoryProjectModel.normalizedRepoRoot).filter { !$0.isEmpty })
    }

    /// Observability for stuck hygiene loads: the FFI report calls have no
    /// timeout, so if one wedges (e.g. a pathological index query) the
    /// loading flag would otherwise pin the UI in "Scanning" forever with a
    /// silently disabled Rescan button. After the mode-specific budget elapses
    /// this records a diagnostics event and flips `storageHygieneLoadExceededBudget`
    /// so an explicit user rescan can supersede the stuck load. It never
    /// cancels the in-flight FFI call.
    private static func storageHygieneLoadBudgetSeconds(for mode: String) -> TimeInterval {
        if mode == "instant_cached" {
            return 120
        }
        switch StorageScanModeSelection(rawValue: mode) {
        case .complete:
            return 480
        case .forensic:
            return 900
        case .fast, nil:
            return 30
        }
    }

    private func configureStorageHygieneLoadWatchdog(mode: String) {
        storageHygieneLoadWatchdogMode = mode
        storageHygieneLoadWatchdogBudgetSeconds = Self.storageHygieneLoadBudgetSeconds(for: mode)
    }

    private func restartStorageHygieneLoadWatchdog() {
        storageHygieneLoadWatchdogTask?.cancel()
        storageHygieneLoadWatchdogTask = nil
        storageHygieneLoadExceededBudget = false
        guard storageHygieneIsLoading else { return }
        let budgetSeconds = storageHygieneLoadWatchdogBudgetSeconds
        let mode = storageHygieneLoadWatchdogMode
        storageHygieneLoadWatchdogTask = Task { [weak self, budgetSeconds, mode] in
            try? await Task.sleep(
                nanoseconds: UInt64(budgetSeconds * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            self?.reportStorageHygieneLoadExceededBudget(
                budgetSeconds: budgetSeconds,
                mode: mode
            )
        }
    }

    private func reportStorageHygieneLoadExceededBudget(
        budgetSeconds: TimeInterval,
        mode: String
    ) {
        guard storageHygieneIsLoading, !storageHygieneLoadExceededBudget else { return }
        storageHygieneLoadExceededBudget = true
        recordLocalDiagnosticsEvent(
            level: .warn,
            subsystem: .ui,
            eventType: "storage-hygiene-load-slow",
            message: "Storage hygiene load has been running for over "
                + "\(Int(budgetSeconds))s in \(StorageScanModeSelection.label(for: mode)) mode; "
                + "the Rescan button was re-enabled so a manual rescan can supersede it.",
            fields: [
                DiagnosticsField(
                    key: "budget_seconds",
                    value: String(Int(budgetSeconds))
                ),
                DiagnosticsField(key: "mode", value: mode),
            ]
        )
    }

    /// On-demand read-only storage hygiene scan for build artifacts, logs,
    /// caches, and dependency trees. This never deletes files.
    func runStorageHygieneScan(
        roots: [String] = [],
        maxDepth: UInt32 = 5,
        limit: UInt32 = 200,
        mode: String = "fast_changed_only"
    ) {
        let dirtySummary = StorageRootChangeJournal.summary(sampleLimit: 4)
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-scan-job-start-requested",
            message: "Requested explicit storage scan job.",
            fields: [
                DiagnosticsField(key: "mode", value: mode),
                DiagnosticsField(key: "root_count", value: String(roots.count)),
                DiagnosticsField(key: "max_depth", value: String(maxDepth)),
                DiagnosticsField(key: "limit", value: String(limit)),
                DiagnosticsField(key: "dirty_path_count", value: String(dirtySummary.dirtyPathCount)),
                DiagnosticsField(
                    key: "dirty_sample_paths",
                    value: dirtySummary.samplePaths.joined(separator: " | ")
                ),
            ]
        )
        startStorageScanJob(
            roots: roots,
            maxDepth: maxDepth,
            limit: limit,
            mode: mode
        )
    }

    func storagePathWasMovedToTrash(_ path: String) -> Bool {
        storageCleanupMovedPaths.contains(Self.normalizedStorageCleanupPath(path))
    }

    func markStoragePathsMovedToTrash(_ paths: [String], refresh: Bool = true) {
        let normalizedPaths = Set(paths.map(Self.normalizedStorageCleanupPath).filter { !$0.isEmpty })
        guard !normalizedPaths.isEmpty else { return }
        invalidateRepositoryReads(roots: repositoryReads.rootsAffected(by: normalizedPaths))
        let newPaths = normalizedPaths.subtracting(storageCleanupMovedPaths)
        guard !newPaths.isEmpty else { return }
        storageCleanupMovedPaths.formUnion(normalizedPaths)
        repositorySummaryInputsGeneration += 1
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-cleanup-paths-reconciled",
            message: "Hid \(newPaths.count) moved storage path(s) pending the next scan refresh.",
            fields: [
                DiagnosticsField(key: "moved_path_count", value: String(newPaths.count)),
            ]
        )
        guard refresh, !storageHygieneIsLoading else { return }
        runStorageHygieneScan(roots: storageHygieneReport?.roots ?? [], mode: "fast_changed_only")
    }

    private static func normalizedStorageCleanupPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private func storageScheduledScanSleepNanos() -> UInt64 {
        guard storageScheduledScansEnabled else {
            return 900_000_000_000
        }
        let now = Date()
        let interval = max(3600, storageScheduledScanIntervalSeconds)
        let lastScanDate = storageHygieneCompletedAt
        let secondsUntilDue: TimeInterval
        if let lastScanDate {
            secondsUntilDue = max(0, interval - now.timeIntervalSince(lastScanDate))
        } else {
            secondsUntilDue = 30
        }
        // Wake at least every 15 minutes so setting changes, cancellations, and
        // manual scans are reflected without keeping a hot timer alive.
        let boundedSeconds = min(max(5, secondsUntilDue), 900)
        return UInt64(boundedSeconds * 1_000_000_000)
    }

    private func runScheduledStorageHygieneScanIfDue() {
        guard storageScheduledScansEnabled else { return }
        guard !storageHygieneIsLoading else { return }

        let interval = max(3600, storageScheduledScanIntervalSeconds)
        if let completedAt = storageHygieneCompletedAt,
           Date().timeIntervalSince(completedAt) < interval
        {
            return
        }

        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-scheduled-scan-started",
            message: "Started an opt-in scheduled storage prevention scan.",
            fields: [
                DiagnosticsField(
                    key: "interval_hours",
                    value: String(format: "%.1f", interval / 3600)
                )
            ]
        )
        runStorageHygieneScan(mode: "fast_changed_only")
    }

    private func synchronizeProvider(_ provider: ProjectProvider) {
        let selection = ProviderCredentialStore().selection(for: provider)
        switch provider {
        case .github: ProviderCredentialAuthority.github.synchronize(selection)
        case .cloudflare: ProviderCredentialAuthority.cloudflare.synchronize(selection)
        }
    }

    private func retireProvider(_ provider: ProjectProvider) {
        switch provider {
        case .github: repositoryProjectGitHubErrorsByRoot.removeAll()
        case .cloudflare: repositoryProjectCloudflareErrorsByKey.removeAll()
        }
        for index in repositoryProjects.indices {
            repositoryProjects[index].removeStatus(for: provider)
        }
        // Tickets capture the old revision. Retire reads immediately while
        // retaining POST reservations until their original completions.
        invalidateProviderRequests()
        repositorySummaryInputsGeneration += 1
    }

    private func invalidateAfterMutation(
        _ provider: ProjectProvider, root: String, link: RepositoryProjectLinkModel? = nil
    ) {
        guard let index = repositoryProjects.firstIndex(where: { $0.primaryRepoRoot == root }) else { return }
        repositoryProjects[index].removeStatus(for: provider, link: link)
        repositorySummaryInputsGeneration += 1
    }

    private func forgetProjectErrors(id: String) {
        guard let project = repositoryProjects.first(where: { $0.id == id }) else { return }
        repositoryProjectGitHubErrorsByRoot[project.primaryRepoRoot] = nil
        for link in project.cloudflareLinks {
            let key = repositoryCloudflareProviderKey(repoRoot: project.primaryRepoRoot, link: link)
            repositoryProjectCloudflareErrorsByKey[key] = nil
        }
    }

    private func invalidateProviderRequests() {
        for request in providerRequests.invalidateObsolete(in: repositoryProjects) {
            switch request {
            case let .github(key):
                repositoryProjectGitHubLoadingRoots.remove(key)
                repositoryGitHubProviderTasks.removeValue(forKey: key)?.cancel()
            case let .cloudflare(key):
                repositoryProjectCloudflareLoadingKeys.remove(key)
                repositoryCloudflareProviderTasks.removeValue(forKey: key)?.cancel()
            }
        }
    }

    func upsertRepositoryProject(_ project: RepositoryProjectModel) {
        forgetProjectErrors(id: project.id)
        let edited = project.applyingEdits(to: repositoryProjects)
        let prior = repositoryProjects.first { $0.id == project.id }?.primaryRepoRoot
        invalidateRepositoryReads(roots: Set([prior, edited.primaryRepoRoot].compactMap { $0 }))
        repositoryProjects = RepositoryProjectStore.upsert(edited, into: repositoryProjects)
        invalidateProviderRequests()
        repositorySummaryInputsGeneration += 1
        persistRepositoryProjects()
    }

    func removeRepositoryProject(id: String) {
        forgetProjectErrors(id: id)
        if let prior = repositoryProjects.first(where: { $0.id == id }) {
            invalidateRepositoryReads(roots: [prior.primaryRepoRoot])
        }
        repositoryProjects = RepositoryProjectStore.remove(id: id, from: repositoryProjects)
        invalidateProviderRequests()
        repositorySummaryInputsGeneration += 1
        persistRepositoryProjects()
    }

    /// Move a repository's reclaimable artifact folders to the Finder Trash
    /// through the shared TrashService — the same reversible path the Storage
    /// tab uses. Only safe/rebuildable tiers are eligible; the caller confirms
    /// first. Closes the loop on the page's headline reclaimable metric, which
    /// previously only ever copied a text brief.
    func trashRepositoryArtifacts(
        repoRoot: String,
        folders: [StorageRepoArtifactFolderModel]
    ) {
        let eligible = folders.filter(StorageReclaimPolicy.repositoryFolderIsTrashActionable)
        guard !eligible.isEmpty else { return }
        let paths = eligible.map(\.path)
        let expectedIdentities = Dictionary(uniqueKeysWithValues: eligible.compactMap { folder in
            folder.identity.map { (folder.path, $0) }
        })
        let bytesByPath = Dictionary(uniqueKeysWithValues: eligible.map { ($0.path, $0.sizeBytes) })
        let activeWriterProbe = cleanupActiveWriterProbe()

        Task.detached(priority: .utility) { [bytesByPath, expectedIdentities, paths, activeWriterProbe] in
            let outcome = TrashService.trash(
                paths: paths,
                expectedIdentities: expectedIdentities,
                activeWriterProbe: activeWriterProbe
            )
            let reclaimed = outcome.movedPaths.reduce(UInt64(0)) { total, path in
                total.addingReportingOverflow(bytesByPath[path] ?? 0).partialValue
            }
            await MainActor.run {
                self.repositoryCleanupResultByRoot[repoRoot] = RepositoryArtifactCleanupResult(
                    movedCount: outcome.movedPaths.count,
                    failedCount: outcome.failedPaths.count,
                    reclaimedBytes: reclaimed,
                    firstError: outcome.failedPaths.values.first
                )
                self.markStoragePathsMovedToTrash(outcome.movedPaths)
                self.recordLocalDiagnosticsEvent(
                    level: outcome.succeeded ? .info : .warn,
                    subsystem: .ui,
                    eventType: outcome.succeeded ? "repository-artifacts-trashed" : "repository-artifacts-trash-partial",
                    message: "Moved \(outcome.movedPaths.count) repository artifact folder(s) to Trash.",
                    fields: [
                        DiagnosticsField(key: "repo_root", value: repoRoot),
                        DiagnosticsField(key: "moved", value: String(outcome.movedPaths.count)),
                        DiagnosticsField(key: "failed", value: String(outcome.failedPaths.count)),
                        DiagnosticsField(key: "reclaimed_bytes", value: String(reclaimed)),
                    ]
                )
                // Nudge a storage-signal refresh so freed space is reflected.
                self.repositorySummaryInputsGeneration += 1
                self.refreshRepositoryInventorySignalsIfQuiescent()
            }
        }
    }

    func clearRepositoryCleanupResult(repoRoot: String) {
        repositoryCleanupResultByRoot[repoRoot] = nil
    }

    func recordStorageCleanupDiagnostics(
        action: String,
        path: String,
        detail: String,
        bytes: UInt64,
        cleanupTier: String?,
        safety: String?,
        blockerCount: Int,
        succeeded: Bool?,
        auditPersisted: Bool
    ) {
        var fields = [
            DiagnosticsField(key: "action", value: action),
            DiagnosticsField(key: "path", value: path),
            DiagnosticsField(key: "bytes", value: String(bytes)),
            DiagnosticsField(key: "blocker_count", value: String(blockerCount)),
            DiagnosticsField(key: "audit_persisted", value: auditPersisted ? "true" : "false"),
        ]
        if let cleanupTier {
            fields.append(DiagnosticsField(key: "cleanup_tier", value: cleanupTier))
        }
        if let safety {
            fields.append(DiagnosticsField(key: "safety", value: safety))
        }
        if let succeeded {
            fields.append(DiagnosticsField(key: "succeeded", value: succeeded ? "true" : "false"))
        }
        recordLocalDiagnosticsEvent(
            level: succeeded == false || !auditPersisted ? .warn : .info,
            subsystem: .ui,
            eventType: "storage-cleanup-\(action)",
            message: detail,
            fields: fields,
            sensitive: true
        )
    }

    func recordStorageSimilarityActionDiagnostics(
        action: String,
        groupKind: String,
        groupFingerprint: String,
        detectorKind: String,
        actionability: String,
        confidenceBand: String,
        confidenceScore: UInt8,
        itemCount: Int,
        totalBytes: UInt64,
        reclaimableBytes: UInt64,
        extraFields: [(key: String, value: String)] = [],
        warning: Bool = false
    ) {
        var fields = [
            DiagnosticsField(key: "action", value: action),
            DiagnosticsField(key: "group_kind", value: groupKind),
            DiagnosticsField(key: "group_fingerprint", value: groupFingerprint),
            DiagnosticsField(key: "detector_kind", value: detectorKind),
            DiagnosticsField(key: "actionability", value: actionability),
            DiagnosticsField(key: "confidence_band", value: confidenceBand),
            DiagnosticsField(key: "confidence_score", value: String(confidenceScore)),
            DiagnosticsField(key: "item_count", value: String(itemCount)),
            DiagnosticsField(key: "total_bytes", value: String(totalBytes)),
            DiagnosticsField(key: "reclaimable_bytes", value: String(reclaimableBytes)),
        ]
        fields.append(contentsOf: extraFields.map { DiagnosticsField(key: $0.key, value: $0.value) })
        recordLocalDiagnosticsEvent(
            level: warning ? .warn : .info,
            subsystem: .ui,
            eventType: "storage-similarity-\(action)",
            message: "Storage similarity group \(action).",
            fields: fields
        )
    }

    func cleanupActiveWriterProbe() -> TrashService.ActiveWriterProbe {
        let bridge = self.bridge
        return { path in
            let result = bridge.resourceHoldersByFileJSON(path: path)
            if let error = result.errorMessage, !error.isEmpty {
                return .unavailable(error)
            }
            guard let payload = result.json?.data(using: .utf8) else {
                return .unavailable("resource holder query returned no payload")
            }
            do {
                let report = try AetowerJSON.snakeCaseDecoder().decode(
                    ResourceHoldersReportModel.self,
                    from: payload
                )
                return .checked(
                    report.holders.map { holder in
                        TrashService.ActiveWriterHolder(
                            pid: holder.pid,
                            command: holder.command,
                            fd: holder.fd,
                            name: holder.name
                        )
                    }
                )
            } catch {
                return .unavailable("resource holder query decode failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Bulk (fleet-scale) operations
    //
    // At ~2800 repos, per-row buttons don't scale. These fan the existing
    // per-repo async methods across a selection and derive progress from the
    // per-repo loading sets those methods already maintain — no duplicated
    // orchestration, no new task bookkeeping.

    private static func normalizedRoots(_ roots: [String]) -> Set<String> {
        Set(roots.map { RepositoryProjectModel.normalizedRepoRoot($0) }.filter { !$0.isEmpty })
    }

    func bulkRunScorecard(roots: [String]) {
        let normalized = Self.normalizedRoots(roots)
        guard !normalized.isEmpty else { return }
        repositoryBulkLabel = "Running Scorecard"
        repositoryBulkRoots = normalized
        for root in normalized {
            runRepositoryScorecard(repoRoot: root, mode: "auto", refresh: false)
        }
    }

    func bulkRefreshProviders(roots: [String]) {
        let normalized = Self.normalizedRoots(roots)
        guard !normalized.isEmpty else { return }
        repositoryBulkLabel = "Refreshing providers"
        repositoryBulkRoots = normalized
        for root in normalized {
            refreshRepositoryGitHubStatus(repoRoot: root, force: true)
            if let project = repositoryProject(forRepoRoot: root) {
                for link in project.cloudflareLinks {
                    refreshRepositoryCloudflareStatus(repoRoot: root, link: link, force: true)
                }
            }
        }
    }

    /// (completed, total) derived from the relevant per-repo loading set, or nil
    /// when idle. Reaching completed == total means the batch has drained.
    var repositoryBulkProgress: (completed: Int, total: Int)? {
        guard let label = repositoryBulkLabel, !repositoryBulkRoots.isEmpty else { return nil }
        let pending: Int
        if label.contains("Scorecard") {
            pending = repositoryBulkRoots.intersection(repositoryScorecardLoadingRoots).count
        } else {
            pending = repositoryBulkRoots.intersection(repositoryProjectGitHubLoadingRoots).count
        }
        return (repositoryBulkRoots.count - pending, repositoryBulkRoots.count)
    }

    func clearRepositoryBulk() {
        repositoryBulkLabel = nil
        repositoryBulkRoots = []
    }

    /// Persist repository project links, surfacing a diagnostics warning on
    /// failure. The store also backs up a corrupt file on load, so a failed
    /// write no longer silently loses every configured link.
    private func persistRepositoryProjects() {
        guard repositoryProjectStoreAvailable else {
            lastError = "Project links are unavailable on disk. Changes are in memory only."
            return
        }
        guard !RepositoryProjectStore.save(repositoryProjects) else { return }
        lastError = "Could not save project links. Changes are in memory only."
        recordLocalDiagnosticsEvent(
            level: .warn,
            subsystem: .ui,
            eventType: "repository-projects-save-failed",
            message: "Could not persist repository project links to disk.",
            fields: [DiagnosticsField(key: "project_count", value: String(repositoryProjects.count))]
        )
    }

    func repositoryProject(forRepoRoot repoRoot: String) -> RepositoryProjectModel? {
        RepositoryProjectStore.project(forRepoRoot: repoRoot, in: repositoryProjects)
    }

    /// Re-run a GitHub Actions workflow from the provider tile, then refresh
    /// status. Turns the read-only CI readout into a control surface.
    func rerunRepositoryWorkflow(repoRoot: String, runId: UInt64) {
        synchronizeProvider(.github)
        let key = RepositoryProjectModel.normalizedRepoRoot(repoRoot)
        guard let project = repositoryProject(forRepoRoot: key),
              let link = project.githubRepositoryLink,
              let owner = link.owner, let repo = link.repo,
              !owner.isEmpty, !repo.isEmpty
        else {
            repositoryProjectGitHubErrorsByRoot[key] = "Link a GitHub repository before re-running a workflow."
            return
        }
        guard let mutation = providerRequests.reserve(
            project: project, link: link, actionID: String(runId)
        ) else { return }
        let client = repositoryGitHubProviderClient
        let token = ProviderCredentialStore().resolvedAccessToken(for: .github)
        let publisher = RepositoryGitHubProviderMainActorPublisher(self)
        Task.detached(priority: .userInitiated) { [client, publisher] in
            let error = await client.rerunWorkflow(owner: owner, repo: repo, runId: runId, token: token)
            await publisher.finishWorkflowRerun(mutation: mutation, repoRoot: key, error: error)
        }
    }

    fileprivate func applyWorkflowRerunResult(
        mutation: ProviderRequestOwnership.Mutation,
        repoRoot: String,
        error: String?
    ) {
        synchronizeProvider(.github)
        guard providerRequests.finish(mutation, current: repositoryProject(forRepoRoot: repoRoot)) else { return }
        if let error {
            repositoryProjectGitHubErrorsByRoot[repoRoot] = error
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "repository-workflow-rerun-failed",
                message: error,
                fields: [DiagnosticsField(key: "repo_root", value: repoRoot)]
            )
            return
        }
        repositoryProjectGitHubErrorsByRoot[repoRoot] = nil
        // Give GitHub a moment to register the queued run, then refresh.
        invalidateAfterMutation(.github, root: repoRoot)
        refreshRepositoryGitHubStatus(repoRoot: repoRoot, force: true)
    }

    func refreshRepositoryGitHubStatus(
        repoRoot: String,
        currentBranch: String? = nil,
        currentHead: String? = nil,
        force: Bool = false
    ) {
        synchronizeProvider(.github)
        let key = RepositoryProjectModel.normalizedRepoRoot(repoRoot)
        guard !key.isEmpty else { return }
        guard let project = repositoryProject(forRepoRoot: key) else {
            repositoryProjectGitHubErrorsByRoot[key] = "Create or link a project before refreshing GitHub status."
            return
        }
        guard let link = project.githubRepositoryLink,
              let owner = link.owner,
              let repo = link.repo,
              !owner.isEmpty,
              !repo.isEmpty
        else {
            repositoryProjectGitHubErrorsByRoot[key] = "Link a GitHub repository before refreshing status."
            return
        }
        if !force,
           let cached = project.githubStatus,
           cached.isFresh()
        {
            repositoryProjectGitHubErrorsByRoot[key] = nil
            return
        }

        repositoryGitHubProviderTasks[key]?.cancel()
        let runID = providerRequests.beginRead(.github(key), project: project, link: link)
        repositoryProjectGitHubLoadingRoots.insert(key)
        repositoryProjectGitHubErrorsByRoot[key] = nil
        let client = repositoryGitHubProviderClient
        let publisher = RepositoryGitHubProviderMainActorPublisher(self)
        let token = ProviderCredentialStore().resolvedAccessToken(for: .github)

        repositoryGitHubProviderTasks[key] = Task.detached(priority: .utility) { [client, publisher] in
            let status = await client.fetchStatus(
                RepositoryGitHubStatusRequest(
                    owner: owner,
                    repo: repo,
                    currentBranch: currentBranch,
                    currentHead: currentHead,
                    token: token
                )
            )
            guard !Task.isCancelled else { return }
            await publisher.publishResult(key: key, runID: runID, status: status)
        }
    }

    func publishRepositoryGitHubProviderStatus(
        key: String,
        runID: String,
        status: RepositoryGitHubProviderStatusModel
    ) {
        synchronizeProvider(.github)
        guard let ticket = providerRequests.takeRead(.github(key), id: runID) else { return }
        repositoryGitHubProviderTasks[key] = nil
        repositoryProjectGitHubLoadingRoots.remove(key)
        guard var project = repositoryProject(forRepoRoot: key), ticket.matches(project) else { return }
        repositoryProjectGitHubErrorsByRoot[key] = nil
        project.githubStatus = status
        repositoryProjects = RepositoryProjectStore.upsert(project, into: repositoryProjects)
        repositorySummaryInputsGeneration += 1
    }

    func repositoryCloudflareProviderKey(
        repoRoot: String,
        link: RepositoryProjectLinkModel
    ) -> String {
        "\(RepositoryProjectModel.normalizedRepoRoot(repoRoot))::\(link.identityKey)"
    }

    /// Retry a failed Cloudflare Pages deployment from the provider tile, then
    /// refresh status. Workers use a different deploy mechanism and are not
    /// retryable this way, so the caller only offers this for pages links.
    func redeployRepositoryCloudflare(
        repoRoot: String,
        link: RepositoryProjectLinkModel,
        deploymentId: String
    ) {
        synchronizeProvider(.cloudflare)
        let key = RepositoryProjectModel.normalizedRepoRoot(repoRoot)
        let loadingKey = repositoryCloudflareProviderKey(repoRoot: key, link: link)
        guard let project = repositoryProject(forRepoRoot: key),
              project.containsCloudflareLink(link), link.kind == .pages,
              let accountID = link.accountId, !accountID.isEmpty,
              let projectName = link.projectName, !projectName.isEmpty
        else {
            repositoryProjectCloudflareErrorsByKey[loadingKey] =
                "Only linked Cloudflare Pages projects can be redeployed here."
            return
        }
        guard let mutation = providerRequests.reserve(
            project: project, link: link, actionID: deploymentId
        ) else { return }
        let client = repositoryCloudflareProviderClient
        let token = ProviderCredentialStore().resolvedAccessToken(for: .cloudflare)
        let publisher = RepositoryCloudflareProviderMainActorPublisher(self)
        Task.detached(priority: .userInitiated) { [client, publisher] in
            let error = await client.redeployPages(
                accountID: accountID,
                projectName: projectName,
                deploymentId: deploymentId,
                token: token
            )
            await publisher.finishRedeploy(mutation: mutation, repoRoot: key, link: link, error: error)
        }
    }

    fileprivate func applyCloudflareRedeployResult(
        mutation: ProviderRequestOwnership.Mutation,
        repoRoot: String,
        link: RepositoryProjectLinkModel,
        error: String?
    ) {
        synchronizeProvider(.cloudflare)
        guard providerRequests.finish(mutation, current: repositoryProject(forRepoRoot: repoRoot)) else { return }
        let loadingKey = repositoryCloudflareProviderKey(repoRoot: repoRoot, link: link)
        if let error {
            repositoryProjectCloudflareErrorsByKey[loadingKey] = error
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "repository-cloudflare-redeploy-failed",
                message: error,
                fields: [DiagnosticsField(key: "repo_root", value: repoRoot)]
            )
            return
        }
        repositoryProjectCloudflareErrorsByKey[loadingKey] = nil
        invalidateAfterMutation(.cloudflare, root: repoRoot, link: link)
        refreshRepositoryCloudflareStatus(repoRoot: repoRoot, link: link, force: true)
    }

    func refreshRepositoryCloudflareStatus(
        repoRoot: String,
        link: RepositoryProjectLinkModel,
        force: Bool = false
    ) {
        synchronizeProvider(.cloudflare)
        let key = RepositoryProjectModel.normalizedRepoRoot(repoRoot)
        let loadingKey = repositoryCloudflareProviderKey(repoRoot: key, link: link)
        guard !key.isEmpty else { return }
        guard let project = repositoryProject(forRepoRoot: key) else {
            repositoryProjectCloudflareErrorsByKey[loadingKey] =
                "Create or link a project before refreshing Cloudflare status."
            return
        }
        guard project.containsCloudflareLink(link),
              link.provider == .cloudflare
        else {
            repositoryProjectCloudflareErrorsByKey[loadingKey] =
                "Link Cloudflare before refreshing deployment status."
            return
        }
        guard link.accountId?.isEmpty == false else {
            repositoryProjectCloudflareErrorsByKey[loadingKey] =
                "Cloudflare link is missing an account ID."
            return
        }
        if !force,
           let cached = project.cloudflareStatus(for: link),
           cached.isFresh()
        {
            repositoryProjectCloudflareErrorsByKey[loadingKey] = nil
            return
        }

        repositoryCloudflareProviderTasks[loadingKey]?.cancel()
        let runID = providerRequests.beginRead(.cloudflare(loadingKey), project: project, link: link)
        repositoryProjectCloudflareLoadingKeys.insert(loadingKey)
        repositoryProjectCloudflareErrorsByKey[loadingKey] = nil
        let client = repositoryCloudflareProviderClient
        let publisher = RepositoryCloudflareProviderMainActorPublisher(self)
        let token = ProviderCredentialStore().resolvedAccessToken(for: .cloudflare)

        repositoryCloudflareProviderTasks[loadingKey] = Task.detached(priority: .utility) {
            [client, publisher] in
            let status = await client.fetchStatus(
                RepositoryCloudflareStatusRequest(
                    link: link,
                    token: token
                )
            )
            guard !Task.isCancelled else { return }
            await publisher.publishResult(
                key: key,
                linkKey: loadingKey,
                runID: runID,
                status: status
            )
        }
    }

    func publishRepositoryCloudflareProviderStatus(
        key: String,
        linkKey: String,
        runID: String,
        status: RepositoryCloudflareProviderStatusModel
    ) {
        synchronizeProvider(.cloudflare)
        guard let ticket = providerRequests.takeRead(.cloudflare(linkKey), id: runID) else { return }
        repositoryCloudflareProviderTasks[linkKey] = nil
        repositoryProjectCloudflareLoadingKeys.remove(linkKey)
        guard var project = repositoryProject(forRepoRoot: key), ticket.matches(project),
              status.linkIdentityKey == ticket.link.identityKey else { return }
        repositoryProjectCloudflareErrorsByKey[linkKey] = nil
        var statuses = project.cloudflareStatuses ?? []
        statuses.removeAll { $0.linkIdentityKey == status.linkIdentityKey }
        statuses.append(status)
        project.cloudflareStatuses = statuses.sorted { left, right in
            left.resourceName.localizedCaseInsensitiveCompare(right.resourceName) == .orderedAscending
        }
        repositoryProjects = RepositoryProjectStore.upsert(project, into: repositoryProjects)
        repositorySummaryInputsGeneration += 1
    }

    private func discardRepositoryRead(_ item: RepositoryReadWindow.Key) {
        switch item {
        case let .detail(key):
            repositoryDetailRunIDs[key] = nil
            repositoryDetailTasks.removeValue(forKey: key)?.cancel()
            repositoryDetailLoadingRoots.remove(key)
            repositoryDetailReportsByRoot[key] = nil
            repositoryDetailErrorsByRoot[key] = nil
        case let .scorecard(key):
            repositoryScorecardRunIDs[key] = nil
            repositoryScorecardTasks.removeValue(forKey: key)?.cancel()
            repositoryScorecardLoadingRoots.remove(key)
            if repositoryScorecardReportsByRoot.removeValue(forKey: key) != nil {
                repositorySummaryInputsGeneration += 1
            }
            repositoryScorecardErrorsByRoot[key] = nil
        }
    }

    private func settleRepositoryRead(_ key: RepositoryReadWindow.Key, success: Bool) {
        for evicted in repositoryReads.finish(key, success: success) { discardRepositoryRead(evicted) }
    }

    private func expireRepositoryReads() {
        for item in repositoryReads.expired() {
            if case let .detail(key) = item, repositoryDetailReportsByRoot[key] != nil {
                repositoryDetailRevision &+= 1
            }
            discardRepositoryRead(item)
        }
    }

    private func invalidateRepositoryReads(roots: Set<String>, allDetails: Bool = false) {
        for item in repositoryReads.invalidate(roots: roots, allDetails: allDetails) {
            if case .detail = item { repositoryDetailRevision &+= 1 }
            discardRepositoryRead(item)
        }
    }

    private func publishRepositoryInventoryChange(_ report: StorageHygieneReportModel, newScan: Bool) {
        let tracked = repositoryReads.roots
        if !tracked.isEmpty {
            func identities(_ rows: [StorageRepositoryInventoryModel]) -> [String: [RepositoryReadWindow.Identity]] {
                var index: [String: [RepositoryReadWindow.Identity]] = [:]
                for row in rows where tracked.contains(row.repoRoot) {
                    index[row.repoRoot, default: []].append(.init(
                        fingerprint: row.inventoryFingerprint, head: row.gitHead,
                        remote: row.gitRemoteOriginUrl, missing: row.notSeenInLatestScan
                    ))
                }
                return index
            }
            let before = identities(storageHygieneReport?.repositoryInventory ?? [])
            let after = identities(report.repositoryInventory)
            let changed = tracked.filter { before[$0] != after[$0] || (newScan && after[$0] == nil) }
            invalidateRepositoryReads(roots: changed, allDetails: newScan)
        }
        storageHygieneReport = report
    }

    /// On-demand per-repo storage drill-down. instant_cached serves from the
    /// index; the endpoint can fall back to a real projection scan on a cold
    /// index, so this always runs detached with a loading state.
    func loadRepositoryStorageDetail(
        repoRoot: String,
        mode: String = "instant_cached",
        force: Bool = false
    ) {
        let key = RepositoryProjectModel.normalizedRepoRoot(repoRoot)
        guard !key.isEmpty else { return }
        expireRepositoryReads()
        guard repositoryReads.requestDetail(key, mode: mode, force: force) else { return }

        let runID = UUID().uuidString
        repositoryDetailTasks[key]?.cancel()
        repositoryDetailRunIDs[key] = runID
        repositoryDetailLoadingRoots.insert(key)
        repositoryDetailErrorsByRoot[key] = nil

        let bridge = self.bridge
        let publisher = RepositoryDetailMainActorPublisher(self)
        repositoryDetailTasks[key] = Task.detached(priority: .utility) { [bridge, publisher] in
            let result = bridge.storageHygieneRepoDetailJSON(repoRoot: key, mode: mode)
            let decoded: StorageRepoDetailModel?
            let errorMessage: String?
            if let json = result.json, result.errorMessage == nil, let data = json.data(using: .utf8) {
                do {
                    decoded = try AetowerJSON.snakeCaseDecoder().decode(StorageRepoDetailModel.self, from: data)
                    errorMessage = nil
                } catch {
                    decoded = nil
                    errorMessage = "Repository detail decode failed: \(error.localizedDescription)"
                }
            } else {
                decoded = nil
                errorMessage = result.errorMessage ?? "Repository detail returned no payload."
            }
            guard !Task.isCancelled else { return }
            await publisher.publish(key: key, runID: runID, detail: decoded, errorMessage: errorMessage)
        }
    }

    func publishRepositoryStorageDetail(
        key: String,
        runID: String,
        detail: StorageRepoDetailModel?,
        errorMessage: String?
    ) {
        // Stale run guard: a newer request for the same root supersedes this one.
        guard repositoryDetailRunIDs[key] == runID else { return }
        repositoryDetailRunIDs[key] = nil
        repositoryDetailLoadingRoots.remove(key)
        repositoryDetailTasks[key] = nil
        settleRepositoryRead(.detail(key), success: detail != nil)
        if let detail {
            repositoryDetailReportsByRoot[key] = detail
            repositoryDetailErrorsByRoot[key] = nil
        } else {
            repositoryDetailReportsByRoot[key] = nil
            repositoryDetailErrorsByRoot[key] = errorMessage ?? "Repository detail unavailable."
        }
    }

    /// On-demand Storage Explorer page fetch. instant_cached serves from the
    /// SQLite index (sorted + paged server-side), so this stays cheap, but the
    /// endpoint can still fall back to a projection scan on a cold index, so
    /// it always runs detached with a loading state. A newer request cancels
    /// and supersedes any in-flight one.
    func loadStorageItemsPage(
        offset: Int,
        limit: Int = 100,
        sortKey: String,
        sortDescending: Bool,
        force: Bool = false
    ) {
        let clampedOffset = max(0, offset)
        let clampedLimit = max(1, limit)
        let reportStamp = storageHygieneReport?.capturedAtMillis
        if !force,
           storageItemsPageRunID != nil,
           storageItemsPageOffset == clampedOffset,
           storageItemsPageSortKey == sortKey,
           storageItemsPageSortDescending == sortDescending,
           storageItemsPageReportCaptureMillis == reportStamp,
           storageItemsPage != nil || storageItemsPageIsLoading
        {
            return
        }

        let runID = UUID().uuidString
        storageItemsPageTask?.cancel()
        storageItemsPageRunID = runID
        storageItemsPageIsLoading = true
        storageItemsPageError = nil
        storageItemsPageOffset = clampedOffset
        storageItemsPageSortKey = sortKey
        storageItemsPageSortDescending = sortDescending
        storageItemsPageReportCaptureMillis = reportStamp

        let roots = storageHygieneReport?.roots ?? []
        let bridge = self.bridge
        let publisher = StorageItemsPageMainActorPublisher(self)
        storageItemsPageTask = Task.detached(priority: .utility) { [bridge, publisher] in
            let result = bridge.storageHygieneItemsPageJSON(
                roots: roots,
                maxDepth: 5,
                offset: UInt32(clampedOffset),
                limit: UInt32(clampedLimit),
                mode: "instant_cached",
                sortKey: sortKey,
                sortDescending: sortDescending
            )
            let decoded: StorageHygieneItemsPageModel?
            let errorMessage: String?
            if let json = result.json, result.errorMessage == nil, let data = json.data(using: .utf8) {
                do {
                    decoded = try AetowerJSON.snakeCaseDecoder().decode(StorageHygieneItemsPageModel.self, from: data)
                    errorMessage = nil
                } catch {
                    decoded = nil
                    errorMessage = "Storage items page decode failed: \(error.localizedDescription)"
                }
            } else {
                decoded = nil
                errorMessage = result.errorMessage ?? "Storage items page returned no payload."
            }
            guard !Task.isCancelled else { return }
            await publisher.publish(runID: runID, page: decoded, errorMessage: errorMessage)
        }
    }

    func publishStorageItemsPage(
        runID: String,
        page: StorageHygieneItemsPageModel?,
        errorMessage: String?
    ) {
        // Stale run guard: a newer page request supersedes this one.
        guard storageItemsPageRunID == runID else { return }
        storageItemsPageIsLoading = false
        storageItemsPageTask = nil
        if let page {
            storageItemsPage = page
            storageItemsPageError = nil
        } else {
            // Keep the previous page (if any) so the table stays usable while
            // the banner explains the failed refresh.
            storageItemsPageError = errorMessage ?? "Storage items page unavailable."
        }
    }

    func runRepositoryScorecard(
        repoRoot: String,
        mode: String = "auto",
        refresh: Bool = false
    ) {
        let key = RepositoryProjectModel.normalizedRepoRoot(repoRoot)
        guard !key.isEmpty else { return }

        let requestedMode = Self.normalizedRepositoryScorecardMode(mode)
        let bridge = self.bridge
        let publisher = RepositoryScorecardMainActorPublisher(self)

        if !refresh, repositoryScorecardLoadingRoots.contains(key),
           repositoryReads.reusable(.scorecard(key), mode: requestedMode) { return }
        let runID = beginRepositoryScorecardRun(key: key, mode: requestedMode)

        repositoryScorecardTasks[key] = Task.detached(priority: .utility) { [bridge, publisher] in
            let result = bridge.scorecardJSON(
                repoRoot: key,
                mode: requestedMode,
                timeoutSeconds: 30,
                refresh: refresh
            )
            guard !Task.isCancelled else { return }
            await publisher.publishResult(
                key: key,
                runID: runID,
                requestedMode: requestedMode,
                result: result
            )
        }
    }

    @discardableResult
    func beginRepositoryScorecardRun(
        key: String,
        runID: String = UUID().uuidString,
        mode: String = "auto"
    ) -> String {
        expireRepositoryReads()
        repositoryReads.begin(.scorecard(key), mode: mode)
        repositoryScorecardTasks[key]?.cancel()
        repositoryScorecardRunIDs[key] = runID
        repositoryScorecardLoadingRoots.insert(key)
        repositoryScorecardErrorsByRoot[key] = nil
        return runID
    }

    func publishRepositoryScorecardResult(
        key: String,
        runID: String,
        requestedMode: String,
        result: JsonQueryResult
    ) {
        publishRepositoryScorecardJSONResult(
            key: key,
            runID: runID,
            requestedMode: requestedMode,
            json: result.json,
            errorMessage: result.errorMessage
        )
    }

    func publishRepositoryScorecardJSONResult(
        key: String,
        runID: String,
        requestedMode: String,
        json: String?,
        errorMessage: String?
    ) {
        guard repositoryScorecardRunIDs[key] == runID else { return }
        repositoryScorecardLoadingRoots.remove(key)
        repositoryScorecardTasks[key] = nil
        repositoryScorecardRunIDs[key] = nil

        let result = JsonQueryResult(json: json, errorMessage: errorMessage)
        if let report = decodeJsonQueryResult(
            result,
            as: RepositoryScorecardReportModel.self
        ) {
            settleRepositoryRead(.scorecard(key), success: report.status == "ok")
            repositoryScorecardReportsByRoot[key] = report
            repositorySummaryInputsGeneration += 1
            repositoryScorecardErrorsByRoot[key] = nil
            recordLocalDiagnosticsEvent(
                level: report.status == "ok" ? .info : .warn,
                subsystem: .ui,
                eventType: "repository-scorecard-completed",
                message: "Completed repository OpenSSF Scorecard request.",
                fields: [
                    DiagnosticsField(key: "repo_root", value: report.repoRoot),
                    DiagnosticsField(key: "status", value: report.status),
                    DiagnosticsField(key: "mode", value: report.mode),
                    DiagnosticsField(key: "requested_mode", value: report.requestedMode),
                    DiagnosticsField(key: "cache_hit", value: report.cacheHit ? "true" : "false"),
                    DiagnosticsField(
                        key: "failed_check_count",
                        value: String(report.failedChecks.count)
                    ),
                    DiagnosticsField(
                        key: "unavailable_check_count",
                        value: String(report.unavailableChecks.count)
                    ),
                ]
            )
        } else {
            // Distinguish a real scan failure (engine returned an error) from a
            // scan that SUCCEEDED but whose payload could not be decoded — the
            // latter previously showed a misleading "scan failed".
            let message: String
            if let engineError = jsonQueryErrorMessage(
                result,
                fallback: "Repository Scorecard scan could not be collected."
            ) {
                message = engineError
            } else if result.json != nil {
                message = "Scorecard scan completed but its data could not be read (see diagnostics)."
            } else {
                message = "Repository Scorecard scan returned no data."
            }
            settleRepositoryRead(.scorecard(key), success: false)
            if repositoryScorecardReportsByRoot.removeValue(forKey: key) != nil {
                repositorySummaryInputsGeneration += 1
            }
            repositoryScorecardErrorsByRoot[key] = message
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "repository-scorecard-failed",
                message: message,
                fields: [
                    DiagnosticsField(key: "repo_root", value: key),
                    DiagnosticsField(key: "mode", value: requestedMode),
                ]
            )
        }
    }

    func startStorageScanJob(
        roots: [String],
        maxDepth: UInt32,
        limit: UInt32,
        mode: String
    ) {
        storageDisplay.cancel(roots: roots)
        repositoryInventorySignalTask?.cancel()
        configureStorageHygieneLoadWatchdog(mode: mode)
        storageHygieneIsLoading = true
        storageHygieneIsVerifyingCache = false
        storageHygieneError = nil
        repositoryInventoryRefreshState = nil
        storageScanJob = nil
        if storageHygieneReport == nil {
            loadStorageSituationForDisplay(roots: roots, loadCache: true, scanPreview: true)
        }
        let dirtyPaths = StorageRootChangeJournal.dirtyPaths()
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-scan-job-dispatched",
            message: "Dispatched storage scan job to the Rust worker.",
            fields: [
                DiagnosticsField(key: "mode", value: mode),
                DiagnosticsField(key: "root_count", value: String(roots.count)),
                DiagnosticsField(key: "max_depth", value: String(maxDepth)),
                DiagnosticsField(key: "limit", value: String(limit)),
                DiagnosticsField(key: "throttle_hint", value: storageScanThrottleHint),
                DiagnosticsField(key: "dirty_path_count", value: String(dirtyPaths.count)),
                DiagnosticsField(key: "dirty_sample_paths", value: dirtyPaths.prefix(4).joined(separator: " | ")),
            ]
        )
        storageScanController.start(
            roots: roots,
            maxDepth: maxDepth,
            limit: limit,
            mode: mode,
            throttleHint: storageScanThrottleHint,
            dirtyPaths: dirtyPaths
        )
    }

    private func publishStorageHygieneCacheHit(_ cache: StorageHygieneReportCacheHit, scanPreview: Bool) {
        guard !Task.isCancelled else { return }
        publishRepositoryInventoryChange(cache.report, newScan: true)
        // A preview may finish after a scan starts. Keep live job state intact.
        if !scanPreview {
            storageScanJob = nil
            storageHygieneError = nil
            updateStorageEstimateStatus(report: cache.report)
        }
        repositorySummaryInputsGeneration += 1
        storageRootChangeMonitor.startWatching(roots: cache.report.roots)
        storageHygieneCompletedAt =
            Date(timeIntervalSince1970: Double(cache.savedAtMillis) / 1000.0)
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-hygiene-cache-hit",
            message: "Loaded cached repository/storage hygiene report.",
            fields: [
                DiagnosticsField(key: "repository_count", value: String(cache.repositoryCount)),
                DiagnosticsField(key: "saved_at_millis", value: String(cache.savedAtMillis)),
                DiagnosticsField(key: "captured_at_millis", value: String(cache.report.capturedAtMillis)),
            ]
        )
    }

    fileprivate func publishStorageHygieneCacheStale(reason: String) {
        guard !Task.isCancelled else { return }
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-hygiene-cache-stale",
            message: "Cached repository/storage hygiene report needs refresh.",
            fields: [DiagnosticsField(key: "reason", value: reason)]
        )
    }

    fileprivate func publishStorageHygieneCacheMissAwaitingScan(reason: String) {
        guard !Task.isCancelled else { return }
        storageHygieneIsLoading = false
        storageHygieneIsVerifyingCache = false
        storageScanJob = nil
        repositoryInventoryRefreshState = nil
        storageHygieneError = nil

        if storageSituationRoots == storageDisplay.roots, let storageSituation, storageSituation.hasCachedFacts {
            updateStorageEstimateStatus(situation: storageSituation)
            recordLocalDiagnosticsEvent(
                level: .info,
                subsystem: .ui,
                eventType: "storage-hygiene-cache-miss-situation-visible",
                message: "Storage hygiene report cache missed, but cache-first storage situation is visible.",
                fields: [
                    DiagnosticsField(key: "reason", value: reason),
                    DiagnosticsField(
                        key: "situation_item_count",
                        value: String(storageSituation.summary.itemCount)
                    ),
                    DiagnosticsField(
                        key: "situation_inventory_size_bytes",
                        value: String(storageSituation.summary.inventorySizeBytes)
                    ),
                ]
            )
            return
        }

        let summary = StorageRootChangeJournal.summary()
        storageEstimateStatus = StorageEstimateStatus(
            confidence: .needsFullScan,
            title: "Scan Needed",
            detail: "No cached storage snapshot is available. Run a scan to build one."
        )
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "storage-hygiene-cache-miss-awaiting-scan",
            message: "Storage opened without a display cache; waiting for an explicit scan instead of querying the persistent index.",
            fields: [
                DiagnosticsField(key: "reason", value: reason),
                DiagnosticsField(key: "dirty_path_count", value: String(summary.dirtyPathCount)),
            ]
        )
    }

    fileprivate func publishRepositoryInventoryRefreshState(_ refreshState: RepositoryInventoryRefreshState?) {
        guard !Task.isCancelled else { return }
        repositoryInventoryRefreshState = refreshState
    }

    fileprivate func publishStorageRepositoryInventoryVerification(
        _ inventory: RepositoryInventoryReportModel,
        signalOnly: Bool = false
    ) {
        guard !Task.isCancelled else { return }
        if !signalOnly {
            storageHygieneIsLoading = false
            storageHygieneIsVerifyingCache = false
        }
        guard var report = storageHygieneReport else {
            repositoryInventoryRefreshState = nil
            recordLocalDiagnosticsEvent(
                level: .info,
                subsystem: .ui,
                eventType: "storage-hygiene-cache-verification-completed",
                message: "Repository inventory verification completed without a display report.",
                fields: [
                    DiagnosticsField(
                        key: "repository_inventory_count",
                        value: String(inventory.repositoryInventory.count)
                    ),
                ]
            )
            return
        }

        if !signalOnly {
            // Signal-only refreshes must not rotate the growth baseline:
            // previousStorageHygieneReport feeds repo growth deltas and would
            // flap if every git-status refresh replaced it.
            previousStorageHygieneReport = storageHygieneReport
        }
        let displayedRoots = Set(report.repositoryInventory.map(\.repoRoot))
        let verifiedRoots = Set(inventory.repositoryInventory.map(\.repoRoot))
        if signalOnly, verifiedRoots.isEmpty {
            repositoryInventoryRefreshState = nil
            recordLocalDiagnosticsEvent(
                level: .info,
                subsystem: .ui,
                eventType: "storage-hygiene-inventory-signal-empty",
                message: "Skipped empty signal-only repository inventory refresh.",
                fields: [
                    DiagnosticsField(key: "displayed_count", value: String(displayedRoots.count)),
                ]
            )
            return
        }

        repositorySummaryInputsGeneration += 1
        let isPartialSignalRefresh = signalOnly
            && !verifiedRoots.isEmpty
            && !displayedRoots.isSubset(of: verifiedRoots)

        if isPartialSignalRefresh {
            var replacements = Dictionary(
                inventory.repositoryInventory.lazy.map { ($0.repoRoot, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            report.repositoryInventory = report.repositoryInventory.map { repository in
                replacements.removeValue(forKey: repository.repoRoot) ?? repository
            }
            report.repositoryInventory.append(contentsOf: replacements.values)
            report.repositoryInventory.sort {
                $0.repoName.localizedCaseInsensitiveCompare($1.repoName) == .orderedAscending
            }
            publishRepositoryInventoryChange(report, newScan: false)
            storageRootChangeMonitor.startWatching(roots: report.roots)
            storageHygieneError = nil
            repositoryInventoryRefreshState = nil
            recordLocalDiagnosticsEvent(
                level: .info,
                subsystem: .ui,
                eventType: "storage-hygiene-inventory-partial-merged",
                message: "Merged changed repository inventory rows into the cached report.",
                fields: [
                    DiagnosticsField(key: "updated_count", value: String(inventory.repositoryInventory.count)),
                ]
            )
            return
        }

        // An incomplete verification walk (budget-truncated under load) must
        // not replace a richer inventory already on screen.
        let displayedCount = report.repositoryInventory.count
        let verifiedIsRicher = inventory.repositoryInventoryComplete
            || inventory.repositoryInventory.count >= displayedCount
        if verifiedIsRicher {
            report.repositoryInventory = inventory.repositoryInventory
            report.repositoryInventoryComplete = inventory.repositoryInventoryComplete
            report.repositoryInventoryTruncated = inventory.repositoryInventoryTruncated
            report.repositoryInventoryRoots = inventory.repositoryInventoryRoots
            report.repositoryInventoryPartialRoots = inventory.repositoryInventoryPartialRoots
            report.repositoryInventoryCoverage = inventory.repositoryInventoryCoverage
            publishRepositoryInventoryChange(report, newScan: false)
        } else {
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "storage-hygiene-verification-skipped-thin",
                message: "Skipped merging truncated inventory verification over a richer displayed inventory.",
                fields: [
                    DiagnosticsField(key: "verified_count", value: String(inventory.repositoryInventory.count)),
                    DiagnosticsField(key: "displayed_count", value: String(displayedCount)),
                ]
            )
        }
        storageRootChangeMonitor.startWatching(roots: report.roots)
        storageHygieneError = nil
        repositoryInventoryRefreshState = nil

        recordLocalDiagnosticsEvent(
            level: inventory.repositoryInventoryComplete ? .info : .warn,
            subsystem: .ui,
            eventType: "storage-hygiene-cache-verification-completed",
            message: "Merged lightweight repository inventory verification into cached report.",
            fields: [
                DiagnosticsField(
                    key: "repository_inventory_count",
                    value: String(inventory.repositoryInventory.count)
                ),
                DiagnosticsField(
                    key: "repository_inventory_complete",
                    value: inventory.repositoryInventoryComplete ? "true" : "false"
                ),
                DiagnosticsField(
                    key: "repository_walk_millis",
                    value: String(inventory.diagnostics.repositoryWalkMillis)
                ),
            ]
        )
    }

    func publishStorageScanJob(_ job: StorageScanJobResponseModel) {
        if !job.isActive { storageDisplay.cancel(roots: storageHygieneReport?.roots) }
        storageHygieneIsVerifyingCache = false
        storageScanJob = job
        storageScanController.setActiveJobId(job.isActive ? job.jobId : nil)
        switch job.status {
        case "queued", "running", "paused":
            storageHygieneIsLoading = true
            storageHygieneError = nil
            let modeLabel = StorageScanModeSelection.label(for: job.mode)
            // Both journal reads synchronously flush pending filesystem events.
            _ = StorageRootChangeJournal.summary()
            _ = StorageRootChangeJournal.lastChangeMillis()
            storageEstimateStatus = StorageEstimateStatus(
                confidence: .refreshing,
                title: "Refreshing",
                detail: "\(modeLabel) · \(job.progress.phase) · \(job.progress.currentPathHint ?? "checking changed storage paths")"
            )
        case "complete":
            storageHygieneIsLoading = true
            storageHygieneError = nil
        case "cancelled":
            storageHygieneIsLoading = false
            storageHygieneError = "Storage scan cancelled."
            updateStorageEstimateStatus()
        case "failed":
            storageHygieneIsLoading = false
            storageHygieneError = job.errorMessage ?? "Storage scan failed."
            updateStorageEstimateStatus()
        default:
            storageHygieneIsLoading = false
            updateStorageEstimateStatus()
        }
    }

    func publishStorageScanFailure(_ message: String) {
        storageDisplay.cancel(roots: storageHygieneReport?.roots)
        storageHygieneIsLoading = false
        storageHygieneIsVerifyingCache = false
        storageHygieneError = message
        storageScanJob = nil
        storageScanController.setActiveJobId(nil)
        updateStorageEstimateStatus()
        recordLocalDiagnosticsEvent(
            level: .warn,
            subsystem: .ui,
            eventType: "storage-scan-job-failed",
            message: message
        )
    }

    func publishPreparedStorageHygieneResult(
        _ prepared: PreparedStorageHygieneResult
    ) {
        guard !Task.isCancelled else { return }
        storageDisplay.cancel()
        storageHygieneIsLoading = false
        storageHygieneIsVerifyingCache = false
        if let report = prepared.report {
            storageSituationRoots = nil
            storageScanController.setActiveJobId(nil)
            let storagePublishStartedAt = CFAbsoluteTimeGetCurrent()
            previousStorageHygieneReport = storageHygieneReport
            publishRepositoryInventoryChange(report, newScan: true)
            if report.scanMode != "instant_cached" {
                storageCleanupMovedPaths.removeAll()
            }
            updateStorageEstimateStatus(report: report)
            repositorySummaryInputsGeneration += 1
            persistedStorageHygieneBaseline = prepared.baseline
            storageRootChangeMonitor.startWatching(roots: report.roots)
            if report.scanMode != "instant_cached" {
                StorageRootChangeJournal.clearDirtyPaths()
            }
            loadStorageSituationForDisplay(roots: report.roots)
            storageHygieneCompletedAt = Date()
            storageHygieneError = nil
            let storagePublishMillis = UInt64(
                max(0, (CFAbsoluteTimeGetCurrent() - storagePublishStartedAt) * 1000)
            )
            let storageBudgetStatus = report.diagnostics.performanceBudget?.status ?? "unknown"
            let storageBudgetCritical = report.scanMode != "instant_cached"
                && storageBudgetStatus == "critical"
            let partialReport = report.isPartialResult
            let repositoryInventoryPartial =
                report.repositoryInventoryTruncated || !report.repositoryInventoryComplete
            let storageDiagnosticsEventType: String
            if report.truncated {
                storageDiagnosticsEventType = "storage-hygiene-storage-walk-truncated"
            } else if repositoryInventoryPartial {
                storageDiagnosticsEventType = "storage-hygiene-scan-completed-inventory-partial"
            } else if partialReport {
                storageDiagnosticsEventType = "storage-hygiene-scan-completed-partial"
            } else {
                storageDiagnosticsEventType = "storage-hygiene-scan-completed"
            }
            recordLocalDiagnosticsEvent(
                level: partialReport || storageBudgetCritical ? .warn : .info,
                subsystem: .ui,
                eventType: storageDiagnosticsEventType,
                message: "Completed read-only developer storage hygiene scan.",
                fields: [
                    DiagnosticsField(
                        key: "duration_millis",
                        value: String(report.scanDurationMillis)
                    ),
                    DiagnosticsField(
                        key: "item_count",
                        value: String(report.summary.itemCount)
                    ),
                    DiagnosticsField(
                        key: "safely_reclaimable_now_bytes",
                        value: String(report.summary.safelyReclaimableNowBytes)
                    ),
                    DiagnosticsField(
                        key: "inventory_size_bytes",
                        value: String(report.summary.inventorySizeBytes)
                    ),
                    DiagnosticsField(
                        key: "repository_inventory_count",
                        value: String(report.repositoryInventory.count)
                    ),
                    DiagnosticsField(
                        key: "payload_bytes",
                        value: String(prepared.payloadBytes)
                    ),
                    DiagnosticsField(
                        key: "storage_budget_status",
                        value: storageBudgetStatus
                    ),
                    DiagnosticsField(
                        key: "storage_scan_latency_millis",
                        value: String(
                            report.diagnostics.performanceBudget?.scanJobLatencyMillis
                                ?? report.scanDurationMillis
                        )
                    ),
                    DiagnosticsField(
                        key: "storage_payload_budget_bytes",
                        value: String(report.diagnostics.performanceBudget?.payloadBudgetBytes ?? 0)
                    ),
                    DiagnosticsField(
                        key: "storage_table_page_millis",
                        value: String(report.diagnostics.performanceBudget?.tablePageMillis ?? 0)
                    ),
                    DiagnosticsField(
                        key: "storage_render_publish_millis",
                        value: String(storagePublishMillis)
                    ),
                    DiagnosticsField(
                        key: "decode_millis",
                        value: String(prepared.decodeMillis)
                    ),
                    DiagnosticsField(
                        key: "cache_save_millis",
                        value: String(prepared.cacheSaveMillis)
                    ),
                    DiagnosticsField(
                        key: "scan_mode",
                        value: report.scanMode
                    ),
                    DiagnosticsField(
                        key: "root_walk_millis",
                        value: String(report.diagnostics.rootWalkMillis)
                    ),
                    DiagnosticsField(
                        key: "size_walk_millis",
                        value: String(report.diagnostics.sizeWalkMillis)
                    ),
                    DiagnosticsField(
                        key: "git_millis",
                        value: String(report.diagnostics.gitMillis)
                    ),
                    DiagnosticsField(
                        key: "sized_entry_count",
                        value: String(report.diagnostics.sizedEntryCount)
                    ),
                    DiagnosticsField(
                        key: "storage_index_hits",
                        value: String(report.diagnostics.storageIndexHits)
                    ),
                    DiagnosticsField(
                        key: "storage_index_misses",
                        value: String(report.diagnostics.storageIndexMisses)
                    ),
                    DiagnosticsField(
                        key: "lazy_git_status",
                        value: report.diagnostics.lazyGitStatus ? "true" : "false"
                    ),
                    DiagnosticsField(
                        key: "repo_storage_footprint_count",
                        value: String(report.repoFootprints.count)
                    ),
                    DiagnosticsField(
                        key: "repository_inventory_complete",
                        value: report.repositoryInventoryComplete ? "true" : "false"
                    ),
                    DiagnosticsField(
                        key: "repository_inventory_truncated",
                        value: report.repositoryInventoryTruncated ? "true" : "false"
                    ),
                    DiagnosticsField(
                        key: "repository_inventory_partial_root_count",
                        value: String(report.repositoryInventoryPartialRoots.count)
                    ),
                    DiagnosticsField(
                        key: "persisted_baseline_available",
                        value: persistedStorageHygieneBaseline == nil ? "false" : "true"
                    ),
                    DiagnosticsField(
                        key: "budget_violation_count",
                        value: String(report.budgetGuardrails.violations.count)
                    ),
                    DiagnosticsField(
                        key: "cleanup_bundle_count",
                        value: String(report.cleanupBundles.count)
                    ),
                    DiagnosticsField(
                        key: "cleanup_bundle_bytes",
                        value: String(
                            report.cleanupBundles.reduce(UInt64(0)) {
                                $0 + $1.estimatedReclaimableBytes
                            }
                        )
                    ),
                    DiagnosticsField(
                        key: "agent_hygiene_count",
                        value: String(report.agentHygiene.agentCount)
                    ),
                    DiagnosticsField(
                        key: "agent_hygiene_bytes",
                        value: String(report.agentHygiene.totalAgentArtifactBytes)
                    ),
                    DiagnosticsField(
                        key: "truncated",
                        value: report.truncated ? "true" : "false"
                    ),
                    DiagnosticsField(
                        key: "partial",
                        value: partialReport ? "true" : "false"
                    ),
                    DiagnosticsField(
                        key: "storage_walk_truncated",
                        value: report.truncated ? "true" : "false"
                    ),
                    DiagnosticsField(
                        key: "top_k_retained",
                        value: report.diagnostics.topKRetained ? "true" : "false"
                    ),
                ]
            )
        } else {
            storageScanController.setActiveJobId(nil)
            storageHygieneError =
                prepared.errorMessage ?? "Storage hygiene scan could not be collected."
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "storage-hygiene-scan-failed",
                message: storageHygieneError ?? "Storage hygiene scan failed."
            )
        }
    }

    func pauseStorageHygieneScan() {
        storageScanController.pause()
    }

    func resumeStorageHygieneScan() {
        storageScanController.resume()
    }

    func cancelStorageHygieneScan() {
        storageScanController.cancel()
    }

    private var storageScanThrottleHint: String {
        var hints: [String] = []
        if snapshot.host.onBattery || snapshot.host.lowPowerMode {
            hints.append("battery")
        }
        switch snapshot.host.thermalState {
        case .serious, .critical:
            hints.append("thermal-pressure")
        case .fair:
            hints.append("thermal")
        case .nominal:
            break
        }
        return hints.isEmpty ? "normal" : hints.joined(separator: ",")
    }

    private static func changedPersistenceItemIds(
        before oldItems: [PersistenceItemModel],
        after newItems: [PersistenceItemModel]
    ) -> Set<String> {
        var oldById: [String: String] = [:]
        for item in oldItems {
            oldById[item.id] = persistenceItemFingerprint(item)
        }
        return Set(
            newItems.compactMap { item in
                let fingerprint = persistenceItemFingerprint(item)
                return oldById[item.id].map { $0 == fingerprint ? nil : item.id } ?? item.id
            }
        )
    }

    private static func persistenceItemFingerprint(_ item: PersistenceItemModel) -> String {
        var parts: [String] = []
        parts.append(item.kind)
        parts.append(item.path)
        parts.append(item.program ?? "")
        parts.append(item.disabled.map(String.init) ?? "")
        parts.append(item.sourceModifiedAtMillis.map(String.init) ?? "")
        parts.append(item.sourceSizeBytes.map(String.init) ?? "")
        parts.append(item.programExists.map(String.init) ?? "")
        parts.append(item.programModifiedAtMillis.map(String.init) ?? "")
        parts.append(item.programSizeBytes.map(String.init) ?? "")
        parts.append(item.signature?.classification ?? "")
        return parts.joined(separator: "|")
    }

    private nonisolated static func nativeProcessStart(_ pid: UInt32) -> UInt64? {
        guard let value = Int32(exactly: pid), value > 0 else { return nil }
        return WindowServerResponsivenessProbe.startTimeMicros(pid: value)
    }

    private func rejectProcessReport(_ pid: UInt32, kind: EntityAnalysisKind) {
        let start = processReportStarts[pid] ?? .absent
        retireProcessReports(pid)
        processReportStarts[pid] = start
        let key = entityAnalysisKey(processAnalysisKey(pid), kind: kind)
        entityAnalysisErrorMessages[key] = "Could not verify the process start time. Refresh the process list and try again."
    }

    private func beginProcessReport(
        _ pid: UInt32, kind: EntityAnalysisKind, nativeMicros: UInt64?
    ) -> ProcessReportIdentity? {
        let start = processReportStarts[pid] ?? .absent
        guard let identity = ProcessReportIdentity(start: start, nativeMicros: nativeMicros) else {
            rejectProcessReport(pid, kind: kind)
            return nil
        }
        if let previous = processReportIdentities[pid], previous != identity {
            retireProcessReports(pid, keeping: kind)
            processReportStarts[pid] = start
        }
        processReportIdentities[pid] = identity
        return identity
    }

    private func runProcessReport(
        pid: UInt32,
        kind: EntityAnalysisKind,
        fallback: String,
        operation: @escaping @MainActor () async -> JsonQueryResult?,
        publish: @escaping @MainActor (AppState, JsonQueryResult, ProcessReportIdentity) -> Bool
    ) {
        if processReportStarts[pid] == nil {
            processReportStarts[pid] = processStarts(in: snapshot, for: [pid])[pid] ?? .absent
        }
        let probe = processIdentityWorker
        let key = entityAnalysisKey(processAnalysisKey(pid), kind: kind)
        setEntityAnalysisLoading(processAnalysisKey(pid), kind: kind, isLoading: true)
        bridgeRequests.replace(.analysis(key)) { [weak self] in
            guard let before = await probe.read({ Self.nativeProcessStart(pid) }), !Task.isCancelled,
                  let identity = self?.beginProcessReport(pid, kind: kind, nativeMicros: before),
                  let result = await operation(), !Task.isCancelled,
                  let after = await probe.read({ Self.nativeProcessStart(pid) }), !Task.isCancelled,
                  let self, self.processReportIdentities[pid] == identity else { return }

            guard identity.matches(start: self.processReportStarts[pid] ?? .absent, nativeMicros: after),
                  publish(self, result, identity) else {
                self.rejectProcessReport(pid, kind: kind)
                return
            }
            self.finishEntityAnalysis(self.processAnalysisKey(pid), kind: kind, result: result, fallback: fallback)
        }
    }

    func runProcessInspection(pid: UInt32) {
        let worker = inspectionWorker
        let bridge = self.bridge
        runProcessReport(
            pid: pid, kind: .processInspect, fallback: "Process inspection could not be collected.",
            operation: {
                await worker.read({ bridge.processInspectJSON(pid: pid) })
            }
        ) { state, result, identity in
            let report = state.decodeJsonQueryResult(result, as: ProcessInspectionReportModel.self)
            if let report, !identity.accepts(report.pid, for: pid, startMillis: report.startTimeMillis) {
                return false
            }
            state.processInspections[pid] = report
            return true
        }
    }

    func runProcessOpenResources(pid: UInt32, limit: UInt32 = 80) {
        let worker = inspectionWorker
        let bridge = self.bridge
        runProcessReport(
            pid: pid, kind: .processResources, fallback: "Open files and sockets could not be collected.",
            operation: {
                await worker.read({ bridge.processOpenResourcesJSON(pid: pid, limit: limit) })
            }
        ) { state, result, identity in
            let report = state.decodeJsonQueryResult(result, as: ProcessOpenResourcesReportModel.self)
            if let report, !identity.accepts(report.pid, for: pid) { return false }
            state.processOpenResources[pid] = report
            return true
        }
    }

    /// Target of a reverse resource-holder lookup.
    enum ResourceHolderQuery: Sendable {
        case port(UInt32)
        case file(String)
    }

    /// Reverse pivot: list every process holding a given file or port, via lsof.
    /// A successful lookup that finds nothing decodes to an empty holder list
    /// (not an error); only a malformed/failed query sets resourceHoldersError.
    func runResourceHolders(_ query: ResourceHolderQuery) {
        let worker = inspectionWorker
        let bridge = self.bridge
        resourceHoldersIsLoading = true
        resourceHoldersError = nil
        bridgeRequests.replace(.holders) { [weak self] in
            guard let result = await worker.read({
                switch query {
                case let .port(port):
                    return bridge.resourceHoldersByPortJSON(port: port)
                case let .file(path):
                    return bridge.resourceHoldersByFileJSON(path: path)
                }
            }), !Task.isCancelled else { return }
            guard let self else { return }
            self.resourceHolders = self.decodeJsonQueryResult(
                result,
                as: ResourceHoldersReportModel.self
            )
            self.resourceHoldersIsLoading = false
            if self.resourceHolders == nil {
                self.resourceHoldersError =
                    result.errorMessage ?? "Could not look up resource holders."
            }
        }
    }

    func runProcessSample(pid: UInt32, durationSeconds: UInt32 = 3, topStacks: UInt32 = 6) {
        let worker = samplingWorker
        let bridge = self.bridge
        runProcessReport(
            pid: pid, kind: .processSample, fallback: "Process sample could not be collected.",
            operation: {
                await worker.read({
                    bridge.processSampleJSON(pid: pid, durationSeconds: durationSeconds, topStacks: topStacks)
                })
            }
        ) { state, result, identity in
            let report = state.decodeJsonQueryResult(result, as: ProcessSampleReportModel.self)
            if let report, !identity.accepts(report.pid, for: pid) { return false }
            state.processSamples[pid] = report
            return true
        }
    }

    func runProcessAction(
        pid targetPid: UInt32,
        action: ProcessActionKind,
        reason: String? = nil,
        actionID: String? = nil,
        expectedTargets: [ProcessActionTargetIdentityModel] = [],
        restoreNiceValue: Int? = nil,
        privilegedHelperApproved: Bool = false
    ) {
        processActionController.runProcessAction(
            pid: targetPid,
            action: action,
            reason: reason,
            actionID: actionID,
            expectedTargets: expectedTargets,
            restoreNiceValue: restoreNiceValue,
            privilegedHelperApproved: privilegedHelperApproved,
            onSettled: { [weak self] in self?.scheduleProcessActionSnapshotRefreshPulse() }
        )
    }

    func runVerifiedProcessAction(
        pid: UInt32,
        action: ProcessActionKind,
        reason: String? = nil,
        actionID: String? = nil,
        privilegedHelperApproved: Bool = false
    ) {
        processActionController.runVerifiedProcessAction(
            pid: pid,
            action: action,
            reason: reason,
            actionID: actionID,
            privilegedHelperApproved: privilegedHelperApproved,
            onSettled: { [weak self] in self?.scheduleProcessActionSnapshotRefreshPulse() }
        )
    }

    private func scheduleProcessActionSnapshotRefreshPulse() {
        processActionRefreshTask?.cancel()
        refresh(force: true)
        processActionRefreshTask = Task { [weak self] in
            let delays: [UInt64] = [350_000_000, 1_200_000_000, 2_500_000_000]
            for delayNanos in delays {
                try? await Task.sleep(nanoseconds: delayNanos)
                guard !Task.isCancelled else { return }
                self?.refresh(force: true)
            }
        }
    }

    func runProcessActionPreview(
        pid: UInt32,
        action: ProcessActionKind,
        reason: String? = nil,
        actionID: String? = nil
    ) {
        processActionController.runProcessActionPreview(
            pid: pid,
            action: action,
            reason: reason,
            actionID: actionID
        )
    }

    func processActionPreview(
        pid: UInt32,
        action: ProcessActionKind,
        matchingActionID: String? = nil
    ) -> ProcessActionReportModel? {
        processActionController.processActionPreview(
            pid: pid,
            action: action,
            matchingActionID: matchingActionID
        )
    }

    func clearProcessActionPreview(
        pid: UInt32,
        action: ProcessActionKind,
        cancelLoading: Bool = false
    ) {
        processActionController.clearProcessActionPreview(
            pid: pid,
            action: action,
            cancelLoading: cancelLoading
        )
    }

    func refreshProcessActionHistory(windowMinutes: UInt32 = 60, limit: UInt32 = 25) {
        processActionController.refreshProcessActionHistory(
            windowMinutes: windowMinutes,
            limit: limit
        )
    }

    public func loadHistory(force: Bool = false) {
        guard historyVisible || force else {
            return
        }
        let now = Date()
        if !force && now.timeIntervalSince(lastHistoryLoadDate) < historyReloadInterval {
            return
        }
        lastHistoryLoadDate = now

        let liveEndMillis = max(
            snapshot.capturedAtMillis,
            UInt64(Date().timeIntervalSince1970 * 1000)
        )
        let endMillis = historyRangeEndOverrideMillis.map { min($0, liveEndMillis) } ?? liveEndMillis
        let rangeMillis = UInt64(historyWindowSeconds * 1000)
        let startMillis = endMillis >= rangeMillis ? endMillis - rangeMillis : 0
        let bridge = self.bridge
        let worker = historyWorker
        let pageLimit = historyInitialPageSize
        let request = historyLoadPhase.refresh()
        historyLoadTask?.cancel()
        historyLoadTask = Task(priority: .utility) { [weak self] in
            let loadStarted = CFAbsoluteTimeGetCurrent()
            guard let summaryResult = await worker.read({
                bridge.historyRangeSummaryResult(startMillis: startMillis, endMillis: endMillis)
            }), !Task.isCancelled else { return }
            let summary = summaryResult.summary
            let pageResult: HistoryPageLoadResult
            let pageDecodeDurationMillis: Double
            if summaryResult.errorMessage == nil, let summary, summary.rangeCount > 0 {
                let pageLoadStarted = CFAbsoluteTimeGetCurrent()
                guard let page = await worker.read({
                    bridge.loadHistoryPageResult(
                        startMillis: startMillis,
                        endMillis: endMillis,
                        beforeMillisExclusive: nil,
                        limit: pageLimit
                    )
                }), !Task.isCancelled else { return }
                pageResult = page
                pageDecodeDurationMillis = (CFAbsoluteTimeGetCurrent() - pageLoadStarted) * 1000.0
            } else {
                pageResult = HistoryPageLoadResult(snapshots: [], errorMessage: nil)
                pageDecodeDurationMillis = 0
            }
            guard let snapshots = await worker.read({
                pageResult.snapshots.sorted { $0.capturedAtMillis < $1.capturedAtMillis }
            }), !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.historyLoadPhase.owns(request) else { return }
                let durationMillis = (CFAbsoluteTimeGetCurrent() - loadStarted) * 1000.0
                let entityCount = snapshots.reduce(into: 0) { count, sample in
                    count += sample.entities.count
                }
                self.historyRangeStartMillis = startMillis
                self.historyRangeEndMillis = endMillis
                self.historyRangeSummary = summary
                self.historyStoreSummary = summary
                self.historySnapshots = snapshots
                self.historyLastLoadDurationMillis = durationMillis
                self.historyUiDiagnostics = HistoryUiDiagnosticsSummary(
                    updatedAt: Date(),
                    pageDecodeDurationMillis: pageDecodeDurationMillis,
                    snapshotCount: snapshots.count,
                    entityCount: entityCount,
                    derivedSummaryBuildDurationMillis: self.historyUiDiagnostics.derivedSummaryBuildDurationMillis,
                    recurringEntityCount: self.historyUiDiagnostics.recurringEntityCount,
                    changeSummaryCount: self.historyUiDiagnostics.changeSummaryCount
                )
                self.historyHasMore = UInt64(snapshots.count) < (summary?.rangeCount ?? 0)
                let loadError = self.historyLoadErrorMessage(
                    summaryError: summaryResult.errorMessage,
                    pageError: pageResult.errorMessage,
                    rangeSummary: summary,
                    loadedCount: snapshots.count
                )
                self.resetHistoryComparisonIfNeeded()
                self.refreshHistorySnapshotDiff()
                let status = self.historyStatusMessage(
                    summary: summary,
                    loadedCount: snapshots.count,
                    durationMillis: durationMillis,
                    maintenance: nil,
                    isLoadMore: false
                )
                self.historyLoadPhase.finish(request, status: status, error: loadError)
                self.historyLoadTask = nil
                self.recordLocalDiagnosticsEvent(
                    level: .info,
                    subsystem: .persistence,
                    eventType: "history-ui-load-completed",
                    message: "Loaded persisted history into the History view.",
                    fields: [
                        DiagnosticsField(key: "duration_millis", value: String(format: "%.1f", durationMillis)),
                        DiagnosticsField(key: "page_decode_millis", value: String(format: "%.1f", pageDecodeDurationMillis)),
                        DiagnosticsField(key: "loaded_count", value: String(snapshots.count)),
                        DiagnosticsField(key: "entity_count", value: String(entityCount)),
                        DiagnosticsField(key: "range_count", value: String(summary?.rangeCount ?? 0)),
                        DiagnosticsField(key: "store_bytes", value: String(summary?.storeBytes ?? 0)),
                        DiagnosticsField(key: "wal_bytes", value: String(summary?.walBytes ?? 0)),
                    ]
                )
            }
        }
    }

    public func loadMoreHistory() {
        guard historyVisible,
              historyHasMore,
              let oldestMillis = historySnapshots.first?.capturedAtMillis,
              case let .success(request) = historyLoadPhase.older()
        else {
            return
        }
        let startMillis = historyRangeStartMillis
        let endMillis = historyRangeEndMillis
        let bridge = self.bridge
        let worker = historyWorker
        let pageLimit = historyLoadMorePageSize
        let previous = historySnapshots
        historyLoadTask?.cancel()
        historyLoadTask = Task(priority: .utility) { [weak self] in
            let pageLoadStarted = CFAbsoluteTimeGetCurrent()
            let loadStarted = CFAbsoluteTimeGetCurrent()
            guard let pageResult = await worker.read({
                bridge.loadHistoryPageResult(
                    startMillis: startMillis,
                    endMillis: endMillis,
                    beforeMillisExclusive: oldestMillis,
                    limit: pageLimit
                )
            }), !Task.isCancelled else { return }
            let pageDecodeDurationMillis = (CFAbsoluteTimeGetCurrent() - pageLoadStarted) * 1000.0
            let olderSnapshots = pageResult.snapshots
            guard let (combined, addedCount) = await worker.read({
                guard pageResult.errorMessage == nil else { return (previous, 0) }
                let existing = Set(previous.map(\.sequence))
                let uniqueOlder = olderSnapshots.filter { !existing.contains($0.sequence) }
                let ordered = (uniqueOlder + previous).sorted { $0.capturedAtMillis < $1.capturedAtMillis }
                return (ordered, uniqueOlder.count)
            }), !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.historyLoadPhase.owns(request) else { return }
                let durationMillis = (CFAbsoluteTimeGetCurrent() - loadStarted) * 1000.0
                if let errorMessage = pageResult.errorMessage {
                    self.historyLoadPhase.finish(
                        request,
                        status: "Older persisted samples could not be loaded.",
                        error: "Failed to load older persisted samples: \(errorMessage)"
                    )
                    self.historyLoadTask = nil
                    return
                }
                self.historySnapshots = combined
                self.historyLastLoadDurationMillis = durationMillis
                let entityCount = self.historySnapshots.reduce(into: 0) { count, sample in
                    count += sample.entities.count
                }
                self.historyUiDiagnostics = HistoryUiDiagnosticsSummary(
                    updatedAt: Date(),
                    pageDecodeDurationMillis: pageDecodeDurationMillis,
                    snapshotCount: self.historySnapshots.count,
                    entityCount: entityCount,
                    derivedSummaryBuildDurationMillis: self.historyUiDiagnostics.derivedSummaryBuildDurationMillis,
                    recurringEntityCount: self.historyUiDiagnostics.recurringEntityCount,
                    changeSummaryCount: self.historyUiDiagnostics.changeSummaryCount
                )
                let rangeCount = self.historyRangeSummary?.rangeCount ?? 0
                let appendedUniqueSamples = addedCount > 0
                self.historyHasMore = UInt64(self.historySnapshots.count) < rangeCount
                    && appendedUniqueSamples
                self.resetHistoryComparisonIfNeeded()
                self.refreshHistorySnapshotDiff()
                self.recordLocalDiagnosticsEvent(
                    level: .info,
                    subsystem: .persistence,
                    eventType: "history-ui-load-more-completed",
                    message: "Appended older persisted history samples into the History view.",
                    fields: [
                        DiagnosticsField(key: "duration_millis", value: String(format: "%.1f", durationMillis)),
                        DiagnosticsField(key: "page_decode_millis", value: String(format: "%.1f", pageDecodeDurationMillis)),
                        DiagnosticsField(key: "loaded_count", value: String(self.historySnapshots.count)),
                        DiagnosticsField(key: "entity_count", value: String(entityCount)),
                        DiagnosticsField(key: "added_count", value: String(addedCount)),
                    ]
                )
                let status: String?
                if olderSnapshots.isEmpty {
                    status = "Reached the beginning of readable persisted history for this range."
                } else if !appendedUniqueSamples {
                    status = "No additional unique persisted samples were returned for this range."
                } else {
                    status = self.historyStatusMessage(
                        summary: self.historyRangeSummary,
                        loadedCount: self.historySnapshots.count,
                        durationMillis: durationMillis,
                        maintenance: nil,
                        isLoadMore: true
                    )
                }
                self.historyLoadPhase.finish(request, status: status)
                self.historyLoadTask = nil
            }
        }
    }

    public func setHistoryComparison(beforeMillis: UInt64?, afterMillis: UInt64?) {
        historyCompareBeforeMillis = beforeMillis
        historyCompareAfterMillis = afterMillis
        refreshHistorySnapshotDiff()
    }

    private func resetHistoryComparisonIfNeeded() {
        let available = Set(historySnapshots.map(\.capturedAtMillis))
        if historyCompareBeforeMillis == nil || !available.contains(historyCompareBeforeMillis ?? 0) {
            historyCompareBeforeMillis = historySnapshots.first?.capturedAtMillis
        }
        if historyCompareAfterMillis == nil || !available.contains(historyCompareAfterMillis ?? 0) {
            historyCompareAfterMillis = historySnapshots.last?.capturedAtMillis
        }
        if let before = historyCompareBeforeMillis,
           let after = historyCompareAfterMillis,
           before > after
        {
            historyCompareBeforeMillis = after
            historyCompareAfterMillis = before
        }
    }

    private func refreshHistorySnapshotDiff(limit: UInt32 = 12) {
        historyDiffTask?.cancel()
        historyDiffTask = nil
        guard let beforeMillis = historyCompareBeforeMillis,
              let afterMillis = historyCompareAfterMillis,
              beforeMillis != afterMillis
        else {
            historySnapshotDiffIsLoading = false
            historySnapshotDiff = nil
            historySnapshotDiffError = historySnapshots.count >= 2
                ? "Select two different persisted samples to compare."
                : nil
            return
        }

        let normalizedBefore = min(beforeMillis, afterMillis)
        let normalizedAfter = max(beforeMillis, afterMillis)
        let worker = historyWorker
        let bridge = self.bridge
        historySnapshotDiffIsLoading = true
        historySnapshotDiffError = nil
        historyDiffTask = Task(priority: .utility) { [weak self] in
            guard let result = await worker.read({
                bridge.diffSnapshotsJSON(
                    beforeMillis: normalizedBefore,
                    afterMillis: normalizedAfter,
                    entityIds: [],
                    limit: limit
                )
                guard !Task.isCancelled else { return }
            }), !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                let currentBefore = self.historyCompareBeforeMillis.map { min($0, self.historyCompareAfterMillis ?? $0) }
                let currentAfter = self.historyCompareAfterMillis.map { max($0, self.historyCompareBeforeMillis ?? $0) }
                guard currentBefore == normalizedBefore, currentAfter == normalizedAfter else {
                    return
                }
                self.historySnapshotDiff = self.decodeJsonQueryResult(result, as: SnapshotDiffReportModel.self)
                self.historySnapshotDiffError = self.jsonQueryErrorMessage(
                    result,
                    fallback: self.historySnapshots.count >= 2 ? "Persisted diff analysis could not be prepared." : nil
                )
                self.historySnapshotDiffIsLoading = false
            }
        }
    }

    public func loadDiagnostics(force: Bool = false, limit: UInt32 = 500) {
        loadDiagnosticsQuery(
            DiagnosticsQuery(
                limit: limit,
                minimumLevel: nil,
                subsystem: nil,
                search: nil,
                sinceMillis: nil,
                includePersisted: false
            ),
            force: force
        )
    }

    public func loadDiagnosticsQuery(_ query: DiagnosticsQuery, force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastDiagnosticsLoadDate) < diagnosticsReloadInterval {
            return
        }
        lastDiagnosticsLoadDate = now
        let bridge = self.bridge
        let boundedQuery = cappedDiagnosticsQuery(query)
        let shouldAnalyzeSessionLogs = force || now.timeIntervalSince(lastSessionLogAnalysisDate) >= sessionLogAnalysisInterval
        if shouldAnalyzeSessionLogs {
            lastSessionLogAnalysisDate = now
        }
        let healthWindowStartMillis = UInt64(
            max(
                0,
                Int64(now.timeIntervalSince1970 * 1000) - Int64(diagnosticsHealthWindowSeconds * 1000)
            )
        )
        let healthQuery = DiagnosticsQuery(
            limit: 500,
            minimumLevel: .warn,
            subsystem: nil,
            search: nil,
            sinceMillis: healthWindowStartMillis,
            includePersisted: false
        )
        diagnosticsLoadTask?.cancel()
        diagnosticsLoadTask = Task(priority: .utility) { [weak self] in
            guard let (snapshot, sessionLogSummary) = await DiagnosticsReads.load(
                bridge: {
                    let events = bridge.queryDiagnostics(boundedQuery)
                    let overview = bridge.diagnosticsOverview()
                    let lag = bridge.latestRuntimeLagMetrics()
                    let window = bridge.queryDiagnostics(healthQuery)
                    return (events, overview, lag, window)
                },
                logs: {
                    shouldAnalyzeSessionLogs ? Result { try SessionLogAnalyzer.analyzeCurrentProcess(lastMinutes: 6) } : nil
                }
            ) else { return }
            let (events, overview, runtimeLagMetrics, healthWindowEvents) = snapshot
            await MainActor.run {
                guard !Task.isCancelled, let self else { return }
                self.diagnosticsLoadTask = nil
                self.diagnosticsEvents = Array(events.prefix(Int(self.diagnosticsMaxRetainedEvents)))
                self.diagnosticsRecentWarningCount = healthWindowEvents.filter { $0.level == .warn }.count
                self.diagnosticsRecentErrorCount = healthWindowEvents.filter { $0.level == .error }.count
                self.diagnosticsOverview = overview
                self.runtimeLagMetrics = runtimeLagMetrics
                self.lastDiagnosticsQueryDate = Date()
                self.diagnosticsLoadError = nil
                if let sessionLogSummary {
                    self.applySessionLogSummary(sessionLogSummary)
                    switch sessionLogSummary {
                    case let .success(summary):
                        self.sessionLogSummary = summary
                        self.sessionLogAnalysisError = nil
                        self.lastSessionLogAnalysisCompletedDate = Date()
                    case let .failure(error):
                        self.sessionLogAnalysisError = error.localizedDescription
                        self.diagnosticsLoadError = "Unified log analysis failed: \(error.localizedDescription)"
                    }
                }
                self.flushSuppressedAnomalySummaryIfNeeded()
            }
        }
    }

    private func cappedDiagnosticsQuery(_ query: DiagnosticsQuery) -> DiagnosticsQuery {
        DiagnosticsQuery(
            limit: min(query.limit, diagnosticsMaxRetainedEvents),
            minimumLevel: query.minimumLevel,
            subsystem: query.subsystem,
            search: query.search,
            sinceMillis: query.sinceMillis,
            includePersisted: query.includePersisted
        )
    }

    private func updateLagMonitoringState() {
        let shouldMonitorLag = diagnosticsVisible || telemetryEnabled
        guard shouldMonitorLag != lagMonitoringActive else {
            return
        }
        lagMonitoringActive = shouldMonitorLag
        if shouldMonitorLag {
            lagMonitor.start()
        } else {
            lagMonitor.stop()
        }
    }

    private func historyStatusMessage(
        summary: HistoryRangeSummary?,
        loadedCount: Int,
        durationMillis: Double,
        maintenance: HistoryMaintenanceReport?,
        isLoadMore: Bool
    ) -> String {
        let total = summary?.rangeCount ?? 0
        let base = total > 0
            ? "Loaded \(loadedCount) of \(total) persisted samples in \(String(format: "%.0f", durationMillis)) ms."
            : "History checked in \(String(format: "%.0f", durationMillis)) ms."
        if let maintenance, maintenance.prunedRows > 0 {
            if let aggressiveReason = maintenance.aggressiveReason, !aggressiveReason.isEmpty {
                return "\(base) Retention trimmed \(maintenance.prunedRows) rows (\(aggressiveReason))."
            }
            return "\(base) Retention trimmed \(maintenance.prunedRows) rows."
        }
        if maintenance?.vacuumed == true {
            return "\(base) Store was compacted."
        }
        if maintenance?.checkpointed == true {
            return "\(base) Store checkpointed before loading."
        }
        if isLoadMore {
            return "\(base) Older samples appended."
        }
        return base
    }

    private func historyLoadErrorMessage(
        summaryError: String?,
        pageError: String?,
        rangeSummary: HistoryRangeSummary?,
        loadedCount: Int
    ) -> String? {
        if let summaryError, !summaryError.isEmpty {
            return "Failed to summarize persisted history: \(summaryError)"
        }
        if let pageError, !pageError.isEmpty {
            return "Failed to load persisted history: \(pageError)"
        }
        guard loadedCount == 0 else {
            return nil
        }
        if rangeSummary?.rangeCount == 0 {
            return "No persisted history in the selected range yet."
        }
        if rangeSummary != nil {
            return "Persisted history exists in this range, but no readable snapshots were returned."
        }
        return "Persisted history is unavailable for the selected range."
    }

    private func observeWorkspaceActivation() {
        workspaceActivationTask.replace(Task { [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.didActivateApplicationNotification
            ) {
                guard !Task.isCancelled, let self else { break }
                self.publishFrontmostState(force: true)
                self.refresh()
            }
        })
    }

    /// Tracks whether any Aetower window is on screen so the refresh loop only
    /// throttles when nothing is visible. Keyed on window occlusion, NOT app
    /// activation: an unfocused window is still visible and its rings must keep
    /// updating. `NSWindow` posts occlusion changes on `NotificationCenter
    /// .default`; we also re-evaluate on app-activation and miniaturize, which
    /// do not always emit an occlusion change.
    private func observeAppActivation() {
        updateWindowsVisible()
        appResignedActiveTask.replace(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: NSWindow.didChangeOcclusionStateNotification
            ) {
                guard !Task.isCancelled, let self else { break }
                self.updateWindowsVisible()
            }
        })
        appBecameActiveTask.replace(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didBecomeActiveNotification
            ) {
                guard !Task.isCancelled, let self else { break }
                self.updateWindowsVisible(forceRefreshOnAppear: true)
            }
        })
    }

    /// A window counts as visible when AppKit reports it on screen (occlusion
    /// `.visible`). This stays true for a visible-but-unfocused window and only
    /// drops when every window is minimized, fully covered, hidden, or on
    /// another Space. Erring toward "visible" is deliberate: over-updating a
    /// barely-visible window is cheap; under-updating a visible one is the bug.
    private func updateWindowsVisible(forceRefreshOnAppear: Bool = false) {
        let visible = NSApplication.shared.windows.contains {
            $0.isVisible && $0.occlusionState.contains(.visible)
        }
        let becameVisible = visible && !windowsVisible
        windowsVisible = visible
        if visible && (becameVisible || forceRefreshOnAppear) {
            // Pull immediately so a returning window shows fresh data rather
            // than whatever was last sampled on the slow off-screen cadence.
            publishFrontmostState(force: true)
            refresh(force: true)
        }
    }

    private func publishFrontmostState(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastFrontmostProbeDate) < frontmostProbeInterval {
            return
        }
        lastFrontmostProbeDate = now

        guard let observation = permissionCoordinator.currentFrontmostAppObservation(includeWindowTitle: false) else {
            if lastPublishedFrontmostSignature != nil {
                bridge.clearFrontmostAppState()
                applyLocalFrontmostState(appName: nil, windowTitle: nil)
                lastPublishedFrontmostBaseSignature = nil
                lastPublishedFrontmostSignature = nil
                lastPublishedFrontmostAppName = nil
                lastPublishedWindowTitle = nil
            }
            return
        }

        let baseSignature = [
            observation.appName,
            observation.bundleId ?? "",
            observation.executablePath ?? ""
        ].joined(separator: "\u{1f}")

        let shouldProbeWindowTitle =
            force
            || baseSignature != lastPublishedFrontmostBaseSignature
            || now.timeIntervalSince(lastWindowTitleProbeDate) >= windowTitleProbeInterval

        // Publish immediately with the last-known title (nil when the app
        // changed) so the base state never waits on AX. The title probe is
        // synchronous IPC that can stall on an unresponsive target, so it
        // runs off the main actor and re-publishes when it lands.
        let staleTitle = baseSignature == lastPublishedFrontmostBaseSignature
            ? lastPublishedWindowTitle
            : nil
        publishFrontmost(
            observation: observation,
            baseSignature: baseSignature,
            windowTitle: staleTitle
        )

        guard shouldProbeWindowTitle else { return }
        lastWindowTitleProbeDate = now
        guard permissionCoordinator.canReadFocusedWindowTitle(bundleId: observation.bundleId)
        else {
            publishFrontmost(observation: observation, baseSignature: baseSignature, windowTitle: nil)
            return
        }
        let pid = observation.processIdentifier
        frontmostTitleProbeTask?.cancel()
        frontmostTitleProbeTask = Task.detached(priority: .utility) { [weak self] in
            let title = PermissionCoordinator.probeFocusedWindowTitle(processIdentifier: pid)
            if Task.isCancelled { return }
            await self?.finishFrontmostTitleProbe(
                observation: observation,
                baseSignature: baseSignature,
                windowTitle: title
            )
        }
    }

    public func refreshBrowserTabAutomation(force: Bool = false) {
        guard browserTabAutomationEnabled || force else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastBrowserTabAutomationProbeDate) < browserTabAutomationProbeInterval {
            return
        }
        if let task = browserTabAutomationTask, !task.isCancelled {
            if !force { return }
            task.cancel()
        }

        lastBrowserTabAutomationProbeDate = now
        browserTabAutomationTask = Task.detached(priority: .utility) { [weak self] in
            let result: Result<BrowserAutomationCollectionSummary, Error>
            do {
                result = .success(try BrowserTabAutomation.collectCurrentChromeTabs())
            } catch {
                result = .failure(error)
            }
            await self?.finishBrowserTabAutomationRefresh(result)
        }
    }

    @MainActor
    private func finishBrowserTabAutomationRefresh(
        _ result: Result<BrowserAutomationCollectionSummary, Error>
    ) {
        guard !Task.isCancelled else { return }
        browserTabAutomationTask = nil
        guard browserTabAutomationEnabled else {
            bridge.updateBrowserTabContext([])
            return
        }

        switch result {
        case .success(let summary):
            browserTabAutomationSummary = summary
            browserTabAutomationError = summary.errorMessage
            let signature = browserTabAutomationSignature(summary)
            if signature != lastPublishedBrowserTabAutomationSignature {
                bridge.updateBrowserTabContext(browserTabContexts(for: summary))
                lastPublishedBrowserTabAutomationSignature = signature
            }
            let capabilityState = summary.errorMessage
                .map(browserTabAutomationCapabilityState(for:)) ?? .granted
            bridge.setCapability(
                .appleAutomation,
                state: capabilityState,
                detail: browserTabAutomationCapabilityDetail(summary)
            )
        case .failure(let error):
            let message = error.localizedDescription
            browserTabAutomationError = message
            browserTabAutomationSummary = nil
            lastPublishedBrowserTabAutomationSignature = nil
            bridge.updateBrowserTabContext([])
            bridge.setCapability(
                .appleAutomation,
                state: browserTabAutomationCapabilityState(for: message),
                detail: message
            )
        }
    }

    private func browserTabContexts(
        for summary: BrowserAutomationCollectionSummary
    ) -> [BrowserTabContextSnapshot] {
        summary.tabs.map { tab in
            BrowserTabContextSnapshot(
                browserBundleId: tab.browserBundleID,
                browserName: tab.browserName,
                title: tab.title,
                url: tab.url,
                windowIndex: tab.windowIndex,
                tabIndex: tab.tabIndex,
                active: tab.active,
                source: tab.source,
                capturedAtMillis: summary.capturedAtMillis,
                confidence: .medium
            )
        }
    }

    private func browserTabAutomationSignature(_ summary: BrowserAutomationCollectionSummary) -> String {
        let tabSignature = summary.tabs.map {
            [
                $0.browserBundleID,
                $0.browserName,
                String($0.windowIndex),
                String($0.tabIndex),
                $0.active ? "active" : "background",
                $0.title,
                $0.url,
            ].joined(separator: "\u{1f}")
        }.joined(separator: "\u{1e}")
        return [
            summary.running ? "running" : "stopped",
            summary.errorMessage ?? "",
            tabSignature,
        ].joined(separator: "\u{1d}")
    }

    private func browserTabAutomationCapabilityDetail(
        _ summary: BrowserAutomationCollectionSummary
    ) -> String {
        if let error = summary.errorMessage, !error.isEmpty {
            return "Aetower reached Chrome, but some tab metadata could not be read: \(error)"
        }
        guard summary.running else {
            return "Current Chrome tab discovery is enabled. Google Chrome is not running."
        }
        let tabLabel = summary.tabCount == 1 ? "tab" : "tabs"
        return "Aetower can read \(summary.tabCount) real Chrome \(tabLabel) via Apple Automation."
    }

    private func browserTabAutomationCapabilityState(for message: String) -> CapabilityState {
        let normalized = message.lowercased()
        if normalized.contains("not granted")
            || normalized.contains("not authorized")
            || normalized.contains("not permitted")
        {
            return .denied
        }
        return .requested
    }

    private func finishFrontmostTitleProbe(
        observation: FrontmostAppObservation,
        baseSignature: String,
        windowTitle: String?
    ) {
        guard !Task.isCancelled else { return }
        frontmostTitleProbeTask = nil
        // Out-of-order guard: drop the result if the frontmost app moved on
        // while the probe ran off-main.
        guard baseSignature == lastPublishedFrontmostBaseSignature else { return }
        publishFrontmost(
            observation: observation,
            baseSignature: baseSignature,
            windowTitle: windowTitle
        )
    }

    private func publishFrontmost(
        observation: FrontmostAppObservation,
        baseSignature: String,
        windowTitle: String?
    ) {
        let signature = [
            baseSignature,
            windowTitle ?? ""
        ].joined(separator: "\u{1f}")

        guard signature != lastPublishedFrontmostSignature else {
            return
        }

        bridge.updateFrontmostAppState(
            appName: observation.appName,
            bundleId: observation.bundleId,
            executablePath: observation.executablePath,
            windowTitle: windowTitle
        )
        applyLocalFrontmostState(appName: observation.appName, windowTitle: windowTitle)
        lastPublishedFrontmostBaseSignature = baseSignature
        lastPublishedFrontmostSignature = signature
        lastPublishedFrontmostAppName = observation.appName
        lastPublishedWindowTitle = windowTitle
    }

    /// Publish the per-slice projections of a freshly-applied snapshot. Hot
    /// slices are material-signature gated before this method is called, while
    /// rare/page-specific slices are equality-gated here to prune invalidation
    /// for views that do not need every process-row wobble.
    @discardableResult
    func publishSnapshotSlices(
        _ snapshot: SystemSnapshot,
        publishHotSlices: Bool = true,
        forceHotPublication: Bool = false
    ) -> Bool {
        pruneProcessReports(snapshot: snapshot)
        let didPublishHotSlices = publishHotSlices
            && shouldPublishHotSlices(snapshot, force: forceHotPublication)
        if didPublishHotSlices {
            hostState = snapshot.host
            hostTrendState = snapshot.hostTrend
            entitiesState = snapshot.entities
            snapshotSequence = snapshot.sequence
            snapshotCapturedAtMillis = snapshot.capturedAtMillis
        }
        let sensorPayload = SensorDashboardPayload(snapshot: snapshot)
        if sensorDashboardPayload != sensorPayload {
            sensorDashboardPayload = sensorPayload
        }
        if timelineState != snapshot.timeline {
            timelineState = snapshot.timeline
            timelineGeneration &+= 1
        }
        if capabilitiesState != snapshot.capabilities {
            capabilitiesState = snapshot.capabilities
        }
        let agentContext = AgentContextSlice(
            chau7Sessions: snapshot.chau7Sessions,
            aiRepoSummaries: snapshot.aiRepoSummaries,
            resourceCostRollups: snapshot.resourceCostRollups
        )
        if agentContextState != agentContext {
            agentContextState = agentContext
        }
        let repositoryRuntimeContext = RepositoryRuntimeContextSlice(
            chau7Sessions: snapshot.chau7Sessions,
            entities: snapshot.entities.compactMap(RepositoryRuntimeEntityContext.init(entity:)),
            aiRepoSummaries: snapshot.aiRepoSummaries,
            resourceCostRollups: snapshot.resourceCostRollups
        )
        if repositoryRuntimeContextState != repositoryRuntimeContext {
            repositoryRuntimeContextState = repositoryRuntimeContext
            repositoryRuntimeContextGeneration &+= 1
        }
        if thermalForecastState != snapshot.thermalForecast {
            thermalForecastState = snapshot.thermalForecast
        }
        return didPublishHotSlices
    }

    private func shouldPublishHotSlices(_ snapshot: SystemSnapshot, force: Bool) -> Bool {
        let signature = SnapshotHotSliceSignature(snapshot: snapshot)
        defer { lastPublishedHotSliceSignature = signature }
        guard !force, let previous = lastPublishedHotSliceSignature else {
            return true
        }
        return previous != signature
    }

    private func applyLocalFrontmostState(appName: String?, windowTitle: String?) {
        // In-place snapshot mutation invalidates every snapshot reader; skip
        // the write when nothing changed.
        guard snapshot.host.frontmostAppName != appName
            || snapshot.host.frontmostWindowTitle != windowTitle
        else { return }
        snapshot.host.frontmostAppName = appName
        snapshot.host.frontmostWindowTitle = windowTitle
        hostState.frontmostAppName = appName
        hostState.frontmostWindowTitle = windowTitle
    }

    private func diffAnomalyStates(snapshot: SystemSnapshot) {
        var newStates: [String: Bool] = [:]
        for entity in snapshot.entities {
            let notificationKey = anomalyNotificationKey(for: entity)
            newStates[notificationKey] = entity.anomalyDetected
            let wasAnomaly = previousAnomalyStates[notificationKey] ?? false
            if entity.anomalyDetected && !wasAnomaly {
                fireAnomalyNotification(for: entity)
            }
        }
        previousAnomalyStates = newStates
    }

    private func fireAnomalyNotification(for entity: EntitySnapshot) {
        let notificationKey = anomalyNotificationKey(for: entity)
        guard notificationsEnabled else {
            suppressedAnomalyNotificationCount += 1
            suppressedAnomalyEntityKeys.insert(notificationKey)
            flushSuppressedAnomalySummaryIfNeeded()
            return
        }
        guard entity.friction.totalScore >= Float(frictionNotificationThreshold) else {
            return
        }
        guard Bundle.main.bundleIdentifier != nil else { return }
        let now = Date()
        if let lastFire = lastAnomalyNotificationDates[notificationKey],
           now.timeIntervalSince(lastFire) < anomalyNotificationCooldown {
            recordLocalDiagnosticsEvent(
                level: .info,
                subsystem: .ui,
                eventType: "anomaly-notification-suppressed",
                message: "Suppressed a repeated anomaly notification within the cooldown window.",
                entityId: entity.entityId,
                fields: [
                    DiagnosticsField(key: "notification_key", value: notificationKey),
                    DiagnosticsField(key: "cooldown_seconds", value: String(Int(anomalyNotificationCooldown))),
                    DiagnosticsField(key: "friction", value: String(format: "%.1f", entity.friction.totalScore)),
                ]
            )
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "Anomaly Detected"
        content.body = "\(entity.displayName) friction is unusually high (\(String(format: "%.1f", entity.friction.totalScore)))."
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "anomaly-\(notificationKey)",
            content: content,
            trigger: nil
        )
        lastAnomalyNotificationDates[notificationKey] = now
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "anomaly-notification-enqueued",
            message: "Enqueued an anomaly notification.",
            entityId: entity.entityId,
            fields: [
                DiagnosticsField(key: "notification_key", value: notificationKey),
                DiagnosticsField(key: "friction", value: String(format: "%.1f", entity.friction.totalScore)),
                DiagnosticsField(key: "threshold", value: String(format: "%.1f", frictionNotificationThreshold)),
            ]
        )
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            guard let self else { return }
            Task { @MainActor in
                if let error {
                    self.recordLocalDiagnosticsEvent(
                        level: .error,
                        subsystem: .ui,
                        eventType: "anomaly-notification-failed",
                        message: "Failed to enqueue an anomaly notification.",
                        entityId: entity.entityId,
                        fields: [
                            DiagnosticsField(key: "notification_key", value: notificationKey),
                            DiagnosticsField(key: "error", value: error.localizedDescription),
                        ]
                    )
                }
            }
        }
    }

    private func requestNotificationPermissionIfNeeded(trigger: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            let authorizationStatus = settings.authorizationStatus
            Task { @MainActor in
                switch authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    notificationAuthorizationStatus = "authorized"
                    recordLocalDiagnosticsEvent(
                        level: .info,
                        subsystem: .ui,
                        eventType: "notification-permission-ready",
                        message: "Notification permission is already available.",
                        fields: [
                            DiagnosticsField(key: "trigger", value: trigger),
                            DiagnosticsField(key: "status", value: authorizationStatusLabel(authorizationStatus)),
                        ]
                    )
                case .denied:
                    notificationAuthorizationStatus = "denied"
                    recordLocalDiagnosticsEvent(
                        level: .warn,
                        subsystem: .ui,
                        eventType: "notification-permission-denied",
                        message: "Notification permission is denied for this app.",
                        fields: [
                            DiagnosticsField(key: "trigger", value: trigger),
                            DiagnosticsField(key: "status", value: authorizationStatusLabel(authorizationStatus)),
                        ]
                    )
                case .notDetermined:
                    Task { @MainActor in
                        do {
                            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                            self.notificationAuthorizationStatus = granted ? "authorized" : "denied"
                            self.recordLocalDiagnosticsEvent(
                                level: granted ? .info : .warn,
                                subsystem: .ui,
                                eventType: "notification-permission-requested",
                                message: granted
                                    ? "Notification permission granted."
                                    : "Notification permission was not granted.",
                                fields: [
                                    DiagnosticsField(key: "trigger", value: trigger),
                                    DiagnosticsField(key: "granted", value: granted ? "true" : "false"),
                                ]
                            )
                        } catch {
                            self.notificationAuthorizationStatus = "error"
                            self.recordLocalDiagnosticsEvent(
                                level: .warn,
                                subsystem: .ui,
                                eventType: "notification-permission-request-failed",
                                message: "Notification permission request failed.",
                                fields: [
                                    DiagnosticsField(key: "trigger", value: trigger),
                                    DiagnosticsField(key: "error", value: error.localizedDescription),
                                ]
                            )
                        }
                    }
                @unknown default:
                    notificationAuthorizationStatus = "unknown"
                    recordLocalDiagnosticsEvent(
                        level: .warn,
                        subsystem: .ui,
                        eventType: "notification-permission-unknown",
                        message: "Notification permission returned an unknown authorization state.",
                        fields: [
                            DiagnosticsField(key: "trigger", value: trigger),
                        ]
                    )
                }
            }
        }
    }

    private func anomalyNotificationKey(for entity: EntitySnapshot) -> String {
        let normalizedName = entity.displayName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalizedName.isEmpty ? entity.entityId : normalizedName
    }

    private func flushSuppressedAnomalySummaryIfNeeded(force: Bool = false) {
        guard suppressedAnomalyNotificationCount > 0 else {
            return
        }
        let now = Date()
        if !force && now.timeIntervalSince(lastSuppressedAnomalySummaryDate) < suppressedAnomalySummaryInterval {
            return
        }
        if !force && suppressedAnomalyNotificationCount < suppressedAnomalySummaryMinimumCount {
            return
        }
        let entities = suppressedAnomalyEntityKeys.sorted().prefix(5).joined(separator: ", ")
        recordLocalDiagnosticsEvent(
            level: .info,
            subsystem: .ui,
            eventType: "anomaly-notifications-suppressed",
            message: "Suppressed anomaly notifications while notifications are disabled.",
            fields: [
                DiagnosticsField(key: "suppressed_count", value: String(suppressedAnomalyNotificationCount)),
                DiagnosticsField(key: "unique_entity_count", value: String(suppressedAnomalyEntityKeys.count)),
                DiagnosticsField(key: "entities_preview", value: entities),
            ]
        )
        suppressedAnomalyNotificationCount = 0
        suppressedAnomalyEntityKeys.removeAll(keepingCapacity: true)
        lastSuppressedAnomalySummaryDate = now
    }

    private func applySessionLogSummary(_ result: Result<SessionLogSummary, Error>) {
        switch result {
        case let .success(summary):
            guard summary.fingerprint != lastSessionLogFingerprint else {
                return
            }
            lastSessionLogFingerprint = summary.fingerprint
            if summary.notificationLogEntries >= 60 {
                recordLocalDiagnosticsEvent(
                    level: .warn,
                    subsystem: .ui,
                    eventType: "session-log-notification-churn",
                    message: "Session logs show repeated notification scheduling chatter.",
                    fields: [
                        DiagnosticsField(key: "window_minutes", value: String(summary.windowMinutes)),
                        DiagnosticsField(key: "notification_log_entries", value: String(summary.notificationLogEntries)),
                    ]
                )
            }
            if summary.notificationAuthorizationFailures > 0 {
                recordLocalDiagnosticsEvent(
                    level: .warn,
                    subsystem: .ui,
                    eventType: "session-log-notification-permission-failure",
                    message: "Unified logs recorded a notification authorization failure in this session.",
                    fields: [
                        DiagnosticsField(key: "count", value: String(summary.notificationAuthorizationFailures)),
                    ]
                )
            }
            if summary.tccAccessRequests > 4 {
                recordLocalDiagnosticsEvent(
                    level: .info,
                    subsystem: .ui,
                    eventType: "session-log-tcc-churn",
                    message: "Unified logs recorded repeated TCC access requests in this session.",
                    fields: [
                        DiagnosticsField(key: "count", value: String(summary.tccAccessRequests)),
                    ]
                )
            }
            if summary.cursorUiEntries >= 120 {
                recordLocalDiagnosticsEvent(
                    level: .info,
                    subsystem: .ui,
                    eventType: "session-log-cursor-noise",
                    message: "Unified logs recorded heavy TextInputUI cursor noise in this session.",
                    fields: [
                        DiagnosticsField(key: "count", value: String(summary.cursorUiEntries)),
                    ]
                )
            }
            if summary.metalLoadFailures > 0 {
                recordLocalDiagnosticsEvent(
                    level: summary.cursorUiEntries > 0 ? .warn : .error,
                    subsystem: .ui,
                    eventType: "session-log-metal-error",
                    message: summary.cursorUiEntries > 0
                        ? "Unified logs recorded a Metal-side load failure while text-input services were active."
                        : "Unified logs recorded a Metal-side load failure in this session.",
                    fields: [
                        DiagnosticsField(key: "count", value: String(summary.metalLoadFailures)),
                    ]
                )
            }
            if summary.viewBridgeCancellationCount > 0 {
                recordLocalDiagnosticsEvent(
                    level: .info,
                    subsystem: .ui,
                    eventType: "session-log-view-bridge-cancelled",
                    message: "Unified logs recorded cancelled TextInputUI view-bridge connections in this session.",
                    fields: [
                        DiagnosticsField(key: "count", value: String(summary.viewBridgeCancellationCount)),
                    ]
                )
            }
            if summary.invalidDisplayIdentifierCount >= SessionLogSummary.invalidDisplayIdentifierWarningThreshold {
                recordLocalDiagnosticsEvent(
                    level: .warn,
                    subsystem: .ui,
                    eventType: "session-log-invalid-display-identifier",
                    message: "Unified logs recorded repeated SkyLight invalid display identifier errors.",
                    fields: [
                        DiagnosticsField(key: "count", value: String(summary.invalidDisplayIdentifierCount)),
                        DiagnosticsField(key: "window_minutes", value: String(summary.windowMinutes)),
                        DiagnosticsField(key: "log_subsystem", value: "com.apple.SkyLight"),
                    ]
                )
            }
            if summary.nonActiveWindowWarnings > 0 {
                recordLocalDiagnosticsEvent(
                    level: .info,
                    subsystem: .ui,
                    eventType: "session-log-window-noise",
                    message: "Unified logs recorded non-active window ordering noise in this session.",
                    fields: [
                        DiagnosticsField(key: "count", value: String(summary.nonActiveWindowWarnings)),
                    ]
                )
            }
        case let .failure(error):
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "session-log-analysis-failed",
                message: "Failed to inspect unified logs for the current app session.",
                fields: [
                    DiagnosticsField(key: "error", value: error.localizedDescription),
                ]
            )
        }
    }

    private func recordLocalDiagnosticsEvent(
        level: DiagnosticsLevel,
        subsystem: DiagnosticsSubsystem,
        eventType: String,
        message: String,
        sequence: UInt64? = nil,
        entityId: String? = nil,
        adapter: String? = nil,
        capability: String? = nil,
        fields: [DiagnosticsField] = [],
        sensitive: Bool = false
    ) {
        let event = DiagnosticsEvent(
            id: "ui-\(UUID().uuidString)",
            timestampMillis: UInt64(Date().timeIntervalSince1970 * 1000),
            level: level,
            subsystem: subsystem,
            eventType: eventType,
            sequence: sequence,
            entityId: entityId,
            adapter: adapter,
            capability: capability,
            message: message,
            fields: fields,
            sensitive: sensitive
        )
        bridge.recordDiagnosticsEvent(event)
        mirrorDiagnosticsToUnifiedLog([event])
    }

    private func mirrorDiagnosticsToUnifiedLog(_ events: [DiagnosticsEvent]) {
        let orderedEvents = events.reversed()
        for event in orderedEvents {
            let signature = diagnosticsMirrorSignature(for: event)
            guard mirroredDiagnosticsSignatures.insert(signature).inserted else {
                continue
            }
            logDiagnosticsEvent(event)
        }
        if mirroredDiagnosticsSignatures.count > 4_000 {
            let retained = Set(events.prefix(2_000).map(diagnosticsMirrorSignature))
            mirroredDiagnosticsSignatures = retained
        }
    }

    private func logDiagnosticsEvent(_ event: DiagnosticsEvent) {
        let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.aetower.app",
            category: "diag.\(diagnosticsSubsystemCategory(event.subsystem))"
        )
        let fieldSummary = event.fields.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        switch event.level {
        case .trace, .debug:
            logger.debug("\(event.eventType, privacy: .public) \(event.message, privacy: .private) \(fieldSummary, privacy: .private)")
        case .info:
            logger.info("\(event.eventType, privacy: .public) \(event.message, privacy: .private) \(fieldSummary, privacy: .private)")
        case .warn:
            logger.warning("\(event.eventType, privacy: .public) \(event.message, privacy: .private) \(fieldSummary, privacy: .private)")
        case .error:
            logger.error("\(event.eventType, privacy: .public) \(event.message, privacy: .private) \(fieldSummary, privacy: .private)")
        }
    }

    private func diagnosticsMirrorSignature(for event: DiagnosticsEvent) -> String {
        [
            String(event.timestampMillis),
            event.eventType,
            event.message,
            event.entityId ?? "",
            event.adapter ?? "",
            event.capability ?? "",
            event.fields.map { "\($0.key)=\($0.value)" }.joined(separator: "|"),
        ].joined(separator: "\u{1f}")
    }

    private func entityAnalysisKey(_ entityID: String, kind: EntityAnalysisKind) -> String {
        "\(entityID)|\(kind.rawValue)"
    }

    private func processAnalysisKey(_ pid: UInt32) -> String {
        "pid:\(pid)"
    }

    private func setEntityAnalysisLoading(_ entityID: String, kind: EntityAnalysisKind, isLoading: Bool) {
        let key = entityAnalysisKey(entityID, kind: kind)
        if isLoading {
            entityAnalysisLoadingKeys.insert(key)
            entityAnalysisErrorMessages[key] = nil
        } else {
            entityAnalysisLoadingKeys.remove(key)
        }
    }

    private func finishEntityAnalysis(
        _ entityID: String,
        kind: EntityAnalysisKind,
        result: JsonQueryResult,
        fallback: String
    ) {
        let key = entityAnalysisKey(entityID, kind: kind)
        entityAnalysisLoadingKeys.remove(key)
        entityAnalysisErrorMessages[key] = jsonQueryErrorMessage(result, fallback: fallback)
        if entityAnalysisErrorMessages[key] == nil {
            entityAnalysisUpdatedAtByKey[key] = Date()
        }
    }

    private static func normalizedRepositoryScorecardMode(_ mode: String) -> String {
        let normalized = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "public_api", "live_cli", "auto":
            return normalized
        default:
            return "auto"
        }
    }

    private func appStateJSONDecoder() -> JSONDecoder {
        return AetowerJSON.snakeCaseDecoder()
    }

    private func decodeJsonQueryResult<T: Decodable>(_ result: JsonQueryResult, as type: T.Type) -> T? {
        guard let payload = result.json?.data(using: .utf8) else {
            return nil
        }
        do {
            return try appStateJSONDecoder().decode(type, from: payload)
        } catch {
            // A silent `try?` here masked real shape drift as an empty result —
            // and made a *successful* scan look "failed". Surface the exact
            // offending key so a Rust field rename is diagnosable, not invisible.
            recordLocalDiagnosticsEvent(
                level: .warn,
                subsystem: .ui,
                eventType: "report-decode-failed",
                message: "Could not decode \(type): \(Self.decodeErrorSummary(error))",
                fields: [DiagnosticsField(key: "model", value: "\(type)")]
            )
            return nil
        }
    }

    /// Extracts the offending coding path from a `DecodingError` so a decode
    /// failure names the exact field that drifted rather than a generic error.
    static func decodeErrorSummary(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map(\.stringValue).joined(separator: ".")
        }
        switch decodingError {
        case let .keyNotFound(key, context):
            return "missing key '\(key.stringValue)' at \(path(context))"
        case let .typeMismatch(_, context):
            return "type mismatch at \(path(context)): \(context.debugDescription)"
        case let .valueNotFound(_, context):
            return "null value at \(path(context))"
        case let .dataCorrupted(context):
            return "corrupted at \(path(context)): \(context.debugDescription)"
        @unknown default:
            return decodingError.localizedDescription
        }
    }

    private func jsonQueryErrorMessage(_ result: JsonQueryResult, fallback: String?) -> String? {
        if let error = result.errorMessage, !error.isEmpty {
            return error
        }
        guard let json = result.json, !json.isEmpty else {
            return fallback
        }
        return nil
    }

    private var exportPrivacyTier: ExportPrivacyTier {
        SettingsStore.persistedExportPrivacyTier()
    }

    private func diagnosticsSubsystemCategory(_ subsystem: DiagnosticsSubsystem) -> String {
        switch subsystem {
        case .engine:
            return "engine"
        case .collector:
            return "collector"
        case .identity:
            return "identity"
        case .attribution:
            return "attribution"
        case .friction:
            return "friction"
        case .history:
            return "history"
        case .persistence:
            return "persistence"
        case .telemetry:
            return "telemetry"
        case .gpu:
            return "gpu"
        case .ffi:
            return "ffi"
        case .ui:
            return "ui"
        case .adapterChromium:
            return "adapter-chromium"
        case .adapterDocker:
            return "adapter-docker"
        case .adapterHelper:
            return "adapter-helper"
        case .adapterChau7:
            return "adapter-chau7"
        case .adapterVsCode:
            return "adapter-vscode"
        }
    }

    private func authorizationStatusLabel(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined:
            return "not-determined"
        case .denied:
            return "denied"
        case .authorized:
            return "authorized"
        case .provisional:
            return "provisional"
        case .ephemeral:
            return "ephemeral"
        @unknown default:
            return "unknown"
        }
    }

    private func publishUiLagMetrics(
        snapshot: SystemSnapshot,
        bridgeFetchMillis: Double,
        uiRefreshMillis: Double,
        refreshStartedAt: CFAbsoluteTime
    ) {
        let sampledAtMillis = UInt64(Date().timeIntervalSince1970 * 1000)
        let snapshotToUiMillis = sampledAtMillis >= snapshot.capturedAtMillis
            ? Double(sampledAtMillis - snapshot.capturedAtMillis)
            : 0
        let sample = lagMonitor.sample()
        bridge.updateUiLagMetrics(
            UiLagMetrics(
                updatedAtMillis: sampledAtMillis,
                bridgeFetchMillis: Float(bridgeFetchMillis),
                uiRefreshMillis: Float(uiRefreshMillis),
                snapshotToUiMillis: Float(snapshotToUiMillis),
                snapshotToRenderMillis: 0,
                renderCommitMillis: 0,
                displayFrameIntervalMillis: Float(sample.displayFrameIntervalMillis),
                displayRefreshHz: Float(sample.displayRefreshHz),
                displayDroppedFrames: sample.displayDroppedFrames,
                inputAvgLatencyMillis: Float(sample.inputAvgLatencyMillis),
                inputMaxLatencyMillis: Float(sample.inputMaxLatencyMillis),
                inputSampleCount: sample.inputSampleCount
            )
        )

        Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let renderSampledAtMillis = UInt64(Date().timeIntervalSince1970 * 1000)
            let renderCommitMillis = (CFAbsoluteTimeGetCurrent() - refreshStartedAt) * 1000.0
            let snapshotToRenderMillis = renderSampledAtMillis >= snapshot.capturedAtMillis
                ? Double(renderSampledAtMillis - snapshot.capturedAtMillis)
                : 0
            let renderSample = self.lagMonitor.sample()
            self.bridge.updateUiLagMetrics(
                UiLagMetrics(
                    updatedAtMillis: renderSampledAtMillis,
                    bridgeFetchMillis: Float(bridgeFetchMillis),
                    uiRefreshMillis: Float(uiRefreshMillis),
                    snapshotToUiMillis: Float(snapshotToUiMillis),
                    snapshotToRenderMillis: Float(snapshotToRenderMillis),
                    renderCommitMillis: Float(renderCommitMillis),
                    displayFrameIntervalMillis: Float(renderSample.displayFrameIntervalMillis),
                    displayRefreshHz: Float(renderSample.displayRefreshHz),
                    displayDroppedFrames: renderSample.displayDroppedFrames,
                    inputAvgLatencyMillis: Float(renderSample.inputAvgLatencyMillis),
                    inputMaxLatencyMillis: Float(renderSample.inputMaxLatencyMillis),
                    inputSampleCount: renderSample.inputSampleCount
                )
            )
        }
    }
}

extension AppState: StorageScanSink {}
