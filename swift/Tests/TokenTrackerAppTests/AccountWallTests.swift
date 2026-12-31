import XCTest
import Observation
import SwiftUI
@testable import TokenTrackerApp
@testable import TokenTrackerCore

final class AccountWallTests: XCTestCase {
    @MainActor
    func testVerificationCodeRequiresExactlyFourASCIIDigits() {
        XCTAssertEqual(CloudAccountCard.verificationCode(" 0007\n"), "0007")
        for input in ["", "123", "12345", "12345678", "12-34", "12 34", "１２３４", "x1234"] {
            XCTAssertNil(CloudAccountCard.verificationCode(input), input)
        }
    }

    @MainActor
    func testNarrowCloudCardFitsBothLanguagesBeforeAndAfterRequestingCode() async throws {
        let original = L10n.language
        defer { L10n.setLanguage(original) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let reply = try JSONEncoder().encode(["challenge_id": String(repeating: "x", count: 43)])
        let client = CloudSyncClient(configuration: .init(baseURL: URL(string: "https://cloud.example.test"))) { _ in
            (202, reply, nil)
        }
        let model = CloudAccountModel(path: dir.appendingPathComponent("usage.db").path,
                                      store: CloudAccountStore(path: dir.appendingPathComponent("session.json").path),
                                      client: client, deviceID: { "fixture-device" })
        let email = String(repeating: "a", count: 64) + "@example.test"
        for pending in [false, true] {
            if pending {
                model.requestCode(email: email)
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while model.phase.busy && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertEqual(model.pendingEmail, email)
            }
            for locale in ["zh-Hans", "en"] {
                L10n.setLanguage(locale)
                for width: CGFloat in [820, 1080] {
                    let host = NSHostingView(rootView: CloudAccountCard(model: model)
                        .frame(width: width - 2 * Metrics.pagePadding))
                    let height = host.fittingSize.height
                    XCTAssertGreaterThan(height, 48)
                    XCTAssertLessThan(height, 144, "Unexpectedly tall card for \(locale), \(width), pending \(pending)")
                }
            }
        }
    }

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
