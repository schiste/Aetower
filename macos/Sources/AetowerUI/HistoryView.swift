import AetowerBridge
import Foundation
import SwiftUI

private enum HistoryRangePreset: Double, CaseIterable, Identifiable {
    case lastHour = 3_600
    case last6Hours = 21_600
    case last24Hours = 86_400
    case last7Days = 604_800

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .lastHour: return "1h"
        case .last6Hours: return "6h"
        case .last24Hours: return "24h"
        case .last7Days: return "7d"
        }
    }

    var detail: String {
        switch self {
        case .lastHour: return "last hour"
        case .last6Hours: return "last 6 hours"
        case .last24Hours: return "last 24 hours"
        case .last7Days: return "last 7 days"
        }
    }
}

private struct HistoricalEntitySummary: Identifiable, Sendable {
    let id: String
    let name: String
    let sightings: Int
    let averageFriction: Double
    let peakFriction: Double
    let peakCPU: Double
    let peakNetworkBps: UInt64
}

/// A single notable-change entry extracted from persisted snapshots.
/// Named struct replaces the anonymous 4-field tuple that was used
/// as a ForEach element.
private struct ChangeNoteSummary: Identifiable, Sendable {
    let id: String
    let name: String
    let summary: String
    let capturedAtMillis: UInt64
}

private struct HistoryCompareChoice: Identifiable, Sendable {
    let millis: UInt64
    let label: String

    var id: UInt64 { millis }
}

private struct HistoryDerivedContent: Sendable {
    let hostFrictionSamples: [Double]
    let hostCPUSamples: [Double]
    let hostMemorySamples: [Double]
    let hostNetworkSamples: [Double]
    let hostGPUSamples: [Double]
    let hostSampleTimestamps: [UInt64]
    let historicalEntities: [HistoricalEntitySummary]
    let changeSummaries: [ChangeNoteSummary]
    let compareChoices: [HistoryCompareChoice]

    static let empty = HistoryDerivedContent(
        hostFrictionSamples: [],
        hostCPUSamples: [],
        hostMemorySamples: [],
        hostNetworkSamples: [],
        hostGPUSamples: [],
        hostSampleTimestamps: [],
        historicalEntities: [],
        changeSummaries: [],
        compareChoices: []
    )
}

public struct HistoryView: View {
    let state: AppState
    let settings: SettingsStore
    @State private var visibilityOwner = UUID()
    @State private var range: HistoryRangePreset = .last7Days
    @State private var rangeEndDate = Date()
    @State private var rangeFollowsNow = true
    @State private var showClearHistoryConfirmation = false
    @State private var showAllEntities = false
    @State private var showEntityDetailsInSafeMode = false
    @State private var showChangeDetailsInSafeMode = false
    private enum Derivation {
        case ready(HistoryDerivedContent)
        case loading(previous: HistoryDerivedContent, task: Task<HistoryDerivedContent, Never>)

        var content: HistoryDerivedContent {
            switch self {
            case let .ready(content), let .loading(content, _):
                return content
            }
        }

        func cancel() {
            if case let .loading(_, task) = self { task.cancel() }
        }
    }

    @State private var derivation = Derivation.ready(.empty)
    private var derivedContent: HistoryDerivedContent { derivation.content }

    private let columns = [GridItem(.adaptive(minimum: 180), spacing: AetowerDesign.Spacing.md)]

