import AppKit
import SwiftUI
import XCTest
@testable import TokenTrackerApp
@testable import TokenTrackerCore

@MainActor
final class ScrollPerformanceTests: XCTestCase {
    override func tearDown() async throws {
        await MainActor.run { ScrollActivity.shared.setScrollingForTesting(nil) }
        try await super.tearDown()
    }

    func testGridMeasuresEachItemOnceAndKeepsIncompleteRowsAligned() {
        let layout = AdaptiveLayout(.grid(minColumnWidth: 180, maxColumns: 3, spacing: 10))
        let heights: [CGFloat] = [10, 45, 32, 58, 17]
        var measured: [Int] = []
        let result = layout.measure(width: 620, count: heights.count) { index, width in
            measured.append(index)
            return CGSize(width: width, height: heights[index])
        }
        XCTAssertEqual(measured, Array(heights.indices))
        XCTAssertEqual(result.size, CGSize(width: 620, height: 113))
        XCTAssertEqual(result.frames[0], CGRect(x: 0, y: 0, width: 200, height: 45))
        XCTAssertEqual(result.frames[4], CGRect(x: 210, y: 55, width: 200, height: 58))
    }

    func testSplitCentersDonutAndDropsDividerBelowThreshold() {
        let donut = AdaptiveLayout(.fixedLeading(leadingWidth: 162, minTrailingWidth: 180, spacing: 18,
                                               verticalSpacing: 14, horizontalAlignment: .center, stackCenterLeading: true))
        let size: (Int, CGFloat) -> CGSize = { index, width in CGSize(width: width, height: index == 0 ? 160 : 80) }
        let stacked = donut.measure(width: 320, count: 2, size: size)
        XCTAssertEqual(stacked.frames[0].minX, 79)
        XCTAssertEqual(stacked.frames[1].minY, 174)
        XCTAssertEqual(donut.measure(width: 360, count: 2, size: size).frames[1].minY, 40)
        let pair = AdaptiveLayout(.divided(minFirstWidth: 260, minSecondWidth: 320, horizontalSpacing: 20, verticalSpacing: 14))
        XCTAssertEqual(pair.measure(width: 620, count: 3, size: size).frames[1], .zero)
        XCTAssertEqual(pair.measure(width: 621, count: 3, size: size).frames[1].width, 1)
    }

    func testGridInvalidatesMeasuredHeightAfterContentAndWidthChanges() {
        func view(width: CGFloat, height: CGFloat) -> some View {
            AdaptiveLayout(.tiles(maxColumns: 2, fallbackColumns: 1, minColumnWidth: 150, spacing: 12)) {
                Color.red.frame(height: height)
                Color.blue.frame(height: 40)
            }.frame(width: width)
        }
        let host = NSHostingView(rootView: view(width: 400, height: 100))
        XCTAssertEqual(host.fittingSize.height, 100, accuracy: 1)
        host.rootView = view(width: 400, height: 166)
        XCTAssertEqual(host.fittingSize.height, 166, accuracy: 1)
        host.rootView = view(width: 280, height: 166)
        XCTAssertEqual(host.fittingSize.height, 218, accuracy: 1)
    }

    func testScrollActivityClearsRegisteredHoversOnScrollStart() {
        let activity = ScrollActivity.shared
        activity.setScrollingForTesting(false)
        XCTAssertFalse(activity.isScrolling)

        var clearedCount = 0
        let box = HoverTokenBox()
        box.setActive(true) { clearedCount += 1 }

        activity.setScrollingForTesting(true)
        XCTAssertTrue(activity.isScrolling)
        XCTAssertEqual(clearedCount, 1)

        // 再次保持滚动状态不应重复触发已清理的回调
        activity.setScrollingForTesting(true)
        XCTAssertEqual(clearedCount, 1)

        // 手动反注册后滚动不应再触发
        activity.setScrollingForTesting(false)
        box.setActive(true) { clearedCount += 1 }
        box.unregister()
        activity.setScrollingForTesting(true)
        XCTAssertEqual(clearedCount, 1)
    }

