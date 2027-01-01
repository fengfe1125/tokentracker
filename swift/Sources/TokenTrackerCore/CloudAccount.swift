//
//  CloudAccount.swift
//  TokenTrackerCore
//
//  TokenTracker 自有账号与跨设备同步。仅连接私有 Cloudflare Worker。
//  访问令牌只保存在本机 0600 文件，云端只接收设置与按天工具汇总。
//

import Foundation

public struct CloudAccountSession: Codable, Equatable, Sendable {
    public var userID: String
    public var email: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAtMs: Int64
    /// 配置切换后，不能把其他服务签发的令牌交给新地址。
    public let serverID: String?
    /// 首次同步完成前即使重启或轮换令牌，也应优先恢复该账号的云端偏好。
    public var pendingInitialSync: Bool?
    /// 本机已经应用、尚未确认上传的偏好。只写本地登录文件，不进入同步请求。
    public var pendingPreferences: CloudPendingPreferences?

    public init(userID: String, email: String, accessToken: String,
                refreshToken: String, expiresAtMs: Int64, serverID: String? = nil,
                pendingInitialSync: Bool? = nil) {
        self.userID = userID
        self.email = email
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAtMs = expiresAtMs
        self.serverID = serverID
        self.pendingInitialSync = pendingInitialSync
    }

    fileprivate var isWellFormed: Bool {
        userID.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil
            && CloudSyncClient.validEmail(email) && expiresAtMs > 0
            && accessToken.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil
            && refreshToken.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil
            && accessToken != refreshToken
    }

    public var isExpired: Bool {
        expiresAtMs <= Int64(Date().timeIntervalSince1970 * 1000) + 30_000
    }
}

public struct CloudSyncConfiguration: Equatable, Sendable {
    // A public endpoint only. Secrets and recipient lists belong to the Worker.
    public static let defaultOrigin = "https://tokentracker-cloud.fye816368.workers.dev"
    public let baseURL: URL?

    public init(baseURL: URL? = nil) { self.baseURL = baseURL }

    public static var current: CloudSyncConfiguration {
        resolve(environment: ProcessInfo.processInfo.environment, info: Bundle.main.infoDictionary ?? [:])
    }

