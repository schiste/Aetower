import Foundation

/// One attempt per connector. A late response from a previous attempt is
/// expected after cancellation and must not affect its replacement.
enum OAuthConnectorPhase: Equatable {
    enum Operation: Equatable {
        case requestDeviceCode
        case registerClient
        case openBrowser
        case disconnect(provider: String)
    }

    enum Step: Equatable {
        case starting(Operation)
        case waiting(userCode: String, verificationURI: URL, slowed: Bool)
        case exchanging
    }

    enum Event {
        case deviceCode(String, URL)
        case polling(slowed: Bool)
        case exchange
        case success(String)
    }

    struct InvalidStateTransitionError: LocalizedError {
        var errorDescription: String? { "Unexpected OAuth response for the current step." }
    }

    case idle
    case working(UUID, Step)
    case succeeded(String)
    case failed(String)

    var isBusy: Bool {
        if case .working = self { return true }
        return false
    }

    var isDisconnecting: Bool {
        if case .working(_, .starting(.disconnect)) = self { return true }
        return false
    }

    var message: String? {
        switch self {
        case .idle: return nil
        case .succeeded(let text), .failed(let text): return text
        case .working(_, .starting(.requestDeviceCode)): return "Requesting GitHub device code."
        case .working(_, .starting(.registerClient)): return "Registering Cloudflare OAuth client."
        case .working(_, .starting(.openBrowser)): return "Opening Cloudflare authorization."
        case .working(_, .starting(.disconnect(let provider))): return "Disconnecting \(provider) OAuth."
        case .working(_, .exchanging): return "Exchanging Cloudflare authorization code."
        case .working(_, .waiting(_, _, let slowed)):
            return slowed ? "GitHub asked Aetower to slow down polling." : "Waiting for GitHub authorization."
        }
    }

    func owns(_ attempt: UUID) -> Bool {
        guard case .working(let current, _) = self else { return false }
        return current == attempt
    }

    mutating func validationFailed(_ message: String) {
        guard !isBusy else { return }
        self = .failed(message)
    }

    mutating func begin(_ operation: Operation) -> UUID? {
        if isBusy {
            guard case .disconnect = operation, !isDisconnecting else { return nil }
        }
        let attempt = UUID()
        self = .working(attempt, .starting(operation))
        return attempt
    }

    mutating func cancel() {
        if isBusy { self = .idle }
    }

    @discardableResult
    mutating func fail(_ message: String, for attempt: UUID) -> Bool {
        guard owns(attempt) else { return false }
        self = .failed(message)
        return true
    }

    @discardableResult
    mutating func receive(_ event: Event, for attempt: UUID) throws -> Bool {
        guard case .working(let current, let step) = self, current == attempt else { return false }
        switch (step, event) {
        case (.starting(.requestDeviceCode), .deviceCode(let code, let uri)):
            self = .working(attempt, .waiting(userCode: code, verificationURI: uri, slowed: false))
        case (.waiting(let code, let uri, _), .polling(let slowed)):
            self = .working(attempt, .waiting(userCode: code, verificationURI: uri, slowed: slowed))
        case (.starting(.openBrowser), .exchange):
            self = .working(attempt, .exchanging)
        case (.waiting, .success(let text)), (.exchanging, .success(let text)),
             (.starting(.registerClient), .success(let text)), (.starting(.disconnect), .success(let text)):
            self = .succeeded(text)
        default:
            throw InvalidStateTransitionError()
        }
        return true
    }
}
