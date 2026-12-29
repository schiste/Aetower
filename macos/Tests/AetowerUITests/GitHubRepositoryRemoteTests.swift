import XCTest
@testable import AetowerUI

final class GitHubRepositoryRemoteTests: XCTestCase {
    func testRemoteFormsAndRedactedInventory() {
        let expected = RepositoryProjectLinkModel.githubRepository(owner: "Org", repo: "app-kit")
        for remote in [
            "git@github.com:Org/app-kit.git", "github.com:Org/app-kit.git",
            "github.com/Org/app-kit", "https://GITHUB.COM/Org/app-kit.git/",
            "ssh://git@github.com:22/Org/app-kit", "http://github.com/Org/app-kit?ref=main",
        ] {
            XCTAssertEqual(GitHubRepositoryRemote.link(remote: remote), expected, remote)
        }
        XCTAssertEqual(
            GitHubRepositoryRemote.link(remote: "", host: "github.com", owner: "Org", name: "app-kit"),
            expected
        )
        XCTAssertEqual(
            GitHubRepositoryRemote.link(remote: "github.com/org/App-Kit", owner: "Org", name: "app-kit"),
            expected
        )
    }

    func testIgnoreUnrelatedOrAmbiguousRemotes() {
        for remote in [
            "notgithub.com/a/b", "https://github.com.example/a/b", "https://github.com@other.example/a/b",
            "https://example.test/github.com/a/b", "https://example.test/a/b?host=github.com",
            "file:///github.com/a/b", "github.com/../abc", "github.com/a/b/extra",
            "git@github.com:a/b%2Fc.git", "github.com/a/.git", "github.com//empty",
        ] {
            XCTAssertNil(GitHubRepositoryRemote.link(remote: remote), remote)
        }
        XCTAssertNil(GitHubRepositoryRemote.link(remote: "github.com/a/b", host: "mirror.test"))
        XCTAssertNil(GitHubRepositoryRemote.link(remote: "github.com/a/b", owner: "other"))
    }
}
