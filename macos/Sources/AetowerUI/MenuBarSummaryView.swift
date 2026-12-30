import SwiftUI
import AetowerBridge

public struct MenuBarSummaryView: View {
    let state: AppState

    @Environment(\.openWindow) private var openWindow
    let select: (WorkspaceTab) -> Void

    public init(state: AppState) {
        self.init(state: state) { tab in
            if let url = URL(string: "aetower://tab/\(tab.rawValue)") { NSWorkspace.shared.open(url) }
        }
    }

    public init(state: AppState, select: @escaping (WorkspaceTab) -> Void) {
        self.state = state
        self.select = select
    }

    private func show(_ tab: WorkspaceTab) {
        select(tab)
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.orderedWindows.first(where: { $0.canBecomeMain && !($0 is NSPanel) }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "workspace")
        }
    }

    public var body: some View {
        let host = state.monitorViewModel.host
        let rows = state.monitorViewModel.processRows
        VStack(alignment: .leading, spacing: 12) {
            Text("Aetower")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            sparklineRow

            HStack {
                Text("Host CPU")
                Spacer()
                Text(String(format: "%.1f%%", host?.cpuPercent ?? state.hostState.cpuPercent))
                    .monospacedDigit()
                    .foregroundStyle(cpuColor(host?.cpuPercent ?? state.hostState.cpuPercent))
            }

            HStack {
                Text("Frontmost")
                Spacer()
                Text(host?.frontmostAppName ?? state.hostState.frontmostAppName ?? "n/a")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack {
                Text("Power")
                Spacer()
                Text(host.map(menuBarPowerSummary) ?? menuBarPowerSummary(state.hostState))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack {
                Text("Thermal")
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: thermalIcon(host?.thermalState ?? state.hostState.thermalState))
                        .foregroundStyle(thermalColor(host?.thermalState ?? state.hostState.thermalState))
                    Text(menuBarThermalSummary(host?.thermalState ?? state.hostState.thermalState))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack {
                Text("GPU")
                Spacer()
                Text(
                    (host?.gpuPercent ?? state.hostState.gpuPercent) > 0
                        || (host?.gpuMemoryBytes ?? state.hostState.gpuMemoryBytes) > 0
                        ? "\(String(format: "%.1f%%", host?.gpuPercent ?? state.hostState.gpuPercent)) · \(formatBytes(host?.gpuMemoryBytes ?? state.hostState.gpuMemoryBytes))"
                        : "idle"
                )
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            let agentRows = rows.filter { $0.entityKind == .aiAgent }
            let agentCount = Int(host?.aiAgentCount ?? UInt32(agentRows.count))
            if agentCount > 0 {
                let running = agentRows.filter { $0.cpuPercent > 0.1 || $0.wakeupsPerSecond > 0.1 }.count
                let agentSummary = running > 0 ? "\(agentCount) (\(running) active)" : "\(agentCount) idle"
                HStack {
                    Text("AI agents")
                    Spacer()
                    Text(agentSummary)
                        .foregroundStyle(.secondary)
                }
            }

            if let top = rows.first {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Highest friction")
                        .accessibilityAddTraits(.isHeader)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(top.displayName)
                        .font(.subheadline.weight(.medium))
                    Text(top.recentChangeSummary ?? "No dominant reason")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Divider()

            Button("Refresh now") {
                state.refresh()
            }
            .buttonStyle(.borderedProminent)

            Button("Export Snapshot") {
                state.exportSnapshot()
            }
            .buttonStyle(.bordered)

            Button("Export Processes (CSV)") {
                state.exportSnapshotCSV()
            }
            .buttonStyle(.bordered)

            Button("Open Monitor") { show(.monitor) }
                .buttonStyle(.bordered)
            Button("Open Settings") { show(.settings) }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .frame(width: 310)
    }

    private var sparklineRow: some View {
        let trend = state.monitorViewModel.hostTrend
        let host = state.monitorViewModel.host
        return HStack(spacing: 8) {
            menuSparkline(
                "CPU",
                samples: trend?.cpuPercent ?? state.hostTrendState.cpuPercent.map { Double($0) },
                value: String(format: "%.0f%%", host?.cpuPercent ?? state.hostState.cpuPercent),
                tone: AetowerDesign.Tone.cpu
            )
            menuSparkline(
                "Memory",
                samples: trend?.memoryUsedBytes ?? state.hostTrendState.memoryUsedBytes.map { Double($0) },
                value: formatBytes(host?.memoryUsedBytes ?? state.hostState.memoryUsedBytes),
                tone: AetowerDesign.Tone.memory
            )
            menuSparkline(
                "Network",
                samples: trend?.networkActivityBps
                    ?? state.hostTrendState.networkActivityBps.map { Double($0) },
                value: "\(formatBytes((host?.networkReceiveBps ?? state.hostState.networkReceiveBps) + (host?.networkSendBps ?? state.hostState.networkSendBps)))/s",
                tone: AetowerDesign.Tone.network
            )
        }
    }

    private func menuSparkline(_ title: String, samples: [Double], value: String, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
            Text(title).font(AetowerDesign.Typography.caption.weight(.medium))
            Text(value)
                .font(AetowerDesign.Typography.body.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            MetricCardSparkline(samples: samples, color: tone, hoverX: nil)
                .frame(height: 22)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

private func cpuColor(_ percent: Float) -> Color {
    switch percent {
    case 70...: return .red
    case 30...: return .orange
    default: return .green
    }
}

private func thermalIcon(_ state: ThermalState) -> String {
    switch state {
    case .critical: return "flame.fill"
    case .serious, .fair: return "thermometer.high"
    case .nominal: return "thermometer.medium"
    }
}

private func thermalColor(_ state: ThermalState) -> Color {
    switch state {
    case .critical: return .red
    case .serious: return .red
    case .fair: return .orange
    case .nominal: return .green
    }
}

private func menuBarPowerSummary(_ host: HostSnapshot) -> String {
    if host.onBattery {
        if let batteryChargePercent = host.batteryChargePercent {
            return host.lowPowerMode ? "Battery \(batteryChargePercent)% · Low Power" : "Battery \(batteryChargePercent)%"
        }
        return host.lowPowerMode ? "Battery · Low Power" : "Battery"
    }
    return host.lowPowerMode ? "AC Power · Low Power" : "AC Power"
}

private func menuBarPowerSummary(_ host: UiHostSummary) -> String {
    if host.onBattery {
        return host.lowPowerMode ? "Battery · Low Power" : "Battery"
    }
    return host.lowPowerMode ? "AC Power · Low Power" : "AC Power"
}

private func menuBarThermalSummary(_ state: ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    }
}
