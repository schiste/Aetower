import SwiftUI

extension AetowerDesign {
    @MainActor
    enum Storage {
        // Preserve the enclosing label hierarchy, including selected rows.
        static let secondaryLabel: HierarchicalShapeStyle = .secondary
        static let tertiaryLabel: HierarchicalShapeStyle = .tertiary
        static let sortIndicator = Font.system(size: 8, weight: .bold)

        static let artifactTitle = Font.subheadline.weight(.semibold)
        static let detailSpacing: CGFloat = 3
        static let artifactRow = RoundedRectangle(cornerRadius: 14, style: .continuous)
        static let compactRow = RoundedRectangle(cornerRadius: 10, style: .continuous)
        static let mapClip = RoundedRectangle(cornerRadius: 18, style: .continuous)
        static let tile = RoundedRectangle(cornerRadius: Radius.lg, style: .continuous)

        static func tileGradient(_ color: Color, expanded: Bool) -> LinearGradient {
            LinearGradient(
                colors: [color.opacity(expanded ? 0.22 : 0.24), color.opacity(expanded ? 0.06 : 0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }

        static func tileBorder(_ color: Color, expanded: Bool) -> some View {
            tile.stroke(color.opacity(expanded ? 0.28 : 0.22), lineWidth: Stroke.hairline)
        }

        @ViewBuilder
        static func loadingPage(_ active: Bool) -> some View {
            if active {
                ProgressView("Loading page…")
                    .controlSize(.small)
                    .padding(Spacing.md)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
            }
        }
    }
}

struct AetowerStorageSymbol: View {
    let name: String
    let tone: Color

    var body: some View {
        Image(systemName: name).foregroundStyle(tone)
    }
}

struct AetowerStorageFlag: View {
    private let title: LocalizedStringKey
    private let tone: Color?

    init(_ title: LocalizedStringKey, tone: Color? = nil) {
        self.title = title
        self.tone = tone
    }

    var body: some View {
        Group {
            if let tone {
                Text(title).foregroundStyle(tone)
            } else {
                Text(title).foregroundStyle(AetowerDesign.Storage.secondaryLabel)
            }
        }
        .font(AetowerDesign.Typography.metadataStrong)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tone?.opacity(0.12) ?? AetowerDesign.Surface.badge, in: Capsule())
    }
}
