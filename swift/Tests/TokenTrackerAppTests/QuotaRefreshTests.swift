import XCTest
@testable import TokenTrackerApp
@testable import TokenTrackerCore

final class QuotaRefreshTests: XCTestCase {
    private func card(_ provider: SubscriptionProvider, token: String, active: Bool,
                      status: SubscriptionStatus, windows: [SubscriptionWindow]) -> SubscriptionCard {
        SubscriptionCard(account: SubscriptionAccount(provider: provider, source: SubscriptionSource(tool: "Test", location: "fixture"),
                                                      isActive: active,
                                                      credential: SubscriptionCredential(kind: .oauth, token: token)),
                         snapshot: SubscriptionSnapshot(status: status, windows: windows,
                                                        sampledAt: Date(timeIntervalSince1970: 1_800_000_000)))
    }

    private let windows = [SubscriptionWindow(id: "primary_window", duration: 18_000, usedPercent: 48),
                           SubscriptionWindow(id: "secondary_window", duration: 604_800, usedPercent: 7)]

    func testMenuBarUsesActiveOfficialAccountOnlyWithoutLocalEstimates() {
        let agWindows = [
            SubscriptionWindow(id: "gemini", name: "Gemini", usedPercent: 62),
            SubscriptionWindow(id: "claude-gpt", name: "Claude / GPT", usedPercent: 95),
        ]
        let entries = QuotaRefresh.menuEntries([
            card(.codex, token: "active", active: true, status: .current, windows: windows),
            card(.claude, token: "other", active: false, status: .current, windows: windows),
            card(.antigravity, token: "ag-active", active: true, status: .current, windows: agWindows),
        ])
        XCTAssertEqual(entries.map(\.id), ["claude", "kimi", "go", "codex", "antigravity"])
        let codex = entries.first { $0.id == "codex" }
        XCTAssertEqual(codex?.windows.map(\.pct), [48, 7])
        XCTAssertEqual(codex?.windows.map(\.label), ["5 小时", "周 (7天)"])
        XCTAssertEqual(codex?.windows.first?.source, "official")
        XCTAssertEqual(codex?.sampledAt, 1_800_000_000)
        let ag = entries.first { $0.id == "antigravity" }
        XCTAssertEqual(ag?.name, "Antigravity")
        XCTAssertEqual(ag?.windows.map(\.label), ["Gemini", "Claude / GPT"])
        XCTAssertEqual(ag?.windows.map(\.pct), [62, 95])
        // 非当前登录账号、无数据账号不填充圆环，也没有本地估算。
        XCTAssertEqual(entries.first { $0.id == "claude" }?.windows.count, 0)
        XCTAssertEqual(entries.first { $0.id == "go" }?.windows.count, 0)
    }

    func testStaleOfficialDataIsMarkedAndFailuresShowNothing() {
        let stale = QuotaRefresh.menuEntries([card(.kimi, token: "k", active: true, status: .stale, windows: windows)])
        XCTAssertEqual(stale.first { $0.id == "kimi" }?.windows.first?.stale, true)
        let failed = QuotaRefresh.menuEntries([card(.kimi, token: "k", active: true, status: .expired, windows: [])])
        XCTAssertEqual(failed.first { $0.id == "kimi" }?.windows.count, 0)
    }

    func testHistorySamplesNeverWaitForScannerWriteTransaction() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("usage.db").path
        let store = try UsageStore(path: path)
        let writer = try UsageStore(path: path)
        try store.conn.execute("PRAGMA busy_timeout=0")
        try writer.conn.beginImmediate()
        let cards = [card(.codex, token: "active", active: true, status: .current, windows: windows)]
        let started = Date()
        try QuotaRefresh.record(store: store, cards: cards)
        XCTAssertEqual(try store.conn.scalarInt("SELECT COUNT(*) FROM quota_samples"), 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertEqual(try store.conn.scalarInt("PRAGMA busy_timeout"), 0)
        try writer.conn.rollback()
        try QuotaRefresh.record(store: store, cards: cards)
        XCTAssertEqual(try store.conn.scalarInt("SELECT COUNT(*) FROM quota_samples WHERE identity LIKE 'codex:%'"), 2)
    }

