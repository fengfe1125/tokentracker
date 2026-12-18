import XCTest
import Observation
@testable import TokenTrackerApp
@testable import TokenTrackerCore

final class AccountWallTests: XCTestCase {
    func testFiltersIncludeStaleExpiredAndUnsupportedAccounts() {
        let groups = SubscriptionCardGroup.group(SubscriptionCard.previewCards())
        XCTAssertEqual(groups.filter(WallFilter.attention.includes).count, 4)
        XCTAssertEqual(groups.filter(WallFilter.connected.includes).count, 5)
    }

    @MainActor
    func testLocalQuotaOptInRefreshAndImmediateRemoval() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let prior = ProcessInfo.processInfo.environment["TT_UI_PREVIEW"]
        setenv("TT_UI_PREVIEW", "1", 1)
        let state = AppState(dbPath: dir.appendingPathComponent("usage.db").path)
        if let prior { setenv("TT_UI_PREVIEW", prior, 1) } else { unsetenv("TT_UI_PREVIEW") }
        let original = state.subscriptionCards
        let menu = state.quotaEntries
        let file = dir.appendingPathComponent(".claude.json")
        func write(_ percent: Int) throws {
            let reset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            let data = Data("""
            {"oauthAccount":{"accountUuid":"fixture"},"cachedUsageUtilization":{"accountUuid":"fixture",
            "fetchedAtMs":\(Date().timeIntervalSince1970 * 1000),"utilization":{"five_hour":{"utilization":\(percent),"resets_at":"\(reset)"}}}}
            """.utf8)
            try data.write(to: file)
        }
        XCTAssertFalse(state.claudeLocalQuotaEnabled)
        for percent in [22, 47] {
            try write(percent)
            let loaded = expectation(description: "Local quota \(percent)")
            withObservationTracking { _ = state.subscriptionCards } onChange: { loaded.fulfill() }
            if percent == 22 { state.claudeLocalQuotaEnabled = true } else { state.refreshQuotas(force: true) }
            await fulfillment(of: [loaded], timeout: 3)
            XCTAssertEqual(state.subscriptionCards.first(where: { $0.usesClaudeLocalQuota })?
                .snapshot.windows.first?.usedPercent, Double(percent))
            XCTAssertEqual(state.quotas.groups.map(\.id), SubscriptionCardGroup.group(state.subscriptionCards).map(\.id))
        }
        state.refreshQuotas()
        state.claudeLocalQuotaEnabled = false
        XCTAssertEqual(state.subscriptionCards, original)
        XCTAssertEqual(state.quotaEntries, menu)
    }
}
