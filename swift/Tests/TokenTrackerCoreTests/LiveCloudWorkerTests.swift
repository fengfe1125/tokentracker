import Foundation
import XCTest
@testable import TokenTrackerCore

/// Opt in with TT_LIVE_CLOUD_WORKER=1 and a local Wrangler instance, never a production host.
/// Wrangler writes a simulated message asynchronously. Match the request
/// reference instead of relying on file order, so simultaneous runs cannot exchange codes.
final class LiveCloudWorkerTests: XCTestCase {
    private func localCode(challenge: String) throws -> String? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../web/worker/.wrangler/tmp/email").standardizedFileURL
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return nil // Miniflare may not create the directory until its first delivery.
        }
        for case let file as URL in files where file.lastPathComponent.hasSuffix("@example.test.txt") {
            guard file.deletingLastPathComponent().lastPathComponent == "email-text",
                  let message = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let lines = message.split(whereSeparator: \.isNewline)
            guard lines.contains(Substring("Request: " + challenge)),
                  let code = lines.first(where: { $0.wholeMatch(of: /[0-9]{4}/) != nil }) else { continue }
            return String(code)
        }
        return nil
    }

    private func login(_ client: CloudSyncClient, email: String) async throws -> CloudAccountSession {
        let challenge = try client.requestCode(email: email)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let code = try localCode(challenge: challenge) {
                let session = try client.signIn(email: email, challengeID: challenge, code: code)
                XCTAssertEqual(session.pendingInitialSync, true)
                XCTAssertThrowsError(try client.signIn(email: email, challengeID: challenge, code: code).userID) {
                    XCTAssertEqual($0 as? CloudAccountError, .invalidCode)
                }
                return session
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TestFailure.missingSimulatedEmail
    }

    private enum TestFailure: Error { case missingSimulatedEmail }

    func testCodeDeviceSyncAndIsolation() async throws {
        #if !DEBUG
        throw XCTSkip("The local HTTP integration requires a debug build.")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TT_LIVE_CLOUD_WORKER"] == "1",
                          "Opt-in local Cloudflare Worker integration")
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8799"))
        let client = CloudSyncClient(configuration: .init(baseURL: endpoint))
        let email = UUID().uuidString.lowercased() + "@example.test"
        let otherEmail = UUID().uuidString.lowercased() + "@example.test"
        var first = try await login(client, email: email)
        defer { client.signOut(first) }
        // Bind the second login to the actual per-email cooldown. Confirm the gate
        // and use the interval for independent checks of persistence and isolation.
        let allowedAgain = ContinuousClock.now.advanced(by: .seconds(60))
        XCTAssertThrowsError(try client.requestCode(email: email).count) {
            XCTAssertEqual($0 as? CloudAccountError, .server(status: 429, message: "rate_limited"))
        }
        let other = try await login(client, email: otherEmail)
        defer { client.signOut(other) }
        XCTAssertNotEqual(first.userID, other.userID)
        let tmp = try TempDir()
        let store = CloudAccountStore(path: tmp.path("session.json"))
        XCTAssertTrue(store.save(first))
        XCTAssertTrue(store.load(for: client.configuration) == first)
        let now = Date()
        let day = now.formatted(.iso8601.year().month().day())
        let timestamp = Int64(now.timeIntervalSince1970 * 1000)
        var snapshot = CloudSyncSnapshot(deviceID: UUID().uuidString, updatedAtMs: timestamp,
                                         settings: CloudSyncedSettings(unitYi: true),
                                         usage: [CloudUsageDay(day: day, tool: "codex", tokens: 120, cost: nil)])
        XCTAssertTrue(try client.pull(session: first).isEmpty)
        try client.push(snapshot, session: first, ifMatch: "empty")
        let initialVersion = try XCTUnwrap(client.pull(session: first).first?.updatedAt)
        XCTAssertTrue(try client.pull(session: other).isEmpty)
        var independent = snapshot
        independent.usage[0].tokens = 17
        try client.push(independent, session: other, ifMatch: "empty")
        snapshot.updatedAtMs += 1
        snapshot.usage[0].tokens = 130
        XCTAssertThrowsError(try client.push(snapshot, session: first, ifMatch: "empty")) {
            XCTAssertEqual($0 as? CloudAccountError, .server(status: 412, message: "version_changed"))
        }
        try client.push(snapshot, session: first, ifMatch: initialVersion)
        let nextVersion = try XCTUnwrap(client.pull(session: first).first?.updatedAt)
        XCTAssertGreaterThan(nextVersion, initialVersion)
        try client.push(snapshot, session: first, ifMatch: nextVersion)
        XCTAssertEqual(try client.pull(session: first).map(\.snapshot), [snapshot])
        XCTAssertEqual(try client.pull(session: other).map(\.snapshot), [independent])
        let previous = first
        first = try client.refresh(previous)
        XCTAssertTrue(first.refreshToken != previous.refreshToken)
        XCTAssertEqual(first.pendingInitialSync, true)
        XCTAssertThrowsError(try client.refresh(previous).userID) {
            XCTAssertEqual($0 as? CloudAccountError, .unauthorized)
        }
        XCTAssertThrowsError(try client.pull(session: previous)) {
            XCTAssertEqual($0 as? CloudAccountError, .unauthorized)
        }
        try await Task.sleep(until: allowedAgain, clock: .continuous)
        let second = try await login(client, email: email)
        defer { client.signOut(second) }
        XCTAssertEqual(second.userID, first.userID)
        let loaded = try client.pull(session: second)
        XCTAssertEqual(loaded.map(\.snapshot), [snapshot])
        let priorVersion = try XCTUnwrap(loaded.first?.updatedAt)
        var secondDevice = snapshot
        secondDevice.deviceID = UUID().uuidString
        secondDevice.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        secondDevice.settings.terminalApp = "iterm"
        secondDevice.usage[0] = CloudUsageDay(day: day, tool: "claude", tokens: 333, cost: 1.25)
        secondDevice.usage.append(CloudUsageDay(day: day, tool: "codex", tokens: 12, cost: 0.75))
        try client.push(secondDevice, session: second, ifMatch: priorVersion)
        // Device one still has the previous version. It cannot undo device two's update.
        var stale = snapshot
        stale.updatedAtMs += 2
        stale.settings.language = "en"
        XCTAssertThrowsError(try client.push(stale, session: first, ifMatch: priorVersion)) {
            XCTAssertEqual($0 as? CloudAccountError, .server(status: 412, message: "version_changed"))
        }
        let synced = try client.pull(session: first)
        XCTAssertEqual(synced.count, 2)
        XCTAssertEqual(synced.first { $0.deviceID == secondDevice.deviceID }?.snapshot, secondDevice)
        XCTAssertEqual(synced.first { $0.deviceID == snapshot.deviceID }?.snapshot, snapshot)
        // A third Mac can plot the priced part without treating it as the full cost or uploading it.
        let observer = CloudSyncSnapshot(deviceID: UUID().uuidString, updatedAtMs: timestamp,
                                         settings: .init(), usage: [])
        let view = try CloudSyncPlan(local: observer, records: synced, newLogin: true, range: day...day)
        let codex = try XCTUnwrap(view.otherDevices.first { $0.tool == "codex" })
        XCTAssertEqual(codex.tokens, 142)
        XCTAssertNil(codex.cost)
        XCTAssertEqual(codex.knownCost, 0.75)
        XCTAssertEqual(view.upload?.usage, [])
        let retry = try CloudSyncPlan(local: stale, records: synced, newLogin: false, range: day...day)
        let merged = try XCTUnwrap(retry.upload)
        XCTAssertEqual(merged.settings.language, "en")
        XCTAssertEqual(merged.settings.terminalApp, "iterm")
        try client.push(merged, session: first, ifMatch: retry.revision)
        XCTAssertEqual(try client.pull(session: second).first { $0.deviceID == merged.deviceID }?.snapshot, merged)
        XCTAssertTrue(client.signOut(second))
        XCTAssertThrowsError(try client.pull(session: second)) {
            XCTAssertEqual($0 as? CloudAccountError, .unauthorized)
        }
        XCTAssertThrowsError(try client.refresh(second).userID) {
            XCTAssertEqual($0 as? CloudAccountError, .unauthorized)
        }
        XCTAssertEqual(try client.pull(session: first).count, 2)
        XCTAssertEqual(try client.pull(session: other).map(\.snapshot), [independent])
        XCTAssertTrue(store.clear())
        #endif
    }
}
