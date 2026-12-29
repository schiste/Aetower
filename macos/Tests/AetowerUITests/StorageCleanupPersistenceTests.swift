import Foundation
import XCTest
@testable import AetowerUI

final class StorageCleanupPersistenceTests: XCTestCase {
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    private func event(_ id: String) -> StorageCleanupAuditEvent {
        StorageCleanupAuditEvent(
            id: id, timestampMillis: 100, action: "trash", path: "/original", detail: "Moved",
            bytes: 42, cleanupTier: nil, safety: nil, blockers: nil, succeeded: true
        )
    }

    func testRecentTailStopsAfterOneBlockAndCountsInvalidRecords() throws {
        var data = Data(repeating: 0x20, count: 2_000_000)
        data.append(0x0A)
        data.append(try JSONEncoder().encode(event("older")))
        data.append(Data("\ninvalid\n\n".utf8))
        data.append(try JSONEncoder().encode(event("最新")))
        var bytes = 0
        let result = StorageCleanupAuditLog.recentRecords(limit: 2, end: UInt64(data.count)) { start, length in
            bytes += length
            return data.subdata(in: Int(start)..<(Int(start) + length))
        }
        XCTAssertEqual(result.map(\.id), ["最新"])
        XCTAssertEqual(bytes, 16_384)
    }

    func testRecentTailJoinsUnicodeAcrossBlocksInReverseOrder() throws {
        let longID = String(repeating: "🌊", count: 9_000)
        var data = try JSONEncoder().encode(event("first"))
        data.append(0x0A)
        data.append(try JSONEncoder().encode(event(longID)))
        data.append(0x0A)
        let result = StorageCleanupAuditLog.recentRecords(limit: 40, end: UInt64(data.count)) { start, length in
            data.subdata(in: Int(start)..<(Int(start) + length))
        }
        XCTAssertEqual(result.map(\.id), [longID, "first"])
        XCTAssertThrowsError(try StorageCleanupAuditLog.recentRecords(limit: 1, end: 100) { _, _ in
            throw CocoaError(.fileReadUnknown)
        })
    }

