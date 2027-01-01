import AppKit
import SwiftUI
import XCTest
@testable import TokenTrackerApp
@testable import TokenTrackerCore

final class RemoteUsagePresentationTests: XCTestCase {
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return result
    }

    // 当地元旦，UTC 仍处于前一天。远端的日期不能先解析为 UTC 再转成本机时区。
    private var now: Date {
        calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 0, minute: 15))!
    }

    private func remote(_ day: String, _ tool: String = "codex", tokens: Int64 = 10,
                        cost: Double? = 1) -> CloudUsageDay {
        CloudUsageDay(day: day, tool: tool, tokens: tokens, cost: cost)
    }

    private func presentation(_ rows: [CloudUsageDay], range: String = "all",
                              tool: String? = nil) -> RemoteUsagePresentation {
        RemoteUsagePresentation(usage: rows, rangeKey: range, tool: tool, now: now, calendar: calendar)
    }

    private func local(_ day: String, _ tool: String = "codex", unpriced: Bool = false) -> UsageStore.DailyRow {
        var stats = UsageStore.ToolStats()
        stats.input = 2
        stats.output = 3
        stats.cacheRead = 5
        stats.cacheWrite = 7
        stats.tokens = 17
        stats.events = 2
        stats.cost = 0.5
        stats.unpriced = unpriced ? 1 : 0
        return UsageStore.DailyRow(tool: tool, day: day, stats: stats)
    }

    func testCrossYearRangeBoundsAndAgentScopeMatchLocalPeriods() {
        let rows = [
            remote("2026-11-30"), remote("2026-12-01"), remote("2026-12-18"),
            remote("2026-12-19"), remote("2026-12-25"), remote("2026-12-26"),
            remote("2026-12-31"), remote("2027-01-01", "claude"), remote("2027-01-02")
        ]
        func days(_ key: String, _ tool: String? = nil) -> [String] {
            presentation(rows, range: key, tool: tool).rows.map(\.day)
        }
        XCTAssertEqual(days("day"), ["2027-01-01"])
        XCTAssertEqual(days("day@1"), ["2026-12-31"])
        XCTAssertEqual(days("week"), ["2026-12-26", "2026-12-31", "2027-01-01"])
        XCTAssertEqual(days("week", "codex"), ["2026-12-26", "2026-12-31"])
        XCTAssertEqual(days("prevWeek"), ["2026-12-19", "2026-12-25"])
        XCTAssertEqual(days("week@2"), ["2026-12-18"])
        XCTAssertEqual(days("month"), ["2027-01-01"])
        XCTAssertEqual(days("lastMonth"), Array(rows[1...6].map(\.day)))
        XCTAssertEqual(days("month@2"), ["2026-11-30"])
        XCTAssertEqual(days("all"), rows.map(\.day))
        XCTAssertEqual(days("invalid"), [])
    }

    func testOppositeSidesOfUTCMidnightKeepTheCalendarDayOfTheLoadedQuery() {
        let rows = [remote("2026-12-31"), remote("2027-01-01")]
        let instant = Date(timeIntervalSince1970: 1_798_763_400) // 2027-01-01 00:30 UTC
        var west = calendar
        west.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        let left = UsageDisplayScope(range: "day", tool: nil, search: "", now: instant, calendar: west)
        let right = UsageDisplayScope(range: "day", tool: nil, search: "", now: instant, calendar: calendar)
        XCTAssertEqual(left.summaries(rows).rows, [rows[0]])
        XCTAssertEqual(right.summaries(rows).rows, [rows[1]])
        let afterMidnight = UsageDisplayScope(range: "day", tool: nil, search: "",
                                               now: instant.addingTimeInterval(8 * 3600), calendar: west)
        XCTAssertNotEqual(left, afterMidnight)
        XCTAssertEqual(afterMidnight.summaries(rows).rows, [rows[1]])
        let prior = UsageDisplayScope(range: "day@1", tool: nil, search: "", now: instant, calendar: calendar)
        XCTAssertEqual(prior.summaries(rows).rows, [rows[0]])
    }

    func testHourlyChartNeverAllocatesDailyUsageOrCostToAnHour() {
        for (range, date) in [("day", "2027-01-01"), ("day@1", "2026-12-31")] {
            let cloud = presentation([remote(date)], range: range)
            XCTAssertTrue(cloud.isHourly)
            XCTAssertEqual(cloud.tokens, 10)
            XCTAssertEqual(cloud.combinedCost(local: UsageStore.ToolStats()), 1)
            XCTAssertTrue(cloud.trendPoints(local: []).isEmpty)
            let hourly = local("00:00")
            let points = cloud.trendPoints(local: [hourly])
            let slots = TodayTrendBuilder.daySlots(from: points, now: now, calendar: calendar, completeDay: range != "day")
            XCTAssertEqual(slots.count, 24)
            XCTAssertTrue(slots.allSatisfy { $0.otherDeviceTokens == nil })
            XCTAssertEqual(slots.reduce(0) { $0 + $1.tokens }, 17)
            XCTAssertEqual(slots.compactMap(\.cost).reduce(0, +), 0.5)
            XCTAssertEqual(cloud.combinedCost(local: hourly.stats), 1.5)
        }
    }

    func testTwoInMemoryDatabasesMergeOnlyAtPresentationTime() throws {
        let first = try UsageStore(path: ":memory:")
        let second = try UsageStore(path: ":memory:")
        let ts = Int64(now.timeIntervalSince1970 * 1000)
        try first.putEvent(tool: "codex", srcKey: "local", sessionID: "my-session", ts: ts,
                           input: 25, output: 75, cost: 0.25)
        try second.putEvent(tool: "codex", srcKey: "away", sessionID: "my-session", ts: ts,
                            input: 20, output: 30, cost: 0.75)
        try second.putEvent(tool: "claude", srcKey: "elsewhere", sessionID: "private", ts: ts,
                            cacheRead: 10, cacheWrite: 5)
        let remoteRows = try second.cloudUsageSnapshot()
        let cloud = presentation(remoteRows)
        let localRows = try first.daily()
        let totals = try first.stats(rangeKey: "all").total
        let point = try XCTUnwrap(cloud.trendPoints(local: localRows).first)
        XCTAssertEqual(point.tokens, 165)
        XCTAssertEqual(cloud.combinedTokens(local: totals.tokens), 165)
        XCTAssertEqual(point.localTokens, 100)
        XCTAssertEqual(point.otherDeviceTokens, 65)
        XCTAssertTrue(point.costIncomplete)
        XCTAssertNil(cloud.combinedCost(local: totals))
        XCTAssertEqual(presentation(remoteRows, tool: "codex").combinedCost(local: totals), 1)
        let sessions = try first.sessions(includeMetadata: false)
        let list = SessionListContent(sessions: sessions, cloud: cloud.rows, removedIDs: [], removed: false, order: [])
        XCTAssertEqual(list.local.map(\.sessionID), ["my-session"])
        XCTAssertEqual(list.cloudCount, 2)
        XCTAssertEqual(Set(list.rows.map(\.id)).count, 3)
        XCTAssertFalse(list.rows.contains { $0.id.contains("private") })
        XCTAssertEqual(try first.daily(), localRows)
        XCTAssertEqual(try first.sessions(includeMetadata: false), sessions)
        XCTAssertEqual(try first.cloudUsageSnapshot().map(\.tokens), [100])
    }

    func testCombinedTotalRetainsExactValueAboveSignedRange() {
        let cloud = presentation([remote("2027-01-01")])
        let total = cloud.combinedTokens(local: Int64.max)
        XCTAssertEqual(total, UInt64(Int64.max) + 10)
        XCTAssertFalse(TrendScale.compactTokens(Double(total), yi: true).isEmpty)
        XCTAssertEqual(TrendScale.compactTokens(12_345, yi: false), UIFormat.compact(12_345, yi: false))
    }

    func testRepeatedPullExcludesThisMacAndGroupsOtherDevicesBeforeBuildingRows() throws {
        let day = "2027-01-01"
        func record(_ deviceID: String, _ rows: [CloudUsageDay]) -> CloudSyncRemoteRecord {
            let snapshot = CloudSyncSnapshot(deviceID: deviceID, updatedAtMs: 1, settings: .init(), usage: rows)
            return CloudSyncRemoteRecord(deviceID: deviceID, updatedAt: "2027-01-01T00:15:00.000Z", snapshot: snapshot)
        }
        let thisMac = record("local", [remote(day, tokens: 17, cost: 0.5)])
        let notebook = record("notebook", [remote(day, tokens: 12), remote(day, "claude", tokens: 9)])
        let workstation = record("workstation", [remote(day, tokens: 8, cost: nil)])
        let localDay = local(day)
        func project(_ others: [CloudSyncRemoteRecord]) throws -> RemoteUsagePresentation {
            let plan = try CloudSyncPlan(local: thisMac.snapshot, records: [thisMac] + others,
                                         newLogin: false, range: day...day)
            XCTAssertNil(plan.upload)
            let projected = presentation(plan.otherDevices, range: "month")
            XCTAssertEqual(projected.tokens, plan.remoteTokens)
            return projected
        }
        for records in [[notebook, workstation], [workstation, notebook]] {
            let cloud = try project(records)
            XCTAssertEqual(cloud.combinedTokens(local: localDay.stats.tokens), 46)
            XCTAssertNil(cloud.combinedCost(local: localDay.stats))
            let point = try XCTUnwrap(cloud.trendPoints(local: [localDay]).first)
            XCTAssertEqual(point.otherDeviceTokens, 29)
            XCTAssertEqual(point.tokens, 46)
            XCTAssertEqual(point.cost, 2.5, "Each device contributes its known price once")
            XCTAssertTrue(point.costIncomplete)
            let list = SessionListContent(sessions: [], cloud: cloud.rows, removedIDs: [], removed: false, order: [])
            XCTAssertEqual(list.cloudCount, 2)
            XCTAssertEqual(list.rows.map(\.id), ["cloud:2027-01-01|claude", "cloud:2027-01-01|codex"])
            XCTAssertEqual(list.rows.map(\.tokens), [9, 20])
            XCTAssertEqual(list.rows.map(\.sortCost), [1, -1])
        }
        // 后续成功拉取只有一台其他设备时，之前的设备不应继续占据任何行。
        let latest = try project([workstation])
        XCTAssertEqual(latest.combinedTokens(local: localDay.stats.tokens), 25)
        XCTAssertEqual(latest.rows.map(\.tool), ["codex"])
        XCTAssertTrue(try project([]).rows.isEmpty)
    }

    func testMergedTrendCombinesToolsAndKeepsRemoteUsageOutOfLocalCategories() throws {
        let rows = [remote("2026-12-31"), remote("2027-01-01"), remote("2027-01-01", "claude", tokens: 20)]
        let cloud = presentation(rows, range: "week")
        let points = cloud.trendPoints(local: [local("2027-01-01"), local("2027-01-01", "pi")])
        let slots = PeriodTrendBuilder.calendarDaySlots(from: points, rangeKey: "week", now: now, calendar: calendar)
        XCTAssertEqual(slots.count, 7)
        XCTAssertEqual(slots.first?.day, "2026-12-26")
        XCTAssertEqual(cloud.tokens, 40)
        let other = try XCTUnwrap(points.first)
        XCTAssertEqual(other.id, "2026-12-31")
        XCTAssertEqual(other.tokens, 10)
        XCTAssertEqual(other.localTokens, 0)
        XCTAssertFalse(other.showsLocalBreakdown)
        let combined = try XCTUnwrap(slots.last)
        XCTAssertEqual(combined.otherDeviceTokens, 30)
        XCTAssertTrue(combined.showsLocalBreakdown)
        XCTAssertEqual([combined.input, combined.output, combined.cacheRead, combined.cacheWrite], [4, 6, 10, 14])
        XCTAssertEqual(combined.tokens, 64)
        XCTAssertEqual(combined.cost, 3)
        XCTAssertFalse(combined.costIncomplete)
        XCTAssertEqual(slots.reduce(0) { $0 + $1.tokens }, 74)
    }

    func testRemoteOnlyWeekMonthAndAllAreActiveEvenWithOneDay() {
        for range in ["week", "month", "all"] {
            let cloud = presentation([remote("2027-01-01")], range: range)
            let points = cloud.trendPoints(local: [])
            let slots = PeriodTrendBuilder.calendarDaySlots(from: points, rangeKey: range, now: now, calendar: calendar)
            XCTAssertTrue(PeriodTrendBuilder.hasActiveData(in: slots))
            XCTAssertEqual(PeriodTrendBuilder.singleActivePoint(in: slots)?.otherDeviceTokens, 10)
            XCTAssertEqual(slots.count, range == "week" ? 7 : 1)
        }
    }

    func testSyncedTrendRetainsKnownCostsWhenOneToolIsUnpriced() {
        let cloud = presentation([
            remote("2026-12-29", cost: 2),
            remote("2026-12-30", cost: 4), remote("2026-12-30", "claude", cost: nil),
            remote("2026-12-31", cost: 0), remote("2026-12-31", "claude", cost: nil),
            remote("2027-01-01", cost: 1)
        ])
        let points = cloud.trendPoints(local: [])
        let series = TrendCostSeries(points: points, fixedDay: false)
        XCTAssertEqual(series.lines.map(\.cost), [2, 4, 0, 1])
        XCTAssertEqual(TrendCostSeries.legendTitle(for: points), L10n.text("已计价小计"))
        XCTAssertEqual(series.maximum, 4)
        XCTAssertEqual(Set(series.lines.map(\.group)).count, 1)
        XCTAssertNil(cloud.combinedCost(local: .init()))
    }

    func testOnlyEntirelyUnknownCostsBreakThePricedSubtotalLine() throws {
        let cloud = presentation([
            remote("2026-12-26"), remote("2026-12-27", cost: nil),
            remote("2026-12-28", cost: nil), remote("2026-12-29", cost: nil),
            remote("2026-12-30"), remote("2026-12-31"), remote("2027-01-01", cost: nil)
        ])
        let entries = [local("2026-12-27"), local("2026-12-31", unpriced: true)]
        XCTAssertNil(cloud.combinedCost(local: entries[0].stats))
        let known = presentation([remote("2026-12-29", cost: 0)])
        XCTAssertNil(known.combinedCost(local: entries[1].stats))
        XCTAssertEqual(known.combinedCost(local: UsageStore.ToolStats()), 0)
        let points = cloud.trendPoints(local: entries)
        let costs = TrendCostSeries(points: points, fixedDay: false)
        XCTAssertEqual(costs.lines.map(\.id), ["2026-12-26", "2026-12-27", "2026-12-30", "2026-12-31"])
        XCTAssertEqual(costs.lines.map(\.cost), [1, 0.5, 1, 1.5])
        XCTAssertEqual(costs.dots.map(\.group), [0, 0, 1, 1])
        XCTAssertEqual(costs.maximum, 1.5)
        XCTAssertEqual(try XCTUnwrap(points.first { $0.id == "2026-12-27" }).tokens, 27)
        XCTAssertEqual(points.filter(\.costIncomplete).count, 5)
        XCTAssertEqual(points.count, 7)
    }

    func testDenseSyncedHistoryConnectsOnlyKnownSubtotalsAndKeepsIslands() {
        let rows = (0..<166).flatMap { i -> [CloudUsageDay] in
            let date = calendar.date(byAdding: .day, value: i - 165, to: now)!
            let day = String(CachedFormatters.shared.sessionDateTime(date: date, timeZone: calendar.timeZone).prefix(10))
            return [remote(day, cost: i == 80 || i == 82 ? nil : Double(i)),
                    remote(day, "claude", cost: i.isMultiple(of: 2) ? nil : 0.5)]
        }
        let points = presentation(rows).trendPoints(local: [])
        let series = TrendCostSeries(points: points, fixedDay: false)
        XCTAssertEqual(series.lines.count, 163)
        XCTAssertEqual(series.lines.first?.cost, 0)
        XCTAssertEqual(series.dots.map(\.cost), [81.5])
        XCTAssertEqual(series.maximum, 165.5)
        XCTAssertEqual(Set(series.lines.map(\.group)).count, 2)
    }

    func testUnknownLocalPriceIsNotAZeroAndGenuineZeroIsStillVisible() throws {
        var missing = local("2026-12-30")
        missing.stats.unpriced = missing.stats.events
        missing.stats.cost = 0
        var partialZero = local("2026-12-31", unpriced: true)
        partialZero.stats.cost = 0
        let cloud = presentation([remote("2027-01-01", cost: nil)])
        let points = cloud.trendPoints(local: [missing, partialZero])
        let costs = TrendCostSeries(points: points, fixedDay: false)
        XCTAssertTrue(costs.lines.isEmpty)
        XCTAssertEqual(costs.dots.map(\.cost), [0])
        XCTAssertEqual(costs.dots.first?.id, partialZero.day)
        XCTAssertTrue(costs.hasSamples)
        XCTAssertTrue(points.allSatisfy(\.costIncomplete))
        XCTAssertNil(TrendCostSeries.legendTitle(for: [points[0], points[2]]))
        XCTAssertNil(presentation([]).combinedCost(local: partialZero.stats))
        XCTAssertEqual(TrendCostSeries.legendTitle(for: presentation([remote("2027-01-01", cost: 0)]).trendPoints(local: [])),
                       L10n.text("成本"))
        XCTAssertFalse(points[0].accessibilitySummary(isHourly: false).contains("$"))
        XCTAssertTrue(points[1].accessibilitySummary(isHourly: false).contains("$0.00"))
        XCTAssertFalse(points[2].accessibilitySummary(isHourly: false).contains("$"))
    }

    func testAccessibilityUsesOriginalBucketAmountsInsteadOfScaledChartValues() {
        let old = L10n.language
        defer { L10n.setLanguage(old) }
        var point = TrendPoint(id: "2026-12-26", day: "2026-12-26", input: 46_700, output: 0,
                               cacheRead: 0, cacheWrite: 0, cost: 1.60, otherDeviceTokens: 46_700)
        L10n.setLanguage("zh-Hans")
        XCTAssertEqual(point.accessibilitySummary(isHourly: false),
                       "2026-12-26 · 93,400 Token · 成本 $1.60 · 其他设备 46,700 Token · 占比 50.0%")
        L10n.setLanguage("en")
        XCTAssertEqual(point.accessibilitySummary(isHourly: false),
                       "2026-12-26 · 93,400 tokens · Cost $1.60 · Other devices 46,700 tokens · 50.0% share")
        point.costIncomplete = true
        let unpriced = point.accessibilitySummary(isHourly: false)
        XCTAssertTrue(unpriced.localizedCaseInsensitiveContains("unpriced"))
        XCTAssertTrue(unpriced.contains("Priced subtotal $1.60"))
        point.costIncomplete = false
        point.cost = 1000.50
        point.otherDeviceTokens = 1
        let priced = point.accessibilitySummary(isHourly: false)
        XCTAssertTrue(priced.contains("$1000.50"))
        XCTAssertTrue(priced.contains("<0.1% share"))
    }

    func testHourlyAccessibilityDoesNotInventFeesForUpcomingOrEmptySlots() {
        let old = L10n.language
        defer { L10n.setLanguage(old) }
        L10n.setLanguage("zh-Hans")
        var point = TrendPoint(id: "23:00", day: "23:00", input: 17, output: 5,
                               cacheRead: 0, cacheWrite: 0, cost: 0.000015)
        XCTAssertEqual(point.accessibilitySummary(isHourly: true), "23:00–00:00 · 22 Token · 成本 $0.000015")
        point.cost = 0
        XCTAssertTrue(point.accessibilitySummary(isHourly: true).contains("成本 $0.00"))
        point.input = 0
        point.output = 0
        XCTAssertEqual(point.accessibilitySummary(isHourly: true), "23:00–00:00 · 0 Token · 无已记录用量")
        point.isFuture = true
        XCTAssertEqual(point.accessibilitySummary(isHourly: true), "23:00–00:00 · 未到")
    }

    func testRemoteSearchOnlyMatchesVisibleScopeAndLocalizableLabels() {
        let old = L10n.language
        defer { L10n.setLanguage(old) }
        let rows = [remote("2026-12-31"), remote("2027-01-01", "claude"), remote("2026-11-30")]
        let cloud = presentation(rows, range: "week")
        XCTAssertEqual(cloud.matching("  CoDeX "), [rows[0]])
        XCTAssertEqual(cloud.matching("01-01"), [rows[1]])
        XCTAssertEqual(cloud.matching("2026-11"), [])
        XCTAssertEqual(cloud.matching(" \n "), Array(rows.prefix(2)))
        XCTAssertEqual(cloud.matching("private-workspace"), [])
        L10n.setLanguage("zh-Hans")
        XCTAssertEqual(cloud.matching("云端摘要"), Array(rows.prefix(2)))
        L10n.setLanguage("en")
        XCTAssertEqual(cloud.matching("cloud"), Array(rows.prefix(2)))
        XCTAssertEqual(cloud.matching("OTHER DEVICES"), Array(rows.prefix(2)))
        XCTAssertEqual(SessionListRow.remote(remote("2027-01-01", cost: nil)).costLabel, L10n.text("未计价"))
    }

    func testSummaryRowsSortWithRealSessionsButStayOutOfLocalActionsAndTrash() throws {
        let stats = local("2027-01-01").stats
        func session(_ id: String, _ ts: Int64, day: String = "2027-01-01") -> UsageStore.SessionRow {
            UsageStore.SessionRow(tool: "codex", sessionID: id, project: "project", lastSeen: day + " 00:10",
                                  ts: ts, model: "test", stats: stats)
        }
        let sessions = [session("early", 1), session("late", 2), session("deleted", 3)]
        let cloud = [remote("2026-12-31"), remote("2027-01-01", cost: nil)]
        func content(_ removed: Bool, order: KeyPathComparator<SessionListRow>) -> SessionListContent {
            SessionListContent(sessions: sessions, cloud: cloud, removedIDs: ["codex|deleted"], removed: removed,
                               order: [order], today: "2027-01-01")
        }
        let time = KeyPathComparator(\SessionListRow.sortTime, order: .reverse)
        let list = content(false, order: time)
        XCTAssertEqual(list.rows.map(\.id), ["cloud:2027-01-01|codex", "codex|late", "codex|early", "cloud:2026-12-31|codex"])
        XCTAssertEqual(list.local.map(\.id), ["codex|late", "codex|early"])
        XCTAssertEqual(list.cloudCount, 2)
        let summary = try XCTUnwrap(list.rows.first)
        XCTAssertEqual(list.summarySelection(summary.id), summary.id)
        XCTAssertNil(list.summarySelection("codex|early"))
        XCTAssertNil(list.summarySelection("cloud:2026-01-01|codex"))
        let signedOut = SessionListContent(sessions: sessions, cloud: [], removedIDs: [], removed: false, order: [])
        XCTAssertNil(signedOut.summarySelection(summary.id))
        XCTAssertNil(summary.localSession)
        XCTAssertNil(summary.sortTime.timestamp)
        XCTAssertEqual(summary.sortCost, -1)
        XCTAssertEqual(summary.sortSpeed, -1)
        XCTAssertEqual(summary.sortTtft, -1)
        XCTAssertEqual(summary.activityExact, -1)
        let byCost = content(false, order: KeyPathComparator(\.sortCost, order: .reverse))
        XCTAssertEqual(byCost.rows.first?.id, "cloud:2026-12-31|codex")
        XCTAssertEqual(byCost.rows.last?.id, "cloud:2027-01-01|codex")
        let trash = content(true, order: time)
        XCTAssertEqual(trash.rows.map(\.id), ["codex|deleted"])
        XCTAssertEqual(trash.cloudCount, 0)
    }

    @MainActor
    func testRemoteOnlyAndMixedChartsHaveFiniteSize() async {
        let rows = [remote("2027-01-01"), remote("2027-01-01", "claude", cost: nil)]
        let cloud = presentation(rows)
        let dayView = NSHostingView(rootView: RemoteDayBreakdown(rows: rows, yi: true).frame(width: 480))
        let charts = [[], [local("2026-12-30"), local("2027-01-01")]].map { localRows in
            let points = cloud.trendPoints(local: localRows)
            return NSHostingView(rootView: TrendChart(points: points, isHourly: false, yi: true).frame(width: 480))
        }
        for size in [dayView.fittingSize] + charts.map(\.fittingSize) {
            XCTAssertTrue(size.width.isFinite && size.height.isFinite)
            XCTAssertGreaterThan(size.width, 0)
            XCTAssertGreaterThan(size.height, 0)
        }
    }
}
