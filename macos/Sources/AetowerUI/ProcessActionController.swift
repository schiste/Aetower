import Foundation
import Observation
import AetowerBridge

private struct ProcessActionControllerRequestEnvelopePayload: Encodable {
    let aetowerProcessActionContext = 1
    let actionID: String?
    let reason: String?
    let expectedTargets: [ProcessActionControllerTargetIdentityPayload]
    let restoreNiceValue: Int?
    let privilegedHelperApproved: Bool
}

private struct ProcessActionControllerTargetIdentityPayload: Encodable {
    let pid: UInt32
    let startTimeMillis: UInt64?
    let executablePath: String?
    let displayName: String?
    let niceValue: Int?

    init(_ identity: ProcessActionTargetIdentityModel) {
        self.pid = identity.pid
        self.startTimeMillis = identity.startTimeMillis
        self.executablePath = identity.executablePath
        self.displayName = identity.displayName
        self.niceValue = identity.niceValue
    }
}

protocol ProcessActionBridge: Sendable {
    func processActionJSON(pid: UInt32, action: String, dryRun: Bool, reason: String?) -> JsonQueryResult
    func processActionHistoryJSON(windowMinutes: UInt32, limit: UInt32) -> JsonQueryResult
}

extension EngineBridge: ProcessActionBridge {}

private struct ProcessActionFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func decodedReply<Report: Decodable>(
    _ result: JsonQueryResult, as type: Report.Type, fallback: String
) throws -> Report {
    if let error = result.errorMessage, !error.isEmpty { throw ProcessActionFailure(message: error) }
    guard let json = result.json,
          let report = try? AetowerJSON.snakeCaseDecoder().decode(type, from: Data(json.utf8))
    else { throw ProcessActionFailure(message: fallback) }
    return report
}

/// Copy the action name and ID once, including across a verified preview.
private struct ProcessActionRequest: Sendable {
    let pid: UInt32
    let action: String
    let id: String
    let reason: String?

    init(_ pid: UInt32, _ action: ProcessActionKind, _ reason: String?, _ actionID: String?) {
        self.pid = pid
        self.action = action.rawValue
        let trimmed = actionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        id = trimmed.isEmpty ? UUID().uuidString : trimmed
        let text = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.reason = text.isEmpty ? nil : text
    }

    func executeProcessAction(
        _ bridge: any ProcessActionBridge, worker: BridgeReadQueue,
        expectedTargets: [ProcessActionTargetIdentityModel], restoreNiceValue: Int?,
        privilegedHelperApproved: Bool
    ) async -> Result<ProcessActionReportModel, Error> {
        await perform(
            bridge, worker: worker, dryRun: false, expectedTargets: expectedTargets,
            restoreNiceValue: restoreNiceValue, privilegedHelperApproved: privilegedHelperApproved
        )
    }

    func preview(
        _ bridge: any ProcessActionBridge, worker: BridgeReadQueue
    ) async throws -> ProcessActionReportModel {
        try await perform(
            bridge, worker: worker, dryRun: true, expectedTargets: [],
            restoreNiceValue: nil, privilegedHelperApproved: false
        ).get()
    }

    private func perform(
        _ bridge: any ProcessActionBridge, worker: BridgeReadQueue, dryRun: Bool,
        expectedTargets: [ProcessActionTargetIdentityModel], restoreNiceValue: Int?,
        privilegedHelperApproved: Bool
    ) async -> Result<ProcessActionReportModel, Error> {
        let reply: Result<ProcessActionReportModel, Error>? = await worker.read {
            Result {
                let payload = ProcessActionControllerRequestEnvelopePayload(
                    actionID: id, reason: reason,
                    expectedTargets: expectedTargets.map(ProcessActionControllerTargetIdentityPayload.init),
                    restoreNiceValue: restoreNiceValue, privilegedHelperApproved: privilegedHelperApproved
                )
                let encoder = JSONEncoder()
                encoder.keyEncodingStrategy = .convertToSnakeCase
                let envelope = String(decoding: try encoder.encode(payload), as: UTF8.self)
                try Task.checkCancellation()
                let result = bridge.processActionJSON(pid: pid, action: action, dryRun: dryRun, reason: envelope)
                let report = try decodedReply(
                    result, as: ProcessActionReportModel.self,
                    fallback: dryRun ? "Process action preview failed." : "Process action failed."
                )
                guard report.pid == pid, report.action == action, report.actionId == id, report.dryRun == dryRun else {
                    throw ProcessActionFailure(message: "Process action response did not match this request.")
                }
                return report
            }
        }
        return reply ?? .failure(CancellationError())
    }
}

