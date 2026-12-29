import Foundation
import XCTest
@testable import AetowerUI

final class ExportWriteTests: XCTestCase {
    @MainActor
    func testInvalidRestrictedExportsFailWithoutIncludingInputInError() throws {
        let malformed = #"{"command":"private-marker""#
        for tier in [ExportPrivacyTier.redacted, .operatorMode] {
            XCTAssertThrowsError(try ExportController.exportControlledJson(malformed, privacyTier: tier)) { error in
                XCTAssertFalse(error.localizedDescription.contains("private-marker"))
            }
        }
        XCTAssertEqual(try ExportController.exportControlledJson(malformed, privacyTier: .full), malformed)
    }

    @MainActor
    func testRestrictedExportMasksSecretsWithoutLosingSafeMetrics() throws {
        let raw = """
        {
          "accessToken": "private-marker", "count": 42,
          "fields": [{"key":"action_value", "value":"private-marker"}],
          "incident": {"sensitive": true, "message":"private-marker",
                       "fields":[{"key":"Authorization","value":"private-marker"}]}
        }
        """
        for tier in [ExportPrivacyTier.redacted, .operatorMode] {
            let output = try ExportController.exportControlledJson(raw, privacyTier: tier)
            XCTAssertFalse(output.contains("private-marker"))
            let result = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
            XCTAssertEqual(result?["count"] as? Int, 42)
        }
        XCTAssertEqual(try ExportController.exportControlledJson(raw, privacyTier: .full), raw)
    }

    @MainActor
    func testStringPrivacyKeepsKeyAndContentRulesDistinct() throws {
        let json = """
        {"path":"","label":"","rows":[{"cwd":"/private/folder","note":"https://example.test/hidden","name":"ok"}]}
        """
        for tier in [ExportPrivacyTier.redacted, .operatorMode, .full] {
            let output = try ExportController.exportControlledJson(json, privacyTier: tier)
            if tier == .full {
                XCTAssertEqual(output, json)
                continue
            }
            let root = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
            let rows = try XCTUnwrap(root?["rows"] as? [[String: String]])
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(root?["path"] as? String, tier == .operatorMode ? "" : "<redacted>")
            XCTAssertEqual(root?["label"] as? String, "")
            XCTAssertEqual(row["cwd"], tier == .operatorMode ? ".../folder" : "<redacted>")
            XCTAssertEqual(row["note"], tier == .operatorMode ? "https://example.test" : "<redacted>")
            XCTAssertEqual(row["name"], "ok")
        }
    }

    @MainActor
    func testRestrictedMetadataDoesNotExposeErrorTextOrPaths() {
        let keys = ["lastErrorMessage", "persistenceError", "persistedPath",
                    "historyLoadError", "sessionLogAnalysisError", "telemetryVerificationStatus"]
        for key in keys {
            let metadata: [String: Any] = [key: "private-marker", "count": 17]
            for tier in [ExportPrivacyTier.redacted, .operatorMode] {
                let safe = ExportController.protectedSupportMetadata(metadata, privacyTier: tier)
                XCTAssertEqual(safe[key] as? String, "<redacted>")
                XCTAssertEqual(safe["count"] as? Int, 17)
            }
            let full = ExportController.protectedSupportMetadata(metadata, privacyTier: .full)
            XCTAssertEqual(full[key] as? String, "private-marker")
        }
    }

    @MainActor
    func testFailedExportReportsOnce() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var errors = [Error]()
        ExportController.save("test", to: directory) { errors.append($0) }
        XCTAssertEqual(errors.count, 1)
        let file = directory.appendingPathComponent("export.csv")
        ExportController.save("test", to: file) { errors.append($0) }
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "test")
    }
}
