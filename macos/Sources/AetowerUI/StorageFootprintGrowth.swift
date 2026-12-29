/// The two growth readouts on a repository card share one signed byte label.
struct StorageFootprintGrowth {
    let delta: Int64?
    let label: String
    let compactValue: String
    let window: String

    static func index(_ sizes: some Sequence<(String, UInt64)>) -> [String: UInt64] {
        // The dashboard historically used the first matching row for each root.
        Dictionary(sizes, uniquingKeysWith: { first, _ in first })
    }

    init(delta: Int64?, hasPreviousReport: Bool, fallbackWindow: String, format: (Int64) -> String) {
        self.delta = delta
        guard let delta else {
            label = "baseline pending"
            compactValue = "Pending"
            window = fallbackWindow
            return
        }
        compactValue = format(delta)
        label = delta == 0 ? "no growth since last scan" : "\(compactValue) since last scan"
        window = hasPreviousReport ? "since previous scan" : "since saved baseline"
    }
}
