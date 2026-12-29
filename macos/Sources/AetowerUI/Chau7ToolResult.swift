import Foundation

struct Chau7ToolResult: Decodable {
    private struct ReplyID: Decodable {
        let value: Int?

        init(from decoder: Decoder) throws {
            let item = try decoder.singleValueContainer()
            if let text = try? item.decode(String.self) {
                value = Int(text)
            } else {
                // Fractional, out-of-range and Boolean IDs cannot match our requests.
                value = try? item.decode(Int.self)
            }
        }
    }

    private struct Header: Decodable {
        let id: ReplyID?
        let jsonrpc: String?
    }

    private struct Reply: Decodable {
        struct Failure: Decodable {
            let message: String?
        }
        let error: Failure?
        let result: Chau7ToolResult?
    }

    private struct Content: Decodable {
        let text: String?
    }

    struct Payload: Decodable {
        struct Agent: Decodable {
            let status: String?
            let tabID: String?
            let prompt: String?
            let error: String?

            enum CodingKeys: String, CodingKey {
                case status, prompt, error
                case tabID = "tab_id"
            }
        }

        let error: String?
        let agents: [Agent]?
        let launched: Int?
        let enterCount: Int?

        enum CodingKeys: String, CodingKey {
            case error, agents, launched
            case enterCount = "enter_count"
        }
    }

    private let isError: Bool?
    private let structuredContent: Payload?
    private let content: [Content]?
    private let text: String?

    var toolText: String? {
        let joined = content?.compactMap(\.text).joined(separator: "\n")
        return joined?.isEmpty == false ? joined : text
    }

    static func decodeReply(_ data: Data, matching id: Int) throws -> Chau7ToolResult? {
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: data)
        // Notifications and replies for other requests can have unrelated payloads.
        guard header.id?.value == id else { return nil }
        if let version = header.jsonrpc, version != "2.0" {
            throw Chau7AgentLaunchError.rpc("unexpected JSON-RPC version")
        }
        let reply = try decoder.decode(Reply.self, from: data)
        if let error = reply.error {
            throw Chau7AgentLaunchError.rpc(error.message ?? "Chau7 RPC failed.")
        }
        guard let result = reply.result else {
            throw Chau7AgentLaunchError.rpc("missing result object")
        }
        return result
    }

    func payload(errorMessage: String) throws -> Payload? {
        if isError == true {
            throw Chau7AgentLaunchError.toolError(toolText ?? errorMessage)
        }
        let payload: Payload
        if let structuredContent {
            payload = structuredContent
        } else if let body = toolText?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty {
            // Some Chau7 versions return a human-readable success message.
            guard body.hasPrefix("{") else { return nil }
            payload = try JSONDecoder().decode(Payload.self, from: Data(body.utf8))
        } else {
            throw Chau7AgentLaunchError.json("missing tool response")
        }
        if let error = payload.error {
            throw Chau7AgentLaunchError.toolError(error)
        }
        guard (payload.launched ?? 0) >= 0, (payload.enterCount ?? 0) >= 0 else {
            throw Chau7AgentLaunchError.json("invalid tool count")
        }
        return payload
    }
}
