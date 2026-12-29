import Foundation
import Testing
@testable import AetowerUI

@MainActor
struct StorageItemsPagerTests {
    private typealias Request = StorageItemsPager.Request
    private typealias Page = StorageHygieneItemsPageModel

    private func key(
        stamp: UInt64? = 10, roots: [String] = ["/one"], offset: Int = 0, limit: Int = 100,
        sort: String = "size", descending: Bool = true
    ) -> Request {
        Request(reportStamp: stamp, roots: roots, offset: offset, limit: limit,
                sortKey: sort, sortDescending: descending)
    }

    @Test
    func requestComparesEveryInputAndClampsToBridgeRange() {
        #expect(key() == key(offset: -5))
        for different in [key(stamp: nil), key(stamp: 11), key(roots: ["/two"]),
                          key(offset: 1), key(limit: 50), key(sort: "path"), key(descending: false)] {
            #expect(key() != different)
        }
        #expect(key(limit: .min).limit == 1)
        #expect(key(offset: .max).offset == UInt32.max)
        #expect(key(limit: .max).limit == UInt32.max)
    }

    @Test
    func coalescesActiveAndLoadedRequestsAndHonorsForce() async throws {
        let task = AppStateTask()
        var calls = 0
        let pager = StorageItemsPager(task: task) { _ in
            calls += 1
            return try Self.page(calls)
        }
        pager.load(key())
        let first = try #require(task.current)
        #expect(pager.isLoading)
        pager.load(key())
        #expect(task.current == first)
        await first.value
        #expect(!pager.isLoading)
        #expect(pager.page?.capturedAtMillis == 1)
        pager.load(key())
        #expect(task.current == nil)
        pager.load(key(), force: true)
        await task.current?.value
        #expect(pager.page?.capturedAtMillis == 2)
        #expect(calls == 2)
    }

    @Test
    func failureKeepsOnlySameReportAndRemainsRetryable() async throws {
        let task = AppStateTask()
        var calls = 0
        let pager = StorageItemsPager(task: task) { _ in
            calls += 1
            if calls == 2 {
                return try StorageItemsPager.decode(.init(json: nil, errorMessage: "index unavailable"))
            }
            return try Self.page(calls)
        }
        pager.load(key())
        await task.current?.value
        let nextPage = key(offset: 100, limit: 20, sort: "path", descending: false)
        pager.load(nextPage)
        await task.current?.value
        #expect(pager.errorMessage == "index unavailable")
        #expect(pager.page?.capturedAtMillis == 1)
        #expect(!pager.isLoading)
        #expect(pager.matches(reportStamp: 10, roots: ["/one"]))
        #expect(!pager.matches(reportStamp: 11, roots: ["/one"]))
        #expect(!pager.matches(reportStamp: 10, roots: ["/two"]))
        let retry = try #require(pager.request)
        #expect(retry == nextPage)
        pager.load(retry)
        #expect(pager.errorMessage == nil)
        await task.current?.value
        #expect(pager.page?.capturedAtMillis == 3)
        for next in [key(roots: ["/two"], limit: 20), key(stamp: 11, roots: ["/two"], limit: 20)] {
            pager.load(next)
            #expect(pager.isLoading)
            #expect(pager.page == nil)
            await task.current?.value
            #expect(pager.page != nil)
        }
        #expect(calls == 5)
    }

    @Test
    func delayedResultsAfterStopForceAndSupersessionCannotPublish() async throws {
        for change in ["stop", "force", "sort"] {
            let task = AppStateTask()
            let pending = Pending()
            let pager = StorageItemsPager(task: task, reader: pending.read)
            pager.load(key())
            let first = try #require(task.current)
            try await pending.waitForRead()
            if change == "stop" {
                pager.stop()
                #expect(!pager.isLoading)
                #expect(task.current == nil)
            }
            let next = change == "sort" ? key(sort: "path", descending: false) : key()
            pager.load(next, force: change == "force")
            let second = try #require(task.current)
            #expect(first.isCancelled)
            #expect(pager.request == next)
            try await pending.waitForRead(count: 2)
            if change == "sort" {
                pending.reads[0].resume(throwing: CancellationError())
            } else {
                pending.reads[0].resume(returning: try Self.page(1))
            }
            await first.value
            #expect(task.current == second)
            #expect(pager.isLoading)
            #expect(pager.page == nil)
            #expect(pager.errorMessage == nil)
            pending.reads[1].resume(returning: try Self.page(2))
            await second.value
            #expect(pager.page?.capturedAtMillis == 2)
        }
    }

    @Test
    func suspendedReadDoesNotRetainPager() async throws {
        let pending = Pending()
        var pager: StorageItemsPager? = StorageItemsPager(reader: pending.read)
        weak var owner = pager
        pager?.load(key())
        try await pending.waitForRead()
        pager = nil
        #expect(owner == nil)
        pending.reads[0].resume(throwing: CancellationError())
    }

    @Test
    func missingAndMalformedPayloadsPreserveFailureMessages() {
        for (json, message) in [(nil, "returned no payload"), ("[", "decode failed")] {
            do {
                _ = try StorageItemsPager.decode(.init(json: json, errorMessage: nil))
                Issue.record("Expected an unavailable or malformed payload to throw")
            } catch {
                #expect(error.localizedDescription.contains(message))
            }
        }
    }

    private static func page(_ stamp: Int) throws -> Page {
        try StorageItemsPager.decode(.init(json: "{\"captured_at_millis\":\(stamp)}", errorMessage: nil))
    }

    /// Simulates native work that returns despite cancellation.
    @MainActor
    private final class Pending {
        var reads: [CheckedContinuation<Page, Error>] = []

        func read(_ request: Request) async throws -> Page {
            try await withCheckedThrowingContinuation { reads.append($0) }
        }

        func waitForRead(count: Int = 1) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while reads.count < count && ContinuousClock.now < deadline { await Task.yield() }
            if reads.count < count { throw CancellationError() }
        }
    }
}