@MainActor
@Observable
final class ProcessActionController {
    private(set) var processActionPreviewReports: [String: ProcessActionReportModel] = [:]
    private(set) var processActionReports: [UInt32: ProcessActionReportModel] = [:]
    private(set) var processActionHistory: ProcessActionHistoryReportModel?

    private let bridge: any ProcessActionBridge
    private let previewWorker = BridgeReadQueue("process-preview")
    private let actionWorker = BridgeReadQueue("process-action")
    private let historyWorker = BridgeReadQueue("process-action-history")
    private let historyTask = AppStateTask()
    @ObservationIgnored private var actions: [UInt32: Task<Void, Never>] = [:]
    @ObservationIgnored private var previews: [UInt32: (key: String, task: AppStateTask)] = [:]
    private var loadingKeys = Set<String>()
    private var errorMessages: [String: String] = [:]
    private var updatedAtByKey: [String: Date] = [:]

    init(bridge: any ProcessActionBridge) {
        self.bridge = bridge
    }

    deinit {
        for task in actions.values { task.cancel() }
    }

    func stop() {
        // A submitted native dialog may still be open. Keep the reservation
        // until that call returns, even if monitoring restarts in the meantime.
        for task in actions.values { task.cancel() }
        for preview in previews.values { preview.task.cancel() }
        previews.removeAll()
        historyTask.cancel()
        processActionPreviewReports.removeAll()
        loadingKeys.removeAll()
    }

    func isLoading(_ entityID: String, kind: EntityAnalysisKind) -> Bool {
        loadingKeys.contains(entityAnalysisKey(entityID, kind: kind))
    }

    func error(_ entityID: String, kind: EntityAnalysisKind) -> String? {
        errorMessages[entityAnalysisKey(entityID, kind: kind)]
    }

    func updatedAt(_ entityID: String, kind: EntityAnalysisKind) -> Date? {
        updatedAtByKey[entityAnalysisKey(entityID, kind: kind)]
    }

    func runProcessAction(
        pid: UInt32,
        action: ProcessActionKind,
        reason: String? = nil,
        actionID: String? = nil,
        expectedTargets: [ProcessActionTargetIdentityModel] = [],
        restoreNiceValue: Int? = nil,
        privilegedHelperApproved: Bool = false,
        onSettled: @escaping @MainActor () -> Void = {}
    ) {
        let request = ProcessActionRequest(pid, action, reason, actionID)
        reserveAction(pid: pid, onSettled: onSettled) { [bridge, actionWorker] in
            await request.executeProcessAction(
                bridge, worker: actionWorker, expectedTargets: expectedTargets,
                restoreNiceValue: restoreNiceValue, privilegedHelperApproved: privilegedHelperApproved
            )
        }
    }

    func runVerifiedProcessAction(
        pid: UInt32,
        action: ProcessActionKind,
        reason: String? = nil,
        actionID: String? = nil,
        privilegedHelperApproved: Bool = false,
        onSettled: @escaping @MainActor () -> Void = {}
    ) {
        let request = ProcessActionRequest(pid, action, reason, actionID)
        reserveAction(pid: pid, onSettled: onSettled) { [bridge, previewWorker, actionWorker] in
            let preview = try await request.preview(bridge, worker: previewWorker)
            try Task.checkCancellation()
            switch ProcessActionPreviewPolicy.validate(preview, pid: pid, action: action, actionID: request.id) {
            case let .blocked(message):
                throw ProcessActionFailure(message: message)
            case let .ready(expectedTargets):
                return await request.executeProcessAction(
                    bridge, worker: actionWorker, expectedTargets: expectedTargets,
                    restoreNiceValue: nil, privilegedHelperApproved: privilegedHelperApproved
                )
            }
        }
    }

