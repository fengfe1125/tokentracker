import Foundation
import XCTest
@testable import TokenTrackerApp
@testable import TokenTrackerCore

/// All requests terminate here, including the detached revocation after sign-out.
/// A gate holds only one reply. Other requests can finish while that reply is pending.
private final class AccountWorkerStub: @unchecked Sendable {
    struct Reply: Sendable {
        let status: Int
        let data: Data
        let gate: DispatchSemaphore?

        init(_ status: Int, _ text: String = "", gate: DispatchSemaphore? = nil) {
            self.status = status
            data = Data(text.utf8)
            self.gate = gate
        }

        init(records: [CloudSyncRemoteRecord], gate: DispatchSemaphore? = nil) throws {
            status = 200
            data = try JSONEncoder().encode(records)
            self.gate = gate
        }

        static let ok = Reply(200, #"{"ok":true}"#)
        static let conflict = Reply(412, #"{"error":"version_changed"}"#)
        static func authenticated(gate: DispatchSemaphore? = nil) -> Reply {
            let access = String(repeating: "c", count: 43)
            let refresh = String(repeating: "d", count: 43)
            return Reply(200, """
                {"user":{"id":"user-1","email":"test@example.test"},"access_token":"\(access)",
                 "refresh_token":"\(refresh)","expires_in":3600}
                """, gate: gate)
        }
    }

    private let lock = NSLock()
    private var received: [URLRequest] = []
    private let replies: [Reply]
    init(_ replies: [Reply]) { self.replies = replies }

    var requests: [URLRequest] { lock.withLock { received } }
    var routes: [String] {
        requests.map { ($0.httpMethod ?? "") + " " + ($0.url?.path ?? "") }
    }

    func send(_ request: URLRequest) -> (Int, Data?, Error?) {
        let index = lock.withLock {
            received.append(request)
            return received.count - 1
        }
        guard replies.indices.contains(index) else {
            XCTFail("Unexpected additional request to \(request.url?.path ?? "")")
            return (500, nil, nil)
        }
        let reply = replies[index]
        if let gate = reply.gate, gate.wait(timeout: .now() + 5) == .timedOut {
            XCTFail("Timed out waiting to release stub response")
            return (500, nil, nil)
        }
        return (reply.status, reply.data, nil)
    }
}

@MainActor
final class CloudAccountModelTests: XCTestCase {
    private typealias Reply = AccountWorkerStub.Reply
    private let config = CloudSyncConfiguration(baseURL: URL(string: "https://sync.example.test"))
    private let deviceID = "local-device"
    private let sourceDate = Date().addingTimeInterval(-86_400)
    private var settings = CloudSyncedSettings()
    private var usage: [CloudUsageDay] = []
    private var session: CloudAccountSession {
        CloudAccountSession(userID: "user-1", email: "test@example.test",
                            accessToken: String(repeating: "a", count: 43),
                            refreshToken: String(repeating: "b", count: 43),
                            expiresAtMs: .max, serverID: config.serverID)
    }

    private func makeStore(account: CloudAccountSession?) throws -> CloudAccountStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let store = CloudAccountStore(path: directory.appendingPathComponent("session.json").path)
        if let account { XCTAssertTrue(store.save(account)) }
        return store
    }

    private func makeModel(_ worker: AccountWorkerStub, store: CloudAccountStore) -> CloudAccountModel {
        let db = URL(fileURLWithPath: store.path).deletingLastPathComponent().appendingPathComponent("usage.db")
        let client = CloudSyncClient(configuration: config, transport: worker.send)
        let model = CloudAccountModel(path: db.path, store: store, client: client, deviceID: { [deviceID] in deviceID })
        model.readSettings = { self.settings }
        model.applySettings = { self.settings = $0; return true }
        model.showUsage = { self.usage = $0 }
        return model
    }

    /// Use a recent source day so CloudSyncPlan exercises its real rolling history.
    private func record(_ device: String, _ revision: Int, settings: CloudSyncedSettings = .init(),
                        tokens: Int64? = nil) -> CloudSyncRemoteRecord {
        let date = sourceDate
        let rows = tokens.map {
            [CloudUsageDay(day: date.formatted(.iso8601.year().month().day()),
                           tool: "codex", tokens: $0, cost: nil)]
        } ?? []
        let snapshot = CloudSyncSnapshot(deviceID: device, updatedAtMs: Int64(date.timeIntervalSince1970 * 1000),
                                         settings: settings, usage: rows)
        let version = String(date.ISO8601Format().prefix(19)) + ".00\(revision)Z"
        return CloudSyncRemoteRecord(deviceID: device, updatedAt: version, snapshot: snapshot)
    }

