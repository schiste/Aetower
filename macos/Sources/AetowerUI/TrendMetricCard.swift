import SwiftUI

enum MonitorChartLayout {
    static let rowHeight: CGFloat = 30
    static let height = 3 * rowHeight + 2 * AetowerDesign.Spacing.xs

    static func columns<Card>(_ cards: [Card]) -> [ArraySlice<Card>] {
        stride(from: 0, to: cards.count, by: 3).map { cards[$0...].prefix(3) }
    }
}

enum TrendMetricStyle {
    case friction
    case cpu
    case memory
    case disk
    case network
    case energy
    case wakeups
    case gpu

    var color: Color {
        switch self {
        case .friction: return AetowerDesign.Tone.friction
        case .cpu: return AetowerDesign.Tone.cpu
        case .memory: return AetowerDesign.Tone.memory
        case .disk: return AetowerDesign.Tone.disk
        case .network: return AetowerDesign.Tone.network
        case .energy: return AetowerDesign.Tone.energy
        case .wakeups: return AetowerDesign.Tone.wakeups
        case .gpu: return AetowerDesign.Tone.gpu
        }
    }
}

enum TrendMetricValueAppearance {
    case neutral
    case ok
    case warning
    case danger

    var weight: Font.Weight {
        warningSymbol == nil ? .regular : .bold
    }

    var warningSymbol: String? {
        switch self {
        case .warning: return "exclamationmark.triangle"
        case .danger: return "exclamationmark.octagon.fill"
        case .ok, .neutral: return nil
        }
    }
}

struct TrendMetricCard: View {
    let title: String
    let value: String
    let subtitle: String
    let samples: [Double]
    let style: TrendMetricStyle
    let valueAppearance: TrendMetricValueAppearance
    let minHeight: CGFloat
    let inline: Bool
    let sampleValueFormatter: (Double) -> String
    /// When set, the sparkline draws on a fixed `0...fixedCeiling` axis. `nil`
    /// keeps relative auto-scaling (the default for every caller except the
    /// Monitor rings in fixed-scaling mode).
    let fixedCeiling: Double?
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hoverX: CGFloat? = nil

    init(
        title: String,
        value: String,
        subtitle: String,
        samples: [Double],
        style: TrendMetricStyle,
        valueAppearance: TrendMetricValueAppearance = .neutral,
        sampleValueFormatter: @escaping (Double) -> String = TrendMetricCard.defaultSampleFormatter,
        minHeight: CGFloat = 104,
        inline: Bool = false,
        fixedCeiling: Double? = nil
    ) {
        self.title = title
        self.value = value
        self.subtitle = subtitle
        self.samples = samples
        self.style = style
        self.valueAppearance = valueAppearance
        self.sampleValueFormatter = sampleValueFormatter
        self.minHeight = minHeight
        self.inline = inline
        self.fixedCeiling = fixedCeiling
    }

    var body: some View {
        let compact = minHeight < 110
        GeometryReader { geometry in
            let inset = AetowerDesign.Size.metricInset
            let width = geometry.size.width - 2 * inset
            if inline {
                let labelWidth: CGFloat = 76
                let valueWidth: CGFloat = 85
                let pinWidth: CGFloat = 30
                let reserved = inset + labelWidth + valueWidth + pinWidth + 2 * AetowerDesign.Spacing.xs
                let plotWidth = max(32, geometry.size.width - reserved)
                HStack(spacing: AetowerDesign.Spacing.xs) {
                    metricLabel.frame(width: labelWidth, alignment: .leading)
                    plot.frame(width: plotWidth, height: 18)
                    reading(width: plotWidth, size: 13)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.leading, inset)
                .padding(.trailing, pinWidth)
                .frame(width: geometry.size.width, height: minHeight)
            } else {
                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
                    metricLabel.padding(.trailing, AetowerDesign.Spacing.xl)
                    reading(width: width, size: compact ? 19 : 23)
                    if !compact {
                        Text(subtitle)
                            .font(AetowerDesign.Typography.caption)
                            .foregroundStyle(AetowerDesign.Ink.secondary)
                            .lineLimit(minHeight >= 150 ? 2 : 1)
                    }
                    plot
                }
                .padding(inset)
                .frame(width: geometry.size.width, height: minHeight, alignment: .topLeading)
            }
        }
        .frame(height: minHeight)
        .monitorSurface(AetowerDesign.Surface.chart, contrast: contrast)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(summary)
        .help(summary)
    }

    private var metricLabel: some View {
        HStack(spacing: AetowerDesign.Spacing.xs) {
            Text(title)
                .font(AetowerDesign.Typography.body.weight(valueAppearance.weight))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
            if let symbol = valueAppearance.warningSymbol {
                Image(systemName: symbol).font(AetowerDesign.Typography.caption)
            }
        }
    }

    private func reading(width: CGFloat, size: CGFloat) -> some View {
        let index = hoverX.flatMap { MetricCursor.index(x: $0, width: width, count: samples.count) }
        return Text(index.map { sampleValueFormatter(samples[$0]) } ?? value)
            .font(AetowerDesign.Typography.metricValue(size: size, weight: valueAppearance.weight))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .foregroundStyle(AetowerDesign.Ink.primary)
    }

    private var plot: some View {
        MetricCardSparkline(samples: samples, color: style.color, hoverX: hoverX, fixedCeiling: fixedCeiling)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): hoverX = location.x
                case .ended: hoverX = nil
                }
            }
            .accessibilityHidden(true)
    }

    private var summary: String {
        var parts = [value]
        switch valueAppearance {
        case .warning: parts.append("Elevated")
        case .danger: parts.append("High")
        case .neutral, .ok: break
        }
        if samples.count > 1, let low = samples.min(), let high = samples.max() {
            parts.append("Low \(sampleValueFormatter(low)), high \(sampleValueFormatter(high))")
        }
        parts.append(subtitle)
        return parts.joined(separator: ". ")
    }

    nonisolated private static func defaultSampleFormatter(_ value: Double) -> String {
        if value >= 1_000_000_000 {
            return String(format: "%.1fG", value / 1_000_000_000)
        } else if value >= 1_000_000 {
            return String(format: "%.1fM", value / 1_000_000)
        } else if value >= 1000 {
            return String(format: "%.0f", value)
        } else {
            return String(format: "%.1f", value)
        }
    }
}
