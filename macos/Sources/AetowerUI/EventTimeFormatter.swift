import Foundation

enum EventTimeFormatter {
    enum OlderStyle {
        case clock
        case weekdayAndClock
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }()

    private static let weekdayAndClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE h:mm a"
        return formatter
    }()

    static func label(_ millis: UInt64, now: Date = Date(), olderStyle: OlderStyle) -> String {
        let date = Date(timeIntervalSince1970: Double(millis) / 1000)
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 { return "just now" }
        if elapsed < 3600 { return "\(Int(elapsed / 60))m ago" }
        if elapsed < 86400 { return "\(Int(elapsed / 3600))h ago" }
        switch olderStyle {
        case .clock: return clock.string(from: date)
        case .weekdayAndClock: return weekdayAndClock.string(from: date)
        }
    }
}