    func testAntigravityFourWindowsGroupingLabelsLocalizationAndHistory() throws {
        let agWindows = [
            SubscriptionWindow(id: "gemini-5h", name: "Gemini", duration: 18_000, usedPercent: 54),
            SubscriptionWindow(id: "gemini-weekly", name: "Gemini", duration: 604_800, usedPercent: 15),
            SubscriptionWindow(id: "3p-5h", name: "Claude / GPT", duration: 18_000, usedPercent: 0),
            SubscriptionWindow(id: "3p-weekly", name: "Claude / GPT", duration: 604_800, usedPercent: 0),
        ]
        let agCard = card(.antigravity, token: "ag-4", active: true, status: .current, windows: agWindows)
        let entries = QuotaRefresh.menuEntries([agCard])
        let ag = try XCTUnwrap(entries.first { $0.id == "antigravity" })
        XCTAssertEqual(ag.windows.map(\.label), [
            "Gemini · 5 小时", "Gemini · 周 (7天)",
            "Claude / GPT · 5 小时", "Claude / GPT · 周 (7天)",
        ])
        XCTAssertEqual(ag.windows.map(\.pct), [54, 15, 0, 0])

        let previous = L10n.language
        defer { L10n.setLanguage(previous) }
        L10n.setLanguage("en")
        let localized = UIFormat.quotaEntry(ag)
        XCTAssertEqual(localized.windows.map(\.label), [
            "Gemini · 5 hours", "Gemini · Week (7 days)",
            "Claude / GPT · 5 hours", "Claude / GPT · Week (7 days)",
        ])
        L10n.setLanguage("zh-Hans")
        let groups = try XCTUnwrap(SubscriptionWindowGroup.groups(from: agWindows))
        XCTAssertEqual(groups.map(\.title), ["Gemini", "Claude / GPT"])
        XCTAssertEqual(groups[0].windows.map(SubscriptionText.windowInGroup), ["5 小时", "周 (7天)"])
        XCTAssertEqual(groups[1].windows.map(SubscriptionText.windowInGroup), ["5 小时", "周 (7天)"])
        XCTAssertNil(SubscriptionWindowGroup.groups(from: windows), "Codex 无同名多周期窗口时保持平铺")
        XCTAssertNil(SubscriptionWindowGroup.groups(from: [
            SubscriptionWindow(id: "gemini", name: "Gemini", usedPercent: 54),
            SubscriptionWindow(id: "claude-gpt", name: "Claude / GPT", usedPercent: 0),
        ]), "旧版 2 项池快照保持平铺")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try UsageStore(path: dir.appendingPathComponent("usage.db").path)
        try QuotaRefresh.record(store: store, cards: [agCard])
        XCTAssertEqual(try store.conn.scalarInt("SELECT COUNT(*) FROM quota_samples WHERE identity LIKE 'antigravity:%'"), 4)
    }