    static func resolve(environment: [String: String], info: [String: Any]) -> Self {
        let raw = environment["TOKENTRACKER_CLOUDFLARE_URL"] ?? info["TokenTrackerCloudURL"] as? String ?? defaultOrigin
        return Self(baseURL: URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    public var isConfigured: Bool { serverID != nil }

    /// 以规范化源地址绑定会话。开发环境也不允许通过局域网明文传输凭据。
    public var serverID: String? {
        guard let url = baseURL, let scheme = url.scheme?.lowercased(),
              let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty,
              !host.contains("%"), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              url.path(percentEncoded: true).isEmpty || url.path(percentEncoded: true) == "/",
              (1...65535).contains(url.port ?? 443) else { return nil }
        #if DEBUG
        if scheme == "http", host == "127.0.0.1" { return "http://127.0.0.1:\(url.port ?? 80)" }
        #endif
        guard scheme == "https" else { return nil }
        return "https://\(host):\(url.port ?? 443)"
    }
}

public struct CloudSyncedSettings: Codable, Equatable, Sendable {
    public var unitYi: Bool
    public var menubarProvider: String
    public var menubarCompact: Bool
    public var menubarStyle: String
    public var terminalApp: String
    public var scanInterval: Int
    public var priceSyncEnabled: Bool
    public var updateBeta: Bool
    public var overviewQuotaPosition: String
    public var language: String

    public init(unitYi: Bool = false, menubarProvider: String = "claude",
                menubarCompact: Bool = false, menubarStyle: String = "native",
                terminalApp: String = "auto", scanInterval: Int = 60,
                priceSyncEnabled: Bool = true, updateBeta: Bool = false,
                overviewQuotaPosition: String = "right", language: String = "system") {
        self.unitYi = unitYi
        self.menubarProvider = menubarProvider
        self.menubarCompact = menubarCompact
        self.menubarStyle = menubarStyle
        self.terminalApp = terminalApp
        self.scanInterval = scanInterval
        self.priceSyncEnabled = priceSyncEnabled
        self.updateBeta = updateBeta
        self.overviewQuotaPosition = overviewQuotaPosition
        self.language = language
    }
}

public struct CloudUsageDay: Codable, Equatable, Sendable, Identifiable {
    public var day: String
    public var tool: String
    public var tokens: Int64
    public var cost: Double?

    /// 仅在本机合并多个设备时保留。部分设备缺价时，cost 仍为 nil。
    public internal(set) var partialCost: Double?
    public var knownCost: Double? { cost ?? partialCost }

    private enum CodingKeys: String, CodingKey {
        case day, tool, tokens, cost
    }

    public init(day: String, tool: String, tokens: Int64, cost: Double?) {
        self.day = day
        self.tool = tool
        self.tokens = tokens
        self.cost = cost
    }

    public var id: String { "\(day)|\(tool)" }
}

public struct CloudSyncSnapshot: Codable, Equatable, Sendable {
    public static let schemaVersion = 1
    public var schemaVersion: Int
    public var deviceID: String
    public var updatedAtMs: Int64
    public var settings: CloudSyncedSettings
    public var usage: [CloudUsageDay]

    public init(deviceID: String, updatedAtMs: Int64,
                settings: CloudSyncedSettings, usage: [CloudUsageDay]) {
        self.schemaVersion = Self.schemaVersion
        self.deviceID = deviceID
        self.updatedAtMs = updatedAtMs
        self.settings = settings
        self.usage = usage
    }
}

public struct CloudSyncRemoteRecord: Codable, Equatable, Sendable {
    public var deviceID: String
    public var updatedAt: String
    public var snapshot: CloudSyncSnapshot

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case updatedAt = "updated_at"
        case snapshot
    }

    public init(deviceID: String, updatedAt: String, snapshot: CloudSyncSnapshot) {
        self.deviceID = deviceID
        self.updatedAt = updatedAt
        self.snapshot = snapshot
    }
}

public enum CloudAccountError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case invalidEmail
    case invalidCode
    case unauthorized
    case server(status: Int, message: String)
    case malformedResponse
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "尚未配置云端服务"
        case .invalidEmail: return "请输入有效的邮箱地址"
        case .invalidCode: return "验证码不正确或已失效"
        case .unauthorized: return "登录状态已失效，请重新登录"
        case let .server(_, message): return message
        case .malformedResponse: return "云端返回的数据格式无法识别"
        case let .network(message): return message
        }
    }
}

/// 账号会话的本机持久化。文件权限为 0600，且不会写入公开统计或订阅账号文件。
public final class CloudAccountStore: @unchecked Sendable {
    public let path: String
    private let lock = NSLock()

    public init(path: String = NSHomeDirectory() + "/.tokentracker/cloud_account.json") {
        self.path = path
    }

    public func load() -> CloudAccountSession? {
        lock.lock(); defer { lock.unlock() }
        // 对同一个文件描述符检查权限并读取，拒绝符号链接和其他用户的文件。
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o777 == 0o600, info.st_size > 0, info.st_size <= 16_384,
              let data = try? file.read(upToCount: 16_384) else { return nil }
        return try? JSONDecoder().decode(CloudAccountSession.self, from: data)
    }

    public func load(for configuration: CloudSyncConfiguration) -> CloudAccountSession? {
        guard let id = configuration.serverID, let session = load(),
              session.serverID == id, session.isWellFormed else { return nil }
        return session
    }

    @discardableResult
    public func save(_ session: CloudAccountSession) -> Bool {
        guard session.isWellFormed, let origin = session.serverID,
              CloudSyncConfiguration(baseURL: URL(string: origin)).serverID == origin else { return false }
        lock.lock(); defer { lock.unlock() }
        let directory = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoded = try JSONEncoder().encode(session)
            guard let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return false }
            try writeAccountJSON(path, object, permissions: 0o600)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    public func clear() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return unlink(path) == 0 || errno == ENOENT
    }
}

