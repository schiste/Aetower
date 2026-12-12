import Foundation
import XCTest
@testable import AetowerUI

final class FleetMetricsTests: XCTestCase {
    func testProjectsMetricsAndIgnoresUnrelatedData() throws {
        let json = """
        {"host":{"cpu_percent":7},"entities":[
          {"friction":{"total_score":4},"components":[{"unused":"ignored"}]},
          {"is_adhoc":true},{"signing_classification":"unsigned"}]}
        """
        let data = Data(("HTTP/1.1 200 OK\r\nX-Name: café\r\n\r\n" + json).utf8)
        let metrics = try FleetService.decodeMetrics(XCTUnwrap(FleetService.extractHTTPBody(data)))
        XCTAssertEqual(metrics.entityCount, 3)
        XCTAssertEqual(metrics.cpuPercent, 7)
        XCTAssertEqual(metrics.friction, 4)
        XCTAssertEqual(metrics.unsignedCount, 2)
        XCTAssertThrowsError(try FleetService.decodeMetrics(Data("{}".utf8)))
    }
}
