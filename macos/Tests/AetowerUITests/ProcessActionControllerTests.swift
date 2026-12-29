import AetowerBridge
import Dispatch
import Synchronization
import XCTest
@testable import AetowerUI

@MainActor
final class ProcessActionControllerTests: XCTestCase {
    private final class FakeBridge: ProcessActionBridge {
        private let gates: [String: DispatchSemaphore]
        private let recorded = Mutex<[(String, String)]>([])

        init(holding names: [String] = []) {
            gates = Dictionary(uniqueKeysWithValues: names.map { ($0, DispatchSemaphore(value: 0)) })
        }

        var calls: [String] { recorded.withLock { $0.map(\.0) } }

        func envelope(_ name: String) throws -> [String: Any] {
            let raw = try XCTUnwrap(recorded.withLock { $0.first { $0.0 == name }?.1 })
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        }

        func resume(_ name: String) { gates[name]?.signal() }

        private func record(_ name: String, _ payload: String = "") {
            dispatchPrecondition(condition: .notOnQueue(.main))
            recorded.withLock { $0.append((name, payload)) }
            if gates[name]?.wait(timeout: .now() + 8) == .timedOut {
                XCTFail("Unreleased test call \(name)")
            }
        }

        func processActionJSON(pid: UInt32, action: String, dryRun: Bool, reason: String?) -> JsonQueryResult {
            let payload = reason ?? ""
            let fields = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            let id = fields?["action_id"] as? String ?? "missing"
            record((dryRun ? "preview:" : "execute:") + id, payload)
            if id == "declined" {
                return JsonQueryResult(json: nil, errorMessage: "Operator declined")
            }
            if id == "malformed" {
                return JsonQueryResult(json: "{}", errorMessage: nil)
            }
            let start = id == "unstable" ? 0 : 123
            let json = """
            {
                "captured_at_millis": 1, "action_id": "\(id)", "pid": \(pid), "target_pids": [\(pid)],
                "target_identities": [{"pid": \(pid), "start_time_millis": \(start), "executable_path": "/fixture"}],
                "action": "\(action)", "signal": "test", "dry_run": \(dryRun), "executed": \(!dryRun),
                "success": true, "command": "", "message": "", "safety_notes": []
            }
            """
            return JsonQueryResult(json: json, errorMessage: nil)
        }

        func processActionHistoryJSON(windowMinutes: UInt32, limit: UInt32) -> JsonQueryResult {
            record("history:\(windowMinutes):\(limit)")
            return JsonQueryResult(
                json: #"{"window_minutes":\#(windowMinutes),"returned":0,"actions":[]}"#,
                errorMessage: nil
            )
        }
    }

