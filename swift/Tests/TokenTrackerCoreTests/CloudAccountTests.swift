import Foundation
import XCTest
@testable import TokenTrackerCore

final class CloudAccountTests: XCTestCase {
    private let config = CloudSyncConfiguration(baseURL: URL(string: "https://sync.example.test"))
    private let email = "me@example.test"
    private let challenge = String(repeating: "x", count: 43)
    private let code = "1234"
    private var session: CloudAccountSession {
        CloudAccountSession(userID: "user-1", email: email, accessToken: String(repeating: "a", count: 43),
                            refreshToken: String(repeating: "b", count: 43), expiresAtMs: .max,
                            serverID: config.serverID)
    }
    private var snapshot: CloudSyncSnapshot {
        CloudSyncSnapshot(deviceID: "device-1234", updatedAtMs: 1_700_000_000_000,
                          settings: CloudSyncedSettings(unitYi: true),
                          usage: [CloudUsageDay(day: "2023-11-14", tool: "codex", tokens: 42, cost: nil)])
    }

    private func loginResponse(user: String = "user-1") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "user": ["id": user, "email": email],
            "access_token": String(repeating: "c", count: 43),
            "refresh_token": String(repeating: "d", count: 43),
            "expires_in": 3600,
        ])
    }

    private func object(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    func testConfigurationAllowsOnlyWorkerOriginAndLocalDebug() {
        let defaults = CloudSyncConfiguration.resolve(environment: [:], info: [:])
        XCTAssertTrue(defaults.isConfigured)
        XCTAssertEqual(defaults.baseURL?.absoluteString, CloudSyncConfiguration.defaultOrigin)
        XCTAssertFalse(CloudSyncConfiguration.resolve(environment: [:], info: ["TokenTrackerCloudURL": ""]).isConfigured)
        XCTAssertFalse(CloudSyncConfiguration.resolve(environment: ["TOKENTRACKER_CLOUDFLARE_URL": ""],
                                                       info: ["TokenTrackerCloudURL": "https://example.test"]).isConfigured)
        let info = ["TokenTrackerCloudURL": "https://SYNC.example.test:443/"]
        XCTAssertEqual(CloudSyncConfiguration.resolve(environment: [:], info: info).serverID, config.serverID)
        let override = ["TOKENTRACKER_CLOUDFLARE_URL": " https://alt.example.test/ "]
        XCTAssertEqual(CloudSyncConfiguration.resolve(environment: override, info: info).serverID,
                       "https://alt.example.test:443")
        for url in ["http://sync.example.test", "http://127.0.0.1.example.test", "http://localhost",
                    "https://user:pass@sync.example.test", "https://sync.example.test/v1",
                    "https://sync.example.test?query", "https://sync.example.test#frag",
                    "https://sync.example.test:65536", "https://sync.example.test:0", ""] {
            XCTAssertFalse(CloudSyncConfiguration(baseURL: URL(string: url)).isConfigured, url)
        }
        let local = CloudSyncConfiguration(baseURL: URL(string: "http://127.0.0.1:8799/"))
        #if DEBUG
        XCTAssertTrue(local.isConfigured)
        #else
        XCTAssertFalse(local.isConfigured)
        #endif
    }

    func testRequestCodeSignInRefreshAndSingleSessionLogout() throws {
        let requests = StateBox<[URLRequest]>([])
        let login = try loginResponse()
        let challengeData = try JSONEncoder().encode(["challenge_id": challenge])
        let client = CloudSyncClient(configuration: config) { request in
            requests.value.append(request)
            switch request.url?.path {
            case "/v1/auth/code":
                return (202, challengeData, nil)
            case "/v1/auth/logout":
                return (200, Data(#"{"ok":true}"#.utf8), nil)
            default:
                return (200, login, nil)
            }
        }
        XCTAssertEqual(try client.requestCode(email: email), challenge)
        let result = try client.signIn(email: " ME@EXAMPLE.TEST ", challengeID: challenge, code: " " + code + "\n")
        XCTAssertEqual(result.userID, session.userID)
        XCTAssertEqual(result.email, email)
        XCTAssertEqual(result.serverID, config.serverID)
        XCTAssertEqual(result.pendingInitialSync, true)
        XCTAssertFalse(result.isExpired)
        let refreshed = try client.refresh(session)
        XCTAssertNil(refreshed.pendingInitialSync)
        XCTAssertNotEqual(refreshed.refreshToken, session.refreshToken)
        let noRotation = CloudSyncClient(configuration: config) { _ in (200, login, nil) }
        XCTAssertThrowsError(try noRotation.refresh(refreshed)) {
            XCTAssertEqual($0 as? CloudAccountError, .malformedResponse)
        }
        XCTAssertTrue(client.signOut(refreshed))
        XCTAssertEqual(requests.value.compactMap(\.url?.path), [
            "/v1/auth/code", "/v1/auth/verify", "/v1/auth/refresh", "/v1/auth/logout",
        ])
        for (index, request) in requests.value.enumerated() {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.host(), config.baseURL?.host())
            XCTAssertNil(request.url?.query)
            if index != 3 { XCTAssertNil(request.value(forHTTPHeaderField: "Authorization")) }
            switch index {
            case 0:
                XCTAssertEqual(try object(request) as? [String: String], ["email": email])
            case 1:
                XCTAssertEqual(try object(request) as? [String: String], ["email": email, "challenge_id": challenge, "code": code])
            case 2:
                XCTAssertEqual(try object(request) as? [String: String], ["refresh_token": session.refreshToken])
            case 3:
                XCTAssertNil(request.httpBody)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + refreshed.accessToken)
            default: XCTFail("Unexpected additional request")
            }
        }
    }

    func testInitialSyncSurvivesRestartAndTokenRotationWithoutBeingSent() throws {
        let tmp = try TempDir()
        let store = CloudAccountStore(path: tmp.path("session.json"))
        let login = try loginResponse()
        let client = CloudSyncClient(configuration: config) { request in
            XCTAssertEqual(request.url?.path, "/v1/auth/refresh")
            let payload = (try? JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())) ?? [:]
            XCTAssertEqual(Set(payload.keys), ["refresh_token"])
            return (200, login, nil)
        }
        for pending in [true, false, nil] as [Bool?] {
            var account = session
            account.pendingInitialSync = pending
            XCTAssertTrue(store.save(account))
            let loaded = try XCTUnwrap(CloudAccountStore(path: store.path).load(for: config))
            XCTAssertEqual(loaded.pendingInitialSync, pending)
            let refreshed = try client.refresh(loaded)
            XCTAssertEqual(refreshed.pendingInitialSync, pending)
            XCTAssertTrue(store.save(refreshed))
            XCTAssertEqual(store.load(for: config)?.pendingInitialSync, pending)
        }
    }

    func testMismatchedAndUnboundCredentialsNeverLeaveDevice() {
        let client = CloudSyncClient(configuration: config) { _ in
            XCTFail("An unbound or invalid session attempted a network request")
            return (0, nil, nil)
        }
        var invalid = session
        invalid.accessToken = String(repeating: "a", count: 42) + "\n"
        for origin in [nil, "https://other.example.test:443"] {
            let other = CloudAccountSession(userID: session.userID, email: email, accessToken: session.accessToken,
                                             refreshToken: session.refreshToken, expiresAtMs: .max, serverID: origin)
            XCTAssertThrowsError(try client.refresh(other))
            XCTAssertThrowsError(try client.pull(session: other))
            XCTAssertThrowsError(try client.push(snapshot, session: other))
            XCTAssertFalse(client.signOut(other))
        }
        XCTAssertThrowsError(try client.pull(session: invalid))
        for address in ["x", "@example.test", "me@foo..example.test", "me @example.test", ".a@example.test",
                        "me@-site.org", "x/../y@example.test", String(repeating: "a", count: 65) + "@example.test"] {
            XCTAssertThrowsError(try client.requestCode(email: address)) {
                XCTAssertEqual($0 as? CloudAccountError, .invalidEmail)
            }
        }
        XCTAssertThrowsError(try client.signIn(email: email, challengeID: "", code: code))
        for value in ["", "123", "12345", "12 34", "12ab", "１２３４"] {
            XCTAssertThrowsError(try client.signIn(email: email, challengeID: challenge, code: value)) {
                XCTAssertEqual($0 as? CloudAccountError, .invalidCode)
            }
        }
        let disabled = CloudSyncClient(configuration: CloudSyncConfiguration()) { _ in
            XCTFail("Unconfigured client attempted a network request")
            return (0, nil, nil)
        }
        XCTAssertThrowsError(try disabled.requestCode(email: email)) {
            XCTAssertEqual($0 as? CloudAccountError, .notConfigured)
        }
    }

    func testRejectsMalformedResponsesAndUnexpectedAuthIdentity() throws {
        let wrongOwner = try loginResponse(user: "user-2")
        let other = CloudSyncClient(configuration: config) { _ in (200, wrongOwner, nil) }
        XCTAssertThrowsError(try other.refresh(session)) {
            XCTAssertEqual($0 as? CloudAccountError, .unauthorized)
        }
        XCTAssertThrowsError(try other.signIn(email: "not-me@example.test", challengeID: challenge, code: code))
        for payload in ["{}", "null", "[]", "invalid", #"{"ok":false}"#, #"{"challenge_id":"too-short"}"#] {
            let client = CloudSyncClient(configuration: config) { _ in (200, Data(payload.utf8), nil) }
            XCTAssertThrowsError(try client.requestCode(email: email))
            XCTAssertThrowsError(try client.signIn(email: email, challengeID: challenge, code: code))
            XCTAssertThrowsError(try client.push(snapshot, session: session))
            XCTAssertFalse(client.signOut(session))
        }
    }

    func testSafeErrorReportingAndRefreshRejection() {
        let denied = CloudSyncClient(configuration: config) { _ in
            (401, Data(#"{"error":"unexpected-value","message":"sensitive content"}"#.utf8), nil)
        }
        XCTAssertThrowsError(try denied.refresh(session)) { XCTAssertEqual($0 as? CloudAccountError, .unauthorized) }
        XCTAssertThrowsError(try denied.pull(session: session)) { XCTAssertEqual($0 as? CloudAccountError, .unauthorized) }
        XCTAssertThrowsError(try denied.signIn(email: email, challengeID: challenge, code: code)) {
            XCTAssertEqual($0 as? CloudAccountError, .server(status: 401, message: "http_401"))
        }
        let expired = CloudSyncClient(configuration: config) { _ in
            (400, Data(#"{"error":"invalid_code"}"#.utf8), nil)
        }
        XCTAssertThrowsError(try expired.signIn(email: email, challengeID: challenge, code: code)) {
            XCTAssertEqual($0 as? CloudAccountError, .invalidCode)
        }
        let limit = CloudSyncClient(configuration: config) { _ in
            (429, Data(#"{"error":"rate_limited","message":"not for display"}"#.utf8), nil)
        }
        XCTAssertThrowsError(try limit.refresh(session)) {
            XCTAssertEqual($0 as? CloudAccountError, .server(status: 429, message: "rate_limited"))
        }
    }

    func testPushAndPullUseThePrivateSnapshotAllowlist() throws {
        let requests = StateBox<[URLRequest]>([])
        let record = CloudSyncRemoteRecord(deviceID: snapshot.deviceID, updatedAt: "2023-11-14T22:13:20.300Z",
                                            snapshot: snapshot)
        let data = try JSONEncoder().encode([record])
        let client = CloudSyncClient(configuration: config) { request in
            requests.value.append(request)
            return (200, request.httpMethod == "GET" ? data : Data(#"{"ok":true}"#.utf8), nil)
        }
        try client.push(snapshot, session: session)
        XCTAssertEqual(try client.pull(session: session), [record])
        XCTAssertEqual(requests.value.compactMap(\.httpMethod), ["PUT", "GET"])
        for request in requests.value {
            XCTAssertEqual(request.url?.path, "/v1/sync")
            XCTAssertNil(request.url?.query)
            XCTAssertNil(request.value(forHTTPHeaderField: "If-Match"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + session.accessToken)
        }
        let body = try object(XCTUnwrap(requests.value.first))
        XCTAssertEqual(Set(body.keys), ["device_id", "updated_at", "snapshot"])
        let payload = try XCTUnwrap(body["snapshot"] as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["schemaVersion", "deviceID", "updatedAtMs", "usage", "settings"])
        let prefs = try XCTUnwrap(payload["settings"] as? [String: Any])
        XCTAssertEqual(Set(prefs.keys), ["unitYi", "menubarProvider", "menubarCompact", "menubarStyle",
                                       "terminalApp", "scanInterval", "priceSyncEnabled", "updateBeta",
                                       "overviewQuotaPosition", "language"])
        let row = try XCTUnwrap((payload["usage"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(row.keys), ["day", "tool", "tokens"])
    }

    func testConditionalWriteQuotesVersionAndSurfacesConflict() throws {
        let requests = StateBox<[URLRequest]>([])
        let client = CloudSyncClient(configuration: config) { request in
            requests.value.append(request)
            if requests.value.count == 1 { return (200, Data(#"{"ok":true}"#.utf8), nil) }
            return (412, Data(#"{"error":"version_changed","message":"ignored"}"#.utf8), nil)
        }
        try client.push(snapshot, session: session, ifMatch: "empty")
        let version = "2024-02-29T23:59:59.999Z"
        XCTAssertThrowsError(try client.push(snapshot, session: session, ifMatch: version)) {
            XCTAssertEqual($0 as? CloudAccountError, .server(status: 412, message: "version_changed"))
        }
        for bad in ["", "*", "\"empty\"", "empty\r\nX: value", "1970-01-01T00:00:00.000Z", "2026-02-29T00:00:00.123Z",
                    "2024-02-29T23:59:59Z", "2024-02-29T23:59:59.999+00:00", version + " "] {
            XCTAssertThrowsError(try client.push(snapshot, session: session, ifMatch: bad)) {
                XCTAssertEqual($0 as? CloudAccountError, .malformedResponse)
            }
        }
        XCTAssertEqual(requests.value.map { $0.value(forHTTPHeaderField: "If-Match") },
                       ["\"empty\"", "\"\(version)\""])
    }

    func testInvalidSnapshotNeverReachesEitherSide() throws {
        var broken = [CloudSyncSnapshot]()
        func invalid(_ modify: (inout CloudSyncSnapshot) -> Void) {
            var value = snapshot
            modify(&value)
            broken.append(value)
        }
        invalid { $0.settings.terminalApp = "/private/project" }
        invalid { $0.settings.scanInterval = -1 }
        invalid { $0.settings.language = "unknown" }
        invalid { $0.deviceID = "wrong id" }
        invalid { $0.updatedAtMs = 0 }
        invalid { $0.updatedAtMs = 9_007_199_254_740_991 }
        invalid { $0.schemaVersion = 2 }
        invalid { $0.usage[0].tool = "private" }
        invalid { $0.usage[0].tokens = -1 }
        invalid { $0.usage[0].tokens = .max }
        invalid { $0.usage[0].cost = -1 }
        invalid { $0.usage[0].cost = 1e11 }
        invalid { $0.usage[0].day = "2026-02-29" }
        invalid { $0.usage[0].day = "2026-13-31" }
        invalid { $0.usage[0].day = "2026-12-32" }
        invalid { $0.usage[0].day = "2026-2-05" }
        invalid { $0.usage[0].day = "2021-11-13" } // UTC -731
        invalid { $0.usage[0].day = "2023-11-16" } // UTC +2
        invalid { $0.usage[0].day = "2023-02-29" }
        invalid { $0.usage.append($0.usage[0]) }
        invalid { $0.usage.append(CloudUsageDay(day: "2023-11-14", tool: "pi", tokens: 9_007_199_254_740_991, cost: 0)) }
        for snap in broken {
            let encoded = try JSONEncoder().encode([CloudSyncRemoteRecord(deviceID: snap.deviceID,
                                                                           updatedAt: "2023-11-14T22:13:20.001Z", snapshot: snap)])
            let client = CloudSyncClient(configuration: config) { request in
                XCTAssertEqual(request.httpMethod, "GET")
                return (200, encoded, nil)
            }
            XCTAssertThrowsError(try client.push(snap, session: session))
            XCTAssertThrowsError(try client.pull(session: session))
        }
    }

    func testRejectsDuplicateAndMismatchedDevices() throws {
        let valid = CloudSyncRemoteRecord(deviceID: snapshot.deviceID, updatedAt: "2023-11-14T22:13:20.001Z", snapshot: snapshot)
        var mismatch = valid
        mismatch.deviceID = "mismatch"
        let invalidDates = ["not a timestamp", "2026-02-29T00:00:00.300Z",
                            "2026-12-31T00:00:00.000Zextra", "2026-12-31T00:00:00Z"].map {
            [CloudSyncRemoteRecord(deviceID: valid.deviceID, updatedAt: $0, snapshot: valid.snapshot)]
        }
        let tooMany = (1...17).map { i -> CloudSyncRemoteRecord in
            var item = valid
            item.deviceID = "device-id-\(i)"
            item.snapshot.deviceID = item.deviceID
            return item
        }
        for rows in [[valid, valid], [mismatch], tooMany] + invalidDates {
            let data = try JSONEncoder().encode(rows)
            let client = CloudSyncClient(configuration: config) { _ in (200, data, nil) }
            XCTAssertThrowsError(try client.pull(session: session)) {
                XCTAssertEqual($0 as? CloudAccountError, .malformedResponse)
            }
        }
    }

    func testOldSnapshotUsesItsOwnDayWithBothTimeZoneMargins() throws {
        var old = snapshot
        old.usage = ["2021-11-14", "2023-11-15"].map {
            CloudUsageDay(day: $0, tool: "codex", tokens: 1, cost: nil)
        }
        let row = CloudSyncRemoteRecord(deviceID: old.deviceID, updatedAt: "2023-11-14T22:13:20.003Z", snapshot: old)
        let data = try JSONEncoder().encode([row])
        let client = CloudSyncClient(configuration: config) { request in
            (200, request.httpMethod == "GET" ? data : Data(#"{"ok":true}"#.utf8), nil)
        }
        try client.push(old, session: session, ifMatch: "empty")
        XCTAssertEqual(try client.pull(session: session), [row])
    }

    func testFullHistoryFitsWorkerAndAnExtraDayIsRejectedLocally() throws {
        var full = snapshot
        let start = Date(timeIntervalSince1970: Double(snapshot.updatedAtMs) / 1000)
        let day = Date.ISO8601FormatStyle().year().month().day()
        full.usage = (0..<730).flatMap { offset in
            let date = day.format(start.addingTimeInterval(-Double(offset) * 86_400))
            return ScannerRegistry.all.map {
                CloudUsageDay(day: date, tool: $0, tokens: 1_000_000_000_000, cost: 1.2345678901234567)
            }
        }
        let calls = StateBox<Int>(0)
        let client = CloudSyncClient(configuration: config) { request in
            calls.value += 1
            XCTAssertLessThanOrEqual(request.httpBody?.count ?? .max, 768 * 1024)
            return (200, Data(#"{"ok":true}"#.utf8), nil)
        }
        try client.push(full, session: session)
        full.usage.append(CloudUsageDay(day: "2021-11-14", tool: "codex", tokens: 1, cost: nil))
        XCTAssertThrowsError(try client.push(full, session: session))
        full.usage.removeAll { $0.tool != "codex" }
        XCTAssertEqual(full.usage.count, 731)
        XCTAssertThrowsError(try client.push(full, session: session))
        XCTAssertEqual(calls.value, 1)
    }

    func testAccountStorePrivateAtomicBoundAndClearable() throws {
        let tmp = try TempDir()
        let path = tmp.path("cloud_account.json")
        let store = CloudAccountStore(path: path)
        XCTAssertTrue(store.save(session))
        var invalid = session
        invalid.accessToken = ""
        XCTAssertFalse(store.save(invalid))
        XCTAssertEqual(store.load(for: config), session)
        XCTAssertNil(store.load(for: .init(baseURL: URL(string: "https://alt.example.test"))))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let unsafe = CloudAccountStore(path: tmp.path("symlink"))
        try FileManager.default.createSymbolicLink(atPath: unsafe.path, withDestinationPath: path)
        XCTAssertNil(unsafe.load())
        XCTAssertTrue(unsafe.clear())
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        XCTAssertNil(store.load())
        var rotated = session
        rotated.refreshToken = String(repeating: "_", count: 43)
        XCTAssertTrue(store.save(rotated))
        XCTAssertEqual(store.load(for: config), rotated)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.url.path), ["cloud_account.json"])
        XCTAssertTrue(store.clear())
        XCTAssertTrue(store.clear())
        XCTAssertNil(store.load())
    }

    func testKnownCostIsLocalOnlyAndCannotBeInjectedByAnotherDevice() throws {
        func decode(_ extra: String) throws -> CloudUsageDay {
            let json = #"{"day":"2026-12-31","tool":"codex","tokens":42\#(extra)}"#
            return try JSONDecoder().decode(CloudUsageDay.self, from: Data(json.utf8))
        }
        let unknown = try decode("")
        XCTAssertNil(unknown.knownCost)
        XCTAssertEqual(try decode(#","partialCost":5,"knownCost":8"#), unknown)
        let free = try decode(#","cost":0,"partialCost":5"#)
        XCTAssertEqual(free.knownCost, 0)
        XCTAssertNil(free.partialCost)

        var merged = unknown
        merged.partialCost = 1.25
        XCTAssertNotEqual(merged, unknown)
        let data = try JSONEncoder().encode(merged)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["day", "tool", "tokens"])
        XCTAssertEqual(try JSONDecoder().decode(CloudUsageDay.self, from: data), unknown)
        XCTAssertEqual(try JSONDecoder().decode(CloudUsageDay.self, from: JSONEncoder().encode(free)), free)
    }

    func testCloudUsageSnapshotAggregatesByDayAndToolWithoutMetadata() throws {
        let store = try UsageStore(path: ":memory:")
        let ts = fixtureTSMs
        try store.putEvent(tool: "codex", srcKey: "one", sessionID: "private-session",
                           project: "/private/project", ts: ts,
                           model: "private-model", input: 10, output: 5, cost: 1.5)
        try store.putEvent(tool: "codex", srcKey: "two", sessionID: "private-session",
                           project: "/private/project", ts: ts,
                           model: "private-model", input: 4, output: 1, cacheRead: 3, cacheWrite: 7, cost: 0.5)
        try store.putEvent(tool: "codex", srcKey: "future", ts: ts + 1, input: 999)
        try store.putEvent(tool: "codex", srcKey: "past", ts: ts - 1, input: 999)
        try store.putEvent(tool: "codex", srcKey: "undated", ts: ts, input: 999, timeQuality: "unallocated")
        try store.putEvent(tool: "codex", srcKey: "spanning", ts: ts, input: 999,
                           timeQuality: "observed", intervalStart: ts - 86_400_000)
        try store.putEvent(tool: "not-a-tool", srcKey: "private", ts: ts, input: 999)
        let rows = try store.cloudUsageSnapshot(sinceMs: ts, beforeMs: ts + 1)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.tool, "codex")
        XCTAssertEqual(rows.first?.tokens, 30)
        XCTAssertEqual(rows.first?.cost, 2.0)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(rows), as: UTF8.self).contains("private"))
        try store.putEvent(tool: "codex", srcKey: "unpriced", ts: ts, input: 4)
        let unpriced = try store.cloudUsageSnapshot(sinceMs: ts, beforeMs: ts + 1)
        XCTAssertEqual(unpriced.first?.tokens, 34)
        XCTAssertNil(unpriced.first?.cost)
        XCTAssertNil(unpriced.first?.knownCost)
    }
}
