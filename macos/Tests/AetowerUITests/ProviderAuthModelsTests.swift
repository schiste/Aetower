import XCTest
@testable import AetowerUI

@MainActor
final class ProviderAuthModelsTests: XCTestCase {
    func testBinaryReputationKeyUsesItsOwnSecretAccount() {
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: makeDefaults(), secrets: secrets)
        XCTAssertTrue(store.storeManualToken("provider", for: .github))
        let metadata = store.metadataJSONData()

        XCTAssertNil(store.binaryReputationKey)
        XCTAssertTrue(store.storeBinaryReputationKey("  sample  "))
        XCTAssertEqual(store.binaryReputationKey, "sample")
        XCTAssertEqual(secrets.retrieve(account: KeychainHelper.binaryReputationAccount), "sample")
        XCTAssertTrue(store.storeBinaryReputationKey(""))
        XCTAssertNil(store.binaryReputationKey)
        XCTAssertEqual(store.manualToken(for: .github), "provider")
        XCTAssertEqual(store.metadataJSONData(), metadata)
    }

    func testManualTokenSetsSourceAndKeepsSecretOutOfMetadataJSON() throws {
        let defaults = makeDefaults()
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: defaults, secrets: secrets)

        XCTAssertTrue(store.storeManualToken(" ghp_secret ", for: .github))

        XCTAssertEqual(store.credentialSource(for: .github), .manualToken)
        XCTAssertEqual(store.manualToken(for: .github), "ghp_secret")
        XCTAssertEqual(
            store.resolvedCredential(for: .github),
            ResolvedProviderCredential(source: .manualToken, accessToken: "ghp_secret")
        )
        let metadataJSON = try XCTUnwrap(jsonString(store.metadataJSONData()))
        XCTAssertTrue(metadataJSON.contains(#""github""#))
        XCTAssertTrue(metadataJSON.contains(#""manual_token""#))
        XCTAssertFalse(metadataJSON.contains("ghp_secret"))
    }

    func testOAuthCredentialStoresOnlyMetadataInSettings() throws {
        let defaults = makeDefaults()
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: defaults, secrets: secrets)

        let credential = ProviderOAuthCredential(
            accessToken: "oauth_access",
            refreshToken: "oauth_refresh",
            expiresAtMillis: 99_999_999_999_999,
            scopes: ["repo", "repo", "workflow"],
            accountIdentity: "octocat",
            capturedAtMillis: 123
        )

        XCTAssertTrue(store.storeOAuthCredential(credential, for: .github))

        XCTAssertEqual(store.credentialSource(for: .github), .oauth)
        XCTAssertEqual(store.oauthCredential(for: .github), credential)
        XCTAssertEqual(
            store.resolvedCredential(for: .github),
            ResolvedProviderCredential(source: .oauth, accessToken: "oauth_access")
        )
        let metadata = store.metadata(for: .github)
        XCTAssertEqual(metadata.oauth?.scopes, ["repo", "workflow"])
        XCTAssertEqual(metadata.oauth?.accountIdentity, "octocat")
        XCTAssertEqual(metadata.oauth?.capturedAtMillis, 123)
        XCTAssertEqual(metadata.oauth?.hasRefreshToken, true)

        let metadataJSON = try XCTUnwrap(jsonString(store.metadataJSONData()))
        XCTAssertTrue(metadataJSON.contains(#""account_identity":"octocat""#))
        XCTAssertTrue(metadataJSON.contains(#""has_refresh_token":true"#))
        XCTAssertFalse(metadataJSON.contains("oauth_access"))
        XCTAssertFalse(metadataJSON.contains("oauth_refresh"))
    }

    func testExpiredOAuthCredentialDoesNotResolveAccessToken() {
        let defaults = makeDefaults()
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: defaults, secrets: secrets)

        let credential = ProviderOAuthCredential(
            accessToken: "expired_access",
            expiresAtMillis: 1,
            capturedAtMillis: 1
        )

        XCTAssertTrue(store.storeOAuthCredential(credential, for: .cloudflare))

        XCTAssertEqual(store.credentialSource(for: .cloudflare), .oauth)
        XCTAssertNil(store.resolvedCredential(for: .cloudflare))
    }

    func testClearingManualTokenFallsBackToExistingOAuthCredential() {
        let defaults = makeDefaults()
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: defaults, secrets: secrets)
        let oauth = ProviderOAuthCredential(
            accessToken: "oauth_access",
            capturedAtMillis: 123
        )

        XCTAssertTrue(store.storeOAuthCredential(oauth, for: .github))
        XCTAssertTrue(store.storeManualToken("manual", for: .github))
        XCTAssertEqual(store.credentialSource(for: .github), .manualToken)

        XCTAssertTrue(store.storeManualToken("", for: .github))

        XCTAssertEqual(store.credentialSource(for: .github), .oauth)
        XCTAssertEqual(
            store.resolvedCredential(for: .github),
            ResolvedProviderCredential(source: .oauth, accessToken: "oauth_access")
        )
    }

    func testClearingOAuthCredentialFallsBackToManualToken() {
        let defaults = makeDefaults()
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: defaults, secrets: secrets)
        let oauth = ProviderOAuthCredential(
            accessToken: "oauth_access",
            capturedAtMillis: 123
        )

        XCTAssertTrue(store.storeManualToken("manual", for: .github))
        XCTAssertTrue(store.storeOAuthCredential(oauth, for: .github))
        XCTAssertEqual(store.credentialSource(for: .github), .oauth)

        store.clearOAuthCredential(for: .github)

        XCTAssertNil(store.oauthCredential(for: .github))
        XCTAssertEqual(store.credentialSource(for: .github), .manualToken)
        XCTAssertEqual(
            store.resolvedCredential(for: .github),
            ResolvedProviderCredential(source: .manualToken, accessToken: "manual")
        )
    }

    func testFailedOAuthReplacementDoesNotMixOldAndNewTokens() {
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: makeDefaults(), secrets: secrets)
        let provider = ProjectProvider.cloudflare
        let old = ProviderOAuthCredential(accessToken: "original", refreshToken: "refresh")
        let replacement = ProviderOAuthCredential(accessToken: "replacement", refreshToken: "different")
        XCTAssertTrue(store.storeOAuthCredential(old, for: provider))
        for blocked in [provider.oauthAccessTokenAccount, provider.oauthRefreshTokenAccount] {
            secrets.blockedAccount = blocked
            XCTAssertFalse(store.storeOAuthCredential(replacement, for: provider))
            XCTAssertEqual(store.oauthCredential(for: provider), old)
        }
        secrets.blockedValue = old.accessToken
        XCTAssertFalse(store.storeOAuthCredential(replacement, for: provider))
        XCTAssertNil(store.oauthCredential(for: provider))
        XCTAssertNil(store.resolvedAccessToken(for: provider))
    }

    func testFailedOAuthRemovalKeepsMetadataForRetry() throws {
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: makeDefaults(), secrets: secrets)
        let provider = ProjectProvider.github
        let oauth = ProviderOAuthCredential(accessToken: "access", refreshToken: "refresh")
        XCTAssertTrue(store.storeOAuthCredential(oauth, for: provider))
        for blocked in [provider.oauthRefreshTokenAccount, provider.oauthAccessTokenAccount] {
            secrets.blockedAccount = blocked
            XCTAssertThrowsError(try store.removeOAuthCredential(for: provider))
            XCTAssertEqual(store.credentialSource(for: provider), .oauth)
            XCTAssertEqual(store.resolvedAccessToken(for: provider), "access")
        }
        secrets.blockedAccount = nil
        XCTAssertEqual(try store.removeOAuthCredential(for: provider), "access")
        XCTAssertNil(store.metadataJSONData())
    }

    func testResetTriesEveryProviderAndReportsPartialDeletion() {
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: makeDefaults(), secrets: secrets)
        XCTAssertTrue(store.storeManualToken("first", for: .github))
        XCTAssertTrue(store.storeManualToken("second", for: .cloudflare))
        secrets.blockedAccount = ProjectProvider.github.manualTokenAccount
        XCTAssertFalse(store.resetAllChecked())
        XCTAssertNotNil(store.metadataJSONData())
        XCTAssertEqual(store.manualToken(for: .github), "first")
        XCTAssertNil(store.manualToken(for: .cloudflare))
        secrets.blockedAccount = nil
        XCTAssertTrue(store.resetAllChecked())
        XCTAssertNil(store.metadataJSONData())
    }

    func testUnreadableSecretAndMalformedMetadataAreNotMissingCredentials() {
        let defaults = makeDefaults()
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: defaults, secrets: secrets)
        secrets.readUnavailable = true
        XCTAssertThrowsError(try store.checkedManualToken(for: .github))
        XCTAssertThrowsError(try store.checkedBinaryReputationKey())
        XCTAssertThrowsError(try store.removeOAuthCredential(for: .github))
        secrets.readUnavailable = false
        let malformed = Data("invalid".utf8)
        defaults.set(malformed, forKey: ProviderCredentialStore.metadataDefaultsKey)
        XCTAssertFalse(store.storeManualToken("new", for: .github))
        XCTAssertNil(store.manualToken(for: .github))
        XCTAssertEqual(store.metadataJSONData(), malformed)
    }

    func testInvalidV1MetadataCannotActivateLingeringManualCredentials() throws {
        let defaults = makeDefaults()
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: defaults, secrets: secrets)
        let key = ProviderCredentialStore.metadataDefaultsKey
        XCTAssertEqual(key, "settings.providerCredentials.v1")
        XCTAssertTrue(store.storeManualToken("earlier", for: .github))
        let invalid: [Any] = [
            "unexpected defaults type",
            Data("not JSON".utf8),
            Data(#"{"github":{"source":"future"}}"#.utf8),
            Data(#"{"unsupported":{"source":"manual_token"}}"#.utf8),
            Data(#"{"github":{"source":"oauth"}}"#.utf8),
            Data(#"{"github":{"source":"oauth","oauth":{"expires_at_millis":1}}}"#.utf8)
        ]
        for value in invalid {
            defaults.set(value, forKey: key)
            XCTAssertEqual(store.selection(for: .github), .invalid)
            XCTAssertEqual(store.credentialSource(for: .github), .none)
            XCTAssertNil(store.resolvedCredential(for: .github))
            XCTAssertNil(store.resolvedAccessToken(for: .github))
            XCTAssertNil(store.manualToken(for: .github))
            XCTAssertThrowsError(try store.checkedManualToken(for: .github))
            XCTAssertFalse(store.credentialNeedsRefresh(for: .github))
            XCTAssertEqual(secrets.reads, 0)
        }
        secrets.blockedAccount = ProjectProvider.github.manualTokenAccount
        XCTAssertFalse(store.resetAllChecked())
        XCTAssertNil(store.resolvedAccessToken(for: .github))
        secrets.blockedAccount = nil
        XCTAssertTrue(store.resetAllChecked())
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertNil(store.resolvedAccessToken(for: .github))
        XCTAssertTrue(store.storeManualToken("new", for: .github))
        XCTAssertEqual(store.resolvedAccessToken(for: .github), "new")
    }

    func testMissingProviderRecordKeepsLegacyManualFallback() {
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: makeDefaults(), secrets: secrets)
        XCTAssertTrue(secrets.store("legacy", account: ProjectProvider.github.manualTokenAccount))
        XCTAssertEqual(store.selection(for: .github), .legacy)
        XCTAssertEqual(store.resolvedAccessToken(for: .github), "legacy")
        XCTAssertTrue(store.storeManualToken("other", for: .cloudflare))
        XCTAssertEqual(store.credentialSource(for: .github), .manualToken)
        XCTAssertEqual(store.resolvedAccessToken(for: .github), "legacy")
        XCTAssertEqual(store.selection(for: .cloudflare), .manualToken)
        XCTAssertEqual(store.resolvedAccessToken(for: .cloudflare), "other")
    }

    func testExpiredOAuthMayUseManualButUnavailableActiveOAuthCannot() {
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: makeDefaults(), secrets: secrets)
        let provider = ProjectProvider.cloudflare
        XCTAssertTrue(store.storeManualToken("manual", for: provider))
        let active = ProviderOAuthCredential(accessToken: "live")
        XCTAssertTrue(store.storeOAuthCredential(active, for: provider))
        XCTAssertEqual(store.resolvedAccessToken(for: provider), "live")
        XCTAssertTrue(secrets.delete(account: provider.oauthAccessTokenAccount))
        XCTAssertNil(store.resolvedAccessToken(for: provider))

        let expired = ProviderOAuthCredential(accessToken: "old", refreshToken: "refresh", expiresAtMillis: 1)
        XCTAssertTrue(store.storeOAuthCredential(expired, for: provider))
        XCTAssertEqual(store.credentialSource(for: provider), .oauth)
        XCTAssertEqual(store.selection(for: provider), .expiredOAuth)
        XCTAssertTrue(store.credentialNeedsRefresh(for: provider))
        XCTAssertEqual(
            store.resolvedCredential(for: provider),
            ResolvedProviderCredential(source: .manualToken, accessToken: "manual")
        )
    }

    func testStatusIdentityTracksExpiryWithoutKeychainReads() {
        let secrets = InMemoryProviderSecretStore()
        let store = ProviderCredentialStore(defaults: makeDefaults(), secrets: secrets)
        let oauth = ProviderOAuthCredential(accessToken: "access", expiresAtMillis: 70_000)
        XCTAssertTrue(store.storeOAuthCredential(oauth, for: .github))
        let baseline = secrets.reads
        let active = store.selection(for: .github, nowMillis: 9_999)
        XCTAssertEqual(active, .oauth(ProviderOAuthCredentialMetadata(credential: oauth)))
        XCTAssertEqual(active.expiresAtMillis, 10_000)
        XCTAssertFalse(oauth.isExpired(nowMillis: 9_999))
        for now in [10_000, 70_000, UInt64.max] {
            XCTAssertTrue(oauth.isExpired(nowMillis: now))
            XCTAssertEqual(store.selection(for: .github, nowMillis: now), .expiredOAuth)
        }
        XCTAssertEqual(secrets.reads, baseline)
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "AetowerProviderAuthTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { [suiteName] in
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func jsonString(_ data: Data?) -> String? {
        guard let data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

final class InMemoryProviderSecretStore: ProviderCredentialSecretStoring, CheckedCredentialReading {
    private var values: [String: String] = [:]
    private(set) var reads = 0
    var blockedAccount: String?
    var blockedValue: String?
    var readUnavailable = false

    func store(_ value: String, account: String) -> Bool {
        guard account != blockedAccount, value != blockedValue else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            values.removeValue(forKey: account)
        } else {
            values[account] = trimmed
        }
        return true
    }

    func retrieve(account: String) -> String? {
        reads += 1
        return values[account]
    }

    func checkedValue(account: String) throws -> String? {
        guard !readUnavailable else { throw CocoaError(.fileReadNoPermission) }
        return retrieve(account: account)
    }

    func delete(account: String) -> Bool {
        guard account != blockedAccount else { return false }
        values.removeValue(forKey: account)
        return true
    }
}
