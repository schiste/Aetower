import AetowerBridge
import Foundation
import Network
import Observation

@MainActor
@Observable
public final class FleetService {
    public private(set) var peers: [FleetPeer] = []
    public private(set) var isEnabled = false

    @ObservationIgnored private var key: FleetKey?
    private(set) var failure: String?
    private static let active = NSHashTable<FleetService>.weakObjects()

    static func replaceKey(with key: FleetKey?) throws {
        for service in active.allObjects { service.stop() }
        try FleetKey.replace(with: key)
    }

    private var browser: NWBrowser?
    private var listener: NWListener?
    private weak var state: AppState?
    private var incoming: [ObjectIdentifier: NWConnection] = [:]
    private var pollTimer: Timer?
    private var discoveredEndpoints: [String: NWEndpoint] = [:]
    /// Active poll connections keyed by peer ID. Each tick cancels the
    /// previous connection before dialing a new one, preventing the
    /// unbounded accumulation that occurred when slow connections
    /// outlived the 5-second poll interval.
    private var activeConnections: [String: NWConnection] = [:]

    private static let serviceType = "_aetower-v2._tcp"
    /// Peers whose lastSeen is older than this are visually marked stale.
    nonisolated static let stalenessThreshold: TimeInterval = 30

    public struct FleetPeer: Identifiable {
        public let id: String
        public var name: String
        public var friction: Float = 0
        public var cpuPercent: Float = 0
        public var entityCount: Int = 0
        /// Number of running entities whose binary is unsigned or ad-hoc signed
        /// — the fleet-wide security signal. Counts only resolved verdicts;
        /// "unknown" (not yet classified) is excluded.
        public var unsignedCount: Int = 0
        public var lastSeen: Date = .now
        public var isLocal: Bool = false

        /// True when the peer has not responded to polls within the
        /// staleness threshold. The view renders these with a dimmed
        /// style so the user knows the data is stale.
        public var isStale: Bool {
            !isLocal && Date.now.timeIntervalSince(lastSeen) > FleetService.stalenessThreshold
        }
    }

