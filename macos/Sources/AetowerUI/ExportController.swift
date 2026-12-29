import AppKit
import Foundation
import UniformTypeIdentifiers
import AetowerBridge

struct ExportSupportBundleContext {
    let diagnosticsOverview: DiagnosticsOverview
    let diagnosticsRecentWarningCount: Int
    let diagnosticsRecentErrorCount: Int
    let runtimeLagMetrics: RuntimeLagMetrics
    let uiPerformanceBudgetDiagnostics: UiPerformanceBudgetDiagnosticsSummary
    let notificationAuthorizationStatus: String
    let lastDiagnosticsQueryDate: Date?
    let lastSessionLogAnalysisCompletedDate: Date?
    let sessionLogAnalysisError: String?
    let sessionLogSummary: SessionLogSummary?
    let historyWindowSeconds: TimeInterval
    let historySnapshots: [SystemSnapshot]
    let historyLoadError: String?
    let historyRangeSummary: HistoryRangeSummary?
    let historyMaintenanceReport: HistoryMaintenanceReport?
    let telemetryVerificationStatus: String?
}

enum ExportSupportBundleResult {
    case success(URL)
    case cancelled
    case failure(String)
}

@MainActor
final class ExportController {
    private let bridge: EngineBridge

    init(bridge: EngineBridge) {
        self.bridge = bridge
    }

