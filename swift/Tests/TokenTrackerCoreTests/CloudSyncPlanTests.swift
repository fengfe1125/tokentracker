import Foundation
import XCTest
@testable import TokenTrackerCore

final class CloudSyncPlanTests: XCTestCase {
    private let range = "2025-01-01"..."2026-12-31"
    private let device = "local-device"

    private func record(_ id: String, second: Int = 1, prefs: CloudSyncedSettings = .init(),
                        usage: [CloudUsageDay] = []) -> CloudSyncRemoteRecord {
        .init(deviceID: id, updatedAt: "2026-12-31T05:12:0\(second).000Z",
              snapshot: .init(deviceID: id, updatedAtMs: Int64(second * 1000), settings: prefs, usage: usage))
    }

    func testNewLoginUsesLatestServerSettingsAndNeverEchoesRemoteUsage() throws {
        var remote = record("other-device", second: 3, prefs: .init(unitYi: true, scanInterval: 300),
                            usage: [.init(day: "2026-12-31", tool: "pi", tokens: 40, cost: nil)])
        // A local clock far ahead of the server cannot choose the winning preferences.
        remote.snapshot.updatedAtMs = 1
        let older = record(device, second: 1, prefs: .init(terminalApp: "iterm"))
        let local = record(device, second: 6, prefs: .init(terminalApp: "terminal"),
                           usage: [.init(day: "2026-12-30", tool: "codex", tokens: 5, cost: 1)])
        let plan = try CloudSyncPlan(local: local.snapshot, records: [remote, older], newLogin: true, range: range)
        XCTAssertEqual(plan.deviceCount, 2)
        XCTAssertEqual(plan.settings, remote.snapshot.settings)
        XCTAssertEqual(plan.revision, remote.updatedAt)
        XCTAssertEqual(plan.upload?.usage, local.snapshot.usage)
        XCTAssertEqual(plan.upload?.settings, remote.snapshot.settings)
        XCTAssertEqual(plan.remoteTokens, 40)
        XCTAssertEqual(plan.otherDevices, remote.snapshot.usage)
    }

    func testLocalFieldChangesWinAndSubsequentIdenticalSnapshotSkipsWrite() throws {
        let previous = record(device)
        let other = record("other-device", second: 3, prefs: .init(unitYi: true, terminalApp: "iterm",
                                                                  scanInterval: 300, language: "en"))
        var local = previous.snapshot
        local.settings.terminalApp = "ghostty"
        local.settings.updateBeta = true
        let sync = try CloudSyncPlan(local: local, records: [previous, other], newLogin: false, range: range)
        let combined = CloudSyncedSettings(unitYi: true, terminalApp: "ghostty", scanInterval: 300,
                                           updateBeta: true, language: "en")
        XCTAssertEqual(sync.settings, combined)
        let current = try XCTUnwrap(sync.upload)
        XCTAssertEqual(current.settings, combined)
        var next = current
        next.updatedAtMs += 120_000
        let noChange = try CloudSyncPlan(local: next, records: [
            .init(deviceID: device, updatedAt: "2026-12-31T05:12:04.001Z", snapshot: current), other
        ], newLogin: false, range: range)
        XCTAssertNil(noChange.upload)
        XCTAssertEqual(noChange.settings, combined)
    }

    func testCommittedInitialUploadReceiptKeepsLaterLocalEditOnNewLogin() throws {
        let remote = record("other-device", second: 3,
                            prefs: .init(terminalApp: "iterm"))
        let firstUpload = record(device, second: 1,
                                 prefs: .init(terminalApp: "auto"))
        let local = record(device, second: 6,
                           prefs: .init(terminalApp: "terminal"))
        let pending = CloudPendingPreferences(
            deviceRevision: "empty",
            baseline: .init(terminalApp: "iterm"),
            initialUploadAtMs: firstUpload.snapshot.updatedAtMs
        )
        let plan = try CloudSyncPlan(local: local.snapshot,
                                     records: [remote, firstUpload],
                                     newLogin: true,
                                     range: range,
                                     pending: pending)
        XCTAssertEqual(plan.settings.terminalApp, "terminal")
        XCTAssertEqual(plan.upload?.settings.terminalApp, "terminal")
    }