private final class CloudTransportResultBox: @unchecked Sendable {
    let lock = NSLock()
    var value: (Int, Data?, Error?) = (0, nil, CloudAccountError.network("没有收到云端响应"))
}

private final class CloudRedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class CloudSyncClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) -> (Int, Data?, Error?)
    public let configuration: CloudSyncConfiguration
    private let transport: Transport

    public init(configuration: CloudSyncConfiguration = .current,
                transport: @escaping Transport = CloudSyncClient.liveTransport) {
        self.configuration = configuration
        self.transport = transport
    }

    public var isConfigured: Bool { configuration.isConfigured }

    /// 只返回当前请求的随机标识。验证码仅通过邮件送达，不写入账号文件。
    public func requestCode(email: String) throws -> String {
        let clean = try normalizedEmail(email)
        let data = try request(path: "/v1/auth/code", method: "POST",
                               body: JSONEncoder().encode(["email": clean]))
        struct Challenge: Decodable { let challenge_id: String }
        guard let result = try? JSONDecoder().decode(Challenge.self, from: data),
              result.challenge_id.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil else {
            throw CloudAccountError.malformedResponse
        }
        return result.challenge_id
    }

    public func signIn(email: String, challengeID: String, code: String) throws -> CloudAccountSession {
        let clean = try normalizedEmail(email)
        let digits = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard challengeID.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil,
              digits.wholeMatch(of: /[0-9]{4}/) != nil else { throw CloudAccountError.invalidCode }
        let body = try JSONEncoder().encode(["email": clean, "challenge_id": challengeID, "code": digits])
        return try decodeSession(request(path: "/v1/auth/verify", method: "POST", body: body),
                                 email: clean, pendingInitialSync: true)
    }

    public func refresh(_ session: CloudAccountSession) throws -> CloudAccountSession {
        try check(session)
        let response = try request(path: "/v1/auth/refresh", method: "POST",
                                   body: JSONEncoder().encode(["refresh_token": session.refreshToken]))
        var refreshed = try decodeSession(response, email: session.email, pendingInitialSync: session.pendingInitialSync)
        refreshed.pendingPreferences = session.pendingPreferences
        guard refreshed.userID == session.userID else { throw CloudAccountError.unauthorized }
        guard refreshed.accessToken != session.accessToken, refreshed.refreshToken != session.refreshToken else {
            throw CloudAccountError.malformedResponse
        }
        return refreshed
    }

    @discardableResult
    public func signOut(_ session: CloudAccountSession) -> Bool {
        do {
            try check(session)
            let result = try request(path: "/v1/auth/logout", method: "POST", token: session.accessToken)
            try acknowledge(result)
            return true
        } catch { return false }
    }

    public func push(_ snapshot: CloudSyncSnapshot, session: CloudAccountSession, ifMatch: String? = nil) throws {
        try check(session)
        if let ifMatch, ifMatch != "empty", Self.serverDate(ifMatch) == nil {
            throw CloudAccountError.malformedResponse
        }
        try validate(snapshot, asOf: Date())
        let date = Date(timeIntervalSince1970: Double(snapshot.updatedAtMs) / 1000)
        let record = CloudSyncRemoteRecord(deviceID: snapshot.deviceID, updatedAt: date.ISO8601Format(), snapshot: snapshot)
        let result = try request(path: "/v1/sync", method: "PUT", token: session.accessToken,
                                 body: JSONEncoder().encode(record), ifMatch: ifMatch)
        try acknowledge(result)
    }

    public func pull(session: CloudAccountSession) throws -> [CloudSyncRemoteRecord] {
        try check(session)
        let rows = try request(path: "/v1/sync", method: "GET", token: session.accessToken)
        guard let records = try? JSONDecoder().decode([CloudSyncRemoteRecord].self, from: rows),
              records.count <= Self.deviceLimit else { throw CloudAccountError.malformedResponse }
        var devices = Set<String>()
        for record in records {
            guard record.deviceID == record.snapshot.deviceID, devices.insert(record.deviceID).inserted,
                  let received = Self.serverDate(record.updatedAt)
            else { throw CloudAccountError.malformedResponse }
            try validate(record.snapshot, asOf: received)
        }
        return records
    }

    private static let deviceLimit = 16
    private static let snapshotByteLimit = 768 * 1024

    private static func serverDate(_ value: String) -> Date? {
        // Foundation 解析会容忍尾部字符及并不存在的日期。排序依赖 Worker 的 UTC 格式，
        // 因此单独检查时分秒与日期，避免浮点舍入造成有效毫秒被误判。
        guard value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z/) != nil,
              let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value),
              date.timeIntervalSince1970 > 0, date.ISO8601Format().dropLast() == value.prefix(19) else { return nil }
        return date
    }

    fileprivate static func validEmail(_ email: String) -> Bool {
        guard email.utf8.count <= 254 else { return false }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let local = parts.first, let domain = parts.last,
              local.wholeMatch(of: /[a-zA-Z0-9!#$%&'*+\/=?^_{|}~.-]{1,64}/) != nil,
              !local.hasPrefix("."), !local.hasSuffix("."), !local.contains(".."),
              domain.contains(".") else { return false }
        return domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            $0.wholeMatch(of: /[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?/) != nil
        }
    }

    private func normalizedEmail(_ email: String) throws -> String {
        guard isConfigured else { throw CloudAccountError.notConfigured }
        let clean = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validEmail(clean) else { throw CloudAccountError.invalidEmail }
        return clean.lowercased()
    }

    private func check(_ session: CloudAccountSession) throws {
        guard let serverID = configuration.serverID else { throw CloudAccountError.notConfigured }
        guard session.serverID == serverID, session.isWellFormed else { throw CloudAccountError.unauthorized }
    }

    private func validate(_ snapshot: CloudSyncSnapshot, asOf receivedAt: Date) throws {
        let prefs = snapshot.settings
        guard snapshot.schemaVersion == CloudSyncSnapshot.schemaVersion,
              (1...9_007_199_254_740_991).contains(snapshot.updatedAtMs),
              Double(snapshot.updatedAtMs) <= (receivedAt.timeIntervalSince1970 * 1000).rounded() + 300_000,
              snapshot.deviceID.wholeMatch(of: /[A-Za-z0-9_-]{8,128}/) != nil,
              SettingsStore.isValid(key: "menubar_provider", value: prefs.menubarProvider),
              SettingsStore.isValid(key: "menubar_style", value: prefs.menubarStyle),
              SettingsStore.isValid(key: "terminal_app", value: prefs.terminalApp),
              SettingsStore.isValid(key: "scan_interval", value: prefs.scanInterval),
              SettingsStore.isValid(key: "overview_quota_position", value: prefs.overviewQuotaPosition),
              ["system", "zh-Hans", "en"].contains(prefs.language),
              snapshot.usage.count <= CloudSyncPlan.historyDays * ScannerRegistry.all.count else {
            throw CloudAccountError.malformedResponse
        }
        // 用快照自身的 UTC 日期作基准。设备的本地日期可相差一天，离线多年的快照也可拉取。
        let utcDay = snapshot.updatedAtMs / 86_400_000
        let validDays = (utcDay - Int64(CloudSyncPlan.historyDays))...(utcDay + 1)
        var ids = Set<String>()
        var days = Set<String>()
        var total: Int64 = 0
        let format = Date.ISO8601FormatStyle().year().month().day()
        for item in snapshot.usage {
            guard ScannerRegistry.all.contains(item.tool), (0...(9_007_199_254_740_991 - total)).contains(item.tokens),
                  item.cost.map({ (0...1_000_000_000).contains($0) }) ?? true, ids.insert(item.id).inserted else {
                throw CloudAccountError.malformedResponse
            }
            total += item.tokens
            if days.insert(item.day).inserted {
                guard days.count <= CloudSyncPlan.historyDays, item.day.utf8.count == 10,
                      let date = try? format.parse(item.day), format.format(date) == item.day,
                      validDays.contains(Int64(date.timeIntervalSince1970) / 86_400) else {
                    throw CloudAccountError.malformedResponse
                }
            }
        }
    }

    private func request(path: String, method: String, token: String? = nil,
                         body: Data? = nil, ifMatch: String? = nil) throws -> Data {
        guard isConfigured, let baseURL = configuration.baseURL,
              let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw CloudAccountError.notConfigured
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let ifMatch { request.setValue("\"\(ifMatch)\"", forHTTPHeaderField: "If-Match") }
        request.httpBody = body
        let (status, data, error) = transport(request)
        if let error { throw CloudAccountError.network(error.localizedDescription) }
        let payload = data ?? Data()
        guard (200..<300).contains(status) else {
            if status == 401, token != nil || path == "/v1/auth/refresh" { throw CloudAccountError.unauthorized }
            // 只传递约定的机器码，避免将服务器回显的请求详情带入 UI 或日志。
            struct Failure: Decodable { let error: String }
            let code = (try? JSONDecoder().decode(Failure.self, from: payload).error) ?? ""
            switch code {
            case "invalid_email": throw CloudAccountError.invalidEmail
            case "invalid_code": throw CloudAccountError.invalidCode
            case "mail_not_configured", "mail_failed", "sync_conflict", "version_changed",
                 "invalid_snapshot", "rate_limited", "service_unavailable", "not_configured":
                throw CloudAccountError.server(status: status, message: code)
            default: throw CloudAccountError.server(status: status, message: "http_\(status)")
            }
        }
        let limit = method == "GET" ? Self.deviceLimit * (Self.snapshotByteLimit + 1) + 2 : 4096
        guard payload.count <= limit else { throw CloudAccountError.malformedResponse }
        return payload
    }

    private func acknowledge(_ data: Data) throws {
        struct Acknowledgement: Decodable { let ok: Bool }
        guard let result = try? JSONDecoder().decode(Acknowledgement.self, from: data), result.ok else {
            throw CloudAccountError.malformedResponse
        }
    }

    private func decodeSession(_ data: Data, email: String, pendingInitialSync: Bool?) throws -> CloudAccountSession {
        struct AuthResult: Decodable {
            struct User: Decodable { let id: String; let email: String }
            let user: User
            let access_token: String
            let refresh_token: String
            let expires_in: Int
        }
        guard let result = try? JSONDecoder().decode(AuthResult.self, from: data),
              (1...3600).contains(result.expires_in),
              result.user.email.lowercased() == email.lowercased() else {
            throw CloudAccountError.malformedResponse
        }
        let session = CloudAccountSession(userID: result.user.id, email: result.user.email,
                                          accessToken: result.access_token, refreshToken: result.refresh_token,
                                          expiresAtMs: Int64((Date().timeIntervalSince1970 + Double(result.expires_in)) * 1000),
                                          serverID: configuration.serverID, pendingInitialSync: pendingInitialSync)
        guard session.isWellFormed else { throw CloudAccountError.malformedResponse }
        return session
    }

    private static let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: CloudRedirectBlocker(), delegateQueue: nil)
    }()

    public static let liveTransport: Transport = { request in
        let semaphore = DispatchSemaphore(value: 0)
        let box = CloudTransportResultBox()
        let task = http.dataTask(with: request) { data, response, error in
            box.lock.lock()
            defer {
                box.lock.unlock()
                semaphore.signal()
            }
            if let http = response as? HTTPURLResponse {
                box.value = (http.statusCode, data, error)
            } else {
                box.value = (0, data, error ?? CloudAccountError.network("不是 HTTP 响应"))
            }
        }
        task.resume()
        if semaphore.wait(timeout: .now() + request.timeoutInterval + 1) == .timedOut {
            task.cancel()
            return (0, nil, CloudAccountError.network("云端请求超时"))
        }
        box.lock.lock()
        defer { box.lock.unlock() }
        return box.value
    }
}
