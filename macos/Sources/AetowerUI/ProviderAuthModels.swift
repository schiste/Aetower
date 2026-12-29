import Foundation

public enum ProviderCredentialSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case manualToken = "manual_token"
    case oauth

    public var id: String { rawValue }
}

public enum ProjectProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case github
    case cloudflare

    public var id: String { rawValue }

    var manualTokenAccount: String {
        switch self {
        case .github: return KeychainHelper.githubProviderTokenAccount
        case .cloudflare: return KeychainHelper.cloudflareProviderTokenAccount
        }
    }

    var oauthAccessTokenAccount: String {
        "provider.oauth.\(rawValue).accessToken"
    }

    var oauthRefreshTokenAccount: String {
        "provider.oauth.\(rawValue).refreshToken"
    }
}

public struct ProviderOAuthCredential: Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAtMillis: UInt64?
    public var scopes: [String]
    public var accountIdentity: String?
    public var capturedAtMillis: UInt64

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAtMillis: UInt64? = nil,
        scopes: [String] = [],
        accountIdentity: String? = nil,
        capturedAtMillis: UInt64 = Self.currentMillis()
    ) {
        self.accessToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.refreshToken = Self.normalizedOptional(refreshToken)
        self.expiresAtMillis = expiresAtMillis
        self.scopes = Self.normalizedScopes(scopes)
        self.accountIdentity = Self.normalizedOptional(accountIdentity)
        self.capturedAtMillis = capturedAtMillis
    }

    /// Treat a token that expires within the skew buffer as already expired, so
    /// we refresh proactively instead of firing a request that 401s in flight.
    static let expiryskewBufferMillis: UInt64 = 60_000

    fileprivate static func effectiveExpiry(_ expiry: UInt64?) -> UInt64? {
        expiry.map { $0 - min($0, expiryskewBufferMillis) }
    }

    public func isExpired(nowMillis: UInt64 = Self.currentMillis()) -> Bool {
        guard let deadline = Self.effectiveExpiry(expiresAtMillis) else { return false }
        return nowMillis >= deadline
    }

    private static func normalizedOptional(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedScopes(_ scopes: [String]) -> [String] {
        var seen = Set<String>()
        return scopes.compactMap { scope in
            let trimmed = scope.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    public static func currentMillis() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1000)
    }
}

public struct ProviderOAuthCredentialMetadata: Codable, Equatable, Sendable {
    public var expiresAtMillis: UInt64?
    public var scopes: [String]
    public var accountIdentity: String?
    public var capturedAtMillis: UInt64
    public var hasRefreshToken: Bool

    public init(
        expiresAtMillis: UInt64? = nil,
        scopes: [String] = [],
        accountIdentity: String? = nil,
        capturedAtMillis: UInt64,
        hasRefreshToken: Bool
    ) {
        self.expiresAtMillis = expiresAtMillis
        self.scopes = scopes
        self.accountIdentity = accountIdentity
        self.capturedAtMillis = capturedAtMillis
        self.hasRefreshToken = hasRefreshToken
    }

    init(credential: ProviderOAuthCredential) {
        self.init(
            expiresAtMillis: credential.expiresAtMillis,
            scopes: credential.scopes,
            accountIdentity: credential.accountIdentity,
            capturedAtMillis: credential.capturedAtMillis,
            hasRefreshToken: credential.refreshToken != nil
        )
    }

    private enum CodingKeys: String, CodingKey {
        case expiresAtMillis = "expires_at_millis"
        case scopes
        case accountIdentity = "account_identity"
        case capturedAtMillis = "captured_at_millis"
        case hasRefreshToken = "has_refresh_token"
    }
}

public struct ProviderCredentialMetadata: Codable, Equatable, Sendable {
    public var source: ProviderCredentialSource
    public var oauth: ProviderOAuthCredentialMetadata?

    public init(
        source: ProviderCredentialSource = .none,
        oauth: ProviderOAuthCredentialMetadata? = nil
    ) {
        self.source = source
        self.oauth = oauth
    }
}

