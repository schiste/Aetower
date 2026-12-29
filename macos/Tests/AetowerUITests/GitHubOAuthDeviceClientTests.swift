import Foundation
import XCTest
@testable import AetowerUI

final class GitHubOAuthDeviceClientTests: XCTestCase {
    func testFormEncodingAndScopeNormalization() throws {
        let request = OAuthForm.request(
            url: try XCTUnwrap(URL(string: "https://github.test/token")),
            parameters: ["z": "a&b", "empty": "", "a": "x y"]
        )
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(request.httpBody, Data("a=x%20y&z=a%26b".utf8))
        XCTAssertEqual(OAuthForm.scopes([" read ", "a b", "read", " "]), ["read", "a b"])
    }

    func testRequestsDeviceCodeWithClientIDAndScopes() async throws {
        let recorder = OAuthRequestRecorder()
        let client = GitHubOAuthDeviceClient(
            githubBaseURL: try XCTUnwrap(URL(string: "https://github.test")),
            apiBaseURL: try XCTUnwrap(URL(string: "https://api.github.test")),
            transport: { request in
                await recorder.record(request)
                return try Self.httpResponse(
                    request: request,
                    body: """
                    {
                      "device_code": "device-123",
                      "user_code": "ABCD-EFGH",
                      "verification_uri": "https://github.com/login/device",
                      "expires_in": 900,
                      "interval": 5
                    }
                    """
                )
            }
        )

        let code = try await client.requestDeviceCode(
            clientID: "client-123",
            scopes: ["repo", "read:user"]
        )

        let recordedRequest = await recorder.lastRequest
        let capturedRequest = try XCTUnwrap(recordedRequest)
        XCTAssertEqual(capturedRequest.url?.path, "/login/device/code")
        XCTAssertEqual(capturedRequest.httpMethod, "POST")
        XCTAssertEqual(capturedRequest.value(forHTTPHeaderField: "Accept"), "application/json")
        let body = String(data: try XCTUnwrap(capturedRequest.httpBody), encoding: .utf8)
        XCTAssertEqual(body, "client_id=client-123&scope=repo%20read:user")
        XCTAssertEqual(code.deviceCode, "device-123")
        XCTAssertEqual(code.userCode, "ABCD-EFGH")
        XCTAssertEqual(code.interval, 5)
    }

    func testPollsPendingSlowDownAndAuthorizedToken() async throws {
        let responseQueue = OAuthResponseQueue([
            #"{"error":"authorization_pending"}"#,
            #"{"error":"slow_down","interval":10}"#,
            #"{"access_token":"gho_token","token_type":"bearer","scope":"repo,read:user,repo"}"#,
        ])
        let client = GitHubOAuthDeviceClient(
            githubBaseURL: try XCTUnwrap(URL(string: "https://github.test")),
            apiBaseURL: try XCTUnwrap(URL(string: "https://api.github.test")),
            transport: { request in
                try Self.httpResponse(
                    request: request,
                    body: await responseQueue.next()
                )
            }
        )

        let pending = try await client.pollAccessToken(
            clientID: "client-123",
            deviceCode: "device-123"
        )
        let slowDown = try await client.pollAccessToken(
            clientID: "client-123",
            deviceCode: "device-123"
        )
        let authorized = try await client.pollAccessToken(
            clientID: "client-123",
            deviceCode: "device-123"
        )

        XCTAssertEqual(pending, .pending)
        XCTAssertEqual(slowDown, .slowDown(interval: 10))
        XCTAssertEqual(
            authorized,
            .authorized(
                GitHubOAuthAccessToken(
                    accessToken: "gho_token",
                    scopes: ["repo", "read:user"],
                    tokenType: "bearer"
                )
            )
        )
    }

