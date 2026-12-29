import XCTest
@testable import AetowerUI

final class ProviderCredentialAuthorityTests: XCTestCase {
    @MainActor
    func testTenConnectionsAllowOnlyLatestToWrite() async {
        let authority = ProviderCredentialAuthority()
        let initial = authority.revision
        let attempts = (0..<10).map { _ in UUID() }
        var superseded: [UUID] = []
        for id in attempts {
            authority.claim(id) { superseded.append(id) }
        }
        XCTAssertEqual(superseded, Array(attempts.dropLast()))
        XCTAssertEqual(initial, authority.revision)
        let winners = await withTaskGroup(of: UUID?.self) { group in
            for id in attempts.reversed() {
                group.addTask {
                    let won = await authority.recordMutation(id)
                    await authority.release(id)
                    return won ? id : nil
                }
            }
            var completed: [UUID] = []
            for await result in group {
                if let result { completed.append(result) }
            }
            return completed
        }
        XCTAssertEqual(winners, Array(attempts.suffix(1)))
        XCTAssertNotEqual(initial, authority.revision)
    }

    @MainActor
    func testTakeoverCancelsFirstConnectorAndStaleReleaseCannotCancelSecond() async throws {
        let authority = ProviderCredentialAuthority()
        var first = OAuthConnectorPhase.idle
        var second = OAuthConnectorPhase.idle
        let old = try XCTUnwrap(first.begin(.openBrowser))
        authority.claim(old) { first.cancel() }
        let latest = try XCTUnwrap(second.begin(.registerClient))
        authority.claim(latest) { second.cancel() }
        authority.release(old)
        XCTAssertEqual(first, .idle)
        XCTAssertFalse(authority.recordMutation(old))
        XCTAssertFalse(try first.receive(.exchange, for: old))
        XCTAssertTrue(authority.owns(latest))
        XCTAssertTrue(second.isBusy)
        authority.invalidate()
        XCTAssertEqual(second, .idle)
        XCTAssertFalse(authority.recordMutation(latest))
    }

    @MainActor
    func testManualEditInvalidatesOnlyOneProvider() async {
        let github = ProviderCredentialAuthority()
        let cloudflare = ProviderCredentialAuthority()
        let id = UUID()
        github.claim(id) {}
        cloudflare.claim(id) {}
        let previous = github.revision
        github.invalidate()
        XCTAssertFalse(github.recordMutation(id))
        XCTAssertNotEqual(github.revision, previous)
        XCTAssertTrue(cloudflare.recordMutation(id))
        cloudflare.release(id)
        XCTAssertFalse(cloudflare.recordMutation(id))
    }
}
