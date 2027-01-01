import AppKit
import Observation
import SwiftUI
import XCTest
@testable import TokenTrackerApp
@testable import TokenTrackerCore

@MainActor
final class OverviewRefreshTests: XCTestCase {
    private func previewState(in directory: URL) -> AppState {
        let keys = ["TT_UI_PREVIEW", "TOKENTRACKER_SETTINGS", "TOKENTRACKER_PRICES"]
        let previous = keys.map { ProcessInfo.processInfo.environment[$0] }
        setenv(keys[0], "1", 1)
        setenv(keys[1], directory.appendingPathComponent("settings.json").path, 1)
        setenv(keys[2], directory.appendingPathComponent("prices.json").path, 1)
        let state = AppState(dbPath: directory.appendingPathComponent("usage.db").path)
        for (key, value) in zip(keys, previous) {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        return state
    }

    /// updatedAt 只在最终快照提交后改变。等待该次提交，再校验实际值。
    private func expectUpdate(_ state: AppState, _ reason: String) -> XCTestExpectation {
        let done = expectation(description: reason)
        withObservationTracking { _ = state.updatedAt } onChange: { done.fulfill() }
        return done
    }

    func testUnrelatedLiveTrafficDoesNotInvalidateNavigationOrQuotaGroups() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)

        let navigation = expectation(description: "navigation changed")
        let quotas = expectation(description: "account groups changed")
        let live = expectation(description: "live data changed")
        withObservationTracking { _ = state.selection } onChange: { navigation.fulfill() }
        withObservationTracking { _ = state.quotas.groups } onChange: { quotas.fulfill() }
        withObservationTracking { _ = state.liveSessions } onChange: { live.fulfill() }
        state.liveSessions = [LiveSessionSnapshot(tool: "codex", sessionID: "test", title: "Test",
            project: "", model: "", phase: .generating, lastActivityAtMs: 1)]
        state.selection = .accounts
        state.subscriptionCards = []
        await fulfillment(of: [live, navigation, quotas], timeout: 1, enforceOrder: true)
        XCTAssertTrue(state.quotas.groups.isEmpty)
    }

    func testNavigationOnlyRequestsDataForTheNewPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try state.readStore.putEvent(tool: "claude", srcKey: "a", sessionID: "a", ts: now, input: 10)
        let initial = expectUpdate(state, "Startup")
        state.refreshVisibleData()
        let ready = expectation(description: "Summary analysis")
        withObservationTracking { _ = state.insights.analyticsLoading } onChange: { ready.fulfill() }
        await fulfillment(of: [initial, ready], timeout: 5)

        state.refreshOnNavigation()
        for page in [NavSelection.ports, .settings] {
            state.selection = page
            state.refreshOnNavigation()
            XCTAssertFalse(state.insights.analyticsLoading)
            XCTAssertFalse(state.dataLoading)
        }
        let settings = state.page
        state.usageTab = .models
        XCTAssertEqual(settings, state.page)
        state.selection = .usage
        state.usageTab = .projects
        state.refreshOnNavigation()
        XCTAssertTrue(state.insights.busy)
        XCTAssertFalse(state.dataLoading)
        let projects = expectation(description: "Project list")
        withObservationTracking { _ = state.insights.busy } onChange: { projects.fulfill() }
        await fulfillment(of: [projects], timeout: 5)
        XCTAssertEqual(state.insights.projects.first?.totals.tokens, 10)
        state.refreshOnNavigation()
        XCTAssertFalse(state.insights.busy)

        let models = expectUpdate(state, "Model rows")
        state.usageTab = .models
        state.refreshOnNavigation()
        await fulfillment(of: [models], timeout: 5)
        XCTAssertEqual(state.modelRows.first?.stats.tokens, 10)
        XCTAssertFalse(state.insights.busy)
        state.selection = .reports
        state.refreshOnNavigation()
        let reports = expectation(description: "Weekly report query")
        withObservationTracking { _ = state.insights.reports } onChange: { reports.fulfill() }
        await fulfillment(of: [reports], timeout: 5)
        XCTAssertFalse(state.dataLoading)
    }

    func testDirectDetailStaysOpenWhenItsSessionFallsOutsideCurrentResults() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)
        let live = LiveSessionSnapshot(tool: "codex", sessionID: "new", title: "Working",
            project: "demo", model: "", phase: .generating, lastActivityAtMs: 1)
        state.openLiveSession(live)
        XCTAssertEqual(state.selectedSession?.title, "Working")
        state.sessionRows = []
        XCTAssertEqual(state.selectedSession?.id, live.id)
        XCTAssertTrue(state.visibleSessionRows.isEmpty)
        state.closeDetail()
        XCTAssertNil(state.selectedSession)
    }

    func testRangeChangeRefreshesStatisticsAndInsightsWithoutViewObserver() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        try state.readStore.putEvent(tool: "codex", srcKey: "today", ts: Int64(now.timeIntervalSince1970 * 1000), input: 10)
        try state.readStore.putEvent(tool: "dsh", srcKey: "yesterday", ts: Int64(yesterday.timeIntervalSince1970 * 1000), input: 20)

        let day = expectUpdate(state, "Today statistics refreshed after changing the selected range")
        state.range = "day"
        XCTAssertEqual(state.insights.query.start, UsageQuery.period("day").start)
        await fulfillment(of: [day], timeout: 3)
        XCTAssertEqual(state.statTotal.tokens, 10)
        XCTAssertEqual(state.loadedRange, "day")
        XCTAssertFalse(state.dataLoading)

        let latest = expectUpdate(state, "Rapid changes publish only the final range")
        state.range = "all"
        state.range = "day"
        state.range = "week"
        await fulfillment(of: [latest], timeout: 3)
        XCTAssertEqual(state.statTotal.tokens, 30)
        XCTAssertEqual(state.insights.query.start, UsageQuery.period("week").start)
    }

    func testHourBucketsSumToolsPerHourAndIgnoreMalformedLabels() {
        func row(_ tool: String, _ label: String, _ input: Int64) -> UsageStore.DailyRow {
            var stats = UsageStore.ToolStats()
            stats.input = input
            stats.tokens = input
            return UsageStore.DailyRow(tool: tool, day: label, stats: stats)
        }
        let hours = AppState.hourBuckets([row("codex", "09:00", 10), row("dsh", "09:00", 5),
                                          row("codex", "23:00", 7), row("codex", "2026-11-12", 99),
                                          row("codex", "24:00", 99)])
        XCTAssertEqual(hours.count, 24)
        XCTAssertEqual(hours[9], 15)
        XCTAssertEqual(hours[23], 7)
        XCTAssertEqual(hours.reduce(0, +), 22)
    }

    func testMenuBarPanelHasFiniteSizeWithAndWithoutData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)
        // 预览模式自带虚构订阅卡片；再覆盖截图同款高密度组合（Codex + Antigravity 4 项 + DeepSeek）和空状态
        let now = Date()
        let denseCards: [SubscriptionCard] = [
            SubscriptionCard(
                account: SubscriptionAccount(provider: .codex, label: "hkd@outlook.lv",
                                             source: SubscriptionSource(tool: "Codex", location: "~/.codex/auth.json"),
                                             isActive: true,
                                             credential: SubscriptionCredential(kind: .oauth, token: "codex-a")),
                snapshot: SubscriptionSnapshot(status: .current, windows: [
                    SubscriptionWindow(id: "secondary_window", duration: 604_800, usedPercent: 4,
                                       resetsAt: now.addingTimeInterval(6 * 86_400)),
                    SubscriptionWindow(id: "primary_window", duration: 18_000, usedPercent: 0),
                ], sampledAt: now)),
            SubscriptionCard(
                account: SubscriptionAccount(provider: .antigravity, label: "xiao@gmail.com",
                                             source: SubscriptionSource(tool: "Antigravity", location: "钥匙串"),
                                             isActive: true, isAutoDiscovered: true,
                                             credential: SubscriptionCredential(kind: .oauth, token: "ag-a")),
                snapshot: SubscriptionSnapshot(status: .current, windows: [
                    SubscriptionWindow(id: "gemini-5h", name: "Gemini", duration: 18_000, usedPercent: 16,
                                       resetsAt: now.addingTimeInterval(3 * 3600)),
                    SubscriptionWindow(id: "gemini-weekly", name: "Gemini", duration: 604_800, usedPercent: 29,
                                       resetsAt: now.addingTimeInterval(6 * 86_400)),
                    SubscriptionWindow(id: "3p-5h", name: "Claude / GPT", duration: 18_000, usedPercent: 0),
                    SubscriptionWindow(id: "3p-weekly", name: "Claude / GPT", duration: 604_800, usedPercent: 0),
                ], sampledAt: now)),
            SubscriptionCard(
                account: SubscriptionAccount(provider: .deepseek, label: "",
                                             source: SubscriptionSource(tool: "DSH", location: "~/.dsh/.credentials.yaml"),
                                             credential: SubscriptionCredential(kind: .apiKey, token: "sk-deepseek-test-d0ea")),
                snapshot: SubscriptionSnapshot(status: .current, balances: [
                    SubscriptionBalance(currency: "CNY", total: Decimal(string: "15.33"),
                                        granted: Decimal(string: "0.00"), toppedUp: Decimal(string: "15.33")),
                ], sampledAt: now)),
        ]
        for cards in [state.subscriptionCards, denseCards, []] {
            state.subscriptionCards = cards
            let view = NSHostingView(rootView: MenuBarPanelView(state: state, actions: MenuBarPanelActions()))
            let size = view.fittingSize
            XCTAssertEqual(size.width, MenuBarPanelView.width, accuracy: 0.5)
            XCTAssertTrue(size.height.isFinite)
            XCTAssertGreaterThan(size.height, 100)
            XCTAssertLessThan(size.height, 760)
            let limited = NSHostingView(rootView: MenuBarPanelView(state: state, actions: MenuBarPanelActions())
                .frame(maxHeight: 350))
            XCTAssertEqual(limited.fittingSize.height, min(350, size.height), accuracy: 1)
            if size.height > 350 {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: limited.fittingSize),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = limited
                defer { window.contentView = nil }
                window.layoutIfNeeded()
                limited.layoutSubtreeIfNeeded()
                func scrollView(in view: NSView) -> NSScrollView? {
                    if let scroll = view as? NSScrollView { return scroll }
                    return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
                }
                let scroll = try XCTUnwrap(scrollView(in: limited))
                XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, scroll.contentSize.height)
            }
        }

        guard let outDir = ProcessInfo.processInfo.environment["TT_VERIFY_QUOTA_UI_DIR"],
              !outDir.isEmpty else { return }

        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        _ = NSApplication.shared
        try state.readStore.putEvent(tool: "codex", srcKey: "snap-1", sessionID: "s-1",
                                     ts: Int64(now.timeIntervalSince1970 * 1000), input: 4_800_000, output: 120_000,
                                     cacheRead: 83_140_000, cost: 33.64)
        state.today = MenuBarToday(tokens: 88_060_000, cost: 33.64)
        var hours = Array(repeating: 0.0, count: 24)
        hours[14] = 8
        hours[15] = 25
        hours[16] = 78
        hours[17] = 16
        state.todayHours = hours

        let extraCards: [SubscriptionCard] = [
            SubscriptionCard(
                account: SubscriptionAccount(provider: .kimi, label: "kimi@example.com",
                                             source: SubscriptionSource(tool: "Kimi", location: "~/.kimi"),
                                             credential: SubscriptionCredential(kind: .oauth, token: "kimi-a")),
                snapshot: SubscriptionSnapshot(status: .current, windows: [
                    SubscriptionWindow(id: "5h", duration: 18_000, usedPercent: 12),
                ], sampledAt: now)),
            SubscriptionCard(
                account: SubscriptionAccount(provider: .grok, label: "grok@example.com",
                                             source: SubscriptionSource(tool: "Grok", location: "~/.grok"),
                                             credential: SubscriptionCredential(kind: .oauth, token: "grok-a")),
                snapshot: SubscriptionSnapshot(status: .current, windows: [
                    SubscriptionWindow(id: "weekly", duration: 604_800, usedPercent: 5),
                ], sampledAt: now)),
        ]

        let multiAccountCards: [SubscriptionCard] = [
            denseCards[0],
            SubscriptionCard(
                account: SubscriptionAccount(provider: .codex, label: "work.team@company.example.com",
                                             source: SubscriptionSource(tool: "Codex", location: "work"),
                                             credential: SubscriptionCredential(kind: .oauth, token: "codex-b")),
                snapshot: SubscriptionSnapshot(status: .stale, windows: [
                    SubscriptionWindow(id: "primary_window", duration: 18_000, usedPercent: 86,
                                       resetsAt: now.addingTimeInterval(2 * 3600)),
                    SubscriptionWindow(id: "secondary_window", duration: 604_800, usedPercent: 52,
                                       resetsAt: now.addingTimeInterval(4 * 86_400)),
                ], sampledAt: now, problem: .rateLimited)),
            denseCards[2],
            SubscriptionCard(
                account: SubscriptionAccount(provider: .deepseek, label: "",
                                             source: SubscriptionSource(tool: "DSH", location: "work"),
                                             credential: SubscriptionCredential(kind: .apiKey, token: "sk-deepseek-test-694f")),
                snapshot: SubscriptionSnapshot(status: .current, balances: [
                    SubscriptionBalance(currency: "CNY", total: Decimal(string: "147.17"),
                                        granted: Decimal(string: "0.00"), toppedUp: Decimal(string: "147.17")),
                ], sampledAt: now)),
        ]

        func snapView<V: View>(_ view: V, name: String, size: NSSize? = nil, dark: Bool = false) throws {
            let wrapped = view
                .background(dark ? Color(nsColor: NSColor(white: 0.14, alpha: 1))
                                 : Color(nsColor: NSColor(white: 0.96, alpha: 1)))
            let hosting = NSHostingController(rootView: wrapped)
            hosting.sizingOptions = size == nil ? [.preferredContentSize] : []
            let win = NSWindow(contentViewController: hosting)
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            win.setContentSize(size ?? hosting.view.fittingSize)
            win.orderFrontRegardless()
            win.layoutIfNeeded()
            win.displayIfNeeded()
            let until = Date().addingTimeInterval(0.6)
            while Date() < until {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            win.layoutIfNeeded()
            win.displayIfNeeded()
            win.contentView?.layoutSubtreeIfNeeded()
            if let v = win.contentView,
               let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try data.write(to: URL(fileURLWithPath: "\(outDir)/\(name).png"))
                }
            }
            win.orderOut(nil)
        }

        let previousLang = L10n.language
        defer { L10n.setLanguage(previousLang) }

        L10n.setLanguage("zh-Hans")
        state.subscriptionCards = denseCards + extraCards
        try snapView(MenuBarPanelView(state: state, actions: MenuBarPanelActions()).appLanguage(),
                     name: "panel_zh_light")
        try snapView(MenuBarPanelView(state: state, actions: MenuBarPanelActions()).appLanguage(),
                     name: "panel_zh_dark", dark: true)

        L10n.setLanguage("en")
        try snapView(MenuBarPanelView(state: state, actions: MenuBarPanelActions()).appLanguage(),
                     name: "panel_en_light")

        L10n.setLanguage("zh-Hans")
        state.subscriptionCards = multiAccountCards
        try snapView(MenuBarPanelView(state: state, actions: MenuBarPanelActions()).appLanguage(),
                     name: "panel_multi_light")

        state.subscriptionCards = denseCards + [multiAccountCards[1]]
        state.selection = .overview
        try snapView(RootView(state: state).appLanguage(),
                     name: "overview_quota_light", size: NSSize(width: 1120, height: 680))
    }

    func testAgentFilterScopesStatisticsSessionsInsightsAndActivityTogether() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try state.readStore.putEvent(tool: "codex", srcKey: "a", sessionID: "s-codex", ts: now, input: 10)
        try state.readStore.putEvent(tool: "dsh", srcKey: "b", sessionID: "s-dsh", ts: now, input: 20)

        let remote = [CloudUsageDay(day: UIFormat.todayString, tool: "codex", tokens: 4, cost: nil),
                      CloudUsageDay(day: UIFormat.todayString, tool: "dsh", tokens: 6, cost: nil)]
        state.cloud.showUsage(remote)
        let filtered = expectUpdate(state, "Only the selected agent is counted")
        state.agentFilter = "dsh"
        // 同一次赋值同步到项目查询和活动页，不需要各页再选一遍
        XCTAssertEqual(state.insights.query.tool, "dsh")
        XCTAssertEqual(state.activityPage.agent, "dsh")
        await fulfillment(of: [filtered], timeout: 3)
        XCTAssertEqual(state.statTotal.tokens, 20)
        XCTAssertEqual(state.sessionRows.map(\.sessionID), ["s-dsh"])
        XCTAssertEqual(state.dailyRows.map(\.tool), ["dsh"])
        XCTAssertEqual(state.loadedAgentFilter, "dsh")
        XCTAssertEqual(state.overviewScope.summaries(state.cloudSyncRemoteUsage).tokens, 6)
        // 菜单栏的今日量不受筛选影响
        XCTAssertEqual(state.today?.tokens, 30)
        XCTAssertEqual(state.todayHours.reduce(0, +), 30)

        let cleared = expectUpdate(state, "Clearing the filter restores every agent")
        state.agentFilter = nil
        // 查询尚未完成时，旧本机统计只能搭配同一范围的云端摘要。
        XCTAssertEqual(state.statTotal.tokens, 20)
        XCTAssertEqual(state.overviewScope.summaries(state.cloudSyncRemoteUsage).tokens, 6)
        XCTAssertEqual(state.sessionScope.summaries(state.cloudSyncRemoteUsage).rows, [remote[1]])
        await fulfillment(of: [cleared], timeout: 3)
        XCTAssertEqual(state.statTotal.tokens, 30)
        XCTAssertNil(state.loadedAgentFilter)
        XCTAssertEqual(state.overviewScope.summaries(state.cloudSyncRemoteUsage).tokens, 10)
        XCTAssertEqual(state.sessionScope.summaries(state.cloudSyncRemoteUsage).rows, remote)
        XCTAssertNil(state.insights.query.tool)
        XCTAssertNil(state.activityPage.agent)

        let searched = expectation(description: "Search and remote summaries switch together")
        withObservationTracking { _ = state.loadedSessionScope } onChange: { searched.fulfill() }
        state.sessionSearch = "codex"
        XCTAssertEqual(state.sessionScope.search, "")
        state.refreshSessions()
        XCTAssertEqual(state.sessionScope.search, "")
        await fulfillment(of: [searched], timeout: 3)
        XCTAssertEqual(state.sessionRows.map(\.sessionID), ["s-codex"])
        let visible = state.sessionScope.summaries(state.cloudSyncRemoteUsage).matching(state.sessionScope.search)
        XCTAssertEqual(visible, [remote[0]])
        XCTAssertEqual(state.overviewScope.summaries(state.cloudSyncRemoteUsage).tokens, 10)
        state.cloud.showUsage([])
        XCTAssertTrue(state.sessionScope.summaries(state.cloudSyncRemoteUsage).rows.isEmpty)
        state.sessionSearch = ""

        // 自定义日期只覆盖时间，Agent 仍跟全局范围走；回到概览后失效
        state.selection = .usage
        state.insights.query.start = 1
        state.insights.query.end = 2
        state.insights.customRange = true
        state.range = "month"
        XCTAssertEqual(state.insights.query.start, 1)
        state.agentFilter = "codex"
        XCTAssertEqual(state.insights.query.tool, "codex")
        XCTAssertEqual(state.insights.query.end, 2)
        state.selection = .overview
        state.refreshVisibleData()
        XCTAssertFalse(state.insights.customRange)
        XCTAssertEqual(state.insights.query.start, UsageQuery.period("month").start)
    }

    func testSessionDrillDownNeedsSelectionStepsThroughListAndClosesOnNavigation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for (index, session) in ["newest", "middle", "oldest"].enumerated() {
            try state.readStore.putEvent(tool: "codex", srcKey: session, sessionID: session,
                                         ts: now - Int64(index) * 60_000, input: 10)
        }
        let loaded = expectUpdate(state, "Sessions loaded")
        state.selection = .usage
        state.refreshVisibleData()
        await fulfillment(of: [loaded], timeout: 3)
        XCTAssertEqual(state.sessionRows.count, 3)

        // 没有选中会话时不进入详情
        state.showSessionDetail()
        XCTAssertNil(state.detail)

        state.selectedSessionID = "codex|middle"
        state.showSessionDetail()
        XCTAssertEqual(state.detail, .session)
        XCTAssertTrue(state.canStepSession(by: -1))
        state.stepSession(by: -1)
        XCTAssertEqual(state.selectedSessionID, "codex|newest")
        XCTAssertFalse(state.canStepSession(by: -1))
        state.stepSession(by: -1)                       // 到头不越界
        XCTAssertEqual(state.selectedSessionID, "codex|newest")
        state.stepSession(by: 2)
        XCTAssertEqual(state.selectedSessionID, "codex|oldest")
        XCTAssertFalse(state.canStepSession(by: 1))

        state.closeDetail()
        state.selection = .sessions
        state.setSessionRemoved("codex|middle", true)
        state.sessionSortOrder = [KeyPathComparator(\SessionListRow.sortTime, order: .forward)]
        let visible = state.visibleSessionRows.map(\.id)
        XCTAssertEqual(visible, ["codex|oldest", "codex|newest"])
        state.selectedSessionID = visible.first
        state.showSessionDetail(tab: "conversation", visibleIDs: visible)
        state.stepSession(by: 1)
        XCTAssertEqual(state.selectedSessionID, "codex|newest")
        XCTAssertFalse(state.canStepSession(by: 1))
        state.stepSession(by: -1)
        XCTAssertEqual(state.selectedSessionID, "codex|oldest")
        state.closeDetail()
        state.showingRemovedSessions = true
        let removed = state.visibleSessionRows.map(\.id)
        XCTAssertEqual(removed, ["codex|middle"])
        state.selectedSessionID = removed.first
        state.showSessionDetail(visibleIDs: removed)
        XCTAssertFalse(state.canStepSession(by: -1))
        XCTAssertFalse(state.canStepSession(by: 1))
        state.closeDetail()
        state.setSessionRemoved("codex|middle", false)
        XCTAssertTrue(state.visibleSessionRows.isEmpty)
        state.showingRemovedSessions = false
        XCTAssertEqual(state.visibleSessionRows.map(\.id), ["codex|oldest", "codex|middle", "codex|newest"])
        state.selectedSessionID = "codex|middle"
        state.showSessionDetail()

        // 切到别的入口时离开详情；显式返回同理
        state.selection = .reports
        XCTAssertNil(state.detail)
        state.showActivityDetail()
        XCTAssertEqual(state.detail, .activity())
        state.showActivityDetail(kind: .tool, query: "shell")
        XCTAssertEqual(state.detail, .activity(kind: .tool, query: "shell"))
        state.closeDetail()
        XCTAssertNil(state.detail)
    }

    func testOverviewDayWeekSwitchUsesWarmCacheKeepsExplanationAndUpgradesSessionMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let jsonl = directory.appendingPathComponent("s-today.jsonl")
        try Data("{\"cwd\":\"\(directory.path)\"}\n".utf8).write(to: jsonl)

        let state = previewState(in: directory)

        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        try state.readStore.setScanCursor(tool: "claude", cursor: [jsonl.path: [0, 0]])
        try state.readStore.putEvent(tool: "claude", srcKey: "\(jsonl.path)|0", sessionID: "s-today",
                                     ts: Int64(now.timeIntervalSince1970 * 1000), input: 10)
        try state.readStore.putEvent(tool: "dsh", srcKey: "yesterday", sessionID: "s-yesterday",
                                     ts: Int64(yesterday.timeIntervalSince1970 * 1000), input: 20)

        // 首次在概览加载默认「近 7 天」
        let initialData = expectUpdate(state, "Initial week overview loaded")
        let initialHeatmap = expectation(description: "Initial week heatmap loaded")
        let initialExplanation = expectation(description: "Initial explanation loaded")
        withObservationTracking { _ = state.insights.explanation } onChange: { initialExplanation.fulfill() }
        state.refreshVisibleData()
        withObservationTracking { _ = state.heatmap.loading } onChange: { initialHeatmap.fulfill() }
        await fulfillment(of: [initialData, initialHeatmap, initialExplanation], timeout: 5)
        XCTAssertEqual(state.loadedRange, "week")
        XCTAssertEqual(state.statTotal.tokens, 30)
        XCTAssertFalse(state.heatmap.loading)

        let baselineExplanation = try XCTUnwrap(state.insights.explanation)
        // 概览页使用轻量会话查询，避免切范围做磁盘路径解析
        XCTAssertEqual(state.sessionRows.first(where: { $0.sessionID == "s-today" })?.filePath, "")

        // 首次从「近 7 天」切到「今天」：主指标与热力图同步直出、不闪 loading、不清空底部 explanation
        let dayValidated = expectUpdate(state, "Day switch validated")
        state.range = "day"
        XCTAssertEqual(state.loadedRange, "day")
        XCTAssertEqual(state.statTotal.tokens, 10)
        XCTAssertEqual(state.yesterdaySameTimeTokens, 20)
        XCTAssertEqual(state.heatmap.loadedRequest?.range, "day")
        XCTAssertEqual(state.heatmap.chart?.totalTokens, 10)
        XCTAssertFalse(state.dataLoading)
        XCTAssertEqual(state.insights.explanation?.status, baselineExplanation.status)
        await fulfillment(of: [dayValidated], timeout: 5)

        // 切回「近 7 天」同样同步直出
        let weekValidated = expectUpdate(state, "Week switch validated")
        state.range = "week"
        XCTAssertEqual(state.loadedRange, "week")
        XCTAssertEqual(state.statTotal.tokens, 30)
        XCTAssertNil(state.yesterdaySameTimeTokens)
        XCTAssertEqual(state.heatmap.loadedRequest?.range, "week")
        XCTAssertEqual(state.heatmap.chart?.totalTokens, 30)
        XCTAssertFalse(state.dataLoading)
        await fulfillment(of: [weekValidated], timeout: 5)

        // 写入新事件后切回「今天」，后台必须按 PRAGMA data_version 失效缓存并刷新新值
        try state.readStore.putEvent(tool: "claude", srcKey: "\(jsonl.path)|1", sessionID: "s-today",
                                     ts: Int64(now.timeIntervalSince1970 * 1000), input: 7)
        let refreshedDay = expectUpdate(state, "Day invalidated after write")
        state.range = "day"
        await fulfillment(of: [refreshedDay], timeout: 5)
        XCTAssertEqual(state.statTotal.tokens, 17)

        // 切到「顶栏 → 会话」后，加载完整元数据（含文件路径与存在标记）
        let fullSessionsLoaded = expectUpdate(state, "Sessions tab loads full metadata")
        state.selection = .sessions
        state.refreshVisibleData()
        await fulfillment(of: [fullSessionsLoaded], timeout: 5)
        let todayRow = try XCTUnwrap(state.sessionRows.first(where: { $0.sessionID == "s-today" }))
        XCTAssertEqual(todayRow.filePath, jsonl.path)
        XCTAssertTrue(todayRow.fileExists)
    }

    func testSessionSearchIsRetainedWithoutFilteringOverviewHighlights() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = previewState(in: directory)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try state.readStore.putEvent(tool: "codex", srcKey: "a", sessionID: "s-local", ts: now, input: 10)
        let day = UIFormat.todayString
        let remote = CloudUsageDay(day: day, tool: "codex", tokens: 12, cost: nil)
        state.cloud.showUsage([remote])
        state.sessionSearch = L10n.text("云端摘要")
        for page in [NavSelection.sessions, .overview, .sessions] {
            state.selection = page
            let updated = expectUpdate(state, "Loaded \(page)")
            state.refreshVisibleData(scopeOnly: true)
            await fulfillment(of: [updated], timeout: 5)
            XCTAssertEqual(state.sessionSearch, L10n.text("云端摘要"))
            XCTAssertEqual(state.statTotal.tokens, 10)
            if page == .overview {
                XCTAssertEqual(state.sessionRows.map(\.sessionID), ["s-local"])
                XCTAssertEqual(state.overviewScope.search, "")
            } else {
                XCTAssertTrue(state.sessionRows.isEmpty)
                XCTAssertEqual(state.sessionScope.search, state.sessionSearch)
                XCTAssertEqual(state.sessionListContent.rows.map(\.id), ["cloud:\(day)|codex"])
                state.refreshSessions()
            }
        }
    }
}
