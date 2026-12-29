import Foundation

struct GitHubOAuthDeviceCode: Equatable, Sendable {
    let deviceCode: String
    let userCode: String
    let verificationURI: URL
    let expiresIn: Int
    let interval: Int

    static func delayNanoseconds(_ seconds: Int) throws -> UInt64 {
        guard seconds > 0 else { throw GitHubOAuthDeviceClientError.invalidInterval }
        let (delay, overflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        guard !overflow else { throw GitHubOAuthDeviceClientError.invalidInterval }
        return delay
    }

    static func slowerInterval(current: Int, suggested: Int?) throws -> Int {
        let (minimum, overflow) = current.addingReportingOverflow(5)
        guard !overflow else { throw GitHubOAuthDeviceClientError.invalidInterval }
        let next = max(minimum, suggested ?? minimum)
        _ = try delayNanoseconds(next)
        return next
    }
}

struct GitHubOAuthAccessToken: Equatable, Sendable {
    let accessToken: String
    let scopes: [String]
    let tokenType: String
}

enum GitHubOAuthDevicePollResult: Equatable, Sendable {
    case pending
    case slowDown(interval: Int?)
    case authorized(GitHubOAuthAccessToken)
    case denied(String)
    case expired(String)
    case failed(String)
}

struct GitHubOAuthDeviceClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let live = GitHubOAuthDeviceClient()

    private let githubBaseURL: URL
    private let apiBaseURL: URL
    private let transport: Transport
    private let decoder: JSONDecoder

    init(
        githubBaseURL: URL = URL(string: "https://github.com")!,
        apiBaseURL: URL = URL(string: "https://api.github.com")!,
        transport: @escaping Transport = Self.urlSessionTransport
    ) {
        self.githubBaseURL = githubBaseURL
        self.apiBaseURL = apiBaseURL
        self.transport = transport
        self.decoder = JSONDecoder()
    }

    func requestDeviceCode(
        clientID: String,
        scopes: [String]
    ) async throws -> GitHubOAuthDeviceCode {
        let response = try await postForm(
            GitHubOAuthDeviceCodeResponse.self,
            url: githubBaseURL.appending(path: "login/device/code"),
            parameters: [
                "client_id": clientID,
                "scope": scopes.joined(separator: " "),
            ]
        )
        guard !response.deviceCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !response.userCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              response.expiresIn > 0,
              let url = URL(string: response.verificationURI),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased()
        else { throw GitHubOAuthDeviceClientError.invalidDeviceCode }
        let port = url.port ?? 443
        let isGitHub = host == "github.com" && port == 443
        let isConfiguredOrigin = host == githubBaseURL.host?.lowercased() && port == (githubBaseURL.port ?? 443)
        guard isGitHub || isConfiguredOrigin else { throw GitHubOAuthDeviceClientError.invalidDeviceCode }

        // RFC 8628 defaults to five seconds when the server omits its interval.
        let interval = response.interval ?? 5
        _ = try GitHubOAuthDeviceCode.delayNanoseconds(interval)
        return GitHubOAuthDeviceCode(
            deviceCode: response.deviceCode,
            userCode: response.userCode,
            verificationURI: url,
            expiresIn: response.expiresIn,
            interval: interval
        )
    }

    func pollAccessToken(
        clientID: String,
        deviceCode: String
    ) async throws -> GitHubOAuthDevicePollResult {
        let response = try await postForm(
            GitHubOAuthAccessTokenResponse.self,
            url: githubBaseURL.appending(path: "login/oauth/access_token"),
            parameters: [
                "client_id": clientID,
                "device_code": deviceCode,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ]
        )
        if response.error == nil,
           let accessToken = response.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accessToken.isEmpty {
            return .authorized(
                GitHubOAuthAccessToken(
                    accessToken: accessToken,
                    scopes: OAuthForm.scopes(response.scope?.split(separator: ",") ?? []),
                    tokenType: response.tokenType ?? "bearer"
                )
            )
        }
        switch response.error {
        case "authorization_pending":
            return .pending
        case "slow_down":
            if let interval = response.interval {
                _ = try GitHubOAuthDeviceCode.delayNanoseconds(interval)
            }
            return .slowDown(interval: response.interval)
        case "expired_token", "token_expired":
            return .expired(response.errorDescription ?? "GitHub device code expired.")
        case "access_denied":
            return .denied(response.errorDescription ?? "GitHub authorization was denied.")
        case let error?:
            return .failed(response.errorDescription ?? "GitHub OAuth failed: \(error).")
        case nil:
            return .failed("GitHub OAuth returned no token.")
        }
    }

    func fetchUserIdentity(accessToken: String) async throws -> String? {
        let url = apiBaseURL.appending(path: "user")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Aetower", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw GitHubOAuthDeviceClientError.httpStatus(response.statusCode)
        }
        let user = try decoder.decode(GitHubOAuthUserResponse.self, from: data)
        return user.login
    }

    private func postForm<T: Decodable>(
        _ type: T.Type,
        url: URL,
        parameters: [String: String]
    ) async throws -> T {
        let request = OAuthForm.request(url: url, parameters: parameters)
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw GitHubOAuthDeviceClientError.httpStatus(response.statusCode)
        }
        return try decoder.decode(type, from: data)
    }

    private static func urlSessionTransport(
        request: URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubOAuthDeviceClientError.invalidResponse
        }
        return (data, http)
    }
}

private struct GitHubOAuthDeviceCodeResponse: Decodable {
    let deviceCode: String
    let userCode: String
    let verificationURI: String
    let expiresIn: Int
    let interval: Int?

    private enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case expiresIn = "expires_in"
        case interval
    }
}

private struct GitHubOAuthAccessTokenResponse: Decodable {
    let accessToken: String?
    let tokenType: String?
    let scope: String?
    let error: String?
    let errorDescription: String?
    let interval: Int?

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case scope
        case error
        case errorDescription = "error_description"
        case interval
    }
}

private struct GitHubOAuthUserResponse: Decodable {
    let login: String?
}

private enum GitHubOAuthDeviceClientError: LocalizedError {
    case invalidResponse
    case invalidDeviceCode
    case invalidInterval
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidDeviceCode:
            return "GitHub returned an invalid device code or verification URL."
        case .invalidInterval:
            return "GitHub returned an invalid device polling interval."
        case .invalidResponse:
            return "GitHub OAuth returned a non-HTTP response."
        case let .httpStatus(status):
            return "GitHub OAuth failed with HTTP \(status)."
        }
    }
}