    public init(state: AppState, settings: SettingsStore) {
        self.state = state
        self.settings = settings
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xl) {
                HStack(alignment: .center, spacing: AetowerDesign.Spacing.md) {
                    Picker("Range", selection: $range) {
                        ForEach(HistoryRangePreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)

                    DatePicker(
                        "End",
                        selection: rangeEndDateBinding,
                        in: ...Date(),
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .datePickerStyle(.compact)
                    .frame(maxWidth: 270)

                    Button("Now") {
                        rangeFollowsNow = true
                        rangeEndDate = Date()
                        state.clearHistoryRangeEndOverride()
                    }
                    .buttonStyle(.bordered)
                    .disabled(rangeFollowsNow || state.historyIsLoading || state.historyIsLoadingMore)

                    Spacer()

                    Button("Reload") {
                        if rangeFollowsNow {
                            rangeEndDate = Date()
                        }
                        state.loadHistory(force: true)
                    }
                    .buttonStyle(.bordered)
                    .disabled(state.historyIsLoading || state.historyIsLoadingMore)

                    Button("Clear persisted history", role: .destructive) {
                        showClearHistoryConfirmation = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(state.historyIsLoading || state.historyIsLoadingMore)
                }

                historyContent
            }
            .padding(AetowerDesign.Spacing.xxl)
        }
        .navigationTitle("History")
        .onAppear {
            rangeEndDate = Date()
            rangeFollowsNow = true
            state.setHistoryWindow(seconds: range.rawValue)
            state.clearHistoryRangeEndOverride()
            state.setHistoryVisible(true, owner: visibilityOwner)
        }
        .task(id: historyDerivationToken) {
            await recomputeDerivedContent()
        }
        .onDisappear {
            state.setHistoryVisible(false, owner: visibilityOwner)
            derivation.cancel()
            derivation = .ready(derivedContent)
        }
        .onChange(of: range) { _, newValue in
            state.setHistoryWindow(seconds: newValue.rawValue)
            showAllEntities = false
            showEntityDetailsInSafeMode = false
            showChangeDetailsInSafeMode = false
        }
        .alert("Clear persisted history?", isPresented: $showClearHistoryConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                state.clearHistory()
            }
        } message: {
            Text("This removes persisted history and quarantine rows from local storage. Live monitoring continues.")
        }
    }

