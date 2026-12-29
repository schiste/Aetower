import Foundation

enum Chau7AgentLaunchError: LocalizedError {
    case socket(String)
    case json(String)
    case rpc(String)
    case toolError(String)
    case timeout(String)
    case disconnected

    var errorDescription: String? {
        switch self {
        case let .socket(detail):
            return "Chau7 socket error: \(detail)"
        case let .json(detail):
            return "Chau7 MCP JSON error: \(detail)"
        case let .rpc(detail):
            return "Chau7 MCP RPC error: \(detail)"
        case let .toolError(detail):
            return "Chau7 launch failed: \(detail)"
        case let .timeout(detail):
            return "Chau7 MCP timed out: \(detail)"
        case .disconnected:
            return "Chau7 closed the MCP connection before replying."
        }
    }
}
