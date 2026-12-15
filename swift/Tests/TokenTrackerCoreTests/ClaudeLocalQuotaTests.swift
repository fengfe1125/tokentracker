import XCTest
@testable import TokenTrackerCore

final class ClaudeLocalQuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1797279608)
    private func read(id: String = "A", age: Double = 1, five: String = "64", reset: String = "2026-12-14T21:50:00.093669+00:00") throws -> SubscriptionCard? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(".claude.json")
        let data = Data("""
        {"oauthAccount":{"accountUuid":"A","organizationType":"claude_pro","emailAddress":"test@example.com"},
         "cachedUsageUtilization":{"accountUuid":"\(id)","fetchedAtMs":\((now.timeIntervalSince1970 - age)*1000),
          "utilization":{"five_hour":{"utilization":\(five),"resets_at":"\(reset)"},
          "seven_day":{"utilization":50,"resets_at":"2026-12-17T11:00:00Z"},"seven_day_opus":null,"limits":[],"member_dashboard_available":true}}}
        """.utf8)
        try data.write(to: file)
        let card = ClaudeLocalQuota.read(home: dir.path, env: [:], now: now)
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [".claude.json"])
        return card
    }

    func testReadOnlyAccountBoundSnapshot() throws {
        let card = try XCTUnwrap(read())
        XCTAssertTrue(card.usesClaudeLocalQuota)
        XCTAssertNil(card.account.credential)
        XCTAssertEqual(card.snapshot.plan, "Pro")
        XCTAssertEqual(card.snapshot.windows.compactMap(\.usedPercent), [64, 50])
        XCTAssertNil(try read(id: "B"))
        XCTAssertNil(try read(age: 86401))
        XCTAssertEqual(try read(age: 901)?.snapshot.status, .stale)
        XCTAssertEqual(try read(five: "null")?.snapshot.windows.map(\.id), ["seven_day"])
        XCTAssertEqual(try read(reset: "2026-12-14T19:00:00Z")?.snapshot.windows.map(\.id), ["seven_day"])
    }

    func testMergeKeepsStoredIdentityAndExplicitSelection() throws {
        let local = try XCTUnwrap(read())
        var saved = local
        saved.account.id = "stored"
        saved.account.isAutoDiscovered = false
        saved.account.sources = [.init(tool: "TokenTracker", location: "login")]
        saved.snapshot = .init(status: .failed)
        let cards = ClaudeLocalQuota.adding(local, to: [saved])
        XCTAssertEqual(cards.map(\.id), ["stored"])
        XCTAssertTrue(cards[0].usesClaudeLocalQuota)
        XCTAssertFalse(cards[0].account.isAutoDiscovered)
        saved.account.providerAccountID = "B"
        let separate = ClaudeLocalQuota.adding(local, to: [saved])
        XCTAssertEqual(separate.count, 2)
        XCTAssertEqual(SubscriptionService.menuBarCard(separate, provider: .claude)?.id, "stored")
    }

    func testNewerUsableQuotaWinsEvenWhenBothAreStale() throws {
        var saved = try XCTUnwrap(read(age: 1000, five: "80"))
        saved.account.id = "stored"
        saved.account.sources = []
        let older = try XCTUnwrap(read(age: 3600, five: "40"))
        XCTAssertEqual(ClaudeLocalQuota.adding(older, to: [saved]), [saved])
        XCTAssertEqual(ClaudeLocalQuota.adding(try read(age: 1000), to: [saved]), [saved])
        let newer = try XCTUnwrap(read(age: 920, five: "85"))
        let merged = ClaudeLocalQuota.adding(newer, to: [saved])
        XCTAssertEqual(merged.first?.snapshot, newer.snapshot)
        XCTAssertEqual(merged.first?.id, "stored")
        XCTAssertEqual(SubscriptionService.menuBarCard(merged, provider: .claude)?.snapshot, newer.snapshot)
    }
}
