import Foundation
import Network
import XCTest
@testable import AetowerUI

final class FleetTransportTests: XCTestCase {
    @MainActor
    func testLoopbackMembership() async throws {
        let key = try FleetKey.generate()
        try await exchange(key, client: FleetKey(code: key.code).parameters(), scenario: "paired", expected: true)
        try await exchange(key, client: FleetKey.generate().parameters(), scenario: "different key", expected: false)
        try await exchange(key, client: .tcp, scenario: "plaintext", expected: false)
    }

    @MainActor
    private func exchange(_ key: FleetKey, client: NWParameters, scenario: String, expected: Bool) async throws {
        let server = try key.parameters()
        server.requiredInterfaceType = .loopback
        let listener = try NWListener(using: server, on: .any)
        let probe = FleetProbe()
        defer {
            listener.cancel()
            probe.stop()
        }
        listener.stateUpdateHandler = { [weak listener] state in
            Task { @MainActor in
                probe.listenerState = String(describing: state)
                switch state {
                case .ready: probe.port = listener?.port
                case .failed: probe.listenerFailed = true
                default: break
                }
            }
        }
        listener.newConnectionHandler = { connection in
            Task { @MainActor in probe.accept(connection) }
        }
        listener.start(queue: .main)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        while probe.port == nil && !probe.listenerFailed && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let port = probe.port, port.rawValue > 0 else {
            return XCTFail("\(scenario) listener failed to bind. \(probe.diagnostic)")
        }
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: client)
        defer { connection.cancel() }
        connection.stateUpdateHandler = { [weak connection] state in
            Task { @MainActor in
                probe.clientState = String(describing: state)
                if case .ready = state, let connection {
                    probe.clientAuthenticated = FleetKey.authenticated(connection)
                    connection.send(content: FleetProbe.request, completion: .contentProcessed { error in
                        if let error {
                            Task { @MainActor in probe.sendError = String(describing: error) }
                        }
                    })
                }
            }
        }
        connection.start(queue: .main)
        let end = clock.now + .seconds(10)
        while probe.accepted == nil && clock.now < end {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let accepted = probe.accepted else {
            return XCTFail("\(scenario) missing handshake result. \(probe.diagnostic)")
        }
        XCTAssertEqual(accepted, expected, "\(scenario) \(probe.diagnostic)")
        XCTAssertEqual(probe.clientAuthenticated, expected, "\(scenario) \(probe.diagnostic)")
    }
}

@MainActor
private final class FleetProbe {
    static let request = Data("GET / HTTP/1.0\r\n\r\n".utf8)
    var listenerState = "initial"
    var listenerFailed = false
    var port: NWEndpoint.Port?
    var clientState = "initial"
    var clientAuthenticated = false
    var sendError = "none"
    private var serverState = "no connection"
    private var socket: NWConnection?
    private(set) var accepted: Bool?
    private var stopped = false

    var diagnostic: String {
        "listener \(listenerState), client \(clientState), server \(serverState), send error \(sendError)"
    }

    func accept(_ connection: NWConnection) {
        guard !stopped else { connection.cancel(); return }
        socket = connection
        serverState = "accepted"
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.serverState = String(describing: state)
                if case .failed = state { self?.accepted = false }
            }
        }
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: Self.request.count, maximumLength: Self.request.count) {
            [weak self, weak connection] data, _, _, error in
            Task { @MainActor in
                guard let connection else { return }
                self?.accepted = data == Self.request && error == nil && FleetKey.authenticated(connection)
            }
        }
    }

    func stop() {
        stopped = true
        socket?.cancel()
    }
}