    private func wait(until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !done() {
            if ContinuousClock.now >= deadline { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func testVerifiedActionOwnsPIDThroughPreviewAndConsent() async throws {
        let bridge = FakeBridge(holding: ["preview:first", "execute:first"])
        let controller = ProcessActionController(bridge: bridge)
        var pulses = 0
        controller.runVerifiedProcessAction(
            pid: 7, action: .suspend, reason: " reason ", actionID: "first", privilegedHelperApproved: true
        ) { pulses += 1 }
        for _ in 0..<10 {
            controller.runVerifiedProcessAction(pid: 7, action: .suspend)
            controller.runProcessAction(pid: 7, action: .resume)
        }
        try await wait { bridge.calls.contains("preview:first") }
        XCTAssertEqual(bridge.calls, ["preview:first"])
        XCTAssertTrue(controller.isLoading("pid:7", kind: .processAction))
        bridge.resume("preview:first")
        try await wait { bridge.calls.contains("execute:first") }
        controller.clearProcessActionPreview(pid: 7, action: .suspend, cancelLoading: true)
        controller.runProcessAction(pid: 7, action: .terminate)
        controller.refreshProcessActionHistory(windowMinutes: 5, limit: 3)
        try await wait { controller.processActionHistory?.windowMinutes == 5 }
        XCTAssertEqual(pulses, 0)
        XCTAssertTrue(controller.isLoading("pid:7", kind: .processAction))
        XCTAssertNil(controller.processActionReports[7])
        let first = try bridge.envelope("preview:first")
        XCTAssertEqual(first["privileged_helper_approved"] as? Bool, false)
        let execution = try bridge.envelope("execute:first")
        XCTAssertEqual(execution["reason"] as? String, "reason")
        XCTAssertEqual(execution["aetower_process_action_context"] as? Int, 1)
        XCTAssertEqual(execution["privileged_helper_approved"] as? Bool, true)
        XCTAssertNil(execution["approval_token"])
        let targets = try XCTUnwrap(execution["expected_targets"] as? [[String: Any]])
        XCTAssertEqual(targets.first?["start_time_millis"] as? Int, 123)
        bridge.resume("execute:first")
        try await wait { controller.processActionHistory?.windowMinutes == 60 }
        XCTAssertEqual(bridge.calls, ["preview:first", "execute:first", "history:5:3", "history:60:25"])
        XCTAssertEqual(controller.processActionReports[7]?.actionId, "first")
        XCTAssertFalse(controller.isLoading("pid:7", kind: .processAction))
        XCTAssertEqual(pulses, 1)
    }

    func testFailureReleasesReservationAndUndoCarriesNewIDAndIdentity() async throws {
        let bridge = FakeBridge()
        let controller = ProcessActionController(bridge: bridge)
        for id in ["unstable", "malformed"] {
            controller.runVerifiedProcessAction(pid: 7, action: .suspend, actionID: id) { XCTFail("No execution") }
            try await wait { !controller.isLoading("pid:7", kind: .processAction) }
            XCTAssertNotNil(controller.error("pid:7", kind: .processAction))
            XCTAssertFalse(bridge.calls.contains("execute:" + id))
        }
        controller.runProcessAction(pid: 7, action: .lowerPriority, actionID: "declined")
        try await wait { !controller.isLoading("pid:7", kind: .processAction) }
        XCTAssertEqual(controller.error("pid:7", kind: .processAction), "Operator declined")
        controller.runVerifiedProcessAction(pid: 7, action: .lowerPriority, actionID: "original")
        try await wait { controller.processActionReports[7]?.actionId == "original" }
        let targets = try XCTUnwrap(controller.processActionReports[7]?.targetIdentities)
        controller.runProcessAction(
            pid: 7, action: .normalPriority, actionID: "undo", expectedTargets: targets,
            restoreNiceValue: -2, privilegedHelperApproved: true
        )
        try await wait { controller.processActionReports[7]?.actionId == "undo" }
        XCTAssertNil(controller.error("pid:7", kind: .processAction))
        let undo = try bridge.envelope("execute:undo")
        XCTAssertEqual(undo["restore_nice_value"] as? Int, -2)
        let identities = try XCTUnwrap(undo["expected_targets"] as? [[String: Any]])
        XCTAssertEqual(identities.first?["executable_path"] as? String, "/fixture")
    }

    func testReplacingAndClearingPreviewsAndHistorySuppressesOldReplies() async throws {
        let bridge = FakeBridge(holding: ["preview:old", "preview:new", "history:1:25", "history:2:25"])
        let controller = ProcessActionController(bridge: bridge)
        controller.runProcessActionPreview(pid: 7, action: .suspend, actionID: "old")
        controller.refreshProcessActionHistory(windowMinutes: 1)
        try await wait { bridge.calls.count == 2 }
        controller.runProcessActionPreview(pid: 7, action: .resume, actionID: "new")
        controller.refreshProcessActionHistory(windowMinutes: 2)
        bridge.resume("preview:old")
        bridge.resume("history:1:25")
        try await wait { bridge.calls.count == 4 }
        XCTAssertNil(controller.processActionPreview(pid: 7, action: .suspend))
        XCTAssertNil(controller.processActionHistory)
        XCTAssertTrue(controller.isLoading("process-actions", kind: .processActionHistory))
        controller.clearProcessActionPreview(pid: 7, action: .suspend, cancelLoading: true)
        XCTAssertTrue(controller.isLoading("pid:7", kind: .processAction))
        controller.clearProcessActionPreview(pid: 7, action: .resume)
        XCTAssertFalse(controller.isLoading("pid:7", kind: .processAction))
        bridge.resume("preview:new")
        bridge.resume("history:2:25")
        controller.runProcessActionPreview(pid: 8, action: .resume, actionID: "current")
        try await wait { controller.processActionPreview(pid: 8, action: .resume)?.actionId == "current" }
        try await wait { controller.processActionHistory?.windowMinutes == 2 }
        XCTAssertNil(controller.processActionPreview(pid: 7, action: .resume))
        XCTAssertFalse(controller.isLoading("pid:7", kind: .processAction))
    }

    func testStopDuringConsentDoesNotPublishOrAllowASecondSubmission() async throws {
        let bridge = FakeBridge(holding: ["execute:first", "preview:pending", "history:1:25"])
        let controller = ProcessActionController(bridge: bridge)
        controller.runProcessAction(pid: 7, action: .suspend, actionID: "first") { XCTFail("Stopped") }
        controller.runVerifiedProcessAction(pid: 8, action: .resume, actionID: "pending")
        controller.refreshProcessActionHistory(windowMinutes: 1)
        try await wait { bridge.calls.count == 3 }
        controller.stop()
        controller.runProcessAction(pid: 7, action: .suspend, actionID: "duplicate")
        bridge.resume("execute:first")
        bridge.resume("preview:pending")
        bridge.resume("history:1:25")
        controller.runVerifiedProcessAction(pid: 9, action: .resume, actionID: "after")
        try await wait { controller.processActionHistory?.windowMinutes == 60 }
        XCTAssertEqual(controller.processActionReports.keys.sorted(), [9])
        XCTAssertFalse(bridge.calls.contains("execute:duplicate"))
        XCTAssertFalse(bridge.calls.contains("execute:pending"))
        XCTAssertFalse(controller.isLoading("pid:7", kind: .processAction))
    }
}