    func testAuditCreatesAndAppendsWithoutReplacingPreviousLines() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("support/audit.ndjson")
            XCTAssertTrue(StorageCleanupAuditLog.append(event("first"), to: url))
            let first = try Data(contentsOf: url)
            XCTAssertTrue(StorageCleanupAuditLog.append(event("second"), to: url))
            let saved = try Data(contentsOf: url)
            XCTAssertTrue(saved.starts(with: first))
            XCTAssertEqual(saved.last, 0x0A)
            let lines = try saved.split(separator: 0x0A).map {
                try JSONDecoder().decode(StorageCleanupAuditEvent.self, from: Data($0))
            }
            XCTAssertEqual(lines.map(\.id), ["first", "second"])
        }
    }

    func testAuditOpenFailureOrConcurrentCreationPreservesHistory() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("audit.ndjson")
            let history = Data("previous record\n".utf8)
            try history.write(to: url)
            for code in [CocoaError.Code.fileWriteNoPermission, .fileNoSuchFile] {
                XCTAssertFalse(StorageCleanupAuditLog.append(event("new"), to: url) { _ in
                    throw CocoaError(code)
                })
                XCTAssertEqual(try Data(contentsOf: url), history)
            }
        }
    }

    func testBrokenAndDuplicateRecordsStayIntactThroughMoveAndRestore() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("tracked.json")
            let trash = directory.appendingPathComponent("moved")
            let row = #"{"originalPath":"/old","trashPath":"/trash/old","bytes":2,"timestampMillis":1}"#
            for document in ["not JSON", "[\(row),\(row)]"] {
                let original = Data(document.utf8)
                try original.write(to: url)
                var store = StorageTrackedTrashStore(url: url)
                store.upsert(originalPath: "/new", trashURL: trash, bytes: 17)
                XCTAssertThrowsError(try store.synchronize()) { error in
                    guard case StorageTrackedTrashStore.Failure.read = error else {
                        return XCTFail("Expected a tracking read error")
                    }
                }
                XCTAssertEqual(store.urls["/new"], trash)
                XCTAssertEqual(store.pendingBytes, 17)
                store.remove(originalPath: "/new", trashURL: trash)
                XCTAssertThrowsError(try store.synchronize(pruneMissing: true))
                XCTAssertTrue(store.urls.isEmpty)
                XCTAssertEqual(try Data(contentsOf: url), original)
            }
        }
    }

    func testUnavailableSupportAndReadErrorsKeepSessionMovesForRetry() throws {
        try withDirectory { directory in
            let moved = directory.appendingPathComponent("moved")
            var unavailable = StorageTrackedTrashStore(url: nil)
            unavailable.upsert(originalPath: "/new", trashURL: moved, bytes: 42)
            XCTAssertThrowsError(try unavailable.synchronize())
            XCTAssertEqual(unavailable.urls["/new"], moved)

            let url = directory.appendingPathComponent("tracked.json")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            var store = StorageTrackedTrashStore(url: url)
            store.upsert(originalPath: "/new", trashURL: moved, bytes: 42)
            XCTAssertThrowsError(try store.synchronize())
            XCTAssertEqual(store.urls["/new"], moved)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.path), [])
            try FileManager.default.removeItem(at: url)
            try store.synchronize()
            var reloaded = StorageTrackedTrashStore(url: url)
            try reloaded.synchronize()
            XCTAssertEqual(reloaded.urls["/new"], moved)
        }
    }

    func testFailedSaveRetainsUndoAndRetriesAgainstExistingRecords() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("tracked.json")
            let old = directory.appendingPathComponent("old")
            let moved = directory.appendingPathComponent("moved")
            var other = StorageTrackedTrashStore(url: url)
            other.upsert(originalPath: "/old", trashURL: old, bytes: 20)
            try other.synchronize()
            let original = try Data(contentsOf: url)
            var writable = false
            var store = StorageTrackedTrashStore(url: url) { data, destination in
                guard writable else { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: destination, options: .atomic)
            }
            store.upsert(originalPath: "/new", trashURL: moved, bytes: UInt64.max)
            XCTAssertThrowsError(try store.synchronize()) { error in
                guard case let StorageTrackedTrashStore.Failure.write(cause) = error else {
                    return XCTFail("Expected a tracking write error")
                }
                XCTAssertEqual((cause as? CocoaError)?.code, .fileWriteOutOfSpace)
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(store.urls, ["/old": old, "/new": moved])
            XCTAssertEqual(store.pendingBytes, UInt64.max)
            other.upsert(originalPath: "/third", trashURL: directory.appendingPathComponent("third"), bytes: 5)
            try other.synchronize()
            writable = true
            try store.synchronize()
            var reloaded = StorageTrackedTrashStore(url: url)
            try reloaded.synchronize()
            XCTAssertEqual(reloaded.urls["/new"], moved)
            XCTAssertEqual(reloaded.urls.count, 3)

            writable = false
            store.remove(originalPath: "/new", trashURL: moved)
            XCTAssertThrowsError(try store.synchronize())
            XCTAssertNil(store.urls["/new"])
            XCTAssertEqual(store.pendingBytes, 25)
            writable = true
            try store.synchronize()
            try reloaded.synchronize()
            XCTAssertEqual(reloaded.urls, store.urls)
        }
    }

    func testReconcilePrunesOnlyMissingFilesAndKeepsReplacements() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("tracked.json")
            let old = directory.appendingPathComponent("missing")
            let replacement = directory.appendingPathComponent("replacement")
            try Data().write(to: replacement)
            var store = StorageTrackedTrashStore(url: url)
            try store.synchronize(pruneMissing: true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            store.upsert(originalPath: "/replace", trashURL: old, bytes: 1)
            store.upsert(originalPath: "/missing", trashURL: old, bytes: 2)
            try store.synchronize()
            var other = StorageTrackedTrashStore(url: url)
            other.upsert(originalPath: "/replace", trashURL: replacement, bytes: 7)
            try other.synchronize()
            store.remove(originalPath: "/replace", trashURL: old)
            try store.synchronize(pruneMissing: true)
            XCTAssertEqual(store.urls, ["/replace": replacement])
            XCTAssertEqual(store.pendingBytes, 7)
            try other.synchronize()
            XCTAssertEqual(other.urls, store.urls)
        }
    }
}
