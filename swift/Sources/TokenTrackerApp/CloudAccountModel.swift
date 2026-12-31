import Foundation
import Combine
import TokenTrackerCore
import CryptoKit

/// Independent sessions for development and production. Both can read the same
/// local ledger, so they must report it under the same opaque device ID.
struct CloudLocalFiles {
    let sessionPath: String
    let devicePath: String

    static func previewDatabase(requested: String?, productionHome: String) -> String {
        let production = URL(fileURLWithPath: productionHome).standardizedFileURL.resolvingSymlinksInPath()
        if let requested, requested != ":memory:" {
            let url = URL(fileURLWithPath: requested).standardizedFileURL
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
            if parent.path != production.path,
               !parent.path.hasPrefix(production.path + "/"),
               !url.resolvingSymlinksInPath().path.hasPrefix(production.path + "/") { return url.path }
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("tt-preview-" + UUID().uuidString)
            .appendingPathComponent("usage.db").path
    }

    init(directory: String, development: Bool, databasePath: String? = nil) {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let sessionStem = development ? "cloud_account_dev" : "cloud_account"
        let suffix = databasePath.flatMap { Self.databaseSuffix($0, defaultDirectory: root) }
        let sessionName = suffix.map { "\(sessionStem)-\($0).json" } ?? "\(sessionStem).json"
        let deviceName = suffix.map { "cloud_device_id-\($0)" } ?? "cloud_device_id"
        sessionPath = root.appendingPathComponent(sessionName).path
        devicePath = root.appendingPathComponent(deviceName).path
    }

    /// Keep the historical filenames for the default ledger. Custom ledgers get
    /// an opaque full SHA-256 suffix, so the original filename never appears on disk.
    private static func databaseSuffix(_ databasePath: String, defaultDirectory: URL) -> String? {
        guard databasePath != ":memory:" else { return "db-" + opaqueDigest(databasePath) }
        let databaseURL: URL
        if databasePath.hasPrefix("/") {
            databaseURL = URL(fileURLWithPath: databasePath)
        } else {
            databaseURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(databasePath)
        }
        let canonical = databaseURL.standardizedFileURL.resolvingSymlinksInPath().path
        let defaultURL = defaultDirectory.appendingPathComponent("usage.db")
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard canonical != defaultURL else { return nil }
        return "db-" + opaqueDigest(canonical)
    }

    private static func opaqueDigest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func deviceID() throws -> String {
        // Create lazily, after a user has signed in. Never use the computer name,
        // hardware serial number, home path or provider credentials as an ID.
        let url = URL(fileURLWithPath: devicePath)
        if !FileManager.default.fileExists(atPath: devicePath) {
            do {
                try Data(UUID().uuidString.lowercased().utf8).write(to: url, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: devicePath)
            } catch CocoaError.fileWriteFileExists {
                // Another local instance created the shared device ID first.
            } catch { throw AccountPersistenceError.create }
        }
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let id = UUID(uuidString: raw) else { throw AccountPersistenceError.corrupt }
        return id.uuidString.lowercased()
    }
}

/// Only the main actor changes persisted login state. A late pull or rotation
/// cannot restore a signed-out session.
@MainActor
final class CloudAccountModel: ObservableObject {
    enum Phase: Equatable {
        case idle, requesting, verifying, syncing, failed
        var busy: Bool { self == .requesting || self == .verifying || self == .syncing }
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var pendingEmail: String?
    @Published private(set) var session: CloudAccountSession?
    @Published private(set) var deviceCount = 0
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var needsRemoval = false
    @Published private var notice: L10n.Template?
    var message: String? { notice.map(L10n.text) }
    var configured: Bool { client.isConfigured }
    private(set) var resendAfter = Date.distantPast
    private var challengeID: String?
    private var operation: Task<Void, Never>?
    private var revocation: Task<Void, Never>?
    private var lastAttempt: Date?

    private let client: CloudSyncClient
    private let store: CloudAccountStore
    private let path: String
    private let deviceID: () throws -> String
    var readSettings: () -> CloudSyncedSettings = { .init() }
    var applySettings: (CloudSyncedSettings) -> Bool = { _ in true }
    var showUsage: ([CloudUsageDay]) -> Void = { _ in }

