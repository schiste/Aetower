import XCTest
@testable import AetowerUI

final class ProviderStatusCacheTests: XCTestCase {
    @MainActor private final class Window {
        var changes = 0
    }

    @MainActor
    func testAllLiveWindowsRetireOnlyTheChangedAccount() async {
        let github = ProviderCredentialAuthority()
        let cloudflare = ProviderCredentialAuthority()
        let first = Window()
        let second = Window()
        var dismissed: Window? = Window()
        weak var reference = dismissed
        if let dismissed { github.observe(dismissed) { $0.changes += 1 } }
        dismissed = nil
        XCTAssertNil(reference)
        for window in [first, second] {
            github.observe(window) { $0.changes += 1 }
            cloudflare.observe(window) { $0.changes += 100 }
        }
        github.synchronize(.manualToken)
        github.synchronize(.manualToken)
        XCTAssertEqual(first.changes, 0)
        let attempt = UUID()
        github.claim(attempt) {}
        XCTAssertTrue(github.recordMutation(attempt))
        XCTAssertEqual(first.changes, 1)
        XCTAssertEqual(second.changes, 1)
        github.invalidate()
        XCTAssertEqual(first.changes, 2)
        cloudflare.invalidate()
        XCTAssertEqual(second.changes, 102)
    }

    @MainActor
    func testFallbackAndCorruptionRetirePriorReads() async {
        let authority = ProviderCredentialAuthority()
        let observer = Window()
        authority.observe(observer) { $0.changes += 1 }
        let oauth = ProviderOAuthCredentialMetadata(
            expiresAtMillis: UInt64.max,
            scopes: [], accountIdentity: nil, capturedAtMillis: 0, hasRefreshToken: false
        )
        authority.synchronize(.oauth(oauth))
        let previous = authority.revision
        authority.synchronize(.expiredOAuth)
        XCTAssertNotEqual(previous, authority.revision)
        authority.synchronize(.invalid)
        XCTAssertEqual(observer.changes, 2)
    }

    func testStaleEditorCannotRestoreRemovedOrRelinkedResults() throws {
        let github = RepositoryProjectLinkModel.githubRepository(owner: "alpha", repo: "app")
        let pages = RepositoryProjectLinkModel.cloudflarePages(accountId: "first", projectName: "web")
        var old = RepositoryProjectModel(name: "App", primaryRepoRoot: "/tmp/a", links: [github, pages])
        old.githubStatus = .init(
            status: "ok", openPrCount: 2, latestCheckState: "success", capturedAtMillis: 1
        )
        old.cloudflareStatuses = [.init(
            status: "ok", kind: "pages", accountId: "first", resourceName: "web",
            linkIdentityKey: pages.identityKey, capturedAtMillis: 1
        )]
        var active = old
        active.removeStatus(for: .github)
        let edited = old.applyingEdits(to: [active])
        XCTAssertNil(edited.githubStatus)
        XCTAssertEqual(edited.cloudflareStatuses, old.cloudflareStatuses)
        active.removeStatus(for: .cloudflare, link: pages)
        XCTAssertNil(active.cloudflareStatus(for: pages))
        var moved = old
        moved.primaryRepoRoot = "/tmp/b"
        XCTAssertEqual(moved.applyingEdits(to: [old]), moved.withoutProviderStatus)
        var relinked = old
        relinked.links = [.githubRepository(owner: "beta", repo: "app")]
        let fresh = relinked.applyingEdits(to: [old])
        XCTAssertNil(fresh.githubStatus)
        XCTAssertTrue(try XCTUnwrap(fresh.cloudflareStatuses).isEmpty)
    }
}
