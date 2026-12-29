import SwiftUI
import AetowerBridge

struct ProcessOriginChip: View {
    let summary: ProcessOriginSummary

    var body: some View {
        Label(summary.chipLabel, systemImage: summary.kind.systemImage)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(summary.kind.tint)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(summary.kind.tint.opacity(0.14), in: Capsule())
            .help(summary.detailLines.joined(separator: "\n"))
    }
}

enum MonitorRowLayout {
    static let height: CGFloat = 30
}

struct EntityRow: View, Equatable {
    let row: MonitorEntityRowModel
    let isSelected: Bool
    let isActionPending: Bool
    var isNotResponding = false

    nonisolated static func == (lhs: EntityRow, rhs: EntityRow) -> Bool {
        lhs.row == rhs.row
            && lhs.isSelected == rhs.isSelected
            && lhs.isActionPending == rhs.isActionPending
            && lhs.isNotResponding == rhs.isNotResponding
    }

    var body: some View {
        MonitorRowChrome(
            frictionScore: row.frictionScore,
            isSelected: isSelected,
            isActionPending: isActionPending,
            helpText: row.helpText
        ) { _ in
            Image(systemName: row.iconName)
                .font(.system(size: 11))
                .foregroundStyle(AetowerDesign.frictionColor(row.frictionScore).opacity(0.8))
                .frame(width: 16)

            Text(row.displayName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            ProcessOriginChip(summary: row.origin)

            if isNotResponding {
                NotRespondingBadge()
            }

            entityBadges

            MonitorMetricColumns(
                cpuText: row.cpuText,
                memoryText: row.memoryText,
                wakeupsText: row.wakeupsText,
                processCountText: row.processCountText
            ) {
                HStack(spacing: 2) {
                    Image(systemName: row.trendDirection.symbol)
                        .font(.system(size: 8))
                        .foregroundStyle(row.trendDirection.color)
                    Text(row.frictionText)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(AetowerDesign.frictionColor(row.frictionScore))
                        .contentTransition(.numericText())
                }
            }
        }
    }

    @ViewBuilder
    private var entityBadges: some View {
        if row.isNewlyLaunched {
            Text("NEW")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(AetowerDesign.Status.success)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(AetowerDesign.Status.success.opacity(0.15), in: Capsule())
        }

        if row.isForeground {
            Circle().fill(.blue).frame(width: 5, height: 5)
        }

        if row.anomalyDetected {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
                .foregroundStyle(.orange)
                .symbolEffect(.pulse.wholeSymbol, isActive: true)
        }

        if row.remoteHostCount > 0 {
            HStack(spacing: 2) {
                Image(systemName: "network")
                    .font(.system(size: 8))
                Text("\(row.remoteHostCount)")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(AetowerDesign.Tone.network)
            .help(row.remoteHostsHelp ?? "")
        }

        if let reputationLabel = row.reputationLabel, let reputationTone = row.reputationTone {
            Text(reputationLabel)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(reputationTone.color)
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(reputationTone.color.opacity(0.15), in: Capsule())
                .help("VirusTotal reputation for this binary.")
        }
    }
}

struct MonitorProcessRow: View, Equatable {
    let row: MonitorProcessRowModel
    let isSelected: Bool
    let isActionPending: Bool
    var isNotResponding = false

    nonisolated static func == (lhs: MonitorProcessRow, rhs: MonitorProcessRow) -> Bool {
        lhs.row == rhs.row
            && lhs.isSelected == rhs.isSelected
            && lhs.isActionPending == rhs.isActionPending
            && lhs.isNotResponding == rhs.isNotResponding
    }

    var body: some View {
        MonitorRowChrome(
            frictionScore: row.frictionScore,
            isSelected: isSelected,
            isActionPending: isActionPending,
            helpText: row.helpText
        ) { _ in
            Image(systemName: "cpu")
                .font(AetowerDesign.Typography.compactData(size: 11))
                .foregroundStyle(AetowerDesign.Ink.tertiary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xxs) {
                Text(row.displayName)
                    .font(AetowerDesign.Typography.caption.weight(.medium))
                    .foregroundStyle(AetowerDesign.Ink.primary)
                    .lineLimit(1)

                Text(row.subtitle)
                    .font(AetowerDesign.Typography.metadata)
                    .foregroundStyle(AetowerDesign.Ink.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isNotResponding {
                NotRespondingBadge()
            }

            Text(row.cpuText)
                .font(AetowerDesign.Typography.data)
                .foregroundStyle(AetowerDesign.Ink.secondary)
                .lineLimit(1)
                .frame(width: 64, alignment: .center)

            Text(row.memoryText)
                .font(AetowerDesign.Typography.data)
                .foregroundStyle(AetowerDesign.Ink.secondary)
                .lineLimit(1)
                .frame(width: 84, alignment: .center)

            Text(row.threadsText)
                .font(AetowerDesign.Typography.compactData())
                .foregroundStyle(AetowerDesign.Ink.secondary)
                .lineLimit(1)
                .frame(width: 72, alignment: .center)

            Text(row.pidText)
                .font(AetowerDesign.Typography.compactData())
                .foregroundStyle(AetowerDesign.Ink.tertiary)
                .lineLimit(1)
                .frame(width: 72, alignment: .center)
        }
    }
}

struct GroupedEntityRow: View, Equatable {
    let row: MonitorGroupRowModel
    let isSelected: Bool
    let isExpanded: Bool
    let canExpand: Bool
    let isActionPending: Bool
    let onToggleExpansion: () -> Void
    var isNotResponding = false

    nonisolated static func == (lhs: GroupedEntityRow, rhs: GroupedEntityRow) -> Bool {
        lhs.row == rhs.row
            && lhs.isSelected == rhs.isSelected
            && lhs.isExpanded == rhs.isExpanded
            && lhs.canExpand == rhs.canExpand
            && lhs.isActionPending == rhs.isActionPending
            && lhs.isNotResponding == rhs.isNotResponding
    }

    var body: some View {
        MonitorRowChrome(
            frictionScore: row.frictionScore,
            isSelected: isSelected,
            isActionPending: isActionPending,
            helpText: row.helpText,
            trailingAction: disclosureAction
        ) { _ in
            Image(systemName: row.iconName)
                .font(.system(size: 11))
                .foregroundStyle(AetowerDesign.frictionColor(row.frictionScore).opacity(0.8))
                .frame(width: 16)

            Text(row.displayName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            ProcessOriginChip(summary: row.origin)

            if isNotResponding {
                NotRespondingBadge()
            }

            if let burdenLeaderText = row.burdenLeaderText {
                AetowerBadge(
                    burdenLeaderText,
                    tone: row.burdenLeaderSeverity?.color ?? AetowerDesign.Status.neutral,
                    size: .compact
                )
                    .help(row.burdenLeaderHelpText ?? "Burden leader in this grouped process tree.")
            }

            if let memberOverflowText = row.memberOverflowText {
                Text(memberOverflowText)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }

            MonitorMetricColumns(
                cpuText: row.cpuText,
                memoryText: row.memoryText,
                wakeupsText: row.wakeupsText,
                processCountText: row.processCountText
            ) {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                    Text(row.frictionText)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(AetowerDesign.frictionColor(row.frictionScore))
                        .contentTransition(.numericText())
                }
                .help("Aggregate burden for grouped processes.")
            }
        }
    }

    private var disclosureAction: MonitorRowTrailingAction? {
        guard canExpand else { return nil }
        return MonitorRowTrailingAction(
            systemImage: isExpanded ? "chevron.down" : "chevron.right",
            accessibilityLabel: isExpanded ? "Collapse grouped processes" : "Expand grouped processes",
            help: isExpanded ? "Collapse grouped processes" : "Show grouped processes inline",
            action: onToggleExpansion
        )
    }
}

private struct MonitorRowTrailingAction {
    let systemImage: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void
}

private struct MonitorRowChrome<Content: View>: View {
    let frictionScore: Float
    let isSelected: Bool
    let isActionPending: Bool
    let helpText: String
    let trailingAction: MonitorRowTrailingAction?
    @ViewBuilder var content: (Bool) -> Content
    @State private var isHovered = false

    init(
        frictionScore: Float,
        isSelected: Bool,
        isActionPending: Bool = false,
        helpText: String,
        trailingAction: MonitorRowTrailingAction? = nil,
        @ViewBuilder content: @escaping (Bool) -> Content
    ) {
        self.frictionScore = frictionScore
        self.isSelected = isSelected
        self.isActionPending = isActionPending
        self.helpText = helpText
        self.trailingAction = trailingAction
        self.content = content
    }

    var body: some View {
        HStack(spacing: 6) {
            content(isSelected || isHovered)

            trailingControl(isActive: isSelected || isHovered)
        }
        .opacity(isActionPending ? 0.48 : 1.0)
        .padding(.horizontal, AetowerDesign.Spacing.sm)
        .padding(.vertical, AetowerDesign.Spacing.xs)
        .frame(maxWidth: .infinity)
        .frame(height: MonitorRowLayout.height)
        .background(
            AetowerDesign.frictionColor(frictionScore)
                .opacity(frictionBackgroundOpacity),
            in: RoundedRectangle(cornerRadius: AetowerDesign.Radius.sm, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AetowerDesign.Radius.sm, style: .continuous)
                .stroke(
                    rowStrokeColor,
                    lineWidth: 1
                )
        )
        .onHover { isHovered = $0 }
        .help(helpText)
        .animation(AetowerDesign.Motion.quick, value: isHovered)
        .animation(AetowerDesign.Motion.quick, value: isActionPending)
    }

    @ViewBuilder
    private func trailingControl(isActive: Bool) -> some View {
        if isActionPending {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 16)
                .help("Process action in progress.")
        } else if let trailingAction {
            Button(action: trailingAction.action) {
                Image(systemName: trailingAction.systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.65))
                    .frame(width: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(trailingAction.accessibilityLabel)
            .help(trailingAction.help)
        } else {
            Image(systemName: "sidebar.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.55))
                .frame(width: 16)
        }
    }

    private var frictionBackgroundOpacity: Double {
        if isActionPending { return 0.08 }
        let base = min(Double(frictionScore) / 100.0, 1.0)
        if isSelected { return base * 0.12 + 0.04 }
        if isHovered { return base * 0.08 + 0.02 }
        return base * 0.05
    }

    private var rowStrokeColor: Color {
        if isActionPending {
            return AetowerDesign.Ink.tertiary.opacity(0.32)
        }
        return isSelected ? Color.accentColor.opacity(0.5) : .clear
    }
}

private struct MonitorMetricColumns<Friction: View>: View {
    let cpuText: String
    let memoryText: String
    let wakeupsText: String
    let processCountText: String
    @ViewBuilder var friction: () -> Friction

    var body: some View {
        Text(cpuText)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: MonitorColumnLayout.cpuWidth, alignment: .center)

        Text(memoryText)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: MonitorColumnLayout.memoryWidth, alignment: .center)

        Text(wakeupsText)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: MonitorColumnLayout.wakeupsWidth, alignment: .center)

        Label(processCountText, systemImage: "number")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.tertiary)
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
            .frame(width: MonitorColumnLayout.processCountWidth, alignment: .center)

        friction()
            .frame(width: MonitorColumnLayout.frictionWidth, alignment: .center)
    }
}