    public func start(state: AppState) {
        // Guard on listener presence, not isEnabled. Since isEnabled
        // is now set asynchronously in the listener's stateUpdateHandler,
        // a rapid stop/start could pass a guard on isEnabled twice and
        // create duplicate listeners, browsers, and timers.
        guard listener == nil else { return }
        failure = nil
        Self.active.add(self)
        self.state = state
        startAdvertising(state: state)
        guard let listener else { return }
        startBrowsing()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self, weak listener] timer in
            guard let self, let listener else {
                timer.invalidate()
                return
            }
            Task { @MainActor in
                guard self.listener === listener else { return }
                self.pollPeers()
            }
        }
    }

    public func stop() {
        Self.active.remove(self)
        key = nil
        isEnabled = false
        state = nil
        for connection in incoming.values {
            connection.cancel()
        }
        incoming.removeAll()
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        pollTimer?.invalidate()
        pollTimer = nil
        for (peerId, connection) in activeConnections {
            finishPoll(connection, for: peerId)
        }
        peers.removeAll()
        discoveredEndpoints.removeAll()
    }

    // MARK: - Advertise

    private func startAdvertising(state: AppState) {
        do {
            guard let key = try FleetKey.load() else {
                stop()
                failure = "Pair this Mac before enabling Fleet."
                return
            }
            self.key = key
            let listener = try NWListener(using: key.parameters())
            listener.service = NWListener.Service(type: Self.serviceType)
            listener.newConnectionHandler = { [weak self, weak state, weak listener] connection in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else {
                        connection.cancel()
                        return
                    }
                    self.handleIncoming(connection, state: state)
                }
            }
            // Only set isEnabled after the listener confirms it is
            // ready. Previously isEnabled was set before this call,
            // so the UI showed "On" even when the listener failed.
            listener.stateUpdateHandler = { [weak self, weak listener] listenerState in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch listenerState {
                    case .ready: self.isEnabled = true
                    case .failed, .cancelled:
                        self.stop()
                        self.failure = "Fleet advertising stopped. Check local network access."
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            stop()
            failure = "Could not open secure Fleet sharing. Check Keychain and network access."
        }
    }

    private func handleIncoming(_ connection: NWConnection, state: AppState?) {
        guard incoming.count < 32 else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        incoming[id] = connection
        // Bound the lifetime of peers that never send or finish reading.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak connection] in
            guard let self, let connection, self.incoming[id] === connection else { return }
            self.closeIncoming(connection)
        }
        connection.start(queue: .main)
        receiveRequest(connection, state: state, frame: FleetHTTPFrame(.request))
    }

    private func receiveRequest(_ connection: NWConnection, state: AppState?, frame: FleetHTTPFrame) {
        let id = ObjectIdentifier(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: frame.remaining) {
            [weak self, weak connection, weak state] data, _, eof, error in
            Task { @MainActor in
                guard let self, let connection, self.incoming[id] === connection else { return }
                guard FleetKey.authenticated(connection), let state, error == nil, let chunk = data else {
                    self.closeIncoming(connection)
                    return
                }
                switch frame.append(chunk, eof: eof) {
                case .more:
                    self.receiveRequest(connection, state: state, frame: frame)
                    return
                case .invalid:
                    self.closeIncoming(connection)
                    return
                case .complete:
                    break
                }
                let json = state.exportSnapshotJSON()
                let data = Data(json.utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Length: \(data.count)\r\nContent-Type: application/json\r\n\r\n"
                connection.send(content: Data(header.utf8) + data, completion: .contentProcessed { [weak self, weak connection] _ in
                    Task { @MainActor in
                        if let connection { self?.closeIncoming(connection) }
                    }
                })
            }
        }
    }

    private func closeIncoming(_ connection: NWConnection) {
        guard incoming.removeValue(forKey: ObjectIdentifier(connection)) != nil else { return }
        connection.cancel()
    }

    // MARK: - Discover

    private func startBrowsing() {
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.updatePeers(from: results)
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    static func indexPeers(_ peers: [FleetPeer]) -> [String: FleetPeer] {
        Dictionary(peers.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func updatePeers(from results: Set<NWBrowser.Result>) {
        let localName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

        // Rebuild discoveredEndpoints from the current result set so
        // departed peers are pruned (previously the dictionary only
        // grew and never shrank).
        var freshEndpoints: [String: NWEndpoint] = [:]
        let previous = Self.indexPeers(peers)
        var updated: [FleetPeer] = []
        freshEndpoints.reserveCapacity(results.count)
        updated.reserveCapacity(results.count)

        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            let isLocal = name == localName

            freshEndpoints[name] = result.endpoint

            if var existing = previous[name] {
                existing.isLocal = isLocal
                if isLocal { syncLocalPeerMetrics(&existing) }
                updated.append(existing)
            } else {
                var peer = FleetPeer(id: name, name: name, isLocal: isLocal)
                if isLocal { syncLocalPeerMetrics(&peer) } else { peer.lastSeen = .distantPast }
                updated.append(peer)
            }
        }

        // Cancel connections for peers that disappeared.
        for id in discoveredEndpoints.keys where freshEndpoints[id] == nil {
            if let connection = activeConnections[id] {
                finishPoll(connection, for: id)
            }
        }

        discoveredEndpoints = freshEndpoints
        peers = updated.sorted { $0.name < $1.name }
    }

    // MARK: - Poll

    private func pollPeers() {
        // Local peers: read directly from AppState.
        for index in peers.indices where peers[index].isLocal {
            syncLocalPeerMetrics(&peers[index])
        }

        // Remote peers: dial via NWConnection keyed by peer ID.
        for peer in peers where !peer.isLocal {
            guard let endpoint = discoveredEndpoints[peer.id] else { continue }
            let peerId = peer.id

            if let old = activeConnections[peerId] {
                finishPoll(old, for: peerId)
            }

            guard let key else { return }
            let connection: NWConnection
            do {
                connection = try NWConnection(to: endpoint, using: key.parameters())
            } catch {
                stop()
                failure = "Fleet TLS is unavailable."
                return
            }
            activeConnections[peerId] = connection
            connection.stateUpdateHandler = { [weak self, weak connection] connState in
                Task { @MainActor in
                    guard let self, let connection, self.activeConnections[peerId] === connection else { return }
                    switch connState {
                    case .ready:
                        guard FleetKey.authenticated(connection) else {
                            self.finishPoll(connection, for: peerId)
                            return
                        }
                        self.requestSnapshot(on: connection, for: peerId)
                    case .failed, .cancelled:
                        self.finishPoll(connection, for: peerId)
                    default:
                        break
                    }
                }
            }
            connection.start(queue: .main)
        }
    }

    private func requestSnapshot(on connection: NWConnection, for peerId: String) {
        let request = Data("GET / HTTP/1.0\r\nHost: local\r\n\r\n".utf8)
        connection.send(content: request, completion: .contentProcessed { [weak self, weak connection] error in
            Task { @MainActor in
                guard let self, let connection, self.activeConnections[peerId] === connection else { return }
                guard error == nil else {
                    self.finishPoll(connection, for: peerId)
                    return
                }
                self.receiveSnapshot(connection, for: peerId, frame: FleetHTTPFrame(.response))
            }
        })
    }

    private func receiveSnapshot(_ connection: NWConnection, for peerId: String, frame: FleetHTTPFrame) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: frame.remaining) {
            [weak self, weak connection] data, _, eof, error in
            Task { @MainActor in
                guard let self, let connection, self.activeConnections[peerId] === connection else { return }
                guard error == nil else {
                    self.finishPoll(connection, for: peerId)
                    return
                }
                switch frame.append(data ?? Data(), eof: eof) {
                case .more:
                    self.receiveSnapshot(connection, for: peerId, frame: frame)
                case .invalid:
                    self.finishPoll(connection, for: peerId)
                case .complete(let body):
                    self.finishPoll(connection, for: peerId, response: body)
                }
            }
        }
    }

    private func finishPoll(_ connection: NWConnection, for peerId: String, response: Data? = nil) {
        // A queued callback from an earlier tick must leave its replacement alone.
        guard activeConnections[peerId] === connection else { return }
        activeConnections.removeValue(forKey: peerId)
        connection.stateUpdateHandler = nil
        connection.cancel()
        if let response { applyRemoteSnapshot(response, forPeerId: peerId) }
    }

    // MARK: - Helpers

    /// Single source of truth for reading local metrics from AppState.
    /// Previously duplicated in updatePeers (2x) and pollPeers.
    private func syncLocalPeerMetrics(_ peer: inout FleetPeer) {
        guard let state else { return }
        peer.cpuPercent = state.hostState.cpuPercent
        peer.entityCount = state.entitiesState.count
        peer.friction = state.entitiesState.first?.friction.totalScore ?? 0
        peer.unsignedCount = state.entitiesState.filter {
            Self.isUnsigned(classification: $0.signingClassification, isAdhoc: $0.isAdhoc)
        }.count
        peer.lastSeen = .now
    }

    /// A binary is flagged when it is ad-hoc signed or explicitly unsigned.
    /// "unknown" means not-yet-classified (the amortized signing fill hasn't
    /// reached it), so it is deliberately not counted — that keeps the headline
    /// number honest while the engine's cache warms up.
    nonisolated static func isUnsigned(classification: String, isAdhoc: Bool) -> Bool {
        isAdhoc || classification == "unsigned"
    }

    struct RemoteMetrics: Decodable {
        let cpuPercent: Float
        let entityCount: Int
        let friction: Float
        let unsignedCount: Int

        private enum Keys: CodingKey { case host, entities }
        private struct Host: Decodable { let cpuPercent: Float }
        private struct Score: Decodable { let totalScore: Float? }
        private struct Entity: Decodable {
            let friction: Score?
            let signingClassification: String?
            let isAdhoc: Bool?
        }

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Keys.self)
            cpuPercent = try root.decode(Host.self, forKey: .host).cpuPercent
            var entities = try root.nestedUnkeyedContainer(forKey: .entities)
            var firstScore: Float = 0
            var unsigned = 0
            while !entities.isAtEnd {
                let entity = try entities.decode(Entity.self)
                if entities.currentIndex == 1 { firstScore = entity.friction?.totalScore ?? 0 }
                if FleetService.isUnsigned(
                    classification: entity.signingClassification ?? "unknown",
                    isAdhoc: entity.isAdhoc ?? false
                ) { unsigned += 1 }
            }
            entityCount = entities.currentIndex
            friction = firstScore
            unsignedCount = unsigned
        }
    }

    nonisolated static func decodeMetrics(_ data: Data) throws -> RemoteMetrics {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(RemoteMetrics.self, from: data)
    }

    private func applyRemoteSnapshot(_ data: Data, forPeerId peerId: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerId }),
              let metrics = try? Self.decodeMetrics(data) else { return }
        peers[index].cpuPercent = metrics.cpuPercent
        peers[index].entityCount = metrics.entityCount
        peers[index].friction = metrics.friction
        peers[index].unsignedCount = metrics.unsignedCount
        peers[index].lastSeen = .now
    }
}
