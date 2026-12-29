import Foundation
import Observation

/// Shared by the tool band, scan settings and browsing panes of one Storage view.
@MainActor
@Observable
final class StorageBrowseState {
    var searchText = ""
    var filter: StorageFilter = .attention
    var scope: StorageArtifactScope = .all
    var sort: StorageArtifactSort = .largest
    var pageIndex = 0
    var rawExpanded = false

    func focus(filter: StorageFilter, scope: StorageArtifactScope, sort: StorageArtifactSort, search: String) {
        self.filter = filter
        self.scope = scope
        self.sort = sort
        searchText = search
    }

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The index owns ordering and pagination. Only search its current page.
    func serverItems(_ items: [StorageHygieneItemModel]) -> (query: String, matches: [StorageHygieneItemModel]) {
        let query = self.query
        return (query, query.isEmpty ? items : items.filter { storageItemMatchesSearch($0, query: query) })
    }

    func localItems(_ candidates: [StorageHygieneItemModel]) -> [StorageHygieneItemModel] {
        let query = self.query
        let filter = self.filter
        let scope = self.scope
        return candidates.filter { item in
            filter.matches(item)
                && scope.matches(item)
                && (query.isEmpty || storageItemMatchesSearch(item, query: query))
        }
        .sorted(by: sort.areInIncreasingOrder)
    }

    /// Narrowing a search clamps the displayed page without losing the user's
    /// position when the search clears.
    func localPage(
        in candidates: [StorageHygieneItemModel]
    ) -> (items: [StorageHygieneItemModel], total: Int, index: Int, count: Int) {
        let visible = localItems(candidates)
        let size = 25
        let count = max(1, Int(ceil(Double(visible.count) / Double(size))))
        let index = min(max(0, pageIndex), count - 1)
        return (Array(visible.dropFirst(index * size).prefix(size)), visible.count, index, count)
    }

    /// Shared text-search predicate for hygiene items. `query` must already be
    /// trimmed and lowercased.
    private func storageItemMatchesSearch(_ item: StorageHygieneItemModel, query: String) -> Bool {
        item.displayName.lowercased().contains(query)
            || item.path.lowercased().contains(query)
            || item.kind.lowercased().contains(query)
            || item.storageRole.lowercased().contains(query)
            || item.gitStatus.lowercased().contains(query)
            || item.reason.lowercased().contains(query)
            || item.recommendation.lowercased().contains(query)
            || item.nextStep.lowercased().contains(query)
            || item.cleanupTier.lowercased().contains(query)
            || item.evidence.contains(where: { $0.lowercased().contains(query) })
            || (item.attribution.repoName?.lowercased().contains(query) ?? false)
            || (item.attribution.gitBranch?.lowercased().contains(query) ?? false)
            || (item.attribution.command?.lowercased().contains(query) ?? false)
            || (item.attribution.processTree?.lowercased().contains(query) ?? false)
            || (item.attribution.aiAgentSession?.lowercased().contains(query) ?? false)
    }
}

enum StorageArtifactScope: String, CaseIterable, Identifiable {
    case all
    case large
    case cold
    case stale
    case repoLinked
    case agentLinked
    case partial

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .all: return "All scopes"
        case .large: return "Large"
        case .cold: return "Cold"
        case .stale: return "Stale"
        case .repoLinked: return "Repo-linked"
        case .agentLinked: return "Agent-linked"
        case .partial: return "Partial sizes"
        }
    }

    func matches(_ item: StorageHygieneItemModel) -> Bool {
        switch self {
        case .all:
            return true
        case .large:
            return item.sizeBytes >= 100 * 1024 * 1024
        case .cold:
            return item.cold
        case .stale:
            return item.stale
        case .repoLinked:
            return item.attribution.repoRoot != nil
        case .agentLinked:
            return item.attribution.aiAgentSession != nil
        case .partial:
            return item.sizeTruncated
        }
    }
}

enum StorageArtifactSort: String, CaseIterable, Identifiable {
    case largest
    case recommended
    case smallest
    case newest
    case oldest
    case path
    case tier

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .largest: return "Largest first"
        case .recommended: return "Recommended (score)"
        case .smallest: return "Smallest first"
        case .newest: return "Newest first"
        case .oldest: return "Oldest first"
        case .path: return "Path"
        case .tier: return "Cleanup tier"
        }
    }

    func areInIncreasingOrder(
        _ left: StorageHygieneItemModel,
        _ right: StorageHygieneItemModel
    ) -> Bool {
        switch self {
        case .recommended:
            return left.recommendationScore == right.recommendationScore
                ? left.path < right.path
                : left.recommendationScore > right.recommendationScore
        case .largest:
            return left.sizeBytes == right.sizeBytes
                ? left.path < right.path
                : left.sizeBytes > right.sizeBytes
        case .smallest:
            return left.sizeBytes == right.sizeBytes
                ? left.path < right.path
                : left.sizeBytes < right.sizeBytes
        case .newest:
            return (left.modifiedMillis ?? 0) == (right.modifiedMillis ?? 0)
                ? left.path < right.path
                : (left.modifiedMillis ?? 0) > (right.modifiedMillis ?? 0)
        case .oldest:
            return (left.modifiedMillis ?? UInt64.max) == (right.modifiedMillis ?? UInt64.max)
                ? left.path < right.path
                : (left.modifiedMillis ?? UInt64.max) < (right.modifiedMillis ?? UInt64.max)
        case .path:
            return left.path.localizedStandardCompare(right.path) == .orderedAscending
        case .tier:
            let leftKey = "\(left.cleanupTier)|\(left.safety)|\(left.path)"
            let rightKey = "\(right.cleanupTier)|\(right.safety)|\(right.path)"
            return leftKey < rightKey
        }
    }
}

enum StorageFilter: String, CaseIterable, Identifiable {
    case attention
    case safe
    case rebuildable
    case expensive
    case risky
    case all

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .attention: return "Attention"
        case .safe: return "Safe"
        case .rebuildable: return "Rebuildable"
        case .expensive: return "Expensive"
        case .risky: return "Risky"
        case .all: return "All items"
        }
    }

    func matches(_ item: StorageHygieneItemModel) -> Bool {
        switch self {
        case .attention:
            item.cleanupTier == "risky"
                || item.cleanupTier == "expensive"
                || item.safety != "safe"
                || item.sizeTruncated
                || item.cold
                || item.sizeBytes >= 100 * 1024 * 1024
        case .safe:
            item.cleanupTier == "safe"
        case .rebuildable:
            item.cleanupTier == "rebuildable"
        case .expensive:
            item.cleanupTier == "expensive"
        case .risky:
            item.cleanupTier == "risky"
        case .all:
            true
        }
    }
}