/// Non-secret routing information for use alongside the authority revision.
/// A legacy account may or may not have a manual token in Keychain.
enum ProviderCredentialSelection: Equatable, Sendable {
    case invalid
    case legacy
    case manualToken
    case oauth(ProviderOAuthCredentialMetadata)
    case expiredOAuth

    /// The instant the active route changes, including the refresh buffer.
    var expiresAtMillis: UInt64? {
        guard case let .oauth(metadata) = self else { return nil }
        return ProviderOAuthCredential.effectiveExpiry(metadata.expiresAtMillis)
    }
}

public struct ResolvedProviderCredential: Equatable, Sendable {
    public var source: ProviderCredentialSource
    public var accessToken: String

    public init(source: ProviderCredentialSource, accessToken: String) {
        self.source = source
        self.accessToken = accessToken
    }
}

public protocol ProviderCredentialSecretStoring {
    @discardableResult
    func store(_ value: String, account: String) -> Bool
    func retrieve(account: String) -> String?
    @discardableResult
    func delete(account: String) -> Bool
}

// Existing secret-store adapters expose only an optional. Keychain reads
// additionally distinguish a missing item from a failure to unlock or decode it.
protocol CheckedCredentialReading {
    func checkedValue(account: String) throws -> String?
}

extension KeychainProviderCredentialSecretStore: CheckedCredentialReading {
    func checkedValue(account: String) throws -> String? {
        try KeychainHelper.checkedValue(account: account)
    }
}

public struct KeychainProviderCredentialSecretStore: ProviderCredentialSecretStoring {
    public init() {}

    @discardableResult
    public func store(_ value: String, account: String) -> Bool {
        KeychainHelper.store(value, account: account)
    }

    public func retrieve(account: String) -> String? {
        KeychainHelper.retrieve(account: account)
    }

    @discardableResult
    public func delete(account: String) -> Bool {
        KeychainHelper.delete(account: account)
    }
}

public struct ProviderCredentialStore {
    public static let metadataDefaultsKey = "settings.providerCredentials.v1"

    private let defaults: UserDefaults
    private let secrets: ProviderCredentialSecretStoring

    public init(
        defaults: UserDefaults = .standard,
        secrets: ProviderCredentialSecretStoring = KeychainProviderCredentialSecretStore()
    ) {
        self.defaults = defaults
        self.secrets = secrets
    }

    // This key is independent of repository provider metadata and OAuth state.
    var binaryReputationKey: String? {
        secrets.retrieve(account: KeychainHelper.binaryReputationAccount)
    }

    @discardableResult
    func storeBinaryReputationKey(_ key: String) -> Bool {
        return secrets.store(key, account: KeychainHelper.binaryReputationAccount)
    }

    private func checkedSecret(_ account: String) throws -> String? {
        if let reader = secrets as? CheckedCredentialReading {
            return normalizedSecret(try reader.checkedValue(account: account))
        }
        return normalizedSecret(secrets.retrieve(account: account))
    }

    func checkedBinaryReputationKey() throws -> String? {
        try checkedSecret(KeychainHelper.binaryReputationAccount)
    }

    func checkedManualToken(for provider: ProjectProvider) throws -> String? {
        guard selection(for: provider) != .invalid else { throw CredentialError.invalidMetadata }
        return try checkedSecret(provider.manualTokenAccount)
    }

    func selection(
        for provider: ProjectProvider,
        nowMillis: UInt64 = ProviderOAuthCredential.currentMillis()
    ) -> ProviderCredentialSelection {
        do {
            guard let metadata = try allMetadata()[provider.rawValue] else { return .legacy }
            switch metadata.source {
            case .none:
                return .legacy
            case .manualToken:
                return .manualToken
            case .oauth:
                guard let oauth = metadata.oauth else { return .invalid }
                let active = ProviderCredentialSelection.oauth(oauth)
                if let deadline = active.expiresAtMillis, nowMillis >= deadline { return .expiredOAuth }
                return active
            }
        } catch {
            return .invalid
        }
    }

    public func credentialSource(for provider: ProjectProvider) -> ProviderCredentialSource {
        switch selection(for: provider) {
        case .invalid: return .none
        case .legacy: return storedManualToken(for: provider) == nil ? .none : .manualToken
        case .manualToken: return .manualToken
        case .oauth, .expiredOAuth: return .oauth
        }
    }

