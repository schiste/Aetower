import SwiftUI
import XCTest
@testable import AetowerUI

final class MonitorPresentationTests: XCTestCase {
    func testOverviewUsesTwoThreeRowColumnsBesideFriction() {
        let metrics: [MonitorMetricCardFocus] = [.cpu, .memory, .disk, .network, .wakeups, .gpu]
        let columns = MonitorChartLayout.columns(metrics).map { Array($0) }
        XCTAssertEqual(columns, [[.cpu, .memory, .disk], [.network, .wakeups, .gpu]])
        XCTAssertEqual(MonitorChartLayout.columns(Array(metrics.prefix(4))).last?.count, 1)
        XCTAssertEqual(MonitorChartLayout.height, 3 * MonitorChartLayout.rowHeight + 2 * AetowerDesign.Spacing.xs)
    }

    func testOnlyStressedMetricsAreBold() {
        XCTAssertEqual(TrendMetricValueAppearance.neutral.weight, .regular)
        XCTAssertEqual(TrendMetricValueAppearance.ok.weight, .regular)
        XCTAssertEqual(TrendMetricValueAppearance.warning.weight, .bold)
        XCTAssertEqual(TrendMetricValueAppearance.danger.weight, .bold)
    }

    func testScrubbingTracksActualWidthAndNearestSample() {
        for width: CGFloat in [96, 160, 912] {
            XCTAssertEqual(MetricCursor.index(x: -1, width: width, count: 5), 0)
            XCTAssertEqual(MetricCursor.index(x: width * 0.49, width: width, count: 5), 2)
            XCTAssertEqual(MetricCursor.index(x: width + 1, width: width, count: 5), 4)
            XCTAssertEqual(MetricCursor.index(x: width, width: width, count: 1), 0)
        }
    }

    func testUnavailableGraphGeometry() {
        XCTAssertNil(MetricCursor.index(x: 0, width: 0, count: 2))
        XCTAssertNil(MetricCursor.index(x: .nan, width: 150, count: 4))
        XCTAssertNil(MetricCursor.index(x: 2, width: 150, count: 0))
    }

    func testKeyboardFollowsIdentityAfterSortAndRemoval() {
        let ids = ["c", "a", "b"]
        XCTAssertEqual(MonitorCursor.destination(ids: ids, selected: nil, step: 1), 0)
        XCTAssertEqual(MonitorCursor.destination(ids: ids, selected: "a", step: 1), 2)
        XCTAssertEqual(MonitorCursor.destination(ids: ids, selected: "b", step: 1), 2)
        XCTAssertEqual(MonitorCursor.destination(ids: ids, selected: "c", step: -1), 0)
        XCTAssertEqual(MonitorCursor.destination(ids: ids, selected: "removed", step: -1), 0)
        XCTAssertNil(MonitorCursor.destination(ids: [], selected: nil, step: 1))
    }
}