    init(path: String, store: CloudAccountStore, client: CloudSyncClient = CloudSyncClient(),
         deviceID: @escaping () throws -> String) {
        self.path = path
        self.store = store
        self.client = client
        self.deviceID = deviceID
        session = store.load(for: client.configuration)
    }

    func requestCode(email: String) {
        guard !phase.busy, session == nil, !needsRemoval else { return }
        let clean = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard pendingEmail != clean || Date() >= resendAfter else { return }
        revocation?.cancel()
        phase = .requesting
        notice = nil
        operation = Task { [client] in
            do {
                let challenge = try await Task.detached { try client.requestCode(email: clean) }.value
                try Task.checkCancellation()
                challengeID = challenge
                resendAfter = Date().addingTimeInterval(60)
                pendingEmail = clean
                phase = .idle
                notice = "4 位验证码在 10 分钟内有效。未收到时请检查垃圾邮件。"
            } catch { fail(error) }
        }
    }

    func changeEmail() {
        guard !phase.busy, session == nil, !needsRemoval else { return }
        pendingEmail = nil
        challengeID = nil
        phase = .idle
        notice = nil
    }

    func signIn(code: String) {
        guard !phase.busy, session == nil, let email = pendingEmail, let challenge = challengeID else { return }
        phase = .verifying
        notice = nil
        operation = Task { [client] in
            do {
                let account = try await Task.detached {
                    try client.signIn(email: email, challengeID: challenge, code: code)
                }.value
                try Task.checkCancellation()
                // The code is consumed even when persisting the new session fails.
                pendingEmail = nil
                challengeID = nil
                try accept(account)
                phase = .idle
                sync()
            } catch { fail(error) }
        }
    }

    private func accept(_ account: CloudAccountSession) throws {
        guard !Task.isCancelled, store.save(account) else {
            Task.detached { [client] in _ = client.signOut(account) }
            if !Task.isCancelled, session != nil { clearAccount() }
            throw AccountPersistenceError.create
        }
        session = account
    }

    func signOut() {
        guard let account = session else { return }
        operation?.cancel()
        clearAccount()
        if !needsRemoval { notice = "已退出 TokenTracker 账号" }
        revocation = Task { [weak self, client] in
            let confirmed = await Task.detached(priority: .utility) { client.signOut(account) }.value
            guard !Task.isCancelled, !confirmed, let self, !self.needsRemoval else { return }
            self.notice = "已退出本机，未能确认云端会话已撤销。"
        }
    }

    func retryRemoval() {
        guard needsRemoval else { return }
        clearAccount()
        if !needsRemoval { notice = "已退出 TokenTracker 账号" }
    }

    private func clearAccount() {
        session = nil
        pendingEmail = nil
        challengeID = nil
        deviceCount = 0
        lastSuccess = nil
        lastAttempt = nil
        showUsage([])
        needsRemoval = !store.clear()
        phase = needsRemoval ? .failed : .idle
        if needsRemoval { notice = "无法删除本机登录文件，请检查文件权限。" }
    }

    func syncIfDue(now: Date = Date()) {
        guard session != nil, lastAttempt.map({ now < $0 || now.timeIntervalSince($0) >= 300 }) ?? true else { return }
        sync()
    }

