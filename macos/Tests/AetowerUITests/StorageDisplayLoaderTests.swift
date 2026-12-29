import Foundation
import XCTest
@testable import AetowerUI

@MainActor
final class StorageDisplayLoaderTests: XCTestCase {
    private final class BlockedRead: @unchecked Sendable {
        private let proceed = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var starts = 0

        var count: Int { lock.withLock { starts } }

        func read() -> String {
            lock.withLock { starts += 1 }
            return proceed.wait(timeout: .now() + 5) == .success ? "loaded" : "timed out"
        }

        func release() { proceed.signal() }
    }

    @MainActor private final class Owner {
        let loader = StorageDisplayLoader()
        var events: [String] = []

        func load(_ roots: [String], inventory: Bool = false, read: @escaping @Sendable () -> String) {
            loader.load(owner: self, roots: roots, inventory: inventory, read: read) { owner, value, verify in
                owner.events.append(value)
                if verify { owner.events.append("inventory") }
            }
        }
    }

    private func waitForStart(_ read: BlockedRead) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while read.count == 0, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(read.count, 1)
    }

    func testBlockedReaderLeavesMainActorFreeAndCoalescesInventory() async throws {
        let owner = Owner()
        let read = BlockedRead()
        owner.load(["A"], read: read.read)
        let pending = try XCTUnwrap(owner.loader.current)
        await waitForStart(read)
        owner.load(["A"], inventory: true, read: read.read)
        XCTAssertEqual(owner.loader.current, pending)
        XCTAssertTrue(owner.events.isEmpty)
        read.release()
        await pending.value
        XCTAssertEqual(owner.events, ["loaded", "inventory"])
        XCTAssertEqual(read.count, 1)
        XCTAssertNil(owner.loader.current)
    }

    func testReplacementAndStopSuppressLateReadsEvenForSameRoots() async throws {
        let owner = Owner()
        for replacement in [true, false] {
            let read = BlockedRead()
            owner.load(["A"], inventory: true, read: read.read)
            let old = try XCTUnwrap(owner.loader.current)
            await waitForStart(read)
            if replacement {
                owner.load(["B"]) { "new" }
                await owner.loader.current?.value
            } else {
                owner.loader.cancel()
                owner.load(["A"]) { "restart" }
                await owner.loader.current?.value
            }
            XCTAssertTrue(old.isCancelled)
            read.release()
            await old.value
        }
        XCTAssertEqual(owner.events, ["new", "restart"])
    }

    func testPollOrderAndCacheRootChangeInvalidateStaleResponses() async {
        let owner = Owner()
        let old = owner.loader.beginPoll()
        owner.load([]) { "cache" }
        let duringLoad = owner.loader.beginPoll()
        await owner.loader.current?.value
        XCTAssertFalse(owner.loader.accept(old))
        XCTAssertFalse(owner.loader.accept(duringLoad))
        let beforeChange = owner.loader.beginPoll()
        owner.loader.adoptCacheRoots(["A"])
        XCTAssertFalse(owner.loader.accept(beforeChange))
        let first = owner.loader.beginPoll()
        let latest = owner.loader.beginPoll()
        XCTAssertEqual(latest.roots, ["A"])
        XCTAssertTrue(owner.loader.accept(latest))
        XCTAssertFalse(owner.loader.accept(first))
        let stopped = owner.loader.beginPoll()
        owner.loader.cancel(roots: ["B"])
        XCTAssertFalse(owner.loader.accept(stopped))
        let scan = owner.loader.beginPoll()
        XCTAssertEqual(scan.roots, ["B"])
        owner.load(["normalized B"]) { "scan" }
        await owner.loader.current?.value
        XCTAssertFalse(owner.loader.accept(scan))
        XCTAssertEqual(owner.loader.beginPoll().roots, ["normalized B"])
    }

    func testCapacityCannotOverwriteNewSituationOrScan() async throws {
        let owner = Owner()
        for scan in [true, false] {
            let read = BlockedRead()
            owner.loader.refreshCapacity(owner: owner, read: read.read) { $0.events.append($1) }
            let old = try XCTUnwrap(owner.loader.capacity)
            await waitForStart(read)
            owner.loader.refreshCapacity(owner: owner, read: read.read) { $0.events.append($1) }
            XCTAssertEqual(owner.loader.capacity, old)
            if scan {
                owner.loader.cancel()
            } else {
                XCTAssertTrue(owner.loader.accept(owner.loader.beginPoll()))
            }
            XCTAssertTrue(old.isCancelled)
            read.release()
            await old.value
            XCTAssertTrue(owner.events.isEmpty)
        }
    }

    func testOwnerCanDisappearDuringBlockingRead() async throws {
        let read = BlockedRead()
        var owner: Owner? = Owner()
        weak var weakOwner = owner
        owner?.load([], read: read.read)
        let task = try XCTUnwrap(owner?.loader.current)
        await waitForStart(read)
        owner = nil
        XCTAssertNil(weakOwner)
        XCTAssertTrue(task.isCancelled)
        read.release()
        await task.value
    }
}
