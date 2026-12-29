import Foundation
import Network
import XCTest
@testable import AetowerUI

final class FleetKeyTests: XCTestCase {
    @MainActor
    func testPairingFailuresAndRemoval() async throws {
        struct Locked: Error {}
        @MainActor final class Store {
            var locked = true
            var item: FleetKey?
        }
        let store = Store()
        let pairing = FleetPairing(load: {
            if store.locked { throw Locked() }
            return store.item
        }, replace: { key in
            if store.locked { throw Locked() }
            store.item = key
        })
        pairing.refresh()
        XCTAssertTrue(pairing.unreadable)
        XCTAssertFalse(pairing.ready)
        store.locked = false
        pairing.refresh()
        XCTAssertFalse(pairing.unreadable)
        XCTAssertFalse(pairing.ready)
        pairing.save(try FleetKey.generate())
        XCTAssertTrue(pairing.ready)
        store.locked = true
        pairing.save(nil)
        XCTAssertNotNil(pairing.issue)
        XCTAssertNotNil(store.item)
        store.locked = false
        pairing.save(nil)
        XCTAssertNil(store.item)
        XCTAssertFalse(pairing.ready)
        XCTAssertNil(pairing.issue)
    }

    func testCanonicalCode() throws {
        let key = try FleetKey.generate()
        XCTAssertEqual(try FleetKey(code: key.code).code, key.code)
        XCTAssertNotEqual(try FleetKey.generate().code, key.code)
        for value in ["", "password", key.code + " ", Data(repeating: 0, count: 32).base64EncodedString()] {
            XCTAssertThrowsError(try FleetKey(code: value))
        }
    }

    @MainActor
    func testLoopbackMembership() async throws {
        let key = try FleetKey.generate()
        try await exchange(key, client: FleetKey(code: key.code).parameters(), expected: true)
        try await exchange(key, client: FleetKey.generate().parameters(), expected: false)
        try await exchange(key, client: .tcp, expected: false)
    }

    @MainActor
    private func exchange(_ key: FleetKey, client: NWParameters, expected: Bool) async throws {
        let server = try key.parameters()
        server.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: server)
        let probe = FleetProbe()
        defer {
            listener.cancel()
            probe.stop()
        }
        listener.newConnectionHandler = { connection in
            Task { @MainActor in probe.accept(connection) }
        }
        listener.start(queue: .main)
        for _ in 0..<250 where listener.port == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try XCTUnwrap(listener.port)
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: client)
        defer { connection.cancel() }
        connection.start(queue: .main)
        connection.send(content: Data("GET / HTTP/1.0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        for _ in 0..<500 where probe.accepted == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try XCTUnwrap(probe.accepted), expected)
        if expected { XCTAssertTrue(FleetKey.authenticated(connection)) }
    }
}

@MainActor
private final class FleetProbe {
    private var socket: NWConnection?
    private(set) var accepted: Bool?
    private var stopped = false

    func accept(_ connection: NWConnection) {
        guard !stopped else { connection.cancel(); return }
        socket = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor in self?.accepted = false }
            }
        }
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self, weak connection] data, _, _, error in
            Task { @MainActor in
                guard let connection else { return }
                self?.accepted = data != nil && error == nil && FleetKey.authenticated(connection)
            }
        }
    }

    func stop() {
        stopped = true
        socket?.cancel()
    }
}
