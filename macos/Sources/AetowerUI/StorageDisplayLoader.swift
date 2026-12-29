/// Coordinates display reads independently of jobs that write the storage index.
@MainActor
final class StorageDisplayLoader {
    struct Poll: Sendable {
        let roots: [String]
        fileprivate let id: UInt64
    }

    private(set) var current: Task<Void, Never>?
    private(set) var capacity: Task<Void, Never>?
    private(set) var roots: [String] = []
    private var needsInventory = false
    private var pollID: UInt64 = 0
    private var publishedID: UInt64 = 0

    deinit {
        current?.cancel()
        capacity?.cancel()
    }

    func cancel(roots: [String]? = nil) {
        current?.cancel()
        current = nil
        capacity?.cancel()
        capacity = nil
        if let roots { self.roots = roots }
        publishedID = pollID
    }

    func load<Owner: AnyObject & Sendable, Value: Sendable>(
        owner: Owner, roots: [String], inventory: Bool,
        read: @escaping @Sendable () -> Value,
        publish: @escaping @MainActor (Owner, Value, Bool) -> Void
    ) {
        if current != nil, self.roots == roots {
            needsInventory = needsInventory || inventory
            return
        }
        cancel(roots: roots)
        needsInventory = inventory
        current = Self.start(owner: owner, read: read) { [weak self] owner, value in
            guard let self else { return }
            self.current = nil
            self.publishedID = self.pollID
            publish(owner, value, self.needsInventory)
        }
    }

    func adoptCacheRoots(_ roots: [String]) {
        self.roots = roots
    }

    func beginPoll() -> Poll {
        pollID &+= 1
        return Poll(roots: roots, id: pollID)
    }

    func accept(_ poll: Poll) -> Bool {
        guard current == nil, poll.roots == roots, poll.id > publishedID else { return false }
        publishedID = poll.id
        capacity?.cancel()
        capacity = nil
        return true
    }

    func refreshCapacity<Owner: AnyObject & Sendable, Value: Sendable>(
        owner: Owner, read: @escaping @Sendable () -> Value,
        publish: @escaping @MainActor (Owner, Value) -> Void
    ) {
        guard current == nil, capacity == nil else { return }
        capacity = Self.start(owner: owner, read: read) { [weak self] owner, value in
            guard let self else { return }
            self.capacity = nil
            publish(owner, value)
        }
    }

    private static func start<Owner: AnyObject & Sendable, Value: Sendable>(
        owner: Owner, read: @escaping @Sendable () -> Value,
        publish: @escaping @MainActor (Owner, Value) -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak owner] in
            guard !Task.isCancelled else { return }
            let value = read()
            await MainActor.run { [weak owner] in
                guard !Task.isCancelled, let owner else { return }
                publish(owner, value)
            }
        }
    }
}
