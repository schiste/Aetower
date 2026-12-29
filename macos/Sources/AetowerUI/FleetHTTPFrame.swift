import Foundation

/// Fleet sends a single GET or JSON reply per connection. A TCP callback may
/// end anywhere in that message, including in the middle of a UTF-8 scalar.
@MainActor
final class FleetHTTPFrame {
    enum Kind { case request, response }
    enum Result: Equatable {
        case more
        case complete(Data)
        case invalid
    }

    private static let separator = Data("\r\n\r\n".utf8)
    private static let headerLimit = 8_192
    private let kind: Kind
    private let limit: Int
    private var bytes = Data()
    private var bodyStart: Int?
    private var length: Int?

    init(_ kind: Kind) {
        self.kind = kind
        limit = kind == .request ? Self.headerLimit : 1_048_576
    }

    var remaining: Int { limit - bytes.count }

    func append(_ chunk: Data, eof: Bool) -> Result {
        guard chunk.count <= remaining, !chunk.isEmpty || eof else { return .invalid }
        let searchStart = max(0, bytes.count - (Self.separator.count - 1))
        bytes.append(chunk)
        if bodyStart == nil {
            let end = min(Self.headerLimit, bytes.count)
            guard let separator = bytes.range(of: Self.separator, in: searchStart..<end) else {
                return eof || bytes.count >= Self.headerLimit ? .invalid : .more
            }
            guard parseHeader(bytes.prefix(separator.lowerBound)) else { return .invalid }
            bodyStart = separator.upperBound
        }
        guard let bodyStart else { return .invalid }
        let received = bytes.count - bodyStart
        if let length {
            guard length <= limit - bodyStart, received <= length else { return .invalid }
            if received != length { return eof ? .invalid : .more }
        } else if !eof {
            return remaining > 0 ? .more : .invalid
        }
        return .complete(bytes.suffix(received))
    }

    private func parseHeader(_ header: Data) -> Bool {
        guard let text = String(data: header, encoding: .utf8) else { return false }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return false }
        switch kind {
        case .request:
            guard first == "GET / HTTP/1.0" || first == "GET / HTTP/1.1" else { return false }
        case .response:
            let parts = first.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2, parts[0] == "HTTP/1.0" || parts[0] == "HTTP/1.1",
                  parts[1] == "200" else { return false }
        }
        var hasHost = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].utf8.allSatisfy({ (33...126).contains($0) }),
                  line.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { return false }
            switch line[..<colon].lowercased() {
            case "host" where kind == .request:
                let host = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !hasHost, !host.isEmpty, !host.contains(where: \.isWhitespace) else { return false }
                hasHost = true
            case "transfer-encoding":
                // Fleet does not send chunked or compressed transfer codings.
                return false
            case "content-length":
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard length == nil, value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let count = Int(value) else { return false }
                length = count
            default:
                continue
            }
        }
        if kind == .request {
            guard first != "GET / HTTP/1.1" || hasHost,
                  length == nil || length == 0 else { return false }
            length = 0
        }
        return true
    }
}
