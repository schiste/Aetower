import Foundation

struct RuntimeConfiguration: Sendable {
    static let current = RuntimeConfiguration(
        environment: ProcessInfo.processInfo.environment,
        homeDirectory: NSHomeDirectory()
    )

    let mcpSocketPath: String

    init(environment: [String: String], homeDirectory: String) {
        if let path = environment["AETOWER_MCP_SOCKET_PATH"],
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mcpSocketPath = path
        } else {
            mcpSocketPath = homeDirectory + "/.aetower/mcp.sock"
        }
    }
}