    func testSummaryWindowHasExactly730LocalCalendarDaysAndFiltersUnallocatedUsage() throws {
        let tmp = try TempDir()
        let path = tmp.path("fixture.db")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 12, day: 31, hour: 13)))
        let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -729, to: calendar.startOfDay(for: now)))
        let firstMs = Int64(start.timeIntervalSince1970) * 1000
        let nowMs = Int64(now.timeIntervalSince1970) * 1000
        let store = try UsageStore(path: path)
        try store.putEvent(tool: "codex", srcKey: "first", ts: firstMs, input: 20, cost: 0.1)
        try store.putEvent(tool: "codex", srcKey: "previous", ts: firstMs - 1, input: 30)
        try store.putEvent(tool: "pi", srcKey: "later", ts: nowMs + 1, input: 400)
        try store.putEvent(tool: "pi", srcKey: "now", ts: nowMs, input: 5, cost: 0.8)
        try store.putEvent(tool: "pi", srcKey: "same-day", ts: nowMs, output: 10,
                           timeQuality: "observed", intervalStart: nowMs - 15_000)
        try store.putEvent(tool: "pi", srcKey: "multiple-days", ts: nowMs, output: 50,
                           timeQuality: "observed", intervalStart: nowMs - 86_400_000)
        try store.conn.commit()
        let remote = record("other-device", usage: [
            .init(day: "2024-12-31", tool: "pi", tokens: 10, cost: nil),
            .init(day: "2025-01-01", tool: "pi", tokens: 39, cost: 0.5),
            .init(day: "2027-01-01", tool: "pi", tokens: 30, cost: nil)
        ])
        let plan = try CloudSyncPlan.make(path: path, deviceID: device, settings: .init(),
                                          records: [remote], newLogin: false, now: now)
        XCTAssertEqual(plan.upload?.usage, [
            .init(day: "2025-01-01", tool: "codex", tokens: 20, cost: 0.1),
            .init(day: "2026-12-31", tool: "pi", tokens: 15, cost: nil)
        ])
        XCTAssertEqual(plan.remoteTokens, 39)
        XCTAssertEqual(try store.conn.scalarInt("SELECT COUNT(*) FROM usage_events"), 6)
    }

    func testMixedDeviceCostsKeepOnlyLatestKnownAmountsWithoutEchoingThisMac() throws {
        func snapshot(_ id: String, _ cost: Double?, second: Int = 2) -> CloudSyncRemoteRecord {
            record(id, second: second, usage: [.init(day: "2026-12-31", tool: "codex", tokens: 10, cost: cost)])
        }
        let mine = snapshot(device, 50)
        let stale = snapshot("device-b", 100, second: 1)
        func merge(_ a: Double?, _ b: Double?, _ c: Double?) throws -> CloudUsageDay {
            let records = [mine, snapshot("device-b", b), snapshot("device-a", a), stale, snapshot("device-c", c)]
            let plan = try CloudSyncPlan(local: mine.snapshot, records: records, newLogin: false, range: range)
            XCTAssertNil(plan.upload)
            XCTAssertEqual(plan.remoteTokens, 30)
            XCTAssertEqual(plan.otherDevices.count, 1)
            let row = try XCTUnwrap(plan.otherDevices.first)
            XCTAssertEqual(row.tokens, 30)
            return row
        }

        for row in try [merge(nil, 1, 2), merge(1, nil, 2), merge(1, 2, nil)] {
            XCTAssertNil(row.cost)
            XCTAssertEqual(row.knownCost, 3)
        }
        let free = try merge(nil, 0, nil)
        XCTAssertNil(free.cost)
        XCTAssertEqual(free.knownCost, 0)
        XCTAssertNil(try merge(nil, nil, nil).knownCost)
        let complete = try merge(1, 0, 2)
        XCTAssertEqual(complete.cost, 3)
        XCTAssertEqual(complete.knownCost, 3)
        XCTAssertNil(complete.partialCost)
    }

    func testDuplicateDevicesAreReplacedAndOutOfRangeTotalsAreRejected() throws {
        let a = record("device-a", usage: [.init(day: "2025-02-01", tool: "codex", tokens: 1, cost: 0.25)])
        var next = record("device-a", second: 2, usage: a.snapshot.usage)
        next.snapshot.usage[0].tokens = 3
        let plan = try CloudSyncPlan(local: record(device).snapshot, records: [next, a], newLogin: false, range: range)
        XCTAssertEqual(plan.remoteTokens, 3)
        XCTAssertEqual(plan.deviceCount, 2)
        let big = record("device-b", usage: [
            .init(day: "2025-02-01", tool: "codex", tokens: 9_007_199_254_740_991, cost: 0.5)
        ])
        let total = try CloudSyncPlan(local: record(device).snapshot, records: [big, next],
                                      newLogin: false, range: range)
        XCTAssertEqual(total.remoteTokens, 9_007_199_254_740_994)
        var invalid = big
        invalid.snapshot.usage[0].tokens = .max
        XCTAssertThrowsError(try CloudSyncPlan(local: record(device).snapshot,
                                              records: [invalid, next], newLogin: false, range: range))
    }
}
