import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import AetowerUI

private let metadata = "/repos/acme/tools"

private actor GitHubTransportTrace {
    enum Event: Hashable {
        case start(String)
        case finish(String)
    }

    private(set) var events: [Event] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func release() {
        released = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }

    func respond(to request: URLRequest, metadataStatus: Int) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let path = url.path
        events.append(.start(path))
        defer { events.append(.finish(path)) }

        // Keep the first three transport calls open until the fourth enters.
        if path != metadata && !released {
            if waiting.count == 3 {
                release()
            } else {
                await withCheckedContinuation { waiting.append($0) }
            }
        }

        let body: String
        switch path {
        case metadata:
            body = metadataStatus == 200 ? #"{"default_branch":"trunk"}"# : #"{"message":"Forbidden"}"#
        case "/search/issues":
            body = #"{"total_count":2}"#
        case metadata + "/pulls":
            body = "[]"
        case metadata + "/actions/runs":
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertTrue(items.contains(URLQueryItem(name: "branch", value: "trunk")))
            XCTAssertTrue(items.contains(URLQueryItem(name: "per_page", value: "2")))
            XCTAssertTrue(items.contains(URLQueryItem(name: "exclude_pull_requests", value: "true")))
            body = #"{"workflow_runs":[]}"#
        case metadata + "/commits/trunk/check-runs":
            body = #"{"check_runs":[]}"#
        default:
            throw URLError(.unsupportedURL)
        }
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: path == metadata ? metadataStatus : 200,
            httpVersion: nil, headerFields: nil
        ))
        return (Data(body.utf8), response)
    }
}

final class RepositoryGitHubTransportTests: XCTestCase {
    private func fetch(metadataStatus: Int) async -> (RepositoryGitHubProviderStatusModel, [GitHubTransportTrace.Event]) {
        let trace = GitHubTransportTrace()
        let client = RepositoryGitHubProviderClient(transport: { request in
            try await trace.respond(to: request, metadataStatus: metadataStatus)
        })
        // A serial implementation must fail the event-order assertion without
        // hanging the test. The timer plays no part in measuring overlap.
        let watchdog = Task {
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            await trace.release()
        }
        let status = await client.fetchStatus(RepositoryGitHubStatusRequest(
            owner: "acme", repo: "tools", currentBranch: nil, currentHead: nil, token: nil
        ))
        watchdog.cancel()
        await watchdog.value
        return (status, await trace.events)
    }

    func testFourTransportSpansOverlapAfterMetadata() async {
        let (status, events) = await fetch(metadataStatus: 200)
        XCTAssertEqual(status.status, "ok")
        XCTAssertEqual(status.checkedRef, "trunk")
        XCTAssertEqual(status.openPrCount, 2)
        XCTAssertEqual(events.count, 10)
        XCTAssertEqual(Array(events.prefix(2)), [.start(metadata), .finish(metadata)])
        let paths = [
            "/search/issues", metadata + "/pulls", metadata + "/actions/runs",
            metadata + "/commits/trunk/check-runs",
        ]
        XCTAssertEqual(Set(events.dropFirst(2).prefix(4)), Set(paths.map(GitHubTransportTrace.Event.start)))
        XCTAssertEqual(Set(events.suffix(4)), Set(paths.map(GitHubTransportTrace.Event.finish)))
    }

    func testDeniedMetadataStopsAllSubsequentRequests() async {
        let (status, events) = await fetch(metadataStatus: 403)
        XCTAssertEqual(status.status, "auth_needed")
        XCTAssertEqual(events, [.start(metadata), .finish(metadata)])
    }
}
