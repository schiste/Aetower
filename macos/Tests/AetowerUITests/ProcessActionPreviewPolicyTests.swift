import XCTest
@testable import AetowerUI

final class ProcessActionPreviewPolicyTests: XCTestCase {
    private let actionID = UUID().uuidString

    private func identity(_ pid: UInt32, start: UInt64? = 42, path: String? = "/test") -> ProcessActionTargetIdentityModel {
        ProcessActionTargetIdentityModel(
            pid: pid, startTimeMillis: start, executablePath: path, displayName: nil, niceValue: nil
        )
    }

    private func decision(
        pid: UInt32 = 7, action: String = "terminate-tree", id: String? = nil,
        dryRun: Bool = true, executed: Bool = false, success: Bool = true,
        planned: [UInt32] = [7], identities: [ProcessActionTargetIdentityModel]? = nil,
        visible: Bool? = nil
    ) -> ProcessActionPreviewPolicy {
        let outcomes = visible.map {
            [ProcessActionTargetOutcomeModel(
                pid: 7, visibleBefore: $0, visibleAfter: nil, niceBefore: nil, statusAfter: nil,
                niceAfter: nil, verification: "preview", detail: ""
            )]
        }
        let preview = ProcessActionReportModel(
            capturedAtMillis: 100, actionId: id ?? actionID, pid: pid, targetPids: planned,
            targetIdentities: identities ?? [identity(7)], blastRadius: nil, action: action, signal: "TERM",
            dryRun: dryRun, executed: executed, success: success, command: "", verification: "preview",
            targetOutcomes: outcomes, followUpChecks: nil, commandResult: nil, privilegedHelperStatus: nil,
            reason: nil, entityId: nil, displayName: nil, message: "", safetyNotes: [], approvalToken: nil
        )
        return ProcessActionPreviewPolicy.validate(preview, pid: 7, action: .terminateTree, actionID: actionID)
    }

    func testMatchingCoverageCarriesThePreviewedIdentities() {
        let result = decision(planned: [7, 9], identities: [identity(9), identity(7)])
        guard case let .ready(targets) = result else { return XCTFail("Valid dry-run rejected") }
        XCTAssertEqual(targets.map(\.pid), [9, 7])
        XCTAssertNil(decision(planned: [], visible: true).blocker)
    }

    func testRejectsWrongActionAndNonPreviewResults() {
        XCTAssertNotNil(decision(id: UUID().uuidString).blocker)
        XCTAssertNotNil(decision(pid: 8).blocker)
        XCTAssertNotNil(decision(action: "suspend").blocker)
        XCTAssertNotNil(decision(dryRun: false).blocker)
        XCTAssertNotNil(decision(executed: true).blocker)
        XCTAssertNotNil(decision(success: false).blocker)
        XCTAssertNotNil(decision(visible: false).blocker)
    }

    func testRequiresEachPlannedIdentityExactlyOnce() {
        XCTAssertNotNil(decision(identities: []).blocker)
        XCTAssertNotNil(decision(identities: [identity(8)]).blocker)
        XCTAssertNotNil(decision(planned: [7, 8]).blocker)
        XCTAssertNotNil(decision(planned: [8], identities: [identity(8)]).blocker)
        XCTAssertNotNil(decision(planned: [7, 7]).blocker)
        XCTAssertNotNil(decision(identities: [identity(7), identity(7)]).blocker)
    }

    func testPriorityRestoreAndExecutionRequireStableIdentities() {
        for target in [identity(7, start: nil), identity(7, start: 0), identity(7, path: nil), identity(7, path: " ")] {
            XCTAssertFalse(ProcessActionPreviewPolicy.haveStableIdentity([target]))
            XCTAssertNotNil(decision(identities: [target]).blocker)
        }
        XCTAssertFalse(ProcessActionPreviewPolicy.haveStableIdentity([]))
        XCTAssertTrue(ProcessActionPreviewPolicy.haveStableIdentity([identity(7)]))
    }
}