    static func save(
        _ text: String,
        to url: URL,
        report: (Error) -> Void = { error in
            NSAlert(error: error).runModal()
        }
    ) {
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            report(error)
        }
    }

    func exportSnapshotJSON() -> String {
        bridge.exportSnapshotJSON()
    }

    func exportSnapshot(privacyTier: ExportPrivacyTier) {
        presentJSONExport(bridge.exportSnapshotJSON(), privacyTier: privacyTier, filename: "aetower-snapshot.json")
    }

    private func presentJSONExport(_ json: String, privacyTier: ExportPrivacyTier, filename: String) {
        do {
            let output = try Self.exportControlledJson(json, privacyTier: privacyTier)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = filename
            if panel.runModal() == .OK, let url = panel.url {
                Self.save(output, to: url)
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    func exportSnapshotCSV(snapshot: SystemSnapshot) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "aetower-processes.csv"
        if panel.runModal() == .OK, let url = panel.url {
            Self.save(snapshotCSV(snapshot: snapshot), to: url)
        }
    }

    func snapshotCSV(snapshot: SystemSnapshot) -> String {
        Self.processCSV(entities: snapshot.entities)
    }

    static func processCSV(entities: [EntitySnapshot]) -> String {
        let header = [
            "entity", "entity_id", "pid", "process", "cpu_percent", "memory_bytes",
            "memory_footprint_bytes", "user", "start_time_millis", "executable_path",
            "command_line", "entity_friction", "entity_energy_nj_per_s",
        ]
        var csv = header.joined(separator: ",")
        for entity in entities {
            // Entities with no process rows need neither field group.
            lazy var identity = [entity.displayName, entity.entityId].map(csvField).joined(separator: ",")
            lazy var metrics = [
                String(format: "%.1f", entity.friction.totalScore),
                String(format: "%.0f", entity.metrics.energyNjPerS),
            ].map(csvField).joined(separator: ",")
            for component in entity.components where component.kind != .adapterContext {
                guard let pid = component.processId else { continue }
                let fields = [
                    String(pid),
                    component.title,
                    String(format: "%.1f", component.cpuPercent),
                    String(component.memoryBytes),
                    String(component.memoryPhysicalFootprintBytes),
                    component.user ?? "",
                    String(component.startTimeMillis),
                    component.executablePath ?? "",
                    component.commandLine ?? "",
                ]
                let process = fields.map(csvField).joined(separator: ",")
                csv += "\n\(identity),\(process),\(metrics)"
            }
        }
        return csv
    }

    func exportDiagnostics(privacyTier: ExportPrivacyTier, limit: UInt32 = 1000) {
        presentJSONExport(diagnosticsJSON(limit: limit), privacyTier: privacyTier, filename: "aetower-diagnostics.json")
    }

    private func diagnosticsJSON(limit: UInt32) -> String {
        bridge.exportDiagnosticsQueryJSON(
            DiagnosticsQuery(
                limit: limit,
                minimumLevel: nil,
                subsystem: nil,
                search: nil,
                sinceMillis: nil,
                includePersisted: true
            )
        )
    }

    func exportSupportBundle(
        _ settings: SettingsStore,
        diagnosticsLimit: UInt32,
        context: ExportSupportBundleContext
    ) -> ExportSupportBundleResult {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = supportBundleDirectoryName()
        guard panel.runModal() == .OK, let url = panel.url else {
            return .cancelled
        }

        do {
            let packageURL = normalizedSupportBundleURL(url)
            try writeSupportBundlePackage(
                to: packageURL,
                settings: settings,
                diagnosticsLimit: diagnosticsLimit,
                context: context
            )
            return .success(packageURL)
        } catch {
            return .failure("Support bundle export failed: \(error.localizedDescription)")
        }
    }

    private static func csvField(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return value
    }

    private func supportBundlePayload(
        _ settings: SettingsStore,
        snapshot: PreparedJSON,
        diagnostics: PreparedJSON,
        context: ExportSupportBundleContext
    ) throws -> [String: Any] {
        let privacyTier = settings.exportPrivacyTier
        func protected(_ summary: [String: Any]) -> [String: Any] {
            Self.protectedSupportMetadata(summary, privacyTier: privacyTier)
        }
        return [
            "generatedAtMillis": UInt64(Date().timeIntervalSince1970 * 1000),
            "privacyTier": privacyTier.rawValue,
            "redacted": privacyTier != .full,
            "app": appMetadata(),
            "settings": protected(settingsSummary(settings, telemetryVerificationStatus: context.telemetryVerificationStatus)),
            "diagnosticsOverview": protected(diagnosticsOverviewSummary(context)),
            "runtimeLagMetrics": runtimeLagSummary(context.runtimeLagMetrics),
            "uiPerformanceBudget": uiPerformanceBudgetSummary(context.uiPerformanceBudgetDiagnostics),
            "sessionHealth": protected(sessionHealthSummary(context)),
            "historySummary": protected(historySummary(context)),
            "snapshot": try snapshot.object(),
            "diagnostics": diagnostics.value,
        ]
    }

    private func appMetadata() -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        return [
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? "unknown",
            "buildVersion": info["CFBundleVersion"] as? String ?? "unknown",
            "shortVersion": info["CFBundleShortVersionString"] as? String ?? "unknown",
            "processIdentifier": ProcessInfo.processInfo.processIdentifier,
            "processName": ProcessInfo.processInfo.processName,
        ]
    }

    private func settingsSummary(
        _ settings: SettingsStore,
        telemetryVerificationStatus: String?
    ) -> [String: Any] {
        let privacyTier = settings.exportPrivacyTier
        return [
            "refreshIntervalSeconds": settings.refreshIntervalSeconds,
            "showMenuBarExtra": settings.showMenuBarExtra,
            "notificationsEnabled": settings.notificationsEnabled,
            "frictionNotificationThreshold": settings.frictionNotificationThreshold,
            "appearanceMode": settings.appearanceMode,
            "operatorSafeModeEnabled": settings.operatorSafeModeEnabled,
            "monitorMetricCardPlacement": settings.monitorMetricCardPlacement.rawValue,
            "monitorMetricCardFocus": settings.monitorMetricCardFocus.rawValue,
            "chromiumEndpointConfigured": !settings.chromiumEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "dockerSocketPath": Self.exportControlledValue(
                settings.dockerSocketPath,
                privacyTier: privacyTier,
                key: "dockerSocketPath"
            ),
            "privilegedHelperEnabled": settings.privilegedHelperEnabled,
            "privilegedHelperPathConfigured": !settings.privilegedHelperPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "chau7EndpointConfigured": !settings.chau7Endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "chau7AgentCommand": Self.exportControlledValue(
                settings.chau7AgentCommand,
                privacyTier: privacyTier,
                key: "chau7AgentCommand"
            ),
            "telemetryEnabled": settings.telemetryEnabled,
            "telemetryEndpoint": Self.exportControlledValue(
                settings.telemetryEndpoint,
                privacyTier: privacyTier,
                key: "telemetryEndpoint"
            ),
            "telemetryExportIntervalSeconds": settings.telemetryExportIntervalSeconds,
            "telemetryVerificationStatus": telemetryVerificationStatus ?? "not-run",
            "collectionProfile": settings.collectionProfile.rawValue,
            "adaptiveCadenceEnabled": settings.adaptiveCadenceEnabled,
            "engineActiveIntervalSeconds": settings.engineActiveIntervalSeconds,
            "engineIdleIntervalSeconds": settings.engineIdleIntervalSeconds,
            "engineLowPowerIntervalSeconds": settings.engineLowPowerIntervalSeconds,
            "gpuSampleIntervalSeconds": settings.gpuSampleIntervalSeconds,
            "gpuSampleLowPowerIntervalSeconds": settings.gpuSampleLowPowerIntervalSeconds,
            "exportPrivacyTier": settings.exportPrivacyTier.rawValue,
            "autoRegisterLocalMcpClientsEnabled": settings.autoRegisterLocalMcpClientsEnabled,
            "localMcpOperatorActionsEnabled": settings.localMcpOperatorActionsEnabled,
        ]
    }

    private func diagnosticsOverviewSummary(_ context: ExportSupportBundleContext) -> [String: Any] {
        let overview = context.diagnosticsOverview
        return [
            "ringCapacity": overview.ringCapacity,
            "currentSize": overview.currentSize,
            "droppedEvents": overview.droppedEvents,
            "warnCount": overview.warnCount,
            "errorCount": overview.errorCount,
            "recentWarnCount": context.diagnosticsRecentWarningCount,
            "recentErrorCount": context.diagnosticsRecentErrorCount,
            "lastEventMillis": jsonOptional(overview.lastEventMillis),
            "lastErrorMillis": jsonOptional(overview.lastErrorMillis),
            "lastErrorMessage": jsonOptional(overview.lastErrorMessage),
            "persistedEvents": overview.persistedEvents,
            "persistedPath": jsonOptional(overview.persistedPath),
            "persistedBytes": overview.persistedBytes,
            "persistenceError": jsonOptional(overview.persistenceError),
        ]
    }

    private func runtimeLagSummary(_ runtime: RuntimeLagMetrics) -> [String: Any] {
        [
            "updatedAtMillis": runtime.updatedAtMillis,
            "engineTickMillis": runtime.engineTickMillis,
            "collectMillis": runtime.collectMillis,
            "identityMillis": runtime.identityMillis,
            "attributionMillis": runtime.attributionMillis,
            "frictionMillis": runtime.frictionMillis,
            "enrichMillis": runtime.enrichMillis,
            "historyMillis": runtime.historyMillis,
            "persistMillis": runtime.persistMillis,
            "gpuSampleMillis": runtime.gpuSampleMillis,
            "targetTickMillis": runtime.targetTickMillis,
            "historyQueueDepth": runtime.historyQueueDepth,
            "diagnosticsQueueDepth": runtime.diagnosticsQueueDepth,
            "selfCpuPercent": runtime.selfCpuPercent,
            "selfMemoryBytes": runtime.selfMemoryBytes,
            "selfMemoryPhysicalFootprintBytes": runtime.selfMemoryPhysicalFootprintBytes,
            "selfWakeupsPerSecond": runtime.selfWakeupsPerSecond,
            "selfEnergyNjPerS": runtime.selfEnergyNjPerS,
            "mcpHelperCount": runtime.mcpHelperCount,
            "staleMcpHelperCount": runtime.staleMcpHelperCount,
            "oldestMcpHelperAgeMillis": runtime.oldestMcpHelperAgeMillis,
            "mcpTotalConnections": runtime.mcpTotalConnections,
            "mcpActiveClientCount": runtime.mcpActiveClientCount,
            "mcpTotalRequests": runtime.mcpTotalRequests,
            "mcpRequestsPerSecond": runtime.mcpRequestsPerSecond,
            "mcpObservedAtMillis": runtime.mcpObservedAtMillis,
            "bridgeFetchMillis": runtime.bridgeFetchMillis,
            "uiRefreshMillis": runtime.uiRefreshMillis,
            "snapshotToUiMillis": runtime.snapshotToUiMillis,
            "snapshotToRenderMillis": runtime.snapshotToRenderMillis,
            "renderCommitMillis": runtime.renderCommitMillis,
            "displayFrameIntervalMillis": runtime.displayFrameIntervalMillis,
            "displayRefreshHz": runtime.displayRefreshHz,
            "displayDroppedFrames": runtime.displayDroppedFrames,
            "inputAvgLatencyMillis": runtime.inputAvgLatencyMillis,
            "inputMaxLatencyMillis": runtime.inputMaxLatencyMillis,
            "inputSampleCount": runtime.inputSampleCount,
        ]
    }

    private func uiPerformanceBudgetSummary(
        _ budget: UiPerformanceBudgetDiagnosticsSummary
    ) -> [String: Any] {
        [
            "updatedAtMillis": jsonOptional(budget.updatedAt.map { UInt64($0.timeIntervalSince1970 * 1000) }),
            "status": budget.status,
            "ffiFetchMillis": budget.ffiFetchMillis,
            "decodeMillis": budget.decodeMillis,
            "rowBuildMillis": budget.rowBuildMillis,
            "renderPublishMillis": budget.renderPublishMillis,
            "totalMeasuredMillis": budget.totalMeasuredMillis,
            "visibleRowCount": budget.visibleRowCount,
            "snapshotBytes": budget.snapshotBytes,
            "compactPayloadKind": budget.compactPayloadKind,
        ]
    }

    private func sessionHealthSummary(_ context: ExportSupportBundleContext) -> [String: Any] {
        [
            "notificationAuthorizationStatus": context.notificationAuthorizationStatus,
            "diagnosticsQueriedAtMillis": jsonOptional(context.lastDiagnosticsQueryDate.map {
                UInt64($0.timeIntervalSince1970 * 1000)
            }),
            "sessionLogAnalyzedAtMillis": jsonOptional(context.lastSessionLogAnalysisCompletedDate.map {
                UInt64($0.timeIntervalSince1970 * 1000)
            }),
            "sessionLogAnalysisError": jsonOptional(context.sessionLogAnalysisError),
            "sessionLogSummary": jsonOptional(context.sessionLogSummary.map { summary in
                [
                    "windowMinutes": summary.windowMinutes,
                    "notificationLogEntries": summary.notificationLogEntries,
                    "notificationAuthorizationFailures": summary.notificationAuthorizationFailures,
                    "metalLoadFailures": summary.metalLoadFailures,
                    "nonActiveWindowWarnings": summary.nonActiveWindowWarnings,
                    "cursorUiEntries": summary.cursorUiEntries,
                    "tccAccessRequests": summary.tccAccessRequests,
                    "viewBridgeCancellationCount": summary.viewBridgeCancellationCount,
                    "invalidDisplayIdentifierCount": summary.invalidDisplayIdentifierCount,
                ]
            }),
        ]
    }

    private func historySummary(_ context: ExportSupportBundleContext) -> [String: Any] {
        let recentSnapshots = context.historySnapshots.suffix(24).map { snapshot in
            [
                "sequence": snapshot.sequence,
                "capturedAtMillis": snapshot.capturedAtMillis,
                "entityCount": snapshot.entities.count,
                "topEntity": jsonOptional(snapshot.entities.first?.displayName),
                "topFriction": jsonOptional(snapshot.entities.first.map { Double($0.friction.totalScore) }),
            ]
        }
        return [
            "windowSeconds": context.historyWindowSeconds,
            "loadedSnapshots": context.historySnapshots.count,
            "historyLoadError": jsonOptional(context.historyLoadError),
            "rangeSummary": jsonOptional(context.historyRangeSummary.map { summary in
                [
                    "storeBytes": summary.storeBytes,
                    "walBytes": summary.walBytes,
                    "snapshotCount": summary.snapshotCount,
                    "quarantineCount": summary.quarantineCount,
                    "rangeCount": summary.rangeCount,
                ]
            }),
            "maintenance": jsonOptional(context.historyMaintenanceReport.map { maintenance in
                [
                    "storeBytesBefore": maintenance.storeBytesBefore,
                    "walBytesBefore": maintenance.walBytesBefore,
                    "storeBytesAfter": maintenance.storeBytesAfter,
                    "walBytesAfter": maintenance.walBytesAfter,
                    "checkpointed": maintenance.checkpointed,
                    "vacuumed": maintenance.vacuumed,
                    "prunedRows": maintenance.prunedRows,
                    "aggressiveReason": jsonOptional(maintenance.aggressiveReason),
                ]
            }),
            "recentSnapshots": recentSnapshots,
        ]
    }

    private func jsonOptional(_ value: Any?) -> Any {
        value ?? NSNull()
    }

    /// One controlled value feeds the embedded bundle and its standalone file.
    struct PreparedJSON {
        let value: Any
        let data: Data

        func object() throws -> [String: Any] {
            guard let object = value as? [String: Any] else {
                throw NSError(
                    domain: "AetowerSupportBundle",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Expected JSON object while building support bundle."]
                )
            }
            return object
        }
    }

    private struct ExportPrivacyError: LocalizedError {
        var errorDescription: String? {
            "The export could not be processed safely. No data was saved."
        }
    }

    static func prepareJSON(_ json: String, privacyTier: ExportPrivacyTier) throws -> PreparedJSON {
        let source = Data(json.utf8)
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: source)
        } catch {
            // Parser errors can include the original payload.
            throw ExportPrivacyError()
        }
        if privacyTier == .full {
            return PreparedJSON(value: value, data: source)
        }
        let redacted = exportControlledValue(value, privacyTier: privacyTier)
        guard let data = try? JSONSerialization.data(
            withJSONObject: redacted,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            throw ExportPrivacyError()
        }
        return PreparedJSON(value: redacted, data: data)
    }

    static func protectedSupportMetadata(
        _ summary: [String: Any],
        privacyTier: ExportPrivacyTier
    ) -> [String: Any] {
        guard privacyTier != .full else { return summary }
        var result = summary
        // Preserve nulls and counters. Free-form errors can contain paths and endpoint credentials.
        let privateKeys = ["lastErrorMessage", "persistedPath", "persistenceError", "sessionLogAnalysisError", "historyLoadError"]
        for key in privateKeys where summary[key] is String {
            result[key] = "<redacted>"
        }
        if let status = summary["telemetryVerificationStatus"] as? String,
           !["not-run", "Verifying...", "Verification succeeded."].contains(status) {
            result["telemetryVerificationStatus"] = "<redacted>"
        }
        return result
    }

    static func exportControlledJson(_ json: String, privacyTier: ExportPrivacyTier) throws -> String {
        guard privacyTier != .full else {
            return json
        }
        let prepared = try prepareJSON(json, privacyTier: privacyTier)
        guard let encoded = String(data: prepared.data, encoding: .utf8) else {
            throw ExportPrivacyError()
        }
        return encoded
    }

    private static func exportControlledValue(
        _ value: Any,
        privacyTier: ExportPrivacyTier,
        key: String? = nil
    ) -> Any {
        let normalizedKey = key?.lowercased() ?? ""
        if privacyTier != .full && isPrivateDiagnosticKey(normalizedKey) {
            return "<redacted>"
        }
        if privacyTier == .redacted && isSensitiveExportKey(normalizedKey) {
            return "<redacted>"
        }

        if let dictionary = value as? [String: Any] {
            var redacted = [String: Any](minimumCapacity: dictionary.count)
            let eventIsSensitive = (dictionary["sensitive"] as? Bool) ?? false
            let fieldKey = dictionary["key"] as? String
            for (childKey, childValue) in dictionary {
                if childKey == "value", let fieldKey, isPrivateDiagnosticKey(fieldKey.lowercased()) {
                    redacted[childKey] = "<redacted>"
                    continue
                }
                if eventIsSensitive, childKey == "message" {
                    redacted[childKey] = privacyTier == .operatorMode
                        ? "<sensitive event>"
                        : "<redacted sensitive event>"
                    continue
                }
                if eventIsSensitive, childKey == "fields" {
                    redacted[childKey] = privacyTier == .operatorMode
                        ? redactSensitiveFieldsOperatorMode(dictionary["fields"])
                        : []
                    continue
                }
                redacted[childKey] = exportControlledValue(
                    childValue,
                    privacyTier: privacyTier,
                    key: childKey
                )
            }
            return redacted
        }

        if let array = value as? [Any] {
            return array.map { child in
                exportControlledValue(child, privacyTier: privacyTier, key: key)
            }
        }

        if let string = value as? String {
            switch privacyTier {
            case .full:
                return string
            case .redacted:
                if shouldRedactStringValue(string) {
                    return "<redacted>"
                }
            case .operatorMode:
                if isSensitiveExportKey(normalizedKey) || shouldRedactStringValue(string) {
                    return sanitizedOperatorStringValue(string, key: normalizedKey)
                }
            }
        }

        return value
    }

    // Historical diagnostics can carry credentials as a named JSON property
    // or a {key, value} field. Neither representation is safe in operator mode.
    private static func isPrivateDiagnosticKey(_ key: String) -> Bool {
        switch key.filter({ $0 != "_" && $0 != "-" }) {
        case "actionvalue", "authorization", "proxyauthorization", "cookie", "setcookie",
             "token", "accesstoken", "refreshtoken", "idtoken", "apikey", "clientsecret",
             "secret", "password", "privatekey":
            return true
        default:
            return false
        }
    }

    private static let sensitiveExportKeys: Set<String> = [
        "commandline", "cwd", "executablepath", "frontmostwindowtitle", "activewindowtitle",
        "windowtitle", "workspacepath", "reporoot", "sessionid", "telemetryendpoint",
        "path", "url", "ports", "entities_preview",
    ]

    private static func isSensitiveExportKey(_ key: String) -> Bool {
        if key.isEmpty {
            return false
        }
        if sensitiveExportKeys.contains(key) {
            return true
        }
        return key.contains("command")
            || key.contains("windowtitle")
            || key.contains("workspace")
            || key.contains("repo")
            || key.contains("endpoint")
            || key.contains("executable")
            || key.contains("path")
    }

    // The tier-specific key rules run before this content-only check.
    private static func shouldRedactStringValue(_ value: String) -> Bool {
        value.hasPrefix("/")
            || value.hasPrefix("file://")
            || value.hasPrefix("http://")
            || value.hasPrefix("https://")
            || value.contains("/Users/")
            || value.contains("/var/")
            || value.contains(".sock")
    }

    private static func redactSensitiveFieldsOperatorMode(_ value: Any?) -> Any {
        guard let fields = value as? [[String: Any]] else {
            return []
        }
        return fields.map { field in
            let key = (field["key"] as? String) ?? "field"
            let rawValue = (field["value"] as? String) ?? ""
            return [
                "key": key,
                "value": sanitizedOperatorStringValue(rawValue, key: key.lowercased()),
            ]
        }
    }

    private static func sanitizedOperatorStringValue(_ value: String, key: String) -> String {
        if value.isEmpty {
            return value
        }
        if isPrivateDiagnosticKey(key) || key.contains("windowtitle") || key == "message" {
            return "<redacted>"
        }
        if key.contains("command") {
            let executable = value
                .split(separator: " ")
                .first
                .map(String.init)
                .map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? "command"
            return executable
        }
        if key.contains("url") || key.contains("endpoint") {
            return sanitizedHostString(value)
        }
        if key.contains("path") || key.contains("cwd") || key.contains("workspace") || key.contains("repo") {
            return sanitizedPathString(value)
        }
        if key == "ports" || key == "sessionid" {
            return "<redacted>"
        }
        if value.hasPrefix("http://") || value.hasPrefix("https://") {
            return sanitizedHostString(value)
        }
        if value.hasPrefix("/") || value.hasPrefix("file://") || value.contains("/Users/") {
            return sanitizedPathString(value)
        }
        return value
    }

    private static func sanitizedHostString(_ value: String) -> String {
        guard let components = URLComponents(string: value), let host = components.host else {
            return "<redacted host>"
        }
        let scheme = components.scheme ?? "https"
        return "\(scheme)://\(host)"
    }

    private static func sanitizedPathString(_ value: String) -> String {
        let cleaned = value.replacingOccurrences(of: "file://", with: "")
        let lastPath = URL(fileURLWithPath: cleaned).lastPathComponent
        return lastPath.isEmpty ? "<redacted path>" : ".../\(lastPath)"
    }

    private func normalizedSupportBundleURL(_ url: URL) -> URL {
        if url.pathExtension == "aetower-supportbundle" {
            return url
        }
        return url.appendingPathExtension("aetower-supportbundle")
    }

    private func writeSupportBundlePackage(
        to packageURL: URL,
        settings: SettingsStore,
        diagnosticsLimit: UInt32,
        context: ExportSupportBundleContext
    ) throws {
        // Validate once before replacing an existing package. Its individual
        // files and embedded payload must describe the same capture.
        let snapshot = try Self.prepareJSON(
            bridge.exportSnapshotJSON(),
            privacyTier: settings.exportPrivacyTier
        )
        let diagnostics = try Self.prepareJSON(
            diagnosticsJSON(limit: diagnosticsLimit),
            privacyTier: settings.exportPrivacyTier
        )
        let payload = try supportBundlePayload(
            settings,
            snapshot: snapshot,
            diagnostics: diagnostics,
            context: context
        )
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: packageURL.path) {
            try fileManager.removeItem(at: packageURL)
        }
        try fileManager.createDirectory(at: packageURL, withIntermediateDirectories: true)

        let manifest: [String: Any] = [
            "format": "aetower-supportbundle/v2",
            "generatedAtMillis": UInt64(Date().timeIntervalSince1970 * 1000),
            "privacyTier": settings.exportPrivacyTier.rawValue,
            "files": [
                "bundle.json",
                "snapshot.json",
                "diagnostics.json",
            ],
        ]

        try writeJsonObject(payload, to: packageURL.appendingPathComponent("bundle.json"))
        try snapshot.data.write(to: packageURL.appendingPathComponent("snapshot.json"), options: .atomic)
        try diagnostics.data.write(to: packageURL.appendingPathComponent("diagnostics.json"), options: .atomic)
        try writeJsonObject(manifest, to: packageURL.appendingPathComponent("manifest.json"))
    }

    private func writeJsonObject(_ value: Any, to url: URL) throws {
        let data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url, options: .atomic)
    }

    private func supportBundleDirectoryName() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "aetower-support-bundle-\(formatter.string(from: Date())).aetower-supportbundle"
    }
}