    func testRejectsMalformedDeviceCodesBeforeNavigation() async throws {
        for body in [
            #"{"device_code":"a","user_code":"b","verification_uri":"file:///tmp/item","expires_in":900}"#,
            #"{"device_code":"a","user_code":"b","verification_uri":"https://other.test","expires_in":900}"#,
            #"{"device_code":"a","user_code":"","verification_uri":"https://github.com","expires_in":900}"#,
            #"{"device_code":"a","user_code":"b","verification_uri":"https://github.com","expires_in":0}"#,
            #"{"device_code":"a","user_code":"b","verification_uri":"https://github.com","expires_in":900,"interval":9223372036854775807}"#,
        ] {
            let client = GitHubOAuthDeviceClient { try Self.httpResponse(request: $0, body: body) }
            do {
                _ = try await client.requestDeviceCode(clientID: "test", scopes: [])
                XCTFail("Accepted invalid device response")
            } catch {
                XCTAssertTrue(error.localizedDescription.hasPrefix("GitHub returned an invalid"))
            }
        }
    }

    func testConfiguredHostAndOptionalPollingInterval() async throws {
        let origin = try XCTUnwrap(URL(string: "https://enterprise.test:8443"))
        let client = GitHubOAuthDeviceClient(githubBaseURL: origin) { request in
            try Self.httpResponse(
                request: request,
                body: #"{"device_code":"a","user_code":"b","verification_uri":"https://enterprise.test:8443/login","expires_in":900}"#
            )
        }
        let code = try await client.requestDeviceCode(clientID: "test", scopes: [])
        XCTAssertEqual(code.verificationURI.host, origin.host)
        XCTAssertEqual(code.interval, 5)
    }

    func testPollBackoffAndBlankToken() async throws {
        XCTAssertThrowsError(try GitHubOAuthDeviceCode.delayNanoseconds(0))
        XCTAssertThrowsError(try GitHubOAuthDeviceCode.slowerInterval(current: .max, suggested: nil))
        XCTAssertThrowsError(try GitHubOAuthDeviceCode.slowerInterval(current: 5, suggested: .max))
        XCTAssertEqual(try GitHubOAuthDeviceCode.slowerInterval(current: 5, suggested: nil), 10)
        XCTAssertEqual(try GitHubOAuthDeviceCode.slowerInterval(current: 5, suggested: 12), 12)
        let client = GitHubOAuthDeviceClient { try Self.httpResponse(request: $0, body: #"{"access_token":" "}"#) }
        let result = try await client.pollAccessToken(clientID: "test", deviceCode: "code")
        guard case .failed = result else { return XCTFail("An empty token must not authorize") }
    }

    func testFetchesUserIdentityWithBearerToken() async throws {
        let recorder = OAuthRequestRecorder()
        let client = GitHubOAuthDeviceClient(
            githubBaseURL: try XCTUnwrap(URL(string: "https://github.test")),
            apiBaseURL: try XCTUnwrap(URL(string: "https://api.github.test")),
            transport: { request in
                await recorder.record(request)
                return try Self.httpResponse(
                    request: request,
                    body: #"{"login":"octocat"}"#
                )
            }
        )

        let identity = try await client.fetchUserIdentity(accessToken: "gho_token")

        let recordedRequest = await recorder.lastRequest
        let request = try XCTUnwrap(recordedRequest)
        let authorizationHeader = request.value(forHTTPHeaderField: "Authorization")
        XCTAssertEqual(authorizationHeader, "Bearer gho_token")
        XCTAssertEqual(identity, "octocat")
    }

    private static func httpResponse(
        request: URLRequest,
        statusCode: Int = 200,
        body: String
    ) throws -> (Data, HTTPURLResponse) {
        let data = try XCTUnwrap(body.data(using: .utf8))
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )
        )
        return (data, response)
    }
}

private actor OAuthRequestRecorder {
    private(set) var requests: [URLRequest] = []

    var lastRequest: URLRequest? {
        requests.last
    }

    func record(_ request: URLRequest) {
        requests.append(request)
    }
}

private actor OAuthResponseQueue {
    private var bodies: [String]

    init(_ bodies: [String]) {
        self.bodies = bodies
    }

    func next() -> String {
        bodies.removeFirst()
    }
}