    public func metadata(for provider: ProjectProvider) -> ProviderCredentialMetadata {
        do {
            return try allMetadata()[provider.rawValue] ?? ProviderCredentialMetadata()
        } catch {
            NSLog("Aetower could not read provider credential metadata.")
            return ProviderCredentialMetadata()
        }
    }

    public func manualToken(for provider: ProjectProvider) -> String? {
        guard selection(for: provider) != .invalid else { return nil }
        return storedManualToken(for: provider)
    }

    private func storedManualToken(for provider: ProjectProvider) -> String? {
        normalizedSecret(secrets.retrieve(account: provider.manualTokenAccount))
    }

    @discardableResult
    public func storeManualToken(_ token: String, for provider: ProjectProvider) -> Bool {
        let sanitized = normalizedSecret(token)
        do {
            var records = try allMetadata()
            var metadata = records[provider.rawValue] ?? ProviderCredentialMetadata()
            if sanitized != nil {
                metadata.source = .manualToken
            } else if metadata.oauth != nil, try checkedSecret(provider.oauthAccessTokenAccount) != nil {
                metadata.source = .oauth
            } else {
                metadata.source = .none
            }
            records[provider.rawValue] = metadata
            let data = try encodedMetadata(records)
            guard secrets.store(sanitized ?? "", account: provider.manualTokenAccount) else { return false }
            saveMetadata(data)
            return true
        } catch {
            return false
        }
    }

