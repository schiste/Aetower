import Foundation
import XCTest
@testable import AetowerUI

final class FleetMetricsTests: XCTestCase {
    @MainActor
    func testProjectsMetricsAndIgnoresUnrelatedData() async throws {
        let json = """
        {"host":{"cpu_percent":7},"entities":[
          {"friction":{"total_score":4},"components":[{"unused":"ignored"}]},
          {"is_adhoc":true},{"signing_classification":"unsigned"}]}
        """
        let data = Data(("HTTP/1.1 200 OK\r\nX-Name: café\r\n\r\n" + json).utf8)
        let message = FleetHTTPFrame(.response)
        XCTAssertEqual(message.append(data, eof: false), .more)
        guard case .complete(let body) = message.append(Data(), eof: true) else {
            return XCTFail("Missing close-delimited response")
        }
        let metrics = try FleetService.decodeMetrics(body)
        XCTAssertEqual(metrics.entityCount, 3)
        XCTAssertEqual(metrics.cpuPercent, 7)
        XCTAssertEqual(metrics.friction, 4)
        XCTAssertEqual(metrics.unsignedCount, 2)
        XCTAssertThrowsError(try FleetService.decodeMetrics(Data("{}".utf8)))
    }

    @MainActor
    func testEveryTCPBoundary() async {
        let json = Data(#"{"name":"café"}"#.utf8)
        let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: \(json.count)\r\n\r\n".utf8) + json
        let request = Data("GET / HTTP/1.0\r\nHost: local\r\n\r\n".utf8)
        for (kind, message, body) in [(FleetHTTPFrame.Kind.request, request, Data()), (.response, reply, json)] {
            for split in 1..<message.count {
                let frame = FleetHTTPFrame(kind)
                XCTAssertEqual(frame.append(message.prefix(split), eof: false), .more)
                XCTAssertEqual(frame.append(message.dropFirst(split), eof: false), .complete(body))
            }
        }
    }

    @MainActor
    func testInvalidRequestsNeverAuthorizeAnExport() async {
        for request in ["x", "GET / HTTP/1.1", "GET / HTTP/1.1\r\nHost: local\r\nHost: other", "POST / HTTP/1.1", "GET /other HTTP/1.0", "GET / HTTP/1.0\r\nbad",
                        "GET / HTTP/1.0\r\nContent-Length: 1", "GET / HTTP/1.0\r\nTransfer-Encoding: chunked"] {
            let frame = FleetHTTPFrame(.request)
            XCTAssertEqual(frame.append(Data((request + "\r\n\r\n").utf8), eof: true), .invalid)
        }
        let short = FleetHTTPFrame(.request)
        XCTAssertEqual(short.append(Data("GET /".utf8), eof: true), .invalid)
        let large = FleetHTTPFrame(.request)
        XCTAssertEqual(large.append(Data(repeating: 65, count: large.remaining), eof: false), .invalid)
    }

    @MainActor
    func testRejectsBrokenResponses() async {
        for header in ["HTTP/1.1 500 Error", "HTTP/1.1 200 OK\r\nContent-Length: 99",
                       "HTTP/1.1 200 OK\r\ncontent-length: 1", "HTTP/1.1 200 OK\r\nContent-Length: +2",
                       "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2",
                       "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked"] {
            let frame = FleetHTTPFrame(.response)
            XCTAssertEqual(frame.append(Data((header + "\r\n\r\n{}").utf8), eof: true), .invalid)
        }
        let huge = FleetHTTPFrame(.response)
        let header = "HTTP/1.1 200 OK\r\nContent-Length: 1048577\r\n\r\n"
        XCTAssertEqual(huge.append(Data(header.utf8), eof: false), .invalid)
    }
}
