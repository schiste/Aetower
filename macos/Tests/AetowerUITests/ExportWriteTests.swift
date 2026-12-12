import Foundation
import XCTest
@testable import AetowerUI

final class ExportWriteTests: XCTestCase {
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
