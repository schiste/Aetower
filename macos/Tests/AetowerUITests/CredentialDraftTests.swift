import XCTest
@testable import AetowerUI

final class CredentialDraftTests: XCTestCase {
    private func store(_ secrets: InMemoryProviderSecretStore) -> ProviderCredentialStore {
        let name = "CredentialDraftTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { [name] in
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        return ProviderCredentialStore(defaults: defaults, secrets: secrets)
    }

    @MainActor
    func testTenDraftsCannotOverwriteFirstCommit() async throws {
        let credentials = store(InMemoryProviderSecretStore())
        var drafts = Array(repeating: CredentialDraft(), count: 10)
        for index in drafts.indices {
            _ = try drafts[index].read(.github, from: credentials)
        }
        try drafts[9].save([.github: "winner"], to: credentials)
        for index in 0..<9 {
            XCTAssertThrowsError(try drafts[index].save([.github: "older"], to: credentials))
        }
        XCTAssertEqual(credentials.manualToken(for: .github), "winner")
    }

    @MainActor
    func testStaleLastFieldRejectsEntireDraftAndUnchangedDoesNotOverrideOAuth() async throws {
        let credentials = store(InMemoryProviderSecretStore())
        var draft = CredentialDraft()
        _ = try draft.read(.github, from: credentials)
        _ = try draft.read(.cloudflare, from: credentials)
        ProviderCredentialAuthority.cloudflare.invalidate()
        let oauth = ProviderOAuthCredential(accessToken: "connected")
        XCTAssertTrue(credentials.storeOAuthCredential(oauth, for: .cloudflare))
        XCTAssertThrowsError(try draft.save([.github: "first", .cloudflare: "last"], to: credentials))
        XCTAssertNil(credentials.manualToken(for: .github))
        try draft.save([.github: "first", .cloudflare: ""], to: credentials)
        XCTAssertEqual(credentials.credentialSource(for: .cloudflare), .oauth)
        XCTAssertEqual(credentials.manualToken(for: .github), "first")
    }

    @MainActor
    func testPartialFailureRetriesOnlyUncommittedFields() async throws {
        let secrets = InMemoryProviderSecretStore()
        let credentials = store(secrets)
        var draft = CredentialDraft()
        _ = try draft.read(.github, from: credentials)
        _ = try draft.read(.cloudflare, from: credentials)
        let changes: [CredentialDraft.Field: String] = [.github: "one", .cloudflare: "two"]
        secrets.blockedAccount = ProjectProvider.cloudflare.manualTokenAccount
        XCTAssertThrowsError(try draft.save(changes, to: credentials))
        XCTAssertEqual(credentials.manualToken(for: .github), "one")
        let revision = ProviderCredentialAuthority.github.revision
        secrets.blockedAccount = ProjectProvider.github.manualTokenAccount
        try draft.save(changes, to: credentials)
        XCTAssertEqual(ProviderCredentialAuthority.github.revision, revision)
        XCTAssertEqual(credentials.manualToken(for: .cloudflare), "two")
    }

    @MainActor
    func testManualEditAndResetRevokePendingOwners() async throws {
        let credentials = store(InMemoryProviderSecretStore())
        var draft = CredentialDraft()
        _ = try draft.read(.github, from: credentials)
        let github = ProviderCredentialAuthority.github
        let cloudflare = ProviderCredentialAuthority.cloudflare
        let id = UUID()
        github.claim(id) {}
        cloudflare.claim(id) {}
        try draft.save([.github: "manual"], to: credentials)
        XCTAssertFalse(github.recordMutation(id))
        XCTAssertTrue(cloudflare.owns(id))
        CredentialDraft.invalidateAll()
        XCTAssertFalse(cloudflare.recordMutation(id))
        XCTAssertThrowsError(try draft.save([.github: "stale"], to: credentials))
    }
}
