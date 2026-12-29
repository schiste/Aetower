import XCTest
@testable import AetowerUI

final class RuntimeConfigurationTests: XCTestCase {
    func testMissingAndEmptySocketOverrideUseHomeDirectory() {
        for environment in [[:], ["AETOWER_MCP_SOCKET_PATH": ""], ["AETOWER_MCP_SOCKET_PATH": " \t"]] {
            let config = RuntimeConfiguration(environment: environment, homeDirectory: "/Users/example")
            XCTAssertEqual(config.mcpSocketPath, "/Users/example/.aetower/mcp.sock")
        }
    }

    func testCustomSocketPathIsPreservedExactly() {
        let path = "/custom directory/proxy.sock"
        let config = RuntimeConfiguration(
            environment: ["AETOWER_MCP_SOCKET_PATH": path],
            homeDirectory: "/Users/example"
        )
        XCTAssertEqual(config.mcpSocketPath, path)
    }
}
