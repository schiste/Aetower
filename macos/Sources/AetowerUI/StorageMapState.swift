import Foundation
import Observation

/// Shared with the storage host so returning to Browse restores the same level.
@Observable
@MainActor
final class StorageMapState {
    var mode: StorageVisualExplorerMode = .table
    var isExpanded = false
    var selectedID: String?

    func level(in roots: [StorageTreemapNodeModel]) -> (
        breadcrumbs: [StorageTreemapNodeModel], nodes: [StorageTreemapNodeModel], totalBytes: UInt64
    ) {
        let path = breadcrumbs(in: roots)
        let nodes = path.last?.children ?? roots
        return (path, nodes, nodes.reduce(0) { storageByteSum($0, $1.sizeBytes) })
    }

    private func breadcrumbs(
        in roots: [StorageTreemapNodeModel]
    ) -> [StorageTreemapNodeModel] {
        guard let selectedID else { return [] }
        return storageTreemapPath(to: selectedID, in: roots) ?? []
    }

    private func storageTreemapPath(
        to id: String,
        in nodes: [StorageTreemapNodeModel]
    ) -> [StorageTreemapNodeModel]? {
        for node in nodes {
            if node.id == id {
                return [node]
            }
            if let childPath = storageTreemapPath(to: id, in: node.children) {
                return [node] + childPath
            }
        }
        return nil
    }
}

enum StorageVisualExplorerMode: String, CaseIterable, Identifiable {
    case fullDisk
    case treemap
    case table

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .fullDisk: return "Full disk"
        case .treemap: return "Treemap"
        case .table: return "Table"
        }
    }
}

func storageByteSum(_ left: UInt64, _ right: UInt64) -> UInt64 {
    let sum = left.addingReportingOverflow(right)
    return sum.overflow ? UInt64.max : sum.partialValue
}
