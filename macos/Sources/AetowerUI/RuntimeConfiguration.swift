import Foundation

struct RuntimeConfiguration: Sendable {
    // Use the startup snapshot for inherited subprocess settings too. Keep it
    // out of the instance so diagnostics describing configuration omit it.
    static let subprocessEnvironment = ProcessInfo.processInfo.environment

    static let current = RuntimeConfiguration(
        environment: subprocessEnvironment,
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