    func testAdaptiveLayoutsSwitchBetweenHorizontalAndVerticalWithFiniteSizes() {
        let splitWide = NSHostingView(rootView: AdaptiveLayout(.fixedTrailing(
            minLeadingWidth: 480, trailingWidth: 300, spacing: 12
        )) {
            Color.red.frame(height: 120)
            Color.blue.frame(height: 80)
        }.frame(width: 900))
        XCTAssertEqual(splitWide.fittingSize.height, 120, accuracy: 1)

        let splitNarrow = NSHostingView(rootView: AdaptiveLayout(.fixedTrailing(
            minLeadingWidth: 480, trailingWidth: 300, spacing: 12
        )) {
            Color.red.frame(height: 120)
            Color.blue.frame(height: 80)
        }.frame(width: 600))
        XCTAssertEqual(splitNarrow.fittingSize.height, 212, accuracy: 1)

        let splitUnbounded = NSHostingView(rootView: AdaptiveLayout(.fixedTrailing(
            minLeadingWidth: 480, trailingWidth: 300, spacing: 12
        )) {
            Color.red.frame(height: 100)
            Color.blue.frame(height: 60)
        })
        XCTAssertTrue(splitUnbounded.fittingSize.width.isFinite)
        XCTAssertTrue(splitUnbounded.fittingSize.height.isFinite)
        XCTAssertEqual(splitUnbounded.fittingSize.height, 100, accuracy: 1)

        let equalWide = NSHostingView(rootView: AdaptiveLayout(.row(
            minColumnWidth: 300, spacing: 16, equalHeight: true
        )) {
            Color.red.frame(height: 140)
            Color.blue.frame(height: 90)
        }.frame(width: 800))
        XCTAssertEqual(equalWide.fittingSize.height, 140, accuracy: 1)

        let equalNarrow = NSHostingView(rootView: AdaptiveLayout(.row(
            minColumnWidth: 300, spacing: 16, equalHeight: true
        )) {
            Color.red.frame(height: 140)
            Color.blue.frame(height: 90)
        }.frame(width: 500))
        XCTAssertEqual(equalNarrow.fittingSize.height, 246, accuracy: 1)

        let tilesWide = NSHostingView(rootView: AdaptiveLayout(.tiles(
            maxColumns: 4, fallbackColumns: 2, minColumnWidth: 118, spacing: 12
        )) {
            Color.red.frame(height: 70)
            Color.green.frame(height: 80)
            Color.blue.frame(height: 65)
            Color.orange.frame(height: 75)
        }.frame(width: 600))
        XCTAssertEqual(tilesWide.fittingSize.height, 80, accuracy: 1)

        let tilesNarrow = NSHostingView(rootView: AdaptiveLayout(.tiles(
            maxColumns: 4, fallbackColumns: 2, minColumnWidth: 118, spacing: 12
        )) {
            Color.red.frame(height: 70)
            Color.green.frame(height: 80)
            Color.blue.frame(height: 65)
            Color.orange.frame(height: 75)
        }.frame(width: 400))
        XCTAssertEqual(tilesNarrow.fittingSize.height, 80 + 12 + 75, accuracy: 1)

        let dividedWide = NSHostingView(rootView: AdaptiveLayout(.divided(
            minFirstWidth: 260, minSecondWidth: 320, horizontalSpacing: 20, verticalSpacing: 14
        )) {
            Color.red.frame(height: 100)
            Divider().frame(height: 112)
            Color.blue.frame(height: 90)
        }.frame(width: 760))
        XCTAssertEqual(dividedWide.fittingSize.height, 112, accuracy: 1)

        let dividedNarrow = NSHostingView(rootView: AdaptiveLayout(.divided(
            minFirstWidth: 260, minSecondWidth: 320, horizontalSpacing: 20, verticalSpacing: 14
        )) {
            Color.red.frame(height: 100)
            Divider().frame(height: 112)
            Color.blue.frame(height: 90)
        }.frame(width: 500))
        XCTAssertEqual(dividedNarrow.fittingSize.height, 204, accuracy: 1)
    }