    public func oauthCredential(for provider: ProjectProvider) -> ProviderOAuthCredential? {
        guard let metadata = metadata(for: provider).oauth,
              let accessToken = normalizedSecret(
                  secrets.retrieve(account: provider.oauthAccessTokenAccount)
              )
        else {
            return nil
        }
        let refreshToken = metadata.hasRefreshToken
            ? normalizedSecret(secrets.retrieve(account: provider.oauthRefreshTokenAccount))
            : nil
        return ProviderOAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMillis: metadata.expiresAtMillis,
            scopes: metadata.scopes,
            accountIdentity: metadata.accountIdentity,
            capturedAtMillis: metadata.capturedAtMillis
        )
    }

    @discardableResult
    public func storeOAuthCredential(
        _ credential: ProviderOAuthCredential,
        for provider: ProjectProvider
    ) -> Bool {
        guard !credential.accessToken.isEmpty else { return false }
        do {
            var records = try allMetadata()
            records[provider.rawValue] = ProviderCredentialMetadata(
                source: .oauth, oauth: ProviderOAuthCredentialMetadata(credential: credential)
            )
            let data = try encodedMetadata(records)
            let account = provider.oauthAccessTokenAccount
            let previous = try checkedSecret(account)
            guard secrets.store(credential.accessToken, account: account) else { return false }
            let refreshStored: Bool
            if let refreshToken = credential.refreshToken {
                refreshStored = secrets.store(refreshToken, account: provider.oauthRefreshTokenAccount)
            } else {
                refreshStored = secrets.delete(account: provider.oauthRefreshTokenAccount)
            }
            guard refreshStored else {
                // Keychain cannot atomically replace two accounts. If even rollback
                // fails, never resolve the new access token with old metadata.
                if !secrets.store(previous ?? "", account: account) {
                    records[provider.rawValue]?.oauth = nil
                    saveMetadata(try encodedMetadata(records))
                    NSLog("Aetower could not restore a previous OAuth credential. Reconnect the provider.")
                }
                return false
            }
            saveMetadata(data)
            return true
        } catch {
            return false
        }
    }

    public func resolvedCredential(for provider: ProjectProvider) -> ResolvedProviderCredential? {
        let selected = selection(for: provider)
        switch selected {
        case .invalid:
            return nil
        case .oauth:
            let token = normalizedSecret(secrets.retrieve(account: provider.oauthAccessTokenAccount))
            // Unlocking Keychain may have crossed the refresh deadline. Only
            // expiry permits a fallback to a different account.
            if let deadline = selected.expiresAtMillis, ProviderOAuthCredential.currentMillis() >= deadline {
                fallthrough
            }
            return token.map { ResolvedProviderCredential(source: .oauth, accessToken: $0) }
        case .manualToken, .legacy, .expiredOAuth:
            guard let token = storedManualToken(for: provider) else { return nil }
            return ResolvedProviderCredential(source: .manualToken, accessToken: token)
        }
    }

    /// True when the OAuth token is expired and a stored refresh token exists —
    /// the signal for the provider client to run a token-refresh exchange.
    public func credentialNeedsRefresh(for provider: ProjectProvider) -> Bool {
        guard credentialSource(for: provider) == .oauth,
              let credential = oauthCredential(for: provider)
        else {
            return false
        }
        return credential.isExpired() && credential.refreshToken != nil
    }

    public func resolvedAccessToken(for provider: ProjectProvider) -> String? {
        resolvedCredential(for: provider)?.accessToken
    }

    public func clear(_ provider: ProjectProvider) {
        do {
            var records = try allMetadata()
            records[provider.rawValue] = nil
            let data = try encodedMetadata(records)
            guard deleteAccounts(for: provider) else { throw CredentialError.deleteFailed }
            saveMetadata(data)
        } catch {
            NSLog("Aetower could not clear all credentials for a provider.")
        }
    }

    public func clearOAuthCredential(for provider: ProjectProvider) {
        do {
            _ = try removeOAuthCredential(for: provider)
        } catch {
            NSLog("Aetower could not disconnect an OAuth credential.")
        }
    }

    // Capture the token to revoke before deleting it. Keep the access item and
    // metadata available for retry if removal of the refresh item fails.
    func removeOAuthCredential(for provider: ProjectProvider) throws -> String? {
        var records = try allMetadata()
        let token = try checkedSecret(provider.oauthAccessTokenAccount)
        let source: ProviderCredentialSource = try checkedManualToken(for: provider) == nil ? .none : .manualToken
        records[provider.rawValue] = ProviderCredentialMetadata(source: source)
        let data = try encodedMetadata(records)
        guard secrets.delete(account: provider.oauthRefreshTokenAccount) else { throw CredentialError.deleteFailed }
        guard secrets.delete(account: provider.oauthAccessTokenAccount) else { throw CredentialError.deleteFailed }
        saveMetadata(data)
        return token
    }

    public func resetAll() {
        if !resetAllChecked() {
            NSLog("Aetower could not clear all provider credentials.")
        }
    }

    func resetAllChecked() -> Bool {
        var cleared = true
        for provider in ProjectProvider.allCases {
            if !deleteAccounts(for: provider) { cleared = false }
        }
        if cleared { defaults.removeObject(forKey: Self.metadataDefaultsKey) }
        return cleared
    }

    private func deleteAccounts(for provider: ProjectProvider) -> Bool {
        let manual = secrets.delete(account: provider.manualTokenAccount)
        let access = secrets.delete(account: provider.oauthAccessTokenAccount)
        let refresh = secrets.delete(account: provider.oauthRefreshTokenAccount)
        return manual && access && refresh
    }

    public func metadataJSONData() -> Data? {
        defaults.data(forKey: Self.metadataDefaultsKey)
    }

    private enum CredentialError: Error {
        case invalidMetadata
        case deleteFailed
    }

    private func allMetadata() throws -> [String: ProviderCredentialMetadata] {
        guard let stored = defaults.object(forKey: Self.metadataDefaultsKey) else { return [:] }
        guard let data = stored as? Data else { throw CredentialError.invalidMetadata }
        let records = try JSONDecoder().decode([String: ProviderCredentialMetadata].self, from: data)
        guard records.keys.allSatisfy({ ProjectProvider(rawValue: $0) != nil }) else {
            throw CredentialError.invalidMetadata
        }
        return records
    }

    private func encodedMetadata(_ metadata: [String: ProviderCredentialMetadata]) throws -> Data? {
        let retained = metadata.filter { _, value in
            value.source != .none || value.oauth != nil
        }
        return retained.isEmpty ? nil : try JSONEncoder().encode(retained)
    }

    private func saveMetadata(_ data: Data?) {
        if let data {
            defaults.set(data, forKey: Self.metadataDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.metadataDefaultsKey)
        }
    }

    private func normalizedSecret(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