    func testQuotaPresentationOrdersByDurationAndKeepsUrgentWindowsWithinLimit() throws {
        // Codex：周占用高于 5 小时，但速览面板固定按周期从短到长排列（5 小时在前，周在后）。
        let codexWindows = [
            SubscriptionWindow(id: "secondary_window", duration: 604_800, usedPercent: 4),
            SubscriptionWindow(id: "primary_window", duration: 18_000, usedPercent: 0),
        ]
        XCTAssertEqual(QuotaPresentation.panelWindows(from: codexWindows).map(\.id),
                       ["primary_window", "secondary_window"])

        // Claude 3 窗口：超出 2 槽上限时先挑最紧的 2 个，再按周期正序展示。
        let claudeNormal = [
            SubscriptionWindow(id: "five_hour", duration: 18_000, usedPercent: 42),
            SubscriptionWindow(id: "seven_day", duration: 604_800, usedPercent: 18),
            SubscriptionWindow(id: "seven_day_opus", name: "Opus", duration: 604_800, usedPercent: 0),
        ]
        XCTAssertEqual(QuotaPresentation.panelWindows(from: claudeNormal, limit: 2).map(\.id),
                       ["five_hour", "seven_day"])

        let claudeHotOpus = [
            SubscriptionWindow(id: "five_hour", duration: 18_000, usedPercent: 42),
            SubscriptionWindow(id: "seven_day", duration: 604_800, usedPercent: 18),
            SubscriptionWindow(id: "seven_day_opus", name: "Opus", duration: 604_800, usedPercent: 95),
        ]
        XCTAssertEqual(QuotaPresentation.panelWindows(from: claudeHotOpus, limit: 2).map(\.id),
                       ["five_hour", "seven_day_opus"])

        // 分组模型池内即使接口逆序返回，也稳定按周期从短到长排列。
        let reversedAG = [
            SubscriptionWindow(id: "gemini-weekly", name: "Gemini", duration: 604_800, usedPercent: 29),
            SubscriptionWindow(id: "gemini-5h", name: "Gemini", duration: 18_000, usedPercent: 16),
            SubscriptionWindow(id: "3p-weekly", name: "Claude / GPT", duration: 604_800, usedPercent: 0),
            SubscriptionWindow(id: "3p-5h", name: "Claude / GPT", duration: 18_000, usedPercent: 0),
        ]
        let groups = try XCTUnwrap(SubscriptionWindowGroup.groups(from: reversedAG))
        XCTAssertEqual(groups[0].windows.map(\.id), ["gemini-5h", "gemini-weekly"])
        XCTAssertEqual(groups[1].windows.map(\.id), ["3p-5h", "3p-weekly"])
    }

    func testQuotaPresentationTightestWindowTieBreakingAndResetSummary() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let inTwoHours = now.addingTimeInterval(2 * 3600)
        let inFiveDays = now.addingTimeInterval(5 * 86_400)

        // 占用率平局时优先选有重置时间、周期更短的窗口。
        let tied = [
            SubscriptionWindow(id: "weekly", duration: 604_800, usedPercent: 0, resetsAt: inFiveDays),
            SubscriptionWindow(id: "five_hour", duration: 18_000, usedPercent: 0, resetsAt: inTwoHours),
            SubscriptionWindow(id: "no_reset", duration: 18_000, usedPercent: 0, resetsAt: nil),
        ]
        XCTAssertEqual(QuotaPresentation.tightestWindow(in: tied)?.id, "five_hour")

        let previous = L10n.language
        defer { L10n.setLanguage(previous) }
        L10n.setLanguage("zh-Hans")

        // Codex 双窗口：带周期前缀，不再歧义。
        let codex = [
            SubscriptionWindow(id: "five_hour", duration: 18_000, usedPercent: 0, resetsAt: nil),
            SubscriptionWindow(id: "weekly", duration: 604_800, usedPercent: 4, resetsAt: inFiveDays),
        ]
        let codexReset = try XCTUnwrap(QuotaPresentation.resetSummary(for: codex, grouped: false, now: now))
        XCTAssertTrue(codexReset.hasPrefix("周 (7天) · "), "codex reset should include window duration: \(codexReset)")
        XCTAssertTrue(codexReset.hasSuffix(" 重置"), "codex reset should end with 重置: \(codexReset)")

        // Antigravity Gemini 组内：标明周期但不重复 Gemini 前缀。
        let gemini = [
            SubscriptionWindow(id: "gemini-5h", name: "Gemini", duration: 18_000, usedPercent: 16, resetsAt: inTwoHours),
            SubscriptionWindow(id: "gemini-weekly", name: "Gemini", duration: 604_800, usedPercent: 29, resetsAt: inFiveDays),
        ]
        let geminiReset = try XCTUnwrap(QuotaPresentation.resetSummary(for: gemini, grouped: true, now: now))
        XCTAssertTrue(geminiReset.hasPrefix("周 (7天) · "), "grouped reset should use duration only: \(geminiReset)")
        XCTAssertFalse(geminiReset.contains("Gemini"), "grouped reset should omit redundant pool title: \(geminiReset)")

