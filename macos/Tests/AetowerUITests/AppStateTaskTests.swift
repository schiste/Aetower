import XCTest
@testable import AetowerUI

final class AppStateTaskTests: XCTestCase {
    @MainActor
    private final class Owner {
        let task = AppStateTask()
        var published: [Int] = []

        func fetch(_ response: Response) {
            task.fetch(owner: self, operation: { try await response.read() }) { owner, result in
                owner.published.append((try? result.get()) ?? -1)
            }
        }
    }

    /// Simulates an in-flight call which returns even after cancellation.
    @MainActor
    private final class Response {
        var pending: CheckedContinuation<Int, Error>?

        func read() async throws -> Int {
            try await withCheckedThrowingContinuation { pending = $0 }
        }
    }

    @MainActor
    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() && ContinuousClock.now < deadline { await Task.yield() }
        guard ready() else { throw TestFailure.timedOut }
    }

    private enum TestFailure: Error { case timedOut }

    @MainActor
    func testOwnerCanDisappearDuringLongSleep() async throws {
        var owner: Owner? = Owner()
        weak var weakOwner = owner
        var sleeping = false
        owner?.task.schedule(owner: try XCTUnwrap(owner), interval: { _ in
            sleeping = true
            return 60_000_000_000
        }) { _ in XCTFail("unexpected tick") }
        let task = try XCTUnwrap(owner?.task.current)
        try await waitUntil { sleeping }
        owner = nil
        XCTAssertNil(weakOwner)
        XCTAssertTrue(task.isCancelled)
    }

    @MainActor
    func testReleaseCancelsBlockedEventConsumerWithoutAnotherEvent() async throws {
        var owner: Owner? = Owner()
        let (events, producer) = AsyncStream<Int>.makeStream()
        defer { producer.finish() }
        let consumer = Task { [weak owner] in
            for await event in events {
                guard !Task.isCancelled, let owner else { break }
                owner.published.append(event)
            }
        }
        owner?.task.replace(consumer)
        producer.yield(1)
        try await waitUntil { owner?.published == [1] }
        owner = nil
        XCTAssertTrue(consumer.isCancelled)
    }

    @MainActor
    func testOwnerCanDisappearDuringFetch() async throws {
        var owner: Owner? = Owner()
        weak var weakOwner = owner
        let response = Response()
        owner?.fetch(response)
        let first = try XCTUnwrap(owner?.task.current)
        try await waitUntil { response.pending != nil }
        owner = nil
        XCTAssertNil(weakOwner)
        XCTAssertTrue(first.isCancelled)
        response.pending?.resume(returning: 1)
        await first.value
    }

    @MainActor
    func testDelayedResultsAfterStopCannotPublishOrEraseRestart() async throws {
        for fail in [false, true] {
            let owner = Owner()
            let old = Response()
            owner.fetch(old)
            let first = try XCTUnwrap(owner.task.current)
            try await waitUntil { old.pending != nil }
            owner.task.cancel()
            let latest = Response()
            owner.fetch(latest)
            let second = try XCTUnwrap(owner.task.current)
            try await waitUntil { latest.pending != nil }
            if fail {
                old.pending?.resume(throwing: CancellationError())
            } else {
                old.pending?.resume(returning: 1)
            }
            await first.value
            XCTAssertTrue(owner.published.isEmpty)
            XCTAssertEqual(owner.task.current, second)
            latest.pending?.resume(returning: 2)
            await second.value
            XCTAssertEqual(owner.published, [2])
            XCTAssertNil(owner.task.current)
        }
    }
}
