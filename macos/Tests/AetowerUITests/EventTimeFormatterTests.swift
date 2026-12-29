import XCTest
@testable import AetowerUI

final class EventTimeFormatterTests: XCTestCase {
    func testRecentEventsUseOneClockAtThresholds() {
        for style in [EventTimeFormatter.OlderStyle.clock, .weekdayAndClock] {
            for (seconds, expected) in [(-1, "just now"), (59, "just now"), (60, "1m ago"),
                                        (3599, "59m ago"), (3600, "1h ago"), (86399, "23h ago")] {
                let now = Date(timeIntervalSince1970: 1 + Double(seconds))
                XCTAssertEqual(EventTimeFormatter.label(1000, now: now, olderStyle: style), expected)
            }
        }
    }

    func testDayOldEventsKeepScreenSpecificFormats() {
        let event = Date(timeIntervalSince1970: 1)
        let now = event.addingTimeInterval(86400)
        let clock = DateFormatter()
        clock.timeStyle = .short
        let weekday = DateFormatter()
        weekday.dateFormat = "EEE h:mm a"
        XCTAssertEqual(EventTimeFormatter.label(1000, now: now, olderStyle: .clock), clock.string(from: event))
        XCTAssertEqual(EventTimeFormatter.label(1000, now: now, olderStyle: .weekdayAndClock), weekday.string(from: event))
    }
}