        // Claude / GPT 组无重置时间：不占底部行。
        let claudeGPT = [
            SubscriptionWindow(id: "3p-5h", name: "Claude / GPT", duration: 18_000, usedPercent: 0, resetsAt: nil),
            SubscriptionWindow(id: "3p-weekly", name: "Claude / GPT", duration: 604_800, usedPercent: 0, resetsAt: nil),
        ]
        XCTAssertNil(QuotaPresentation.resetSummary(for: claudeGPT, grouped: true, now: now))

        // 单窗口账号：省略冗余周期前缀。
        let single = [SubscriptionWindow(id: "credits", duration: 604_800, usedPercent: 10, resetsAt: inFiveDays)]
        let singleReset = try XCTUnwrap(QuotaPresentation.resetSummary(for: single, grouped: false, now: now))
        XCTAssertFalse(singleReset.contains(" · "), "single-window reset should omit duration prefix: \(singleReset)")

        // 英文界面检查。
        L10n.setLanguage("en")
        let enReset = try XCTUnwrap(QuotaPresentation.resetSummary(for: gemini, grouped: true, now: now))
        XCTAssertTrue(enReset.hasPrefix("Week (7 days) · Resets "), "English reset summary: \(enReset)")
    }

    func testQuotaPresentationDisambiguationAndTooltip() {
        let codexA = SubscriptionCardGroup(cards: [SubscriptionCard(
            account: SubscriptionAccount(provider: .codex, label: "first@example.com",
                                         source: SubscriptionSource(tool: "Codex", location: "a"),
                                         credential: SubscriptionCredential(kind: .oauth, token: "t1")),
            snapshot: SubscriptionSnapshot(status: .current, windows: windows))])
        let codexB = SubscriptionCardGroup(cards: [SubscriptionCard(
            account: SubscriptionAccount(provider: .codex, label: "second@example.com",
                                         source: SubscriptionSource(tool: "Codex", location: "b"),
                                         credential: SubscriptionCredential(kind: .oauth, token: "t2")),
            snapshot: SubscriptionSnapshot(status: .stale, windows: windows, problem: .rateLimited))])
        let deepseek = SubscriptionCardGroup(cards: [SubscriptionCard(
            account: SubscriptionAccount(provider: .deepseek, label: "",
                                         source: SubscriptionSource(tool: "DSH", location: "c"),
                                         credential: SubscriptionCredential(kind: .apiKey, token: "sk-test-token-d0ea")),
            snapshot: SubscriptionSnapshot(status: .current, balances: [
                SubscriptionBalance(currency: "CNY", total: Decimal(string: "15.33"),
                                    granted: Decimal(string: "0.00"), toppedUp: Decimal(string: "15.33")),
            ]))])

        XCTAssertEqual(QuotaPresentation.disambiguatedProviders(in: [codexA, deepseek]), [])
        XCTAssertEqual(QuotaPresentation.disambiguatedProviders(in: [codexA, codexB, deepseek]), [.codex])

        let previous = L10n.language
        defer { L10n.setLanguage(previous) }
        L10n.setLanguage("zh-Hans")

        XCTAssertEqual(QuotaPresentation.accountTooltip(for: codexA), "fir…@example.com")
        let staleTip = QuotaPresentation.accountTooltip(for: codexB)
        XCTAssertTrue(staleTip.contains("sec…@example.com"))
        XCTAssertTrue(staleTip.contains("接口限流"))

        let balanceTip = QuotaPresentation.accountTooltip(for: deepseek)
        XCTAssertTrue(balanceTip.contains("API Key ····d0ea"))
        XCTAssertTrue(balanceTip.contains("总余额 · CNY"))
        XCTAssertTrue(balanceTip.contains("15.33"))
    }
}