    private func reserveAction(
        pid: UInt32, onSettled: @escaping @MainActor () -> Void,
        operation: @escaping @MainActor () async throws -> Result<ProcessActionReportModel, Error>
    ) {
        let key = entityAnalysisKey(processAnalysisKey(pid), kind: .processAction)
        guard actions[pid] == nil else {
            if actions[pid]?.isCancelled == true {
                errorMessages[key] = "A previous process action is still finishing."
            }
            return
        }
        discardPreview(pid)
        processActionReports[pid] = nil
        begin(key)
        actions[pid] = Task { [weak self] in
            defer { self?.actions[pid] = nil }
            do {
                try Task.checkCancellation()
                let result = try await operation()
                guard !Task.isCancelled, let self else { return }
                self.processActionReports[pid] = self.finish(key, result)
                self.refreshProcessActionHistory()
                onSettled()
            } catch {
                // A failed preview never reached execution.
                guard !Task.isCancelled else { return }
                self?.loadingKeys.remove(key)
                self?.errorMessages[key] = error.localizedDescription
            }
        }
    }

    func runProcessActionPreview(
        pid: UInt32, action: ProcessActionKind, reason: String? = nil, actionID: String? = nil
    ) {
        guard actions[pid] == nil else { return }
        discardPreview(pid)
        let request = ProcessActionRequest(pid, action, reason, actionID)
        let previewKey = processActionPreviewKey(pid: pid, action: action)
        let key = entityAnalysisKey(processAnalysisKey(pid), kind: .processAction)
        let task = AppStateTask()
        previews[pid] = (previewKey, task)
        begin(key)
        task.fetch(owner: self, operation: { [bridge, previewWorker] in
            try await request.preview(bridge, worker: previewWorker)
        }) { owner, result in
            owner.processActionPreviewReports[previewKey] = owner.finish(key, result)
        }
    }

    func processActionPreview(
        pid: UInt32, action: ProcessActionKind, matchingActionID: String? = nil
    ) -> ProcessActionReportModel? {
        let report = processActionPreviewReports[processActionPreviewKey(pid: pid, action: action)]
        guard let matchingActionID else { return report }
        return report?.actionId == matchingActionID ? report : nil
    }

    func clearProcessActionPreview(
        pid: UInt32, action: ProcessActionKind, cancelLoading: Bool = false
    ) {
        guard let preview = previews[pid], preview.key == processActionPreviewKey(pid: pid, action: action) else {
            return
        }
        // A cancelled fetch cannot run its completion to release the indicator.
        // Execution removes its preview before taking over the same loading key.
        if cancelLoading || preview.task.current != nil {
            loadingKeys.remove(entityAnalysisKey(processAnalysisKey(pid), kind: .processAction))
        }
        discardPreview(pid)
    }

    private func discardPreview(_ pid: UInt32) {
        guard let previous = previews.removeValue(forKey: pid) else { return }
        previous.task.cancel()
        processActionPreviewReports[previous.key] = nil
    }

    func refreshProcessActionHistory(windowMinutes: UInt32 = 60, limit: UInt32 = 25) {
        let key = entityAnalysisKey("process-actions", kind: .processActionHistory)
        begin(key)
        historyTask.fetch(owner: self, operation: { [bridge, worker = historyWorker] in
            let reply: Result<ProcessActionHistoryReportModel, Error>? = await worker.read {
                Result {
                    let result = bridge.processActionHistoryJSON(windowMinutes: windowMinutes, limit: limit)
                    return try decodedReply(
                        result, as: ProcessActionHistoryReportModel.self,
                        fallback: "Process action history could not be loaded."
                    )
                }
            }
            guard let reply else { throw CancellationError() }
            return try reply.get()
        }) { owner, result in
            owner.processActionHistory = owner.finish(key, result)
        }
    }

    private func processActionPreviewKey(pid: UInt32, action: ProcessActionKind) -> String {
        "\(pid)|\(action.rawValue)"
    }

    private func processAnalysisKey(_ pid: UInt32) -> String {
        "pid:\(pid)"
    }

    private func entityAnalysisKey(_ entityID: String, kind: EntityAnalysisKind) -> String {
        "\(entityID)|\(kind.rawValue)"
    }

    private func begin(_ key: String) {
        loadingKeys.insert(key)
        errorMessages[key] = nil
    }

    private func finish<Report>(_ key: String, _ result: Result<Report, Error>) -> Report? {
        loadingKeys.remove(key)
        switch result {
        case let .success(report):
            updatedAtByKey[key] = Date()
            return report
        case let .failure(error):
            errorMessages[key] = error.localizedDescription
            return nil
        }
    }
}
