import SwiftUI

struct StorageBrowseToolBand<Actions: View>: View {
    @Bindable var browse: StorageBrowseState
    let badges: [AetowerToolBadgeItem]
    @ViewBuilder var actions: Actions

    var body: some View {
        AetowerTabToolBand(
            searchText: $browse.searchText,
            searchPrompt: "Search storage artifacts and paths",
            searchWidth: 300
        ) {
            EmptyView()
        } filterTools: {
            EmptyView()
        } badges: {
            AetowerToolBadgeGroup(badges, visibleCount: 4)
        } actions: {
            actions
        }
    }
}

struct StorageBrowsePickers: View {
    @Bindable var browse: StorageBrowseState

    var body: some View {
        HStack(spacing: AetowerDesign.Spacing.md) {
            Picker("List filter", selection: $browse.filter) {
                ForEach(StorageFilter.allCases) { filter in
                    Text(filter.label).tag(filter)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 180)

            Picker("Table scope", selection: $browse.scope) {
                ForEach(StorageArtifactScope.allCases) { scope in
                    Text(scope.label).tag(scope)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 180)

            Picker("Sort", selection: $browse.sort) {
                ForEach(StorageArtifactSort.allCases) { sort in
                    Text(sort.label).tag(sort)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 180)
        }
    }
}

struct StorageExplorerTable<Row: View>: View {
    let state: AppState
    let browse: StorageBrowseState
    let visibleItems: @MainActor () -> [StorageHygieneItemModel]
    @ViewBuilder var row: @MainActor (StorageHygieneItemModel, Bool) -> Row

    private struct ReportKey: Equatable {
        let capturedAtMillis: UInt64
        let roots: [String]
    }

    private var currentReportKey: ReportKey? {
        state.storageHygieneReport.map { report in
            ReportKey(capturedAtMillis: report.capturedAtMillis, roots: report.roots)
        }
    }

    var body: some View {
        let reportKey = currentReportKey
        VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
            if let error = state.storageItemsPageError {
                storageItemsPageErrorBanner(error)
            }
            if let page = state.storageItemsPage {
                storageServerExplorerTable(page)
            } else if state.storageItemsPageIsLoading || state.storageItemsPageError == nil {
                ContentUnavailableView(
                    "Loading indexed storage page",
                    systemImage: "list.bullet.rectangle",
                    description: Text("Aetower is fetching a small server-side page instead of sorting the full scan on the UI thread.")
                )
            } else {
                // Fallback for the first paint and for older engines that do
                // not serve the items-page endpoint: the in-memory top-K
                // report slice with client-side sort/filter/paging.
                storageLocalExplorerTable()
            }
        }
        .overlay(alignment: .center) {
            if state.storageItemsPageIsLoading {
                ProgressView("Loading page…")
                    .controlSize(.small)
                    .padding(AetowerDesign.Spacing.md)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .task(id: reportKey) {
            guard !Task.isCancelled, let reportKey, reportKey == currentReportKey else { return }
            state.loadStorageItemsPage(
                offset: state.storageItemsPage?.offset ?? 0,
                sortKey: state.storageItemsPageSortKey,
                sortDescending: state.storageItemsPageSortDescending
            )
        }
    }

    private func storageItemsPageErrorBanner(_ message: String) -> some View {
        HStack(spacing: AetowerDesign.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(AetowerDesign.Status.warning)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Retry") {
                state.loadStorageItemsPage(
                    offset: state.storageItemsPage?.offset ?? 0,
                    sortKey: state.storageItemsPageSortKey,
                    sortDescending: state.storageItemsPageSortDescending,
                    force: true
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(state.storageItemsPageIsLoading)
        }
        .padding(AetowerDesign.Spacing.sm)
        .background(AetowerDesign.Status.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func storageServerExplorerTable(_ page: StorageHygieneItemsPageModel) -> some View {
        let (query, visibleItems) = browse.serverItems(page.items)
        let pageLimit = max(1, page.limit)
        let firstRow = page.items.isEmpty ? page.offset : page.offset + 1
        let lastRow = page.offset + page.items.count

        return VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
            HStack(spacing: AetowerDesign.Spacing.sm) {
                if let total = page.totalAvailable {
                    AetowerBadge("rows \(firstRow)-\(lastRow) of \(total)", tone: AetowerDesign.Tone.disk)
                } else {
                    AetowerBadge("rows \(firstRow)-\(lastRow)", tone: AetowerDesign.Tone.disk)
                }
                if !query.isEmpty {
                    AetowerBadge("\(visibleItems.count) match on this page", tone: AetowerDesign.Tone.memory)
                }
                Text("Sorted server-side from the storage index; click a column to re-sort. Search filters current page.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Previous") {
                    state.loadStorageItemsPage(
                        offset: max(0, page.offset - pageLimit),
                        limit: pageLimit,
                        sortKey: state.storageItemsPageSortKey,
                        sortDescending: state.storageItemsPageSortDescending
                    )
                }
                .disabled(page.offset == 0 || state.storageItemsPageIsLoading)
                Button("Next") {
                    state.loadStorageItemsPage(
                        offset: page.offset + pageLimit,
                        limit: pageLimit,
                        sortKey: state.storageItemsPageSortKey,
                        sortDescending: state.storageItemsPageSortDescending
                    )
                }
                .disabled(!page.hasMore || state.storageItemsPageIsLoading)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if visibleItems.isEmpty {
                ContentUnavailableView(
                    "No matching items",
                    systemImage: "list.bullet.rectangle",
                    description: Text(
                        query.isEmpty
                            ? "This page is empty. Move to another page or run a scan."
                            : "No rows on this page match the search; it filters the current page only."
                    )
                )
            } else {
                LazyVStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
                    storageExplorerTableHeader(pageLimit: pageLimit)
                    ForEach(visibleItems) { item in
                        row(item, true)
                    }
                }
            }
        }
    }

    private func storageExplorerTableHeader(pageLimit: Int? = nil) -> some View {
        HStack(spacing: AetowerDesign.Spacing.sm) {
            storageExplorerColumn("Item", key: "path", pageLimit: pageLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
            storageExplorerColumn("Tier", key: "tier", pageLimit: pageLimit)
                .frame(width: 88, alignment: .center)
            storageExplorerColumn("Kind", key: "kind", pageLimit: pageLimit)
                .frame(width: 92, alignment: .center)
            if let pageLimit {
                storageExplorerColumn("Score", key: "score", pageLimit: pageLimit)
                    .frame(width: 56, alignment: .trailing)
            }
            storageExplorerColumn("Size", key: "size", pageLimit: pageLimit)
                .frame(width: 80, alignment: .trailing)
            Text("Actions")
                .frame(width: 52, alignment: .trailing)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, AetowerDesign.Spacing.sm)
    }

    @ViewBuilder
    private func storageExplorerColumn(_ label: String, key: String, pageLimit: Int?) -> some View {
        if let pageLimit {
            storageExplorerSortButton(label, key: key, pageLimit: pageLimit)
        } else {
            Text(label)
        }
    }

    private func storageExplorerSortButton(_ label: String, key: String, pageLimit: Int) -> some View {
        let isActive = state.storageItemsPageSortKey == key
        return Button {
            let descending = isActive
                ? !state.storageItemsPageSortDescending
                : key == "size" || key == "score"
            state.loadStorageItemsPage(
                offset: 0,
                limit: pageLimit,
                sortKey: key,
                sortDescending: descending
            )
        } label: {
            HStack(spacing: 2) {
                Text(label)
                if isActive {
                    Image(systemName: state.storageItemsPageSortDescending ? "arrow.down" : "arrow.up")
                        .font(.system(size: 8, weight: .bold))
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(state.storageItemsPageIsLoading)
        .help("Sort by \(label.lowercased()) (server-side)")
    }

    private func storageLocalExplorerTable() -> some View {
        let (pageItems, total, page, pageCount) = browse.localPage(in: visibleItems())

        return VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
            HStack(spacing: AetowerDesign.Spacing.sm) {
                AetowerBadge("\(total) visible", tone: AetowerDesign.Tone.disk)
                AetowerBadge("Page \(page + 1)/\(pageCount)", tone: AetowerDesign.Tone.memory)
                Text("Sort/filter uses the same controls as Raw artifacts; MCP item pages now expose sort + offset for agent clients.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Previous") {
                    browse.pageIndex = max(0, page - 1)
                }
                .disabled(page == 0)
                Button("Next") {
                    browse.pageIndex = min(pageCount - 1, page + 1)
                }
                .disabled(page >= pageCount - 1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if pageItems.isEmpty {
                ContentUnavailableView(
                    "No matching items",
                    systemImage: "list.bullet.rectangle",
                    description: Text("Change the filter, search text, or scan root.")
                )
            } else {
                LazyVStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
                    storageExplorerTableHeader()
                    ForEach(pageItems) { item in
                        row(item, false)
                    }
                }
            }
        }
    }
}

struct StorageRawArtifacts<Row: View, Header: View>: View {
    @Bindable var browse: StorageBrowseState
    let visibleItems: @MainActor () -> [StorageHygieneItemModel]
    @ViewBuilder var row: @MainActor (StorageHygieneItemModel) -> Row
    @ViewBuilder var label: @MainActor (Int) -> Header

    var body: some View {
        let candidates = visibleItems()
        DisclosureGroup(isExpanded: $browse.rawExpanded) {
            if browse.rawExpanded {
                let visibleItems = browse.localItems(candidates)
                VStack(alignment: .leading, spacing: AetowerDesign.Spacing.md) {
                    HStack(spacing: AetowerDesign.Spacing.sm) {
                        Picker("Artifact scope", selection: $browse.scope) {
                            ForEach(StorageArtifactScope.allCases) { scope in
                                Text(scope.label).tag(scope)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)

                        Picker("Sort artifacts", selection: $browse.sort) {
                            ForEach(StorageArtifactSort.allCases) { sort in
                                Text(sort.label).tag(sort)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)

                        Spacer()

                        Text("\(visibleItems.count) visible of \(candidates.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if visibleItems.isEmpty {
                        ContentUnavailableView(
                            "No matching artifacts",
                            systemImage: "line.3.horizontal.decrease.circle",
                            description: Text("Change the filter, search text, root, or depth and scan again.")
                        )
                    } else {
                        LazyVStack(alignment: .leading, spacing: AetowerDesign.Spacing.sm) {
                            ForEach(visibleItems.prefix(120)) { item in
                                row(item)
                            }
                        }
                        if visibleItems.count > 120 {
                            AetowerInfoBanner(
                                "Showing the first 120 matching artifacts. Use the Explore table for paged server-side browsing.",
                                systemImage: "line.3.horizontal.decrease.circle",
                                tone: AetowerDesign.Status.neutral,
                                level: .card
                            )
                        }
                    }
                }
                .padding(.top, AetowerDesign.Spacing.sm)
            }
        } label: {
            label(candidates.count)
        }
    }
}
