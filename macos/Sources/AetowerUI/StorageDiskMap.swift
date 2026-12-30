import SwiftUI

struct StorageDiskMap<Table: View>: View {
    @Bindable var navigation: StorageMapState
    let roots: [StorageTreemapNodeModel]
    let reveal: @MainActor (String) -> Void
    @ViewBuilder var table: @MainActor () -> Table

    var body: some View {
        VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
            HStack(alignment: .center, spacing: AetowerDesign.Spacing.md) {
                Label("Full disk map and advanced explorer", systemImage: "square.grid.3x3.topleft.filled")
                    .font(AetowerDesign.Typography.sectionTitle)
                Spacer()
                Picker("", selection: $navigation.mode) {
                    ForEach(StorageVisualExplorerMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .accessibilityLabel("Storage view")
                .frame(width: 220)
            }

            Text("Choose a folder to explore its contents or a file to reveal it in Finder.")
                .font(AetowerDesign.Typography.caption)
                .foregroundStyle(AetowerDesign.Storage.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)

            switch navigation.mode {
            case .table:
                table()
            case .fullDisk:
                storageFullDiskExplorer()
            case .treemap:
                storageTreemapExplorer()
            }
        }
        .padding(AetowerDesign.Spacing.lg)
    }

    private func storageFullDiskExplorer() -> some View {
        let (breadcrumbs, nodes, totalBytes) = navigation.level(in: roots)
        let preferredUnitBytes = storageCubePreferredUnitBytes(for: breadcrumbs.last)
        let projection = storageCubeProjection(for: nodes, preferredUnitBytes: preferredUnitBytes)
        let cubeBinsByNodeID = Dictionary(
            projection.bins.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )

        return VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
            storageTreemapNavigationBar(
                breadcrumbs: breadcrumbs,
                blockCount: nodes.count,
                totalBytes: totalBytes,
                totalLabel: breadcrumbs.last?.label ?? "Full disk"
            )

            if nodes.isEmpty {
                ContentUnavailableView(
                    "No full disk map yet",
                    systemImage: "square.grid.3x3",
                    description: Text("Run a scan with storage candidates, then return to Full disk.")
                )
                .frame(maxWidth: .infinity)
            } else {
                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.sm) {
                    HStack(spacing: AetowerDesign.Spacing.sm) {
                        AetowerBadge("1 cube = \(storageFileSize(projection.unitBytes))", tone: AetowerDesign.Tone.disk)
                        if projection.unitBytes > preferredUnitBytes {
                            AetowerBadge("scaled from \(storageFileSize(preferredUnitBytes))", tone: AetowerDesign.Status.warning)
                        }
                        AetowerBadge("\(projection.totalCubes) cube\(projection.totalCubes == 1 ? "" : "s")", tone: AetowerDesign.Tone.memory)
                        AetowerBadge("rounded up", tone: AetowerDesign.Status.warning)
                        Spacer()
                    }

                    GeometryReader { proxy in
                        let bounds = CGRect(origin: .zero, size: proxy.size)
                        let layouts = storageProportionalTreemapLayouts(for: nodes, in: bounds)
                        ZStack(alignment: .topLeading) {
                            ForEach(layouts) { layout in
                                storageFullDiskBlock(
                                    layout,
                                    displayedTotalBytes: totalBytes,
                                    cubeBin: cubeBinsByNodeID[layout.node.id]
                                )
                            }
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    .frame(minHeight: 360, idealHeight: 460)
                    .clipShape(AetowerDesign.Storage.mapClip)

                    HStack(spacing: AetowerDesign.Spacing.sm) {
                        Label("Area is proportional to displayed bytes", systemImage: "ruler")
                        Text("Cubes show rounded byte units inside each folder. Click a folder to drill down; click a leaf to reveal it in Finder.")
                    }
                    .font(AetowerDesign.Typography.caption)
                    .foregroundStyle(AetowerDesign.Ink.secondary)
                }
            }
        }
    }

    private func storageTreemapExplorer() -> some View {
        let (breadcrumbs, nodes, totalBytes) = navigation.level(in: roots)

        return VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
            HStack(spacing: AetowerDesign.Spacing.sm) {
                if navigation.isExpanded {
                    storageTreemapNavigationBar(
                        breadcrumbs: breadcrumbs,
                        blockCount: nodes.count,
                        totalBytes: totalBytes,
                        totalLabel: breadcrumbs.last?.label ?? "All roots"
                    )
                } else {
                    Label("Treemap is idle until requested.", systemImage: "pause.circle")
                        .font(AetowerDesign.Typography.caption)
                        .foregroundStyle(AetowerDesign.Storage.secondaryLabel)
                    Spacer()
                    Button {
                        navigation.isExpanded = true
                    } label: {
                        Label("Load visual map", systemImage: "square.grid.3x3")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(roots.isEmpty)
                }
            }

            if navigation.isExpanded {
                if nodes.isEmpty {
                    ContentUnavailableView(
                        "No visual map yet",
                        systemImage: "square.grid.3x3",
                        description: Text("Run a scan with storage candidates, then load the map again.")
                    )
                    .frame(maxWidth: .infinity)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 150), spacing: AetowerDesign.Spacing.sm)],
                        alignment: .leading,
                        spacing: AetowerDesign.Spacing.sm
                    ) {
                        ForEach(nodes) { node in
                            storageTreemapBlock(node, totalBytes: totalBytes)
                        }
                    }
                }
            }
        }
    }

    private func storageTreemapNavigationBar(
        breadcrumbs: [StorageTreemapNodeModel],
        blockCount: Int,
        totalBytes: UInt64,
        totalLabel: String
    ) -> some View {
        HStack(spacing: AetowerDesign.Spacing.sm) {
            Button("All roots") {
                navigation.selectedID = nil
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            ForEach(breadcrumbs) { node in
                Image(systemName: "chevron.right")
                    .accessibilityHidden(true)
                    .font(AetowerDesign.Typography.metadata)
                    .foregroundStyle(AetowerDesign.Storage.tertiaryLabel)
                Button(node.label) {
                    navigation.selectedID = node.id
                }
                .buttonStyle(.borderless)
                .accessibilityAddTraits(navigation.selectedID == node.id ? .isSelected : [])
                .controlSize(.small)
            }

            Spacer()
            AetowerBadge(totalLabel, tone: AetowerDesign.Tone.disk)
            AetowerBadge("\(blockCount) block\(blockCount == 1 ? "" : "s")", tone: AetowerDesign.Tone.disk)
            AetowerBadge(storageFileSize(totalBytes), tone: AetowerDesign.Tone.memory)
        }
    }

    private func storageFullDiskBlock(
        _ layout: StorageTreemapLayout,
        displayedTotalBytes: UInt64,
        cubeBin: StorageCubeProjectionBin?
    ) -> some View {
        let node = layout.node
        let color = storageTreemapColor(node.colorKey)
        let rect = layout.rect
        let share = displayedTotalBytes == 0 ? 0 : Double(node.sizeBytes) / Double(displayedTotalBytes)
        let isTiny = rect.width < 72 || rect.height < 58
        let isCompact = rect.width < 150 || rect.height < 104
        let insetRect = rect.insetBy(dx: 2, dy: 2)
        let usableRect = insetRect.width > 0 && insetRect.height > 0 ? insetRect : rect

        return Button {
            if !node.children.isEmpty {
                navigation.selectedID = node.id
            } else {
                reveal(node.path)
            }
        } label: {
            ZStack(alignment: .topLeading) {
                AetowerDesign.Storage.tile.fill(AetowerDesign.Storage.tileGradient(color, expanded: true))
                storageFullDiskCubeCanvas(
                    cubeCount: cubeBin?.cubeCount ?? 0,
                    color: color,
                    isTiny: isTiny
                )
                AetowerDesign.Storage.tileBorder(color, expanded: true)

                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
                    HStack(alignment: .top, spacing: AetowerDesign.Spacing.xs) {
                        AetowerStorageSymbol(name: storageTreemapIcon(node), tone: color)
                        if !isTiny {
                            Text(node.label)
                                .font(AetowerDesign.Typography.caption.weight(.semibold))
                                .lineLimit(isCompact ? 1 : 2)
                        }
                    }

                    if !isTiny {
                        Spacer(minLength: AetowerDesign.Spacing.xs)
                        Text(storageFileSize(node.sizeBytes))
                            .font(AetowerDesign.Typography.metricValue(size: isCompact ? 14 : 18, weight: .semibold))
                            .lineLimit(1)
                        Text("\(Int((share * 100).rounded()))% of displayed total")
                            .font(AetowerDesign.Typography.caption)
                            .foregroundStyle(AetowerDesign.Ink.secondary)
                            .lineLimit(1)
                        if let cubeBin {
                            Text("\(cubeBin.cubeCount) cube\(cubeBin.cubeCount == 1 ? "" : "s")")
                                .font(AetowerDesign.Typography.caption)
                                .foregroundStyle(AetowerDesign.Ink.tertiary)
                                .lineLimit(1)
                        }
                    }

                    if !isCompact {
                        Text("\(node.itemCount) item\(node.itemCount == 1 ? "" : "s") · \(node.fileType)")
                            .font(AetowerDesign.Typography.caption)
                            .foregroundStyle(AetowerDesign.Ink.tertiary)
                            .lineLimit(1)
                        if node.hasMore {
                            Text("Grouped overflow")
                                .font(AetowerDesign.Typography.caption.weight(.medium))
                                .foregroundStyle(AetowerDesign.Ink.secondary)
                        }
                    }
                }
                .padding(isTiny ? AetowerDesign.Spacing.xs : AetowerDesign.Spacing.sm)
            }
            .frame(width: max(0, usableRect.width), height: max(0, usableRect.height))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .position(x: usableRect.midX, y: usableRect.midY)
        .accessibilityLabel(node.label)
        .accessibilityValue("\(storageFileSize(node.sizeBytes)), \(Int((share * 100).rounded())) percent of displayed total")
        .accessibilityHint(node.children.isEmpty ? "Reveal in Finder" : "Show contents")
        .help("\(node.path) · \(storageFileSize(node.sizeBytes)) · \(Int((share * 100).rounded()))% of displayed total")
    }

    private func storageFullDiskCubeCanvas(
        cubeCount: Int,
        color: Color,
        isTiny: Bool
    ) -> some View {
        Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: true) { context, size in
            guard cubeCount > 0, size.width > 0, size.height > 0 else { return }
            let layout = storageCubeGridLayout(cubeCount: cubeCount, in: size)
            guard layout.cubeSize > 0 else { return }
            for index in 0 ..< cubeCount {
                var rect = storageCubeRect(index: index, layout: layout)
                rect = rect.insetBy(dx: max(0, min(0.35, rect.width * 0.08)), dy: max(0, min(0.35, rect.height * 0.08)))
                guard rect.width > 0, rect.height > 0 else { continue }
                context.fill(
                    Path(roundedRect: rect, cornerRadius: min(3, rect.width / 4)),
                    with: .color(color.opacity(isTiny ? 0.34 : 0.50))
                )
            }
        }
        .allowsHitTesting(false)
    }

    private func storageTreemapBlock(_ node: StorageTreemapNodeModel, totalBytes: UInt64) -> some View {
        let ratio = totalBytes == 0 ? 0 : Double(node.sizeBytes) / Double(totalBytes)
        let height = min(210, max(86, 86 + ratio * 320))
        let color = storageTreemapColor(node.colorKey)
        return Button {
            if !node.children.isEmpty {
                navigation.selectedID = node.id
            } else {
                reveal(node.path)
            }
        } label: {
            VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
                HStack(alignment: .top, spacing: AetowerDesign.Spacing.xs) {
                    AetowerStorageSymbol(name: storageTreemapIcon(node), tone: color)
                    Text(node.label)
                        .font(AetowerDesign.Typography.caption.weight(.semibold))
                        .lineLimit(2)
                    Spacer(minLength: AetowerDesign.Spacing.xs)
                }
                Spacer(minLength: AetowerDesign.Spacing.sm)
                Text(storageFileSize(node.sizeBytes))
                    .font(AetowerDesign.Typography.metricValue(size: 18, weight: .semibold))
                Text("\(node.itemCount) item\(node.itemCount == 1 ? "" : "s") · \(node.fileType)")
                    .font(AetowerDesign.Typography.metadata)
                    .foregroundStyle(AetowerDesign.Storage.secondaryLabel)
                    .lineLimit(1)
                if node.hasMore {
                    Text("Grouped overflow")
                        .font(AetowerDesign.Typography.metadata.weight(.medium))
                        .foregroundStyle(AetowerDesign.Storage.secondaryLabel)
                }
            }
            .padding(AetowerDesign.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
            .background(AetowerDesign.Storage.tileGradient(color, expanded: false), in: AetowerDesign.Storage.tile)
            .overlay(AetowerDesign.Storage.tileBorder(color, expanded: false))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(node.label)
        .accessibilityValue("\(storageFileSize(node.sizeBytes)), \(node.itemCount) items, \(node.fileType)")
        .accessibilityHint(node.children.isEmpty ? "Reveal in Finder" : "Show contents")
        .help(node.path)
    }

    private func storageCubeProjection(
        for nodes: [StorageTreemapNodeModel],
        preferredUnitBytes: UInt64
    ) -> StorageCubeProjection {
        StorageCubeProjectionBuilder.build(
            inputs: nodes
                .filter { $0.sizeBytes > 0 }
                .sorted { left, right in
                    left.sizeBytes == right.sizeBytes ? left.label < right.label : left.sizeBytes > right.sizeBytes
                }
                .map { StorageCubeProjectionInput(id: $0.id, sizeBytes: $0.sizeBytes) },
            maxCubes: 2400,
            preferredUnitBytes: preferredUnitBytes
        )
    }

    private func storageCubePreferredUnitBytes(for selectedNode: StorageTreemapNodeModel?) -> UInt64 {
        let mib = UInt64(1024 * 1024)
        guard let selectedNode else { return 50 * mib }
        switch selectedNode.depth {
        case 0: return 10 * mib
        case 1: return 5 * mib
        case 2: return 1 * mib
        default: return 256 * 1024
        }
    }

    private func storageProportionalTreemapLayouts(
        for nodes: [StorageTreemapNodeModel],
        in bounds: CGRect
    ) -> [StorageTreemapLayout] {
        let visibleNodes = nodes
            .filter { $0.sizeBytes > 0 }
            .sorted { left, right in
                if left.sizeBytes == right.sizeBytes {
                    return left.label < right.label
                }
                return left.sizeBytes > right.sizeBytes
            }
        let totalBytes = visibleNodes.reduce(UInt64(0)) { total, node in
            storageByteSum(total, node.sizeBytes)
        }
        guard totalBytes > 0, bounds.width > 0, bounds.height > 0 else {
            return []
        }
        return storageSliceTreemapLayouts(
            for: visibleNodes,
            totalBytes: totalBytes,
            in: bounds
        )
    }

    private func storageSliceTreemapLayouts(
        for nodes: [StorageTreemapNodeModel],
        totalBytes: UInt64,
        in bounds: CGRect
    ) -> [StorageTreemapLayout] {
        guard !nodes.isEmpty, totalBytes > 0 else { return [] }
        if nodes.count == 1 {
            return [StorageTreemapLayout(node: nodes[0], rect: bounds)]
        }

        let splitIndex = storageTreemapSplitIndex(for: nodes, targetBytes: totalBytes / 2)
        let firstNodes = Array(nodes.prefix(splitIndex))
        let secondNodes = Array(nodes.dropFirst(splitIndex))
        let firstBytes = firstNodes.reduce(UInt64(0)) { total, node in
            storageByteSum(total, node.sizeBytes)
        }
        let firstRatio = CGFloat(Double(firstBytes) / Double(totalBytes))

        let firstRect: CGRect
        let secondRect: CGRect
        if bounds.width >= bounds.height {
            let firstWidth = bounds.width * firstRatio
            firstRect = CGRect(x: bounds.minX, y: bounds.minY, width: firstWidth, height: bounds.height)
            secondRect = CGRect(
                x: bounds.minX + firstWidth,
                y: bounds.minY,
                width: max(0, bounds.width - firstWidth),
                height: bounds.height
            )
        } else {
            let firstHeight = bounds.height * firstRatio
            firstRect = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: firstHeight)
            secondRect = CGRect(
                x: bounds.minX,
                y: bounds.minY + firstHeight,
                width: bounds.width,
                height: max(0, bounds.height - firstHeight)
            )
        }

        return storageSliceTreemapLayouts(for: firstNodes, totalBytes: firstBytes, in: firstRect)
            + storageSliceTreemapLayouts(
                for: secondNodes,
                totalBytes: totalBytes >= firstBytes ? totalBytes - firstBytes : 0,
                in: secondRect
            )
    }

    private func storageTreemapSplitIndex(
        for nodes: [StorageTreemapNodeModel],
        targetBytes: UInt64
    ) -> Int {
        var accumulated: UInt64 = 0
        for index in nodes.indices.dropLast() {
            let next = storageByteSum(accumulated, nodes[index].sizeBytes)
            if next >= targetBytes {
                return max(1, index + 1)
            }
            accumulated = next
        }
        return max(1, nodes.count / 2)
    }

    private func storageTreemapIcon(_ node: StorageTreemapNodeModel) -> String {
        if node.nodeType == "root" {
            return "externaldrive"
        }
        if !node.children.isEmpty {
            return "folder"
        }
        switch node.colorKey {
        case "xcode": return "hammer"
        case "rust": return "gearshape.2"
        case "node": return "network"
        case "docker": return "shippingbox"
        case "app": return "app.dashed"
        case "system": return "internaldrive"
        case "log": return "doc.text"
        case "risky": return "exclamationmark.triangle"
        default: return "doc"
        }
    }

    private func storageTreemapColor(_ key: String) -> Color {
        switch key {
        case "xcode": return .blue
        case "rust": return .orange
        case "node": return .green
        case "docker": return .cyan
        case "app": return .pink
        case "system": return .indigo
        case "log": return .gray
        case "file": return AetowerDesign.Tone.disk
        case "expensive": return AetowerDesign.Status.warning
        case "risky": return AetowerDesign.Status.error
        default: return AetowerDesign.Tone.memory
        }
    }
}

