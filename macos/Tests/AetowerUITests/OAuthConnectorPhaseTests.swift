import Foundation
import XCTest
@testable import AetowerUI

final class OAuthConnectorPhaseTests: XCTestCase {
    func testDevicePromptExistsOnlyWhilePolling() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/verify"))
        var phase = OAuthConnectorPhase.idle
        let attempt = try XCTUnwrap(phase.begin(.requestDeviceCode))
        try phase.receive(.deviceCode("code", url), for: attempt)
        for slowed in [true, false] {
            try phase.receive(.polling(slowed: slowed), for: attempt)
            XCTAssertEqual(phase, .working(attempt, .waiting(userCode: "code", verificationURI: url, slowed: slowed)))
        }
        var expired = phase
        XCTAssertTrue(expired.fail("expired", for: attempt))
        XCTAssertEqual(expired, .failed("expired"))
        XCTAssertFalse(expired.isBusy)
        XCTAssertFalse(try expired.receive(.success("too late"), for: attempt))
        try phase.receive(.success("connected"), for: attempt)
        XCTAssertEqual(phase, .succeeded("connected"))
    }

    func testCancellationAndNewAttemptRejectLateCallbacks() throws {
        var phase = OAuthConnectorPhase.idle
        let old = try XCTUnwrap(phase.begin(.openBrowser))
        try phase.receive(.exchange, for: old)
        phase.cancel()
        XCTAssertEqual(phase, .idle)
        let current = try XCTUnwrap(phase.begin(.openBrowser))
        XCTAssertFalse(try phase.receive(.exchange, for: old))
        XCTAssertFalse(try phase.receive(.success("old token"), for: old))
        XCTAssertFalse(phase.fail("old error", for: old))
        XCTAssertEqual(phase, .working(current, .starting(.openBrowser)))
        try phase.receive(.exchange, for: current)
        try phase.receive(.success("connected"), for: current)
        XCTAssertFalse(phase.fail("duplicate callback", for: current))
        XCTAssertEqual(phase.message, "connected")
    }

    func testDisconnectSupersedesOnceAndCannotClearANewerAttempt() throws {
        var phase = OAuthConnectorPhase.idle
        let register = try XCTUnwrap(phase.begin(.registerClient))
        XCTAssertNil(phase.begin(.openBrowser))
        let operation = OAuthConnectorPhase.Operation.disconnect(provider: "Cloudflare")
        let disconnect = try XCTUnwrap(phase.begin(operation))
        XCTAssertTrue(phase.isDisconnecting)
        XCTAssertNil(phase.begin(operation))
        XCTAssertNil(phase.begin(.registerClient))
        XCTAssertFalse(try phase.receive(.success("registered"), for: register))
        XCTAssertTrue(phase.owns(disconnect))
        phase.cancel()
        let replacement = try XCTUnwrap(phase.begin(.registerClient))
        XCTAssertFalse(try phase.receive(.success("disconnected"), for: disconnect))
        XCTAssertFalse(phase.fail("revoke failed", for: disconnect))
        try phase.receive(.success("registered"), for: replacement)
        let next = try XCTUnwrap(phase.begin(operation))
        try phase.receive(.success("disconnected"), for: next)
        XCTAssertEqual(phase, .succeeded("disconnected"))
    }

    func testValidationAtRestAndFailuresFromEveryWorkingStep() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/verify"))
        var phase = OAuthConnectorPhase.idle
        phase.validationFailed("missing client")
        XCTAssertEqual(phase, .failed("missing client"))
        let steps: [OAuthConnectorPhase.Step] = [
            .starting(.registerClient), .starting(.openBrowser), .exchanging,
            .starting(.requestDeviceCode), .waiting(userCode: "code", verificationURI: url, slowed: false),
            .starting(.disconnect(provider: "GitHub")),
        ]
        for step in steps {
            let attempt = UUID()
            phase = .working(attempt, step)
            phase.validationFailed("ignored")
            XCTAssertTrue(phase.owns(attempt))
            XCTAssertTrue(phase.fail("failure", for: attempt))
            XCTAssertEqual(phase, .failed("failure"))
            XCTAssertFalse(phase.owns(attempt))
        }
    }

    func testInvalidSameAttemptTransitionThrowsWithoutChangingState() throws {
        var phase = OAuthConnectorPhase.idle
        let attempt = try XCTUnwrap(phase.begin(.requestDeviceCode))
        for event in [OAuthConnectorPhase.Event.success("premature"), .exchange, .polling(slowed: false)] {
            XCTAssertThrowsError(try phase.receive(event, for: attempt)) {
                XCTAssertTrue($0 is OAuthConnectorPhase.InvalidStateTransitionError)
            }
            XCTAssertEqual(phase, .working(attempt, .starting(.requestDeviceCode)))
        }
        phase.cancel()
        let browser = try XCTUnwrap(phase.begin(.openBrowser))
        XCTAssertThrowsError(try phase.receive(.success("premature"), for: browser))
        try phase.receive(.exchange, for: browser)
        XCTAssertThrowsError(try phase.receive(.exchange, for: browser))
        XCTAssertEqual(phase, .working(browser, .exchanging))
    }
}
