import XCTest
@testable import AetowerUI

final class ProviderRequestOwnershipTests: XCTestCase {
    private let github = RepositoryProjectLinkModel.githubRepository(owner: "Org", repo: "Repo")
    private let pages = RepositoryProjectLinkModel.cloudflarePages(accountId: "account", projectName: "site")

    private func project(_ links: [RepositoryProjectLinkModel]) -> RepositoryProjectModel {
        RepositoryProjectModel(name: "App", primaryRepoRoot: "/project", links: links)
    }

    @MainActor
    func testTenConcurrentPostsReserveOneRemoteActionEvenAcrossCredentialChanges() async throws {
        for link in [github, pages] {
            let owner = ProviderRequestOwnership()
            let current = project([link])
            let accepted = await withTaskGroup(of: ProviderRequestOwnership.Mutation?.self) { group in
                for _ in 0..<10 {
                    group.addTask { await owner.reserve(project: current, link: link, actionID: "42") }
                }
                var actions: [ProviderRequestOwnership.Mutation] = []
                for await action in group {
                    if let action { actions.append(action) }
                }
                return actions
            }
            XCTAssertEqual(accepted.count, 1)
            let first = try XCTUnwrap(accepted.first)
            let authority: ProviderCredentialAuthority = link == github ? .github : .cloudflare
            authority.invalidate()
            XCTAssertNil(owner.reserve(project: current, link: link, actionID: "42"))
            XCTAssertFalse(owner.finish(first, current: current))
            let retry = try XCTUnwrap(owner.reserve(project: current, link: link, actionID: "42"))
            XCTAssertFalse(owner.finish(first, current: current))
            XCTAssertTrue(owner.finish(retry, current: current))
        }
    }

    @MainActor
    func testRemoteActionDoesNotDependOnLocalWindowOrBranch() async throws {
        let owner = ProviderRequestOwnership()
        let current = project([github, pages])
        let preview = RepositoryProjectLinkModel.cloudflarePages(accountId: "account", projectName: "site", branch: "dev")
        let alias = RepositoryProjectLinkModel.githubRepository(owner: "org", repo: "repo")
        let other = RepositoryProjectModel(name: "Clone", primaryRepoRoot: "/clone", links: [alias, preview])
        let retry = try XCTUnwrap(owner.reserve(project: current, link: github, actionID: "1"))
        let deploy = try XCTUnwrap(owner.reserve(project: current, link: pages, actionID: "1"))
        XCTAssertNil(owner.reserve(project: other, link: preview, actionID: "1"))
        XCTAssertNil(owner.reserve(project: other, link: alias, actionID: "1"))
        let newer = try XCTUnwrap(owner.reserve(project: current, link: github, actionID: "2"))
        XCTAssertTrue(owner.finish(newer, current: current))
        XCTAssertFalse(owner.finish(retry, current: current))
        XCTAssertTrue(owner.finish(deploy, current: current))
    }

    @MainActor
    func testReverseCompletionAndAccountSwitch() async throws {
        let owner = ProviderRequestOwnership()
        let current = project([github, pages])
        let key = ProviderRequestOwnership.ReadKey.github("/project")
        let older = owner.beginRead(key, project: current, link: github)
        let newer = owner.beginRead(key, project: current, link: github)
        XCTAssertNil(owner.takeRead(key, id: older))
        let ticket = try XCTUnwrap(owner.takeRead(key, id: newer))
        XCTAssertTrue(ticket.matches(current))
        XCTAssertFalse(ticket.matches(project([github, pages])))
        XCTAssertNil(owner.takeRead(key, id: older))
        XCTAssertNil(owner.takeRead(key, id: newer))
        ProviderCredentialAuthority.cloudflare.invalidate()
        XCTAssertTrue(ticket.matches(current))
        ProviderCredentialAuthority.github.invalidate()
        XCTAssertFalse(ticket.matches(current))
    }

    @MainActor
    func testRelinkRemoveAndStopMakePreviousOwnersPermanentlyStale() async throws {
        let current = project([github, pages])
        var relinked = current
        relinked.links = [github]
        for projects in [[relinked], [], nil] as [[RepositoryProjectModel]?] {
            let owner = ProviderRequestOwnership()
            let key = ProviderRequestOwnership.ReadKey.cloudflare("/project")
            let read = owner.beginRead(key, project: current, link: pages)
            let deploy = try XCTUnwrap(owner.reserve(project: current, link: pages, actionID: "1"))
            XCTAssertNil(owner.reserve(project: relinked, link: pages, actionID: "2"))
            if let projects {
                XCTAssertEqual(owner.invalidateObsolete(in: projects), [key])
                XCTAssertTrue(owner.invalidateObsolete(in: [current]).isEmpty)
            } else {
                owner.stop()
            }
            XCTAssertNil(owner.takeRead(key, id: read))
            XCTAssertNil(owner.reserve(project: current, link: pages, actionID: "1"))
            XCTAssertFalse(owner.finish(deploy, current: current))
            XCTAssertNotNil(owner.reserve(project: current, link: pages, actionID: "1"))
        }
    }
}