    private var historyLoadingState: some View {
        ContentUnavailableView {
            Label("Loading persisted history", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
        } description: {
            VStack(alignment: .center, spacing: AetowerDesign.Spacing.sm) {
                Text(state.historyLoadStatus ?? "Preparing the local history store and loading recent samples first.")
                if let summary = state.historyRangeSummary {
                    Text(
                        "\(summary.rangeCount) samples in range · store \(formatBytes(summary.storeBytes)) · WAL \(formatBytes(summary.walBytes))"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                ProgressView()
                    .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var historyContent: some View {
        if state.historyIsLoading && state.historySnapshots.isEmpty {
            historyLoadingState
        } else if let historyLoadError = state.historyLoadError, state.historySnapshots.isEmpty {
            ContentUnavailableView(
                "No persisted history yet",
                systemImage: "clock.badge.questionmark",
                description: Text(historyLoadError)
            )
            .frame(maxWidth: .infinity)
        } else {
            switch derivation {
            case let .loading(previous, _) where previous.hostFrictionSamples.isEmpty:
                historyLoadingState
            case .loading, .ready:
                hostTrendSection
                historyDiffSection
                recurringEntitiesSection
                changeSummariesSection
                historyLoadMoreSection
                storeCoverageSection
            }
        }
    }

    private var hostTrendSection: some View {
        let frictionSamples = derivedContent.hostFrictionSamples
        let cpuSamples = derivedContent.hostCPUSamples
        let memorySamples = derivedContent.hostMemorySamples
        let networkSamples = derivedContent.hostNetworkSamples
        let gpuSamples = derivedContent.hostGPUSamples
        let lastHost = state.historySnapshots.last?.host

        let timestamps = derivedContent.hostSampleTimestamps

        return GroupBox("Host trend") {
            LazyVGrid(columns: columns, alignment: .leading, spacing: AetowerDesign.Spacing.md) {
                HorizonGraph(
                    title: "Friction",
                    subtitle: range.detail,
                    samples: frictionSamples,
                    timestamps: timestamps,
                    tone: AetowerDesign.Tone.friction,
                    format: { String(format: "%.1f", $0) }
                )
                HorizonGraph(
                    title: "CPU",
                    subtitle: "\(state.historySnapshots.count) persisted samples",
                    samples: cpuSamples,
                    timestamps: timestamps,
                    tone: AetowerDesign.Tone.cpu,
                    format: { String(format: "%.1f%%", $0) }
                )
                HorizonGraph(
                    title: "Memory",
                    subtitle: "peak \(memorySamples.max().flatMap(historyUnsignedValue).map(formatBytes) ?? "n/a")",
                    samples: memorySamples,
                    timestamps: timestamps,
                    tone: AetowerDesign.Tone.memory,
                    format: { historyUnsignedValue($0).map(formatBytes) ?? "n/a" }
                )
                HorizonGraph(
                    title: "Network",
                    subtitle: "peak \(networkSamples.max().flatMap(historyUnsignedValue).map(formatRate) ?? "n/a")",
                    samples: networkSamples,
                    timestamps: timestamps,
                    tone: AetowerDesign.Tone.network,
                    format: { historyUnsignedValue($0).map(formatRate) ?? "n/a" }
                )
                HorizonGraph(
                    title: "GPU",
                    subtitle: "ANE \(String(format: "%.1f%%", lastHost.map { Double($0.anePercent) } ?? 0)) · \(formatBytes(lastHost?.gpuMemoryBytes ?? 0)) memory",
                    samples: gpuSamples,
                    timestamps: timestamps,
                    tone: AetowerDesign.Tone.gpu,
                    format: { String(format: "%.1f%%", $0) }
                )
            }
            .padding(.top, AetowerDesign.Spacing.xs)
        }
    }

    private var recurringEntitiesSection: some View {
        GroupBox("Most recurring entities") {
            if derivedContent.historicalEntities.isEmpty {
                Text("No entity-level history is persisted for this range yet.")
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.sm) {
                    if settings.operatorSafeModeEnabled {
                        Text("\(derivedContent.historicalEntities.count) recurring entities derived from \(state.historySnapshots.count) persisted samples.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        DisclosureGroup("Expand detailed entity history", isExpanded: $showEntityDetailsInSafeMode) {
                            recurringEntityList
                                .padding(.top, AetowerDesign.Spacing.sm)
                        }
                    } else {
                        recurringEntityList
                    }
                }
                .padding(.top, AetowerDesign.Spacing.xs)
            }
        }
    }

    private var changeSummariesSection: some View {
        GroupBox("Notable changes across range") {
            if derivedContent.changeSummaries.isEmpty {
                Text("No persisted recent-change summaries are available in this range yet.")
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.sm) {
                    if settings.operatorSafeModeEnabled {
                        Text("\(derivedContent.changeSummaries.count) persisted change summaries are available for this range.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        DisclosureGroup("Expand change summaries", isExpanded: $showChangeDetailsInSafeMode) {
                            changeSummaryList
                                .padding(.top, AetowerDesign.Spacing.sm)
                        }
                    } else {
                        changeSummaryList
                    }
                }
                .padding(.top, AetowerDesign.Spacing.xs)
            }
        }
    }

    private var recurringEntityList: some View {
        let visibleEntities = showAllEntities
            ? derivedContent.historicalEntities
            : Array(derivedContent.historicalEntities.prefix(12))
        return LazyVStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
            ForEach(visibleEntities) { entity in
                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
                    HStack {
                        Text(entity.name)
                            .font(.headline)
                        Spacer()
                        Text(String(format: "avg %.1f", entity.averageFriction))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(
                        "\(entity.sightings) sightings · peak friction \(String(format: "%.1f", entity.peakFriction)) · peak CPU \(String(format: "%.1f%%", entity.peakCPU)) · peak net \(formatRate(entity.peakNetworkBps))"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            if !showAllEntities && derivedContent.historicalEntities.count > 12 {
                Button("Show all \(derivedContent.historicalEntities.count) entities") {
                    showAllEntities = true
                }
                .font(.caption)
            }
        }
    }

    private var changeSummaryList: some View {
        LazyVStack(alignment: .leading, spacing: AetowerDesign.Spacing.sm) {
            ForEach(derivedContent.changeSummaries) { item in
                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
                    HStack {
                        Text(item.name)
                            .font(.headline)
                        Spacer()
                        Text(historyTimestamp(item.capturedAtMillis))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Text(item.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var historyLoadMoreSection: some View {
        if state.historyIsLoadingMore {
            ProgressView("Loading older samples...")
                .progressViewStyle(.linear)
        } else if state.historyHasMore {
            Button {
                state.loadMoreHistory()
            } label: {
                Label("Load more persisted samples", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.bordered)
        }
    }

    private var storeCoverageSection: some View {
        GroupBox("Store coverage") {
            VStack(alignment: .leading, spacing: AetowerDesign.Spacing.sm) {
                LabeledContent("Range", value: range.detail)
                LabeledContent(
                    "Range end",
                    value: rangeFollowsNow
                        ? "now"
                        : historyTimestamp(historyUnsignedValue(rangeEndDate.timeIntervalSince1970 * 1000))
                )
                LabeledContent(
                    "Loaded samples",
                    value: "\(state.historySnapshots.count)\(state.historyRangeSummary.map { " of \($0.rangeCount)" } ?? "")"
                )
                LabeledContent(
                    "Store size",
                    value: formatBytes(state.historyRangeSummary?.storeBytes ?? 0)
                )
                LabeledContent(
                    "WAL size",
                    value: formatBytes(state.historyRangeSummary?.walBytes ?? 0)
                )
                LabeledContent(
                    "Persisted samples",
                    value: "\(state.historyRangeSummary?.snapshotCount ?? 0)"
                )
                LabeledContent(
                    "Quarantine rows",
                    value: "\(state.historyRangeSummary?.quarantineCount ?? 0)"
                )
                LabeledContent(
                    "First sample",
                    value: historyTimestamp(state.historyRangeSummary?.oldestMillis ?? state.historySnapshots.first?.capturedAtMillis)
                )
                LabeledContent(
                    "Last sample",
                    value: historyTimestamp(state.historyRangeSummary?.newestMillis ?? state.historySnapshots.last?.capturedAtMillis)
                )
                LabeledContent(
                    "Last load",
                    value: String(format: "%.0f ms", state.historyLastLoadDurationMillis)
                )
                if let historyLoadStatus = state.historyLoadStatus {
                    Text(historyLoadStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Aetower keeps seven days of persisted history on a bounded local budget by default, with WAL checkpoints and emergency hard-cap trims when the store grows too large.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, AetowerDesign.Spacing.xs)
        }
    }

    @ViewBuilder
    private var historyDiffSection: some View {
        GroupBox("Before / After across range") {
            VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
                AnalysisMetadataStrip(
                    descriptor: AnalysisDescriptor(
                        label: "Persisted diff",
                        confidence: .persisted,
                        overhead: .low,
                        detail: "Compares the selected persisted snapshots loaded for the current range."
                    ),
                    trailing: range.detail
                )

                if historyCompareChoices.count >= 2 {
                    HStack(alignment: .center, spacing: AetowerDesign.Spacing.md) {
                        LabeledContent("Before") {
                            Picker("Before", selection: historyCompareBeforeBinding) {
                                ForEach(historyCompareChoices) { choice in
                                    Text(choice.label).tag(Optional(choice.millis))
                                }
                            }
                            .pickerStyle(.menu)
                            .frame(minWidth: 180)
                        }

                        LabeledContent("After") {
                            Picker("After", selection: historyCompareAfterBinding) {
                                ForEach(historyCompareChoices) { choice in
                                    Text(choice.label).tag(Optional(choice.millis))
                                }
                            }
                            .pickerStyle(.menu)
                            .frame(minWidth: 180)
                        }
                    }
                }

                if state.historySnapshotDiffIsLoading {
                    HStack(spacing: AetowerDesign.Spacing.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Preparing persisted diff…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let diff = state.historySnapshotDiff {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(diff.summary.hostSummary)
                            .font(.subheadline.weight(.medium))
                        Text(diff.summary.entitySummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    LazyVGrid(columns: columns, alignment: .leading, spacing: AetowerDesign.Spacing.md) {
                        HistoryDeltaMetricCard(
                            title: "Friction",
                            delta: SnapshotMetricDeltaReport(
                                before: derivedContent.hostFrictionSamples.first ?? 0,
                                after: derivedContent.hostFrictionSamples.last ?? 0,
                                delta: (derivedContent.hostFrictionSamples.last ?? 0) - (derivedContent.hostFrictionSamples.first ?? 0),
                                percentChange: nil
                            ),
                            style: .friction
                        )
                        if let cpu = diff.host["cpu_percent"] {
                            HistoryDeltaMetricCard(title: "CPU", delta: cpu, style: .cpu, valueSuffix: "%")
                        }
                        if let memory = diff.host["memory_used_bytes"] {
                            HistoryDeltaMetricCard(title: "Memory", delta: memory, style: .memory, bytesMode: true)
                        }
                        if let wakeups = diff.host["wakeups_per_second"] {
                            HistoryDeltaMetricCard(title: "Wakeups", delta: wakeups, style: .energy, rateMode: true)
                        }
                    }

                    VStack(alignment: .leading, spacing: AetowerDesign.Spacing.sm) {
                        HStack {
                            Text("Biggest entity deltas")
                                .font(.headline)
                            Spacer()
                            Text("\(historyTimestamp(diff.beforeSnapshotMillis)) → \(historyTimestamp(diff.afterSnapshotMillis))")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }

                        ForEach(diff.entities.prefix(6)) { entity in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entity.displayName)
                                            .font(.subheadline.weight(.semibold))
                                        Text(historyEntityDeltaSummary(entity))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer()
                                    Button("Focus in Monitor") {
                                        state.focusEntityInMonitor(entity.entityId)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                if let summary = entity.recentChangeSummary, !summary.isEmpty {
                                    Text(summary)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(10)
                            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                } else if let error = state.historySnapshotDiffError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Load at least two persisted samples in the selected range to compare before/after changes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, AetowerDesign.Spacing.xs)
        }
    }

    private var historyDerivationToken: String {
        let snapshots = state.historySnapshots
        let firstSequence = snapshots.first?.sequence ?? 0
        let lastSequence = snapshots.last?.sequence ?? 0
        return "\(snapshots.count)|\(firstSequence)|\(lastSequence)"
    }

    @MainActor
    private func recomputeDerivedContent() async {
        let snapshots = state.historySnapshots
        let token = historyDerivationToken
        derivation.cancel()
        guard !snapshots.isEmpty else {
            derivation = .ready(.empty)
            return
        }

        let derivationStarted = CFAbsoluteTimeGetCurrent()
        let task = Task.detached(priority: .utility) {
            buildHistoryDerivedContent(from: snapshots)
        }
        derivation = .loading(previous: derivedContent, task: task)
        let derived = await task.value
        guard case let .loading(previous, current) = derivation, current == task else { return }
        guard !Task.isCancelled, !task.isCancelled, historyDerivationToken == token else {
            derivation = .ready(previous)
            return
        }
        derivation = .ready(derived)
        state.recordHistoryDerivedDiagnostics(
            durationMillis: (CFAbsoluteTimeGetCurrent() - derivationStarted) * 1000.0,
            snapshotCount: snapshots.count,
            recurringEntityCount: derived.historicalEntities.count,
            changeSummaryCount: derived.changeSummaries.count
        )
    }
}

private func buildHistoryDerivedContent(from snapshots: [SystemSnapshot]) -> HistoryDerivedContent {
    struct Accumulator {
        var name: String
        var sightings: Int = 0
        var totalFriction: Double = 0
        var peakFriction: Double = 0
        var peakCPU: Double = 0
        var peakNetworkBps: UInt64 = 0
    }

    let sortedSnapshots = snapshots.sorted { $0.capturedAtMillis < $1.capturedAtMillis }
    let hostFrictionSamples = sortedSnapshots.map(historyMachineFriction)
    let hostCPUSamples = sortedSnapshots.map { Double($0.host.cpuPercent) }
    let hostMemorySamples = sortedSnapshots.map { Double($0.host.memoryUsedBytes) }
    let hostNetworkSamples = sortedSnapshots.map {
        Double($0.host.networkReceiveBps + $0.host.networkSendBps)
    }
    let hostGPUSamples = sortedSnapshots.map { Double($0.host.gpuPercent) }
    let hostSampleTimestamps = sortedSnapshots.map { $0.capturedAtMillis }

    var grouped: [String: Accumulator] = [:]
    var bestByEntity: [String: ChangeNoteSummary] = [:]

    for snapshot in sortedSnapshots {
        for entity in snapshot.entities {
            let network = entity.metrics.networkReceiveBps + entity.metrics.networkSendBps
            var accumulator = grouped[entity.entityId] ?? Accumulator(name: entity.displayName)
            accumulator.sightings += 1
            accumulator.totalFriction += Double(entity.friction.totalScore)
            accumulator.peakFriction = max(accumulator.peakFriction, Double(entity.friction.totalScore))
            accumulator.peakCPU = max(accumulator.peakCPU, Double(entity.metrics.cpuPercent))
            accumulator.peakNetworkBps = max(accumulator.peakNetworkBps, network)
            grouped[entity.entityId] = accumulator

            guard let summary = entity.recentChangeSummary, !summary.isEmpty else {
                continue
            }
            let candidate = ChangeNoteSummary(
                id: entity.entityId,
                name: entity.displayName,
                summary: summary,
                capturedAtMillis: snapshot.capturedAtMillis
            )
            if let existing = bestByEntity[entity.entityId] {
                if candidate.capturedAtMillis > existing.capturedAtMillis {
                    bestByEntity[entity.entityId] = candidate
                }
            } else {
                bestByEntity[entity.entityId] = candidate
            }
        }
    }

    var historicalEntities = [HistoricalEntitySummary]()
    historicalEntities.reserveCapacity(grouped.count)
    for (id, accumulator) in grouped {
        let averageFriction = accumulator.sightings == 0
            ? 0
            : accumulator.totalFriction / Double(accumulator.sightings)
        historicalEntities.append(
            HistoricalEntitySummary(
                id: id,
                name: accumulator.name,
                sightings: accumulator.sightings,
                averageFriction: averageFriction,
                peakFriction: accumulator.peakFriction,
                peakCPU: accumulator.peakCPU,
                peakNetworkBps: accumulator.peakNetworkBps
            )
        )
    }
    historicalEntities.sort {
        $0.averageFriction > $1.averageFriction
            || ($0.averageFriction == $1.averageFriction && $0.peakCPU > $1.peakCPU)
    }

    let changeSummaries = bestByEntity.values
        .sorted { $0.capturedAtMillis > $1.capturedAtMillis }
        .prefix(12)
        .map { $0 }

    let compareChoices = sortedSnapshots.map {
        HistoryCompareChoice(
            millis: $0.capturedAtMillis,
            label: "\($0.sequence) · \(historyTimestamp($0.capturedAtMillis))"
        )
    }

    return HistoryDerivedContent(
        hostFrictionSamples: hostFrictionSamples,
        hostCPUSamples: hostCPUSamples,
        hostMemorySamples: hostMemorySamples,
        hostNetworkSamples: hostNetworkSamples,
        hostGPUSamples: hostGPUSamples,
        hostSampleTimestamps: hostSampleTimestamps,
        historicalEntities: historicalEntities,
        changeSummaries: changeSummaries,
        compareChoices: compareChoices
    )
}

private struct HistoryDeltaMetricCard: View {
    let title: String
    let delta: SnapshotMetricDeltaReport
    let style: TrendMetricStyle
    var valueSuffix: String = ""
    var bytesMode = false
    var rateMode = false

    var body: some View {
        MetricCardSurface(
            tone: style.color,
            samples: [delta.before, delta.after],
            minHeight: 124
        ) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(deltaLabel)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                Text("from \(valueLabel(delta.before)) to \(valueLabel(delta.after))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        } hoverOverlay: {
            EmptyView()
        }
    }

    private var deltaLabel: String {
        if bytesMode {
            let prefix = delta.delta > 0 ? "+" : delta.delta < 0 ? "-" : ""
            guard let bytes = historyUnsignedValue(abs(delta.delta)) else { return "n/a" }
            return "\(prefix)\(formatBytes(bytes))"
        }
        let prefix = delta.delta > 0 ? "+" : ""
        return "\(prefix)\(valueLabel(delta.delta))"
    }

    private func valueLabel(_ value: Double) -> String {
        if bytesMode {
            return historyUnsignedValue(value).map(formatBytes) ?? "n/a"
        }
        if rateMode {
            return formatWakeups(Float(value))
        }
        return String(format: "%.1f%@", value, valueSuffix)
    }
}

/// Round fractional display samples toward zero. Double(UInt64.max)
/// rounds up to 2^64, so even equality at that boundary is out of range.
func historyUnsignedValue(_ sample: Double) -> UInt64? {
    guard sample.isFinite, sample >= 0 else { return nil }
    return UInt64(exactly: sample.rounded(.towardZero))
}

private func historyMachineFriction(_ snapshot: SystemSnapshot) -> Double {
    machineFrictionScore(for: snapshot.host)
}

private func historyTimestamp(_ millis: UInt64?) -> String {
    guard let millis else {
        return "n/a"
    }
    let date = Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
    return date.formatted(date: .abbreviated, time: .shortened)
}

private func historyEntityDeltaSummary(_ entity: SnapshotEntityDeltaReport) -> String {
    let friction = String(format: "%+.1f", entity.friction.delta)
    let cpu = String(format: "%+.1f%%", entity.cpuPercent.delta)
    let wakeups = String(format: "%+.0f/s", entity.wakeupsPerSecond.delta)
    let memory = historyUnsignedValue(entity.memoryBytes.after).map(formatBytes) ?? "n/a"
    let footprint = entity.memoryPhysicalFootprintBytes.after > 0
        ? " · footprint \(historyUnsignedValue(entity.memoryPhysicalFootprintBytes.after).map(formatBytes) ?? "n/a")"
        : ""
    return "friction \(friction) · CPU \(cpu) · wakeups \(wakeups) · resident \(memory)\(footprint)"
}

private extension HistoryView {
    var rangeEndDateBinding: Binding<Date> {
        Binding(
            get: { rangeEndDate },
            set: { newValue in
                rangeFollowsNow = false
                rangeEndDate = newValue
                state.setHistoryRangeEnd(date: newValue)
            }
        )
    }

    var historyCompareChoices: [HistoryCompareChoice] {
        derivedContent.compareChoices
    }

    var historyCompareBeforeBinding: Binding<UInt64?> {
        Binding(
            get: { state.historyCompareBeforeMillis },
            set: { newValue in
                state.setHistoryComparison(
                    beforeMillis: newValue,
                    afterMillis: state.historyCompareAfterMillis
                )
            }
        )
    }

    var historyCompareAfterBinding: Binding<UInt64?> {
        Binding(
            get: { state.historyCompareAfterMillis },
            set: { newValue in
                state.setHistoryComparison(
                    beforeMillis: state.historyCompareBeforeMillis,
                    afterMillis: newValue
                )
            }
        )
    }
}
