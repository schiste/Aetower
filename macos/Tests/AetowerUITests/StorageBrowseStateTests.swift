import Foundation
import Observation
import Synchronization
import XCTest
@testable import AetowerUI

@MainActor
final class StorageBrowseStateTests: XCTestCase {
    func testSearchInvalidatesOnlyReadersOfThisWindowsQuery() async {
        let browse = StorageBrowseState()
        let otherWindow = StorageBrowseState()
        let unrelated = Mutex(false)
        let table = Mutex(false)
        let raw = Mutex(false)
        withObservationTracking {
            _ = browse.rawExpanded
            _ = browse.pageIndex
            _ = otherWindow.localItems([])
        } onChange: {
            unrelated.withLock { $0 = true }
        }
        withObservationTracking {
            _ = browse.serverItems([])
        } onChange: {
            table.withLock { $0 = true }
        }
        withObservationTracking {
            _ = browse.localItems([])
        } onChange: {
            raw.withLock { $0 = true }
        }

        browse.searchText = "docker build"
        XCTAssertTrue(table.withLock { $0 })
        XCTAssertTrue(raw.withLock { $0 })
        XCTAssertFalse(unrelated.withLock { $0 })
        XCTAssertTrue(otherWindow.searchText.isEmpty)
    }

    func testServerSearchIgnoresLocalControlsAndPreservesCurrentPageOrder() async throws {
        let browse = StorageBrowseState()
        let page = try [item("b", size: 2), item("a", size: 1), item("other", size: 3)]
        browse.searchText = "  TARGET\n"
        let changed = Mutex(false)
        let result = withObservationTracking {
            browse.serverItems(page)
        } onChange: {
            changed.withLock { $0 = true }
        }
        browse.sort = .smallest
        browse.scope = .partial
        browse.filter = .risky
        browse.pageIndex = 5
        XCTAssertFalse(changed.withLock { $0 })
        XCTAssertEqual(result.query, "target")
        XCTAssertEqual(result.matches.map(\.id), ["b", "a"])
        XCTAssertTrue(browse.localItems(page).isEmpty)
        browse.searchText = " "
        XCTAssertEqual(browse.serverItems(page).matches.map(\.id), ["b", "a", "other"])
    }

    func testFocusAppliesSearchFilterScopeAndSortToRawAndLocalRows() async throws {
        let browse = StorageBrowseState()
        let candidates = try [
            item("b", size: 9, cold: true), item("a", size: 9, cold: true),
            item("small", size: 3, cold: true), item("warm", size: 30),
            item("risk", size: 20, cold: true, tier: "risky"),
            item("other", size: 99, cold: true),
        ]
        browse.focus(filter: .safe, scope: .cold, sort: .largest, search: "Target")
        XCTAssertEqual(browse.localItems(candidates).map(\.id), ["a", "b", "small"])
        XCTAssertEqual(browse.localPage(in: candidates).items.map(\.id), ["a", "b", "small"])
    }

    func testLocalPageClampsDuringSearchWithoutForgettingPosition() async throws {
        let candidates = try (1...51).map { try item("row-\($0)", size: $0) }
        let browse = StorageBrowseState()
        browse.filter = .all
        browse.pageIndex = 2
        let last = browse.localPage(in: candidates)
        XCTAssertEqual(last.total, 51)
        XCTAssertEqual(last.count, 3)
        XCTAssertEqual(last.items.map(\.id), ["row-1"])
        browse.searchText = "row-51"
        let narrowed = browse.localPage(in: candidates)
        XCTAssertEqual(narrowed.index, 0)
        XCTAssertEqual(narrowed.items.map(\.id), ["row-51"])
        browse.searchText = "missing"
        let empty = browse.localPage(in: candidates)
        XCTAssertEqual(empty.count, 1)
        XCTAssertTrue(empty.items.isEmpty)
        browse.searchText = ""
        XCTAssertEqual(browse.localPage(in: candidates).index, 2)
    }

    private func item(
        _ id: String, size: Int, cold: Bool = false, tier: String = "safe"
    ) throws -> StorageHygieneItemModel {
        let fields: [String: Any] = [
            "id": id, "displayName": id, "path": "/storage/\(id)",
            "sizeBytes": size, "kind": "cache", "cleanupTier": tier, "safety": "safe",
            "cold": cold, "stale": false, "sizeTruncated": false,
            "reason": "local", "recommendation": "review", "commandHint": "",
            "attribution": [
                "confidence": "high", "notes": [],
                "gitBranch": id == "other" ? "main" : "target",
            ] as [String: Any],
        ]
        let data = try JSONSerialization.data(withJSONObject: fields)
        return try JSONDecoder().decode(StorageHygieneItemModel.self, from: data)
    }
}
