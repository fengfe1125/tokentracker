import XCTest
@testable import TokenTrackerApp

final class MenuBarTodayHeatStripTests: XCTestCase {
    func testSummaryEmptySingleAndMultiHour() {
        let empty = TodayHeatStripModel.summary(hours: [])
        XCTAssertEqual(empty.maxVal, 0)
        XCTAssertNil(empty.peakHour)
        XCTAssertEqual(empty.activeCount, 0)

        var single = Array(repeating: 0.0, count: 24)
        single[15] = 2_459_000
        let singleSummary = TodayHeatStripModel.summary(hours: single)
        XCTAssertEqual(singleSummary.maxVal, 2_459_000)
        XCTAssertEqual(singleSummary.peakHour, 15)
        XCTAssertEqual(singleSummary.activeCount, 1)

        var multi = Array(repeating: 0.0, count: 24)
        multi[9] = 1_280_000
        multi[14] = 3_120_000
        multi[15] = 3_120_000
        let multiSummary = TodayHeatStripModel.summary(hours: multi)
        XCTAssertEqual(multiSummary.maxVal, 3_120_000)
        XCTAssertEqual(multiSummary.peakHour, 14)
        XCTAssertEqual(multiSummary.activeCount, 3)
    }

    func testNormalizedHoursClampsNegativeAndPadsTo24() {
        let normalized = TodayHeatStripModel.normalizedHours([-10, 500, .nan, .infinity])
        XCTAssertEqual(normalized.count, 24)
        XCTAssertEqual(normalized[0], 0)
        XCTAssertEqual(normalized[1], 500)
        XCTAssertEqual(normalized[2], 0)
        XCTAssertEqual(normalized[3], 0)
        XCTAssertEqual(normalized[23], 0)
    }

    func testIntensityLevelsCoverZeroAndFourTiers() {
        XCTAssertEqual(TodayHeatStripModel.intensityLevel(value: 0, maxValue: 100), 0)
        XCTAssertEqual(TodayHeatStripModel.intensityLevel(value: 10, maxValue: 0), 0)
        XCTAssertEqual(TodayHeatStripModel.intensityLevel(value: 10, maxValue: 100), 1)
        XCTAssertEqual(TodayHeatStripModel.intensityLevel(value: 25, maxValue: 100), 2)
        XCTAssertEqual(TodayHeatStripModel.intensityLevel(value: 50, maxValue: 100), 3)
        XCTAssertEqual(TodayHeatStripModel.intensityLevel(value: 72, maxValue: 100), 4)
        XCTAssertEqual(TodayHeatStripModel.intensityLevel(value: 100, maxValue: 100), 4)
    }

    func testToolSharesSortAndSumTo100() {
        XCTAssertTrue(TodayHeatStripModel.toolShares(from: [:]).isEmpty)
        XCTAssertTrue(TodayHeatStripModel.toolShares(from: ["codex": 0]).isEmpty)

        let single = TodayHeatStripModel.toolShares(from: ["antigravity": 2_459_000])
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single[0].id, "antigravity")
        XCTAssertEqual(single[0].name, "Antigravity")
        XCTAssertEqual(single[0].percent, 100)

        let multi = TodayHeatStripModel.toolShares(from: [
            "claude": 150,
            "antigravity": 540,
            "codex": 310,
            "kimi": 0,
        ])
        XCTAssertEqual(multi.map(\.id), ["antigravity", "codex", "claude"])
        XCTAssertEqual(multi.map(\.percent), [54, 31, 15])
        XCTAssertEqual(multi.reduce(0) { $0 + $1.percent }, 100)
    }

    func testHoveredHourIndexBoundaryClamping() {
        XCTAssertEqual(TodayHeatStripModel.hoveredHourIndex(x: 10, width: 0), 0)
        XCTAssertEqual(TodayHeatStripModel.hoveredHourIndex(x: -5, width: 240), 0)
        XCTAssertEqual(TodayHeatStripModel.hoveredHourIndex(x: 0, width: 240), 0)
        XCTAssertEqual(TodayHeatStripModel.hoveredHourIndex(x: 155, width: 240), 15)
        XCTAssertEqual(TodayHeatStripModel.hoveredHourIndex(x: 240, width: 240), 23)
        XCTAssertEqual(TodayHeatStripModel.hoveredHourIndex(x: 300, width: 240), 23)
    }

    func testHoverReadoutZhAndEn() {
        let previous = L10n.language
        defer { L10n.setLanguage(previous) }

        L10n.setLanguage("zh-Hans")
        let activeZh = TodayHeatStripModel.hoverReadout(hour: 15, value: 2_459_000, currentHour: 16, yi: true)
        XCTAssertEqual(activeZh.range, "15:00–16:00")
        XCTAssertEqual(activeZh.detail, "245.9万 Token")
        XCTAssertTrue(activeZh.isActive)

        let zeroZh = TodayHeatStripModel.hoverReadout(hour: 10, value: 0, currentHour: 16, yi: true)
        XCTAssertEqual(zeroZh.range, "10:00–11:00")
        XCTAssertEqual(zeroZh.detail, "无用量")
        XCTAssertFalse(zeroZh.isActive)

        let futureZh = TodayHeatStripModel.hoverReadout(hour: 23, value: 0, currentHour: 16, yi: true)
        XCTAssertEqual(futureZh.range, "23:00–24:00")
        XCTAssertEqual(futureZh.detail, "未到")
        XCTAssertFalse(futureZh.isActive)

        L10n.setLanguage("en")
        let activeEn = TodayHeatStripModel.hoverReadout(hour: 15, value: 2_459_000, currentHour: 16, yi: true)
        XCTAssertEqual(activeEn.range, "15:00–16:00")
        XCTAssertEqual(activeEn.detail, "2.46M tokens")
        XCTAssertTrue(activeEn.isActive)

        let zeroEn = TodayHeatStripModel.hoverReadout(hour: 10, value: 0, currentHour: 16, yi: true)
        XCTAssertEqual(zeroEn.detail, "No usage")
        XCTAssertFalse(zeroEn.isActive)

        let futureEn = TodayHeatStripModel.hoverReadout(hour: 23, value: 0, currentHour: 16, yi: true)
        XCTAssertEqual(futureEn.detail, "Upcoming")
        XCTAssertFalse(futureEn.isActive)
    }
}
