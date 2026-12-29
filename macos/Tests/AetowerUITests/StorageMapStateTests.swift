import Testing
@testable import AetowerUI

@MainActor
struct StorageMapStateTests {
    private func node(_ id: String, _ children: [StorageTreemapNodeModel] = []) -> StorageTreemapNodeModel {
        StorageTreemapNodeModel(
            id: id, path: "/\(id)", label: id, depth: 0, nodeType: "dir",
            fileType: "", colorKey: "test", sizeBytes: 1, itemCount: 1,
            children: children, hasMore: false
        )
    }

    @Test func navigationSurvivesModeChangesAndDifferentRootSets() {
        let map = StorageMapState()
        let roots = [node("first"), node("root", [node("folder", [node("leaf")])])]
        #expect(map.mode == .table)
        #expect(!map.isExpanded)
        #expect(map.level(in: roots).breadcrumbs.isEmpty)
        map.mode = .treemap
        map.isExpanded = true
        map.selectedID = "leaf"
        map.mode = .table
        #expect(map.level(in: [node("other")]).nodes.map(\.id) == ["other"])
        map.mode = .fullDisk
        #expect(map.level(in: roots).breadcrumbs.map(\.id) == ["root", "folder", "leaf"])
        #expect(map.level(in: roots).nodes.isEmpty)
        map.selectedID = "folder"
        #expect(map.level(in: roots).nodes.map(\.id) == ["leaf"])
        #expect(map.level(in: roots).totalBytes == 1)
        #expect(map.isExpanded)
        map.selectedID = nil
        #expect(map.level(in: roots).breadcrumbs.isEmpty)
    }

    @Test func selectionIsLocalAndTotalsSaturate() {
        let map = StorageMapState()
        map.selectedID = "nested"
        let other = StorageMapState()
        #expect(other.selectedID == nil)
        #expect(storageByteSum(.max, 1) == UInt64.max)
        #expect(storageByteSum(12, 14) == 26)
    }
}
