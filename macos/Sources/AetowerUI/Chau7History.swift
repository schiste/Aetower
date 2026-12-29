/// Both menus consume the same ascending history. Sequence numbers keep rows
/// distinct when more than one sample has the same millisecond timestamp.
struct Chau7History {
    struct Choice: Identifiable {
        let id: UInt64
        let millis: UInt64
        let label: String
    }

    private(set) var choices: [Choice] = []
    private(set) var sessionCounts: [Double] = []

    init() {}

    init<Snapshot>(
        _ snapshots: [Snapshot],
        sequence: KeyPath<Snapshot, UInt64>,
        timestamp: KeyPath<Snapshot, UInt64>,
        label: (UInt64) -> String,
        count: (Snapshot) -> Int
    ) {
        choices = snapshots.map { sample in
            let id = sample[keyPath: sequence]
            let millis = sample[keyPath: timestamp]
            return Choice(id: id, millis: millis, label: "\(id) · \(label(millis))")
        }
        sessionCounts = snapshots.suffix(24).map { Double(count($0)) }
    }
}