    func testMeterBarAndSegmentedBarHaveFiniteDimensions() {
        for fraction in [-0.2, 0.0, 0.001, 0.5, 1.0, 1.5] {
            let host = NSHostingView(rootView: MeterBar(fraction: fraction, tint: .blue, height: 4).frame(width: 200))
            XCTAssertEqual(host.fittingSize.height, 4, accuracy: 0.5)
        }
        let segHost = NSHostingView(rootView: SegmentedBar(segments: [
            SegmentedBarSegment(value: 70, color: .indigo),
            SegmentedBarSegment(value: 20, color: .blue),
            SegmentedBarSegment(value: 10, color: .green),
        ], height: 10).frame(width: 240))
        XCTAssertEqual(segHost.fittingSize.height, 10, accuracy: 0.5)
    }

    func testCachedFormattersRespectDayAndTimezoneBoundaries() {
        var cal = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        let tokyo = TimeZone(secondsFromGMT: 9 * 3600)!
        cal.timeZone = utc

        let lateUTC = cal.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 20, minute: 0))!
        XCTAssertEqual(CachedFormatters.shared.todayString(now: lateUTC, calendar: cal), "2026-11-22")

        var tokyoCal = Calendar(identifier: .gregorian)
        tokyoCal.timeZone = tokyo
        // 20:00 UTC is already 05:00 the next day in Tokyo
        XCTAssertEqual(CachedFormatters.shared.todayString(now: lateUTC, calendar: tokyoCal), "2026-11-23")

        let ms = Int64(lateUTC.timeIntervalSince1970 * 1000)
        XCTAssertEqual(UIFormat.sessionDateTime(ms: ms, timeZone: utc), "2026-11-22 20:00")
        XCTAssertEqual(UIFormat.sessionDateTime(ms: ms, timeZone: tokyo), "2026-11-23 05:00")
    }

    func testHeatmapSuppressesMouseHoverDuringActiveScroll() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 12))!
        let chart = UsageHeatmap(rows: [], year: 2026, now: now, calendar: cal)
        let canvas = HeatmapCanvasView(frame: NSRect(x: 0, y: 0, width: 560, height: 140))
        canvas.update(chart, locale: Locale(identifier: "zh-Hans"))
        let layout = HeatmapGridLayout(chart: chart, width: 560)
        guard let targetIdx = chart.cells.indices.first(where: { chart.cells[$0] != nil }) else {
            XCTFail("Expected non-nil heatmap cell")
            return
        }
        let rect = layout.rect(targetIdx)

        var focusCalls = 0
        canvas.onFocus = { _ in focusCalls += 1 }

        // 正常聚焦应触发
        ScrollActivity.shared.setScrollingForTesting(false)
        canvas.focus(at: NSPoint(x: rect.midX, y: rect.midY))
        XCTAssertEqual(focusCalls, 1)

        // 模拟滚动态：mouseMoved 必须直接忽略
        ScrollActivity.shared.setScrollingForTesting(true)
        if let moveEvent = NSEvent.mouseEvent(
            with: .mouseMoved,
            location: NSPoint(x: rect.midX, y: rect.midY),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ) {
            canvas.mouseMoved(with: moveEvent)
        }
        XCTAssertEqual(focusCalls, 1)
    }

    func testAdaptiveSplitAndLeadingFixedEqualHeight() {
        var splitTrailingHeight: CGFloat = 0
        let splitWide = NSHostingView(rootView: AdaptiveLayout(.fixedTrailing(
            minLeadingWidth: 480, trailingWidth: 300, spacing: 12, equalHeight: true
        )) {
            VStack {
                Color.red.frame(height: 220)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            VStack {
                Color.blue.frame(height: 90)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(GeometryReader { proxy in
                Color.clear.onAppear { splitTrailingHeight = proxy.size.height }
            })
        }.frame(width: 900, height: 220))
        splitWide.layoutSubtreeIfNeeded()
        XCTAssertEqual(splitWide.fittingSize.height, 220, accuracy: 1)
        XCTAssertEqual(splitTrailingHeight, 220, accuracy: 1)

        // 窄屏纵排时 equalHeight 不应拉出无限高度，仍按自然高度堆叠
        let splitNarrow = NSHostingView(rootView: AdaptiveLayout(.fixedTrailing(
            minLeadingWidth: 480, trailingWidth: 300, spacing: 12, equalHeight: true
        )) {
            VStack { Color.red.frame(height: 220) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            VStack {
                Color.blue.frame(height: 90)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.frame(width: 600))
        XCTAssertEqual(splitNarrow.fittingSize.height, 322, accuracy: 1)

        var leadingFixedHeight: CGFloat = 0
        let leadingWide = NSHostingView(rootView: AdaptiveLayout(.fixedLeading(
            leadingWidth: 300, minTrailingWidth: 480, spacing: 12, equalHeight: true
        )) {
            VStack {
                Color.blue.frame(height: 110)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(GeometryReader { proxy in
                Color.clear.onAppear { leadingFixedHeight = proxy.size.height }
            })
            VStack { Color.red.frame(height: 240) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.frame(width: 900, height: 240))
        leadingWide.layoutSubtreeIfNeeded()
        XCTAssertEqual(leadingWide.fittingSize.height, 240, accuracy: 1)
        XCTAssertEqual(leadingFixedHeight, 240, accuracy: 1)
    }

    func testAdaptiveAutoGridBreakpointsAndRowHeights() {
        XCTAssertEqual(AdaptiveLayout.maxColumnsFitting(width: 748, minColumnWidth: 260, maxColumns: 4, spacing: 10), 2)
        XCTAssertEqual(AdaptiveLayout.maxColumnsFitting(width: 828, minColumnWidth: 260, maxColumns: 4, spacing: 10), 3)
        XCTAssertEqual(AdaptiveLayout.maxColumnsFitting(width: 1008, minColumnWidth: 260, maxColumns: 4, spacing: 10), 3)
        XCTAssertEqual(AdaptiveLayout.maxColumnsFitting(width: 1128, minColumnWidth: 260, maxColumns: 4, spacing: 10), 4)
        XCTAssertEqual(AdaptiveLayout.maxColumnsFitting(width: 1328, minColumnWidth: 260, maxColumns: 4, spacing: 10), 4)
        XCTAssertEqual(AdaptiveLayout.columns(for: 1008, itemCount: 2, minColumnWidth: 260, maxColumns: 4, spacing: 10), 2)

        // 8 个卡片在 1008pt 下为 3 列（3+3+2 共 3 行），每行取该行最高子视图
        let heights: [CGFloat] = [80, 92, 84, 70, 88, 76, 82, 95]
        let grid3Col = NSHostingView(rootView: AdaptiveLayout(.grid(
            minColumnWidth: 260, maxColumns: 4, spacing: 10
        )) {
            ForEach(heights.indices, id: \.self) { idx in
                Color.blue.frame(height: heights[idx])
            }
        }.frame(width: 1008))
        // Row0 max=92, Row1 max=88, Row2 max=95 + 2*10 spacing = 295
        XCTAssertEqual(grid3Col.fittingSize.height, 92 + 88 + 95 + 20, accuracy: 1)

        // 同样 8 个卡片在 1208pt 下为 4 列（4+4 共 2 行）
        let grid4Col = NSHostingView(rootView: AdaptiveLayout(.grid(
            minColumnWidth: 260, maxColumns: 4, spacing: 10
        )) {
            ForEach(heights.indices, id: \.self) { idx in
                Color.blue.frame(height: heights[idx])
            }
        }.frame(width: 1208))
        // Row0 max=92 (80,92,84,70), Row1 max=95 (88,76,82,95) + 10 spacing = 197
        XCTAssertEqual(grid4Col.fittingSize.height, 92 + 95 + 10, accuracy: 1)
    }

    func testOverviewQuotaBudgetMatchesSidebarAndWideCaps() {
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(hasWindowFlags: [], wide: false), 0)
        // 纯窗口行每行 2 单位，上限 10 单位 => 最多 5 行
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(hasWindowFlags: Array(repeating: true, count: 5), wide: false), 5)
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(hasWindowFlags: Array(repeating: true, count: 8), wide: false), 5)
        // 3 窗口 + 2 余额（共 8 单位）全部展示
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(hasWindowFlags: [true, true, false, false, true], wide: false), 5)
        // 3 窗口 + 4 余额（共 10 单位）全部展示
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(hasWindowFlags: [true, true, true, false, false, false, false], wide: false), 7)
        // 纯余额行每行 1 单位，受 sidebarMaxRows=8 限制
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(hasWindowFlags: Array(repeating: false, count: 10), wide: false), 8)
        // 宽卡片模式上限 12 行
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(hasWindowFlags: Array(repeating: true, count: 15), wide: true), 12)
        // 多池账号（如 Antigravity 双池）按 3 单位计：Codex(2) + AG(3) + DeepSeek×2(1+1) + WorkBuddy(2) = 9 <= 10，全部展示
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(barCounts: [1, 2, 0, 0, 1], wide: false), 5)
        // 4 个单池 + 1 个双池（2+2+3+2=9，第 5 个超 10）截断为 4 个账号
        XCTAssertEqual(OverviewQuotaBudget.visibleCount(barCounts: [1, 1, 2, 1, 1], wide: false), 4)
    }

    func testLiveMetricsDistinguishEstimatedMissingAndReportedTTFT() {
        var session = LiveSessionSnapshot(
            tool: "codex", sessionID: "s", title: "Test", project: "", model: "",
            phase: .waitingFirstToken, lastActivityAtMs: 0, avgTtftMs: 850,
            speedHistory: (1...30).map(Double.init)
        )
        XCTAssertEqual(session.speedHistory, (7...30).map(Double.init))
        XCTAssertEqual(LiveSessionPresentation.ttftText(for: session), "—")
        session.lastTtftMs = 920
        session.isTtftEstimated = true
        XCTAssertEqual(LiveSessionPresentation.ttftText(for: session), "≈920ms")
        session.isTtftEstimated = false
        XCTAssertEqual(LiveSessionPresentation.ttftText(for: session), "920ms")
        session.isTtftEstimated = true
        session.lastTtftMs = .nan
        XCTAssertEqual(LiveSessionPresentation.ttftText(for: session), "—")
    }

    func testLiveCardUsesCurrentTurnBeforeAverageAndNeverShowsStaleSpeedAsLive() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_120)
        var session = LiveSessionSnapshot(
            tool: "codex", sessionID: "recent", title: "TokenTracker", project: "", model: "",
            phase: .generating, lastActivityAtMs: 0, lastSpeedTokPerSec: 87, speedHistory: [25, 41],
            intervals: [.init(endMs: 1_700_000_120_000, durationMs: 5_000, tokens: 300)])
        let metric = try XCTUnwrap(LiveSessionPresentation.speedMetric(for: session, now: now))
        XCTAssertEqual(metric.label, L10n.text("实时速度"))
        XCTAssertEqual(metric.value, 60)
        let later = now.addingTimeInterval(11)
        XCTAssertNil(LiveSessionPresentation.speedMetric(for: session, now: later))
        XCTAssertFalse(LiveSessionPresentation.tooltip(for: session, yi: false, now: later).contains("tok/s"))
        session.avgSpeedTokPerSec = 43.3
        let average = try XCTUnwrap(LiveSessionPresentation.speedMetric(for: session, now: later))
        XCTAssertEqual(average.label, L10n.text("加权均速"))
        XCTAssertEqual(average.value, 43.3)
        session.phase = .recentlyActive
        let latest = try XCTUnwrap(LiveSessionPresentation.speedMetric(for: session, now: later))
        XCTAssertEqual(latest.label, L10n.text("最近速度"))
        XCTAssertEqual(latest.value, 87)
        for invalid in [0.0, -.infinity, .nan, -2.0] {
            session.lastSpeedTokPerSec = invalid
            XCTAssertEqual(LiveSessionPresentation.speedMetric(for: session, now: later)?.value, 43.3)
            session.avgSpeedTokPerSec = invalid
            XCTAssertNil(LiveSessionPresentation.speedMetric(for: session, now: later))
            session.avgSpeedTokPerSec = 43.3
        }
        session.phase = .generating
        session.recentTokens = 18_660_000
        session.lastTtftMs = 2870
        for width in [CGFloat(760), 1040] {
            let host = NSHostingView(rootView: LiveActivityCard(
                sessions: [session], yi: true, onSelect: { _ in }
            ).frame(width: width))
            XCTAssertLessThan(host.fittingSize.height, 130)
            XCTAssertGreaterThan(host.fittingSize.height, 60)
        }
    }

    func testLiveSessionPresentationDeduplicatesProjectAndRendersCard() {
        let now = Date(timeIntervalSince1970: 1_700_000_120)
        let startMs = Int64((now.timeIntervalSince1970 - 15) * 1000)

        let dupProject = LiveSessionSnapshot(
            tool: "antigravity",
            sessionID: "s1",
            title: "TokenTracker",
            project: "TokenTracker",
            model: "gemini-3.5-pro",
            phase: .waitingFirstToken,
            stepStartedAtMs: startMs,
            lastActivityAtMs: startMs,
            recentTokens: 2_750_000,
            lastSpeedTokPerSec: 12.0
        )
        XCTAssertNil(LiveSessionPresentation.displayedSpeed(for: dupProject, now: now))
        var completed = dupProject
        completed.phase = .recentlyActive
        XCTAssertEqual(LiveSessionPresentation.displayedSpeed(for: completed, now: now), 12)
        XCTAssertFalse(LiveSessionPresentation.metaLine(for: dupProject).hasSuffix("· TokenTracker"))

        let distinctProject = LiveSessionSnapshot(
            tool: "antigravity",
            sessionID: "s2",
            title: "/swarm 修复首页布局",
            project: "TokenTracker",
            model: "gemini-3.5-pro",
            phase: .generating,
            stepStartedAtMs: startMs,
            lastActivityAtMs: startMs,
            recentTokens: 3_481_000,
            lastSpeedTokPerSec: 81.0,
            lastTtftMs: 1420
        )
        XCTAssertTrue(LiveSessionPresentation.metaLine(for: distinctProject).hasSuffix("· TokenTracker"))

        let singleHost = NSHostingView(rootView: LiveActivityCard(
            sessions: [distinctProject], yi: true, onSelect: { _ in }
        ).frame(width: 1040))
        XCTAssertTrue(singleHost.fittingSize.height.isFinite)
        XCTAssertGreaterThan(singleHost.fittingSize.height, 60)

        let multiSessions = (0..<8).map { i in
            LiveSessionSnapshot(
                tool: "antigravity",
                sessionID: "m\(i)",
                title: "Session \(i)",
                project: "TokenTracker",
                model: "gemini-3.5-pro",
                phase: .waitingFirstToken,
                stepStartedAtMs: startMs,
                lastActivityAtMs: startMs,
                recentTokens: 1_000_000
            )
        }
        let multiHost = NSHostingView(rootView: LiveActivityCard(
            sessions: multiSessions, yi: true, onSelect: { _ in }
        ).frame(width: 1040))
        XCTAssertTrue(multiHost.fittingSize.height.isFinite)
        XCTAssertLessThan(multiHost.fittingSize.height, 220)
    }

    func testWindowCanvasPreservesCardContrastInLightAndDarkAppearances() {
        let light = NSAppearance(named: .aqua)!
        light.performAsCurrentDrawingAppearance {
            let canvas = NSColor.windowCanvas.usingColorSpace(.sRGB)!
            let card = NSColor.cardSurface.usingColorSpace(.sRGB)!
            // 浅色下画布不能退化为纯白，必须与白色卡片保持明显明度差
            XCTAssertLessThan(canvas.redComponent, 0.96)
            XCTAssertGreaterThan(card.redComponent - canvas.redComponent, 0.04)
        }

        let dark = NSAppearance(named: .darkAqua)!
        dark.performAsCurrentDrawingAppearance {
            let canvas = NSColor.windowCanvas.usingColorSpace(.sRGB)!
            let sys = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)!
            let card = NSColor.cardSurface.usingColorSpace(.sRGB)!
            XCTAssertEqual(canvas.redComponent, sys.redComponent, accuracy: 0.001)
            XCTAssertEqual(canvas.greenComponent, sys.greenComponent, accuracy: 0.001)
            XCTAssertEqual(canvas.blueComponent, sys.blueComponent, accuracy: 0.001)
            XCTAssertGreaterThan(card.alphaComponent, 0.04)
        }
    }
}