    func sync() {
        guard !phase.busy, configured, let account = session else { return }
        phase = .syncing
        notice = "正在同步设置与统计摘要…"
        lastAttempt = Date()
        let before = readSettings()
        operation = Task {
            do {
                try Task.checkCancellation()
                let id = try deviceID()
                var renewed = account.isExpired
                var current = renewed ? try await renew(account) : account
                var conflicts = 0
                var lastApplied = before
                while true {
                    try Task.checkCancellation()
                    do {
                        let plan = try await pull(current, id: id, settings: before, pending: account.pendingPreferences)
                        try Task.checkCancellation()
                        // Persist first. An interrupted upload must not make our old
                        // local preferences look like edits on the next launch.
                        let local = readSettings()
                        let merged = local.merging(remote: plan.settings, since: lastApplied)
                        if merged != local, !applySettings(merged) { throw AccountPersistenceError.replace }
                        // On a new Mac even equal preferences were adopted from
                        // the cloud. Track edits made after an interrupted first PUT.
                        if plan.upload != nil, plan.revision != "empty",
                           merged != local || current.pendingInitialSync == true || current.pendingPreferences != nil,
                           current.pendingPreferences != plan.pendingPreferences {
                            current.pendingPreferences = plan.pendingPreferences
                            guard store.save(current) else {
                                if merged != local { _ = applySettings(local) }
                                throw AccountPersistenceError.replace
                            }
                            session = current
                        }
                        lastApplied = plan.settings
                        if var upload = plan.upload {
                            try Task.checkCancellation()
                            upload.settings = merged
                            try await push(upload, session: current, revision: plan.revision)
                        }
                        try Task.checkCancellation()
                        if current.pendingInitialSync == true || current.pendingPreferences != nil {
                            current.pendingInitialSync = nil
                            current.pendingPreferences = nil
                            guard store.save(current) else { throw AccountPersistenceError.replace }
                            session = current
                        }
                        showUsage(plan.otherDevices)
                        deviceCount = plan.deviceCount
                        lastSuccess = Date()
                        notice = nil
                        phase = .idle
                        return
                    } catch CloudAccountError.unauthorized where !renewed {
                        // Base this on what we actually did, even if a request
                        // just crossed the local token renewal threshold.
                        current = try await renew(current)
                        renewed = true
                    } catch CloudAccountError.server(status: 412, message: _) where conflicts < 2 {
                        // A second device wrote after GET. Re-evaluate the same
                        // original edits against its newest preferences.
                        conflicts += 1
                    }
                }
            } catch { fail(error) }
        }
    }

    private func renew(_ old: CloudAccountSession) async throws -> CloudAccountSession {
        try Task.checkCancellation()
        let refreshed = try await Task.detached(priority: .utility) { [client] in
            try client.refresh(old)
        }.value
        // Rotation has invalidated the previous token even if a later upload fails.
        try accept(refreshed)
        return refreshed
    }

    private func pull(_ current: CloudAccountSession, id: String, settings: CloudSyncedSettings,
                      pending: CloudPendingPreferences?) async throws -> CloudSyncPlan {
        try await Task.detached(priority: .utility) { [client, path] in
            let records = try client.pull(session: current)
            return try CloudSyncPlan.make(path: path, deviceID: id, settings: settings,
                                          records: records, newLogin: current.pendingInitialSync == true,
                                          pending: pending)
        }.value
    }

    private func push(_ upload: CloudSyncSnapshot, session: CloudAccountSession, revision: String) async throws {
        try await Task.detached(priority: .utility) { [client] in
            try client.push(upload, session: session, ifMatch: revision)
        }.value
    }

    private func fail(_ error: Error) {
        guard !Task.isCancelled, !needsRemoval else { return }
        if let error = error as? CloudAccountError {
            switch error {
            case .unauthorized:
                clearAccount()
                if needsRemoval { return }
                notice = "登录已失效，请重新获取验证码。"
            case .notConfigured: notice = "尚未配置云端服务"
            case .invalidEmail: notice = "请输入有效的邮箱地址"
            case .invalidCode: notice = "验证码错误或已失效，请检查后重试。"
            case .malformedResponse: notice = "云端摘要无效，请检查客户端版本。"
            case .network: notice = "无法连接同步服务，请检查网络。"
            case .server(let status, let code):
                switch (status, code) {
                case (429, _): notice = "请求过于频繁，请稍后重试。"
                case (409, _): notice = "同步冲突，请检查系统时间和设备数量。"
                case (412, _): notice = "其他设备正在同步，请稍后重试。"
                case (_, "mail_failed"), (_, "mail_not_configured"): notice = "暂时无法发送验证码，请稍后重试。"
                default: notice = "云端请求失败（HTTP \(status)）"
                }
            }
        } else if error is AccountPersistenceError {
            notice = "无法保存账号或设置，请检查本机文件权限。"
        } else {
            notice = "无法读取本机用量，请稍后重试。"
        }
        phase = .failed
    }
}
