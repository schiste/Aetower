import XCTest
@testable import AetowerUI

final class LocalMcpControllerTests: XCTestCase {
    @MainActor
    private final class Recorder {
        var calls: [String] = []
        var startError: String?
        var registrationErrors: [String] = []
        var reachable = true

        func controller() -> LocalMcpController {
            LocalMcpController(operations: .init(
                start: { enabled in
                    self.calls.append(enabled ? "start" : "start-read-only")
                    return self.startError
                },
                stop: { self.calls.append("stop") },
                probe: { _ in
                    self.calls.append("probe")
                    return LocalMcpSocketProbe(reachable: self.reachable, detail: "test probe")
                },
                inspect: { self.inspect("inspect") },
                register: {
                    self.calls.append("register")
                    return LocalMcpClientRegistrationReport(
                        statuses: self.inspect("verify"),
                        updatedProviders: self.registrationErrors.isEmpty ? ["Test"] : [],
                        errors: self.registrationErrors
                    )
                }
            ))
        }

        private func inspect(_ detail: String) -> [LocalMcpClientRegistrationStatus] {
            calls.append(detail)
            return [.init(
                id: "test", displayName: "Test", isInstalled: true, state: .registered,
                detail: detail, configPath: nil, supportsAutomaticRegistration: true, manualSnippet: nil
            )]
        }
    }

    @MainActor
    func testStartInspectsAfterProbingAndHealthCheckSkipsRepeatedWork() async {
        let recorder = Recorder()
        let controller = recorder.controller()
        controller.start()
        controller.ensureServer()
        XCTAssertEqual(recorder.calls, ["probe", "start", "probe", "inspect"])
        XCTAssertEqual(controller.clientStatuses.first?.detail, "inspect")
        XCTAssertTrue(controller.serverHealthy)
    }

    @MainActor
    func testFirstAutomaticStartUsesVerificationAndRestartOnlyInspects() async {
        let recorder = Recorder()
        let controller = recorder.controller()
        controller.start(autoRegisterClients: true, operatorActionsEnabled: false)
        XCTAssertEqual(recorder.calls, ["probe", "start-read-only", "probe", "register", "verify"])
        XCTAssertEqual(controller.clientStatuses.first?.detail, "verify")
        XCTAssertEqual(controller.registrationStatusMessage, "Registered Aetower MCP in Test.")
        recorder.calls.removeAll()
        controller.stop()
        controller.start(autoRegisterClients: true)
        XCTAssertEqual(recorder.calls, ["stop", "probe", "start", "probe", "inspect"])
        XCTAssertEqual(controller.clientStatuses.first?.detail, "inspect")
        XCTAssertEqual(controller.restartCount, 1)
    }

    @MainActor
    func testStartErrorStillRefreshesAndKeepsRegistrationErrorsSeparate() async {
        let recorder = Recorder()
        recorder.startError = "bind failed"
        recorder.registrationErrors = ["client configuration error"]
        let controller = recorder.controller()
        controller.start()
        XCTAssertEqual(recorder.calls, ["probe", "start", "inspect"])
        XCTAssertEqual(controller.consumeLastError(), "bind failed")
        recorder.calls.removeAll()
        controller.start(autoRegisterClients: true)
        XCTAssertEqual(recorder.calls, ["probe", "start", "register", "verify"])
        XCTAssertEqual(controller.consumeLastError(), "bind failed")
        XCTAssertEqual(controller.registrationStatusMessage, "client configuration error")
        XCTAssertEqual(controller.clientStatuses.first?.detail, "verify")
    }

    @MainActor
    func testHealthRestartInspectsOnlyAfterAcceptedStartEvenWhenUnreachable() async {
        let recorder = Recorder()
        let controller = recorder.controller()
        controller.start()
        recorder.calls.removeAll()
        recorder.reachable = false
        controller.ensureServer(operatorActionsEnabled: false)
        XCTAssertEqual(recorder.calls, ["probe", "start-read-only", "probe", "probe", "probe", "inspect"])
        XCTAssertFalse(controller.serverHealthy)
        XCTAssertNotNil(controller.lastStartError)
        recorder.calls.removeAll()
        recorder.startError = "listener failed"
        controller.ensureServer(force: true)
        XCTAssertEqual(recorder.calls, ["probe", "start"])
        XCTAssertEqual(controller.lastStartError, "listener failed")
    }
}