    private enum TestFailure: Error { case timeout }
    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for model or transport event", file: file, line: line)
                throw TestFailure.timeout
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testCodeRequestsAndVerificationCoalesceAcrossCooldownAndRetry() async throws {
        let challenge = String(repeating: "x", count: 43)
        let worker = AccountWorkerStub([
            Reply(202, #"{"challenge_id":"\#(challenge)"}"#),
            Reply(400, #"{"error":"invalid_code"}"#), .authenticated(), Reply(200, "[]"), .ok,
        ])
        let store = try makeStore(account: nil)
        let model = makeModel(worker, store: store)
        let start = Date()
        model.requestCode(email: " TEST@EXAMPLE.TEST ")
        model.requestCode(email: session.email)
        try await until { !model.phase.busy }
        XCTAssertEqual(model.pendingEmail, session.email)
        XCTAssertGreaterThanOrEqual(model.resendAfter.timeIntervalSince(start), 60)
        model.requestCode(email: session.email)
        XCTAssertEqual(model.phase, .idle)
        model.signIn(code: "0001")
        model.signIn(code: "0001")
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertEqual(model.pendingEmail, session.email)
        XCTAssertNil(store.load())
        model.signIn(code: "0002")
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNotNil(model.lastSuccess)
        XCTAssertNil(model.pendingEmail)
        XCTAssertEqual(store.load(for: config)?.userID, session.userID)
        XCTAssertNil(store.load(for: config)?.pendingInitialSync)
        model.syncIfDue()
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(worker.routes, ["POST /v1/auth/code", "POST /v1/auth/verify", "POST /v1/auth/verify",
                                       "GET /v1/sync", "PUT /v1/sync"])
    }

    func testUnauthorizedRotatesBeforeFailedUploadThenRestartRestoresCloudPreferences() async throws {
        var account = session
        account.pendingInitialSync = true
        let store = try makeStore(account: account)
        let remote = CloudSyncedSettings(unitYi: true, terminalApp: "iterm")
        let worker = AccountWorkerStub([
            Reply(401), .authenticated(), Reply(200, "[]"), Reply(503),
            try Reply(records: [record(deviceID, 1), record("remote-device", 2, settings: remote)]), .ok,
        ])
        let model = makeModel(worker, store: store)
        model.sync()
        model.sync()
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.lastSuccess)
        let persisted = try XCTUnwrap(store.load(for: config))
        XCTAssertTrue(persisted.refreshToken != account.refreshToken)
        XCTAssertTrue(model.session == persisted)
        XCTAssertEqual(persisted.pendingInitialSync, true)
        let body = try XCTUnwrap(worker.requests.last?.httpBody)
        let attempted = try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: body)
        XCTAssertEqual(persisted.pendingPreferences?.initialUploadAtMs, attempted.snapshot.updatedAtMs)
        XCTAssertTrue(worker.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer " + persisted.accessToken)
        // A fresh model must not treat the previous account's local setting as a new edit.
        settings.terminalApp = "terminal"
        let restarted = makeModel(worker, store: CloudAccountStore(path: store.path))
        restarted.syncIfDue()
        try await until { !restarted.phase.busy }
        XCTAssertEqual(restarted.phase, .idle)
        XCTAssertEqual(settings, remote)
        XCTAssertNotNil(restarted.lastSuccess)
        XCTAssertNil(restarted.session?.pendingInitialSync)
        XCTAssertNil(try XCTUnwrap(store.load(for: config)).pendingInitialSync)
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "POST /v1/auth/refresh", "GET /v1/sync",
                                       "PUT /v1/sync", "GET /v1/sync", "PUT /v1/sync"])
    }

