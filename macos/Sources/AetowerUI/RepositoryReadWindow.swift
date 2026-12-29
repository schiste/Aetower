/// Metadata only. AppState keeps the observed payloads and in-flight task IDs.
struct RepositoryReadWindow {
    enum Key: Hashable {
        case detail(String)
        case scorecard(String)

        var root: String {
            switch self {
            case let .detail(root), let .scorecard(root): root
            }
        }
    }

    struct DetailID: Equatable {
        let root: String
        let revision: UInt64
    }

    struct Identity: Equatable {
        let fingerprint: String
        let head: String?
        let remote: String?
        let missing: Bool
    }

    private struct Entry {
        let mode: String
        let finished: ContinuousClock.Instant
        let expires: ContinuousClock.Instant
        let success: Bool
    }

    static let capacity = 64
    private var running: [Key: String] = [:]
    private var settled: [Key: Entry] = [:]
    private var nextExpiry: ContinuousClock.Instant?
    private var preferredDetail: Key?

    var roots: Set<String> { Set(running.keys.map(\.root)).union(settled.keys.map(\.root)) }

    func reusable(_ key: Key, mode: String, now: ContinuousClock.Instant = .now) -> Bool {
        if let active = running[key] { return active == mode }
        guard let entry = settled[key] else { return false }
        return entry.mode == mode && entry.success && now < entry.expires
    }

    /// Keep the last selected detail through a bulk Scorecard run, including
    /// when navigation reuses a previous result. Return true for a new read.
    mutating func requestDetail(_ root: String, mode: String, force: Bool) -> Bool {
        let key = Key.detail(root)
        preferredDetail = key
        if !force, reusable(key, mode: mode) { return false }
        begin(key, mode: mode)
        return true
    }

    mutating func begin(_ key: Key, mode: String) {
        running[key] = mode
        settled[key] = nil
    }

    mutating func finish(
        _ key: Key, success: Bool, now: ContinuousClock.Instant = .now
    ) -> Set<Key> {
        guard let mode = running.removeValue(forKey: key) else { return [] }
        if !success, preferredDetail == key { preferredDetail = nil }
        let seconds = switch key {
        case .detail: 300
        case .scorecard: 3_600
        }
        let expires = now.advanced(by: .seconds(success ? seconds : 60))
        settled[key] = Entry(mode: mode, finished: now, expires: expires, success: success)
        nextExpiry = min(nextExpiry ?? expires, expires)
        // Active requests are never evicted to meet a settled-result budget.
        if settled.count > Self.capacity,
           let oldest = settled.filter({ $0.key != key && $0.key != preferredDetail })
            .min(by: { $0.value.finished < $1.value.finished }) {
            settled[oldest.key] = nil
            return [oldest.key]
        }
        return []
    }

    mutating func expired(now: ContinuousClock.Instant = .now) -> Set<Key> {
        guard let deadline = nextExpiry, now >= deadline else { return [] }
        let keys = Set(settled.compactMap { $0.value.expires <= now ? $0.key : nil })
        for key in keys { discard(key) }
        nextExpiry = settled.values.map(\.expires).min()
        return keys
    }

    func rootsAffected(by moved: Set<String>) -> Set<String> {
        roots.filter { root in
            moved.contains { path in
                root == path || root == "/" || path == "/"
                    || root.hasPrefix(path + "/") || path.hasPrefix(root + "/")
            }
        }
    }

    @discardableResult
    mutating func cancelPending() -> Set<Key> {
        let keys = Set(running.keys)
        for key in keys { discard(key) }
        return keys
    }

    mutating func invalidate(roots: Set<String>, allDetails: Bool) -> Set<Key> {
        let keys = Set(running.keys).union(settled.keys).filter { key in
            if allDetails, case .detail = key { return true }
            return roots.contains(key.root)
        }
        for key in keys { discard(key) }
        return keys
    }

    private mutating func discard(_ key: Key) {
        running[key] = nil
        settled[key] = nil
        if preferredDetail == key { preferredDetail = nil }
    }
}