private struct StorageTreemapLayout: Identifiable {
    let node: StorageTreemapNodeModel
    let rect: CGRect

    var id: String {
        node.id
    }
}

private struct StorageCubeGridLayout {
    let columns: Int
    let cubeSize: CGFloat
    let gap: CGFloat
    let origin: CGPoint
    let cubeCount: Int
}

private func storageCubeGridLayout(
    cubeCount: Int,
    in size: CGSize
) -> StorageCubeGridLayout {
    guard cubeCount > 0, size.width > 0, size.height > 0 else {
        return StorageCubeGridLayout(columns: 1, cubeSize: 0, gap: 0, origin: .zero, cubeCount: 0)
    }

    let aspect = max(0.25, min(4.0, Double(size.width / max(1, size.height))))
    let columns = max(1, Int(ceil(sqrt(Double(cubeCount) * aspect))))
    let rows = max(1, Int(ceil(Double(cubeCount) / Double(columns))))
    let coarseGap = CGFloat(2)
    let coarseCubeSize = min(
        (size.width - coarseGap * CGFloat(max(0, columns - 1))) / CGFloat(columns),
        (size.height - coarseGap * CGFloat(max(0, rows - 1))) / CGFloat(rows)
    )
    let gap = coarseCubeSize < 6 ? CGFloat(1) : coarseGap
    let cubeSize = max(
        1,
        min(
            (size.width - gap * CGFloat(max(0, columns - 1))) / CGFloat(columns),
            (size.height - gap * CGFloat(max(0, rows - 1))) / CGFloat(rows)
        )
    )
    let gridWidth = cubeSize * CGFloat(columns) + gap * CGFloat(max(0, columns - 1))
    let gridHeight = cubeSize * CGFloat(rows) + gap * CGFloat(max(0, rows - 1))
    return StorageCubeGridLayout(
        columns: columns,
        cubeSize: cubeSize,
        gap: gap,
        origin: CGPoint(
            x: max(0, (size.width - gridWidth) / 2),
            y: max(0, (size.height - gridHeight) / 2)
        ),
        cubeCount: cubeCount
    )
}

private func storageCubeRect(index: Int, layout: StorageCubeGridLayout) -> CGRect {
    guard layout.columns > 0, index >= 0, index < layout.cubeCount else { return .zero }
    let row = index / layout.columns
    let column = index % layout.columns
    return CGRect(
        x: layout.origin.x + CGFloat(column) * (layout.cubeSize + layout.gap),
        y: layout.origin.y + CGFloat(row) * (layout.cubeSize + layout.gap),
        width: layout.cubeSize,
        height: layout.cubeSize
    )
}
