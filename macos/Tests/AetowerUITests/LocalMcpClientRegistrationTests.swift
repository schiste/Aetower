import Foundation
import XCTest
@testable import AetowerUI

final class LocalMcpClientRegistrationTests: XCTestCase {
    private func register(at url: URL) throws -> Bool {
        try LocalMcpClientRegistrar.updateClaudeDesktopConfig(
            at: url,
            commandPath: "/app/proxy",
            socketPath: "/local/socket"
        )
    }

    func testInvalidExistingConfigIsUnchanged() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let malformed = [
            Data([0xff, 0x80]),
            Data(#"{"mcpServers":null}"#.utf8),
            Data(#"{"mcpServers":[]}"#.utf8),
            Data(#"{"mcpServers":{"aetower":"custom"}}"#.utf8),
            Data(#"{"mcpServers":{"aetower":null}}"#.utf8),
        ]
        for data in malformed {
            try data.write(to: url)
            XCTAssertThrowsError(try register(at: url))
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testRegistrationPreservesSiblingsAndSkipsCurrentConfig() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(try register(at: url))
        let existing = #"{"mcpServers":{"other":{"command":"other"},"aetower":{"cwd":"custom"}}}"#
        try Data(existing.utf8).write(to: url)
        XCTAssertTrue(try register(at: url))
        XCTAssertFalse(try register(at: url))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let root = try XCTUnwrap(json as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: [String: Any]])
        XCTAssertEqual(servers["other"]?["command"] as? String, "other")
        XCTAssertEqual(servers["aetower"]?["cwd"] as? String, "custom")
        XCTAssertEqual(servers["aetower"]?["command"] as? String, "/app/proxy")
        XCTAssertEqual(servers["aetower"]?["args"] as? [String], ["/local/socket"])
    }
}
