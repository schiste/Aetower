import XCTest
@testable import AetowerUI

final class RuntimeInventoryReadsTests: XCTestCase {
    @MainActor
    func testSharedReadRejectsCancelledWaiterAndDoesNotPersist() async {
        let reads = RuntimeInventoryReads<Int>()
        let suspended = SuspendedProbe()
        let first = Task { await reads.read { await suspended.load() } }
        await suspended.waitUntilStarted()
        first.cancel()
        // This release can only run after the current MainActor turn yields
        // inside the second read, once it has joined the same task.
        Task { suspended.finish() }
        let joined = await reads.read { 42 }
        let cancelled = await first.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(joined, 17)
        let next = await reads.read { 31 }
        XCTAssertEqual(next, 31)
    }

    @MainActor
    func testOldReadCannotPublishOrClearReplacement() async {
        let reads = RuntimeInventoryReads<Int>()
        let suspended = SuspendedProbe()
        let old = Task { await reads.read { await suspended.load() } }
        await suspended.waitUntilStarted()
        reads.invalidate()
        let replacement = await reads.read { 24 }
        suspended.finish()
        let late = await old.value
        XCTAssertNil(late)
        XCTAssertEqual(replacement, 24)
    }
}

@MainActor
private final class SuspendedProbe {
    private var waiter: CheckedContinuation<Int, Never>?
    func load() async -> Int {
        await withCheckedContinuation { waiter = $0 }
    }
    func waitUntilStarted() async {
        while waiter == nil { await Task.yield() }
    }
    func finish() {
        waiter?.resume(returning: 17)
        waiter = nil
    }
}
