import Foundation
import XCTest
@testable import AetowerUI

final class Chau7ToolResultTests: XCTestCase {
    private func result(_ json: String) throws -> Chau7ToolResult {
        let reply = Data(#"{"jsonrpc":"2.0","id":1,"result":\#(json)}"#.utf8)
        let decoded = try Chau7ToolResult.decodeReply(reply, matching: 1)
        return try XCTUnwrap(decoded)
    }

    func testReplyCorrelation() throws {
        for id in ["true", "1.5", "1e25", "null", "2", #""not-an-id""#] {
            let reply = Data(#"{"id":\#(id),"result":false}"#.utf8)
            XCTAssertNil(try Chau7ToolResult.decodeReply(reply, matching: 1))
        }
        let notification = Data(#"{"method":"notifications/initialized"}"#.utf8)
        XCTAssertNil(try Chau7ToolResult.decodeReply(notification, matching: 1))
        for id in ["1", #""1""#, "1.0"] {
            let reply = Data(#"{"id":\#(id),"result":{}}"#.utf8)
            XCTAssertNotNil(try Chau7ToolResult.decodeReply(reply, matching: 1))
        }
    }

    func testStructuredAndTextToolResults() throws {
        let structured = try result(#"{"structuredContent":{"agents":[{"status":"launched","tab_id":"abc"}]}}"#)
        let payload = try structured.payload(errorMessage: "failed")
        XCTAssertEqual(payload?.agents?.first?.tabID, "abc")
        XCTAssertNil(payload?.launched)
        let text = try result(#"{"content":[{"text":"{\"enter_count\":2}"}]}"#)
        XCTAssertEqual(try text.payload(errorMessage: "failed")?.enterCount, 2)
        let message = try result(#"{"text":"Accepted"}"#)
        XCTAssertNil(try message.payload(errorMessage: "failed"))
        XCTAssertEqual(message.toolText, "Accepted")
    }

    func testMalformedAndFailedRepliesDoNotSucceed() {
        for invalid in [
            #"{}"#, #"{"isError":true}"#, #"{"isError":1}"#,
            #"{"structuredContent":{"agents":false}}"#,
            #"{"structuredContent":{"error":"failure"}}"#,
            #"{"structuredContent":{"launched":true}}"#,
            #"{"structuredContent":{"enter_count":-1}}"#,
            #"{"text":"{bad"}"#,
        ] {
            XCTAssertThrowsError(try result(invalid).payload(errorMessage: "failed"))
        }
        let error = Data(#"{"id":1,"error":{"message":"failed"}}"#.utf8)
        XCTAssertThrowsError(try Chau7ToolResult.decodeReply(error, matching: 1))
    }
}