    func testRejectedRefreshClearsTheSessionAndPreviouslyVisibleUsage() async throws {
        let store = try makeStore(account: session)
        let worker = AccountWorkerStub([
            try Reply(records: [record(deviceID, 1), record("remote-device", 2, tokens: 43)]),
            Reply(401), Reply(401),
        ])
        let model = makeModel(worker, store: store)
        model.sync()
        try await until { !model.phase.busy }
        XCTAssertEqual(usage.map(\.tokens), [43])
        XCTAssertEqual(model.deviceCount, 2)
        XCTAssertNotNil(model.lastSuccess)
        model.sync()
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.session)
        XCTAssertNil(store.load())
        XCTAssertNil(model.lastSuccess)
        XCTAssertEqual(model.deviceCount, 0)
        XCTAssertTrue(usage.isEmpty)
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "GET /v1/sync", "POST /v1/auth/refresh"])
    }

    func testLogoutDuringPullDiscardsLateUsageAndSettingsWithoutUploading() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let store = try makeStore(account: session)
        let remote = record("remote-device", 1, settings: .init(unitYi: true), tokens: 100)
        let worker = AccountWorkerStub([try Reply(records: [remote], gate: gate), .ok])
        var model: CloudAccountModel? = makeModel(worker, store: store)
        let finished = { [weak model] in model == nil }
        model?.sync()
        try await until { worker.requests.count == 1 }
        model?.signOut()
        XCTAssertTrue(usage.isEmpty)
        XCTAssertNil(model?.session)
        XCTAssertNil(store.load())
        // The cancelled sync owns the last strong reference until it processes the late reply.
        model = nil
        try await until { worker.requests.count == 2 }
        gate.signal()
        try await until(finished)
        XCTAssertFalse(settings.unitYi)
        XCTAssertTrue(usage.isEmpty)
        XCTAssertNil(store.load())
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "POST /v1/auth/logout"])
    }

    func testLogoutDuringRotationRevokesBothCredentialsWithoutRestoringTheSession() async throws {
        var expired = session
        expired.expiresAtMs = 1
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let store = try makeStore(account: expired)
        let worker = AccountWorkerStub([.authenticated(gate: gate), .ok, .ok])
        let model = makeModel(worker, store: store)
        model.sync()
        try await until { worker.requests.count == 1 }
        model.signOut()
        try await until { worker.requests.count == 2 }
        gate.signal()
        try await until { worker.requests.count == 3 }
        XCTAssertNil(model.session)
        XCTAssertNil(store.load())
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(worker.routes, ["POST /v1/auth/refresh", "POST /v1/auth/logout", "POST /v1/auth/logout"])
        let logouts = worker.requests.dropFirst().compactMap { $0.value(forHTTPHeaderField: "Authorization") }
        XCTAssertEqual(Set(logouts).count, 2)
    }

    func testFailedSettingsPersistencePreventsUploadAndAllowsRetry() async throws {
        let store = try makeStore(account: session)
        let remote = record("remote-device", 1, settings: .init(unitYi: true), tokens: 87)
        let pull = try Reply(records: [remote])
        let worker = AccountWorkerStub([pull, pull, .ok])
        let model = makeModel(worker, store: store)
        model.applySettings = { _ in false }
        model.sync()
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.lastSuccess)
        XCTAssertTrue(usage.isEmpty)
        XCTAssertEqual(worker.routes, ["GET /v1/sync"])
        model.applySettings = { self.settings = $0; return true }
        model.sync()
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(settings.unitYi)
        XCTAssertEqual(usage.map(\.tokens), [87])
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "GET /v1/sync", "PUT /v1/sync"])
    }

    func testConflictRepullsAndPreservesEditsMadeBeforeAndDuringSync() async throws {
        let store = try makeStore(account: session)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let previous = record(deviceID, 1)
        let first = record("remote-device", 2, settings: .init(terminalApp: "terminal"))
        let latest = record("remote-device", 3, settings: .init(unitYi: true, terminalApp: "iterm", scanInterval: 300),
                            tokens: 55)
        let worker = AccountWorkerStub([
            try Reply(records: [previous, first]), Reply(412, #"{"error":"version_changed"}"#, gate: gate),
            try Reply(records: [previous, latest]), .ok,
        ])
        settings.language = "en"
        let model = makeModel(worker, store: store)
        model.sync()
        try await until { worker.requests.count == 2 }
        XCTAssertEqual(settings.terminalApp, "terminal")
        settings.scanInterval = 600
        gate.signal()
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "PUT /v1/sync", "GET /v1/sync", "PUT /v1/sync"])
        let uploads = worker.requests.filter { $0.httpMethod == "PUT" }
        XCTAssertEqual(uploads.map { $0.value(forHTTPHeaderField: "If-Match") },
                       ["\"\(first.updatedAt)\"", "\"\(latest.updatedAt)\""])
        let last = try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: XCTUnwrap(uploads.last?.httpBody))
        XCTAssertEqual(last.snapshot.settings, .init(unitYi: true, terminalApp: "iterm", scanInterval: 600, language: "en"))
        XCTAssertEqual(settings, last.snapshot.settings)
        XCTAssertTrue(last.snapshot.usage.isEmpty)
        XCTAssertEqual(usage.map(\.tokens), [55])
    }

    func testConflictReplacesPartialCostsAndUploadsOnlyTheLocalLedger() async throws {
        let store = try makeStore(account: session)
        let db = URL(fileURLWithPath: store.path).deletingLastPathComponent().appendingPathComponent("usage.db")
        let ledger = try UsageStore(path: db.path)
        try ledger.putEvent(tool: "codex", srcKey: "local", ts: Int64(sourceDate.timeIntervalSince1970 * 1000),
                            input: 15, cost: 0.25)
        let local = try XCTUnwrap(ledger.cloudUsageSnapshot().first)
        func remote(_ device: String, _ revision: Int, tokens: Int64, cost: Double?) -> CloudSyncRemoteRecord {
            var value = record(device, revision)
            value.snapshot.usage = [CloudUsageDay(day: local.day, tool: local.tool, tokens: tokens, cost: cost)]
            return value
        }
        let unpriced = remote("remote-unpriced", 1, tokens: 7, cost: nil)
        let first = remote("remote-priced", 2, tokens: 90, cost: 1)
        let latest = remote("remote-priced", 3, tokens: 20, cost: 2)
        let worker = AccountWorkerStub([
            try Reply(records: [first, unpriced]), .conflict,
            try Reply(records: [unpriced, latest]), .ok,
        ])
        let model = makeModel(worker, store: store)
        model.sync()
        try await until { !model.phase.busy }

        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "PUT /v1/sync", "GET /v1/sync", "PUT /v1/sync"])
        XCTAssertEqual(usage.map(\.id), [local.id])
        let merged = try XCTUnwrap(usage.first)
        XCTAssertEqual(merged.tokens, 27)
        XCTAssertNil(merged.cost)
        XCTAssertEqual(merged.knownCost, 2)
        for request in worker.requests where request.httpMethod == "PUT" {
            let body = try XCTUnwrap(request.httpBody)
            let sent = try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: body)
            XCTAssertEqual(sent.snapshot.usage, [local])
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("partialCost"))
        }
        XCTAssertEqual(try ledger.cloudUsageSnapshot(), [local])
    }

    func testRepeatedConflictsStopAfterTwoRetriesWithoutClearingSession() async throws {
        let store = try makeStore(account: session)
        let worker = AccountWorkerStub(Array(repeating: [Reply(200, "[]"), .conflict], count: 3).flatMap { $0 })
        let model = makeModel(worker, store: store)
        model.sync()
        try await until { !model.phase.busy }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.lastSuccess)
        XCTAssertTrue(model.session == session)
        XCTAssertEqual(worker.routes, Array(repeating: ["GET /v1/sync", "PUT /v1/sync"], count: 3).flatMap { $0 })
    }

    func testRestartAfterFailedUploadDoesNotRepublishSupersededRemoteSetting() async throws {
        try await checkFailedUploadRecovery(editLocalTerminal: false)
    }

    func testRestartAfterFailedUploadPublishesOnlyAnActualLocalEdit() async throws {
        try await checkFailedUploadRecovery(editLocalTerminal: true)
    }

    func testRestartDuringPreferenceWriteKeepsEditsAndFollowsNewerCloudValues() async throws {
        let previous = record(deviceID, 1)
        let initial = record("remote-device", 2, settings: .init(terminalApp: "iterm"))
        let latest = record("remote-device", 3, settings: .init(terminalApp: "ghostty", language: "zh-Hans"))
        for didWrite in [false, true] {
            settings = .init(language: "en")
            let store = try makeStore(account: session)
            let worker = AccountWorkerStub([try Reply(records: [previous, initial])])
            let model = makeModel(worker, store: store)
            var interrupted: CloudAccountSession?
            model.applySettings = { value in
                // Capture the account file as it existed when the process stopped,
                // immediately before or after replacing the separate settings file.
                interrupted = store.load(for: self.config)
                if didWrite { self.settings = value }
                return false
            }
            model.sync()
            try await until { !model.phase.busy }
            XCTAssertEqual(worker.routes, ["GET /v1/sync"])
            let recovered = try makeStore(account: XCTUnwrap(interrupted))
            let retry = AccountWorkerStub([try Reply(records: [previous, latest]), .ok])
            let restarted = makeModel(retry, store: recovered)
            restarted.syncIfDue()
            try await until { !restarted.phase.busy }
            XCTAssertEqual(restarted.phase, .idle)
            XCTAssertEqual(settings, .init(terminalApp: "ghostty", language: "en"))
            let next = try XCTUnwrap(retry.requests.last?.httpBody)
            XCTAssertEqual(try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: next).snapshot.settings, settings)
        }
    }

    func testFirstUploadCommittedWithoutAcknowledgementPreservesEditsAfterRestart() async throws {
        var account = session
        account.pendingInitialSync = true
        let store = try makeStore(account: account)
        let worker = AccountWorkerStub([Reply(200, "[]"), Reply(200)])
        let first = makeModel(worker, store: store)
        first.sync()
        try await until { !first.phase.busy }
        XCTAssertEqual(first.phase, .failed)
        // The server retained the actual first PUT, but its acknowledgement was lost.
        let body = try XCTUnwrap(worker.requests.last?.httpBody)
        var committed = try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: body)
        let stamp = String(Date().ISO8601Format().prefix(19))
        committed.updatedAt = stamp + ".001Z"
        var newer = record("remote-device", 2, settings: .init(unitYi: true, terminalApp: "iterm"))
        newer.updatedAt = stamp + ".002Z"
        let retry = AccountWorkerStub([try Reply(records: [committed, newer]), .ok])
        let restarted = makeModel(retry, store: CloudAccountStore(path: store.path))
        settings.terminalApp = "terminal"
        restarted.syncIfDue()
        try await until { !restarted.phase.busy }
        XCTAssertEqual(restarted.phase, .idle)
        XCTAssertEqual(settings, .init(unitYi: true, terminalApp: "terminal"))
        let next = try XCTUnwrap(retry.requests.last?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: next).snapshot.settings, settings)
        XCTAssertNil(store.load(for: config)?.pendingPreferences)
    }

    func testFirstUploadFailureKeepsMatchingRemoteBaselineForNewDeviceAfterRestart() async throws {
        var account = session
        account.pendingInitialSync = true
        let store = try makeStore(account: account)
        // This Mac has no previous snapshot. The account does, and the first pull
        // happens to match this Mac exactly, so applying settings would be a no-op.
        let initial = record("remote-device", 1, settings: settings)
        let updated = record("remote-device", 2, settings: .init(unitYi: true, terminalApp: "iterm"))
        let worker = AccountWorkerStub([
            try Reply(records: [initial]), Reply(503),
            try Reply(records: [updated]), .ok,
        ])
        let first = makeModel(worker, store: store)
        first.sync()
        try await until { !first.phase.busy }
        XCTAssertEqual(first.phase, .failed)
        let persisted = try XCTUnwrap(store.load(for: config))
        XCTAssertEqual(persisted.pendingInitialSync, true)
        XCTAssertEqual(persisted.pendingPreferences?.deviceRevision, "empty")
        XCTAssertEqual(persisted.pendingPreferences?.baseline, initial.snapshot.settings)

        settings.terminalApp = "terminal"
        let restarted = makeModel(worker, store: CloudAccountStore(path: store.path))
        restarted.syncIfDue()
        try await until { !restarted.phase.busy }
        XCTAssertEqual(restarted.phase, .idle)
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "PUT /v1/sync", "GET /v1/sync", "PUT /v1/sync"])
        let upload = try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: XCTUnwrap(worker.requests.last?.httpBody))
        XCTAssertEqual(upload.snapshot.settings, .init(unitYi: true, terminalApp: "terminal"))
        XCTAssertEqual(settings, upload.snapshot.settings)
        let saved = try XCTUnwrap(store.load(for: config))
        XCTAssertNil(saved.pendingInitialSync)
        XCTAssertNil(saved.pendingPreferences)
    }

    private func checkFailedUploadRecovery(editLocalTerminal: Bool) async throws {
        let store = try makeStore(account: session)
        let previous = record(deviceID, 1)
        let intermediate = record("remote-device", 2, settings: .init(unitYi: true))
        let latest = record("remote-device", 3, settings: .init(unitYi: false,
                            terminalApp: editLocalTerminal ? "iterm" : "auto"))
        let worker = AccountWorkerStub([
            try Reply(records: [previous, intermediate]), Reply(503),
            try Reply(records: [previous, latest]), .ok,
        ])
        let first = makeModel(worker, store: store)
        first.sync()
        try await until { !first.phase.busy }
        XCTAssertEqual(first.phase, .failed)
        XCTAssertTrue(settings.unitYi)
        let pending = try XCTUnwrap(store.load(for: config)?.pendingPreferences)
        XCTAssertEqual(pending.deviceRevision, previous.updatedAt)
        XCTAssertEqual(pending.baseline, intermediate.snapshot.settings)
        XCTAssertEqual(worker.routes, ["GET /v1/sync", "PUT /v1/sync"])
        // The other device has since changed unitYi back. Only the new terminal choice
        // is a local edit. The state that distinguishes these cases must survive restart.
        if editLocalTerminal { settings.terminalApp = "terminal" }
        let restarted = makeModel(worker, store: CloudAccountStore(path: store.path))
        restarted.syncIfDue()
        try await until { !restarted.phase.busy }
        XCTAssertEqual(restarted.phase, .idle)
        XCTAssertFalse(settings.unitYi)
        XCTAssertNil(try XCTUnwrap(store.load(for: config)).pendingPreferences)
        XCTAssertNil(restarted.session?.pendingPreferences)
        if editLocalTerminal {
            XCTAssertEqual(settings.terminalApp, "terminal")
            XCTAssertEqual(worker.routes, ["GET /v1/sync", "PUT /v1/sync", "GET /v1/sync", "PUT /v1/sync"])
            let upload = try JSONDecoder().decode(CloudSyncRemoteRecord.self, from: XCTUnwrap(worker.requests.last?.httpBody))
            XCTAssertFalse(upload.snapshot.settings.unitYi)
            XCTAssertEqual(upload.snapshot.settings.terminalApp, "terminal")
        } else {
            XCTAssertEqual(worker.routes, ["GET /v1/sync", "PUT /v1/sync", "GET /v1/sync"])
        }
    }

    func testConsumedCodeIsDiscardedAndSessionRevokedIfLocalSignInCannotBeSaved() async throws {
        let store = try makeStore(account: nil)
        // A directory at the session filename makes atomic replacement fail even for privileged tests.
        try FileManager.default.createDirectory(atPath: store.path, withIntermediateDirectories: false)
        let challenge = String(repeating: "x", count: 43)
        let worker = AccountWorkerStub([Reply(202, #"{"challenge_id":"\#(challenge)"}"#), .authenticated(), .ok])
        let model = makeModel(worker, store: store)
        model.requestCode(email: session.email)
        try await until { !model.phase.busy }
        model.signIn(code: "0001")
        try await until { !model.phase.busy && worker.requests.count == 3 }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.pendingEmail)
        XCTAssertNil(model.session)
        XCTAssertNil(store.load())
        model.signIn(code: "0001")
        XCTAssertEqual(model.phase, .failed)
        XCTAssertEqual(worker.routes, ["POST /v1/auth/code", "POST /v1/auth/verify", "POST /v1/auth/logout"])
    }

    func testRemovalFailureBlocksNewLoginUntilRetryCanClearLocalState() async throws {
        let store = try makeStore(account: session)
        let challenge = String(repeating: "x", count: 43)
        let worker = AccountWorkerStub([.ok, Reply(202, #"{"challenge_id":"\#(challenge)"}"#)])
        let model = makeModel(worker, store: store)
        try FileManager.default.removeItem(atPath: store.path)
        try FileManager.default.createDirectory(atPath: store.path, withIntermediateDirectories: false)
        model.signOut()
        try await until { worker.requests.count == 1 }
        XCTAssertTrue(model.needsRemoval)
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.session)
        model.requestCode(email: session.email)
        XCTAssertEqual(model.phase, .failed)
        try FileManager.default.removeItem(atPath: store.path)
        model.retryRemoval()
        XCTAssertFalse(model.needsRemoval)
        XCTAssertEqual(model.phase, .idle)
        model.requestCode(email: session.email)
        try await until { !model.phase.busy }
        XCTAssertEqual(model.pendingEmail, session.email)
        XCTAssertEqual(worker.routes, ["POST /v1/auth/logout", "POST /v1/auth/code"])
    }
}
