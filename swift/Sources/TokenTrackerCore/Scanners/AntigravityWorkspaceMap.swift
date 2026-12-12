//
//  AntigravityWorkspaceMap.swift
//  TokenTrackerCore
//
//  Antigravity 可选 hooks.json 工作区映射：
//  只记录 conversationId -> 绝对工作目录路径，不保存提示词、参数或对话正文。
//  写入走 flock 锁 + 原子替换 + 0600 权限，多个并发会话同时触发 Hook 也不会互相覆盖。
//

import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

public struct AntigravityLiveStatus: Equatable, Sendable {
    public var conversationID: String
    public var status: String
    public var notFullyIdle: Bool
    public var lastModifiedMs: Int64
    public var appDataDir: String
    /// 仅驻留内存供「实时读取」界面展示原始对话标题，不写入 `usage.db`、缓存或日志。
    public var title: String
    public var agentName: String
    public var parentConversationID: String
    public var killed: Bool

    private var normalizedStatus: String {
        status.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    public var isExplicitlyRunning: Bool {
        !killed && normalizedStatus == "CASCADE_RUN_STATUS_RUNNING"
    }

    public var isExplicitlyIdle: Bool {
        killed || normalizedStatus == "CASCADE_RUN_STATUS_IDLE"
    }

    public var isFullyIdle: Bool {
        killed || (normalizedStatus == "CASCADE_RUN_STATUS_IDLE" && !notFullyIdle)
    }

    /// 仅当会话自身处于 `CASCADE_RUN_STATUS_RUNNING` 且未被 kill 时视为运行中；
    /// 父会话在 `CASCADE_RUN_STATUS_IDLE + not_fully_idle=1`（仅等待子代理）时不视为自身仍在生成。
    public var isRunning: Bool {
        isExplicitlyRunning
    }

    public init(conversationID: String, status: String = "", notFullyIdle: Bool = false,
                lastModifiedMs: Int64 = 0, appDataDir: String = "",
                title: String = "", agentName: String = "",
                parentConversationID: String = "", killed: Bool = false) {
        self.conversationID = conversationID
        self.status = status
        self.notFullyIdle = notFullyIdle
        self.lastModifiedMs = lastModifiedMs
        self.appDataDir = appDataDir
        self.title = title
        self.agentName = agentName
        self.parentConversationID = parentConversationID
        self.killed = killed
    }
}

public enum AntigravityWorkspaceMap {
    public static let defaultPath = NSHomeDirectory() + "/.tokentracker/antigravity_workspaces.json"
    private static let maxEntries = 5_000

    private struct Entry: Codable {
        var workspace: String
        var updatedAt: Int64

        enum CodingKeys: String, CodingKey {
            case workspace
            case updatedAt = "updated_at"
        }
    }

    private struct Document: Codable {
        var version: Int = 1
        var conversations: [String: Entry] = [:]
    }

    public static func load(path: String = defaultPath) -> [String: String] {
        let resolved = expandPath(path)
        guard let data = FileManager.default.contents(atPath: resolved),
              let doc = try? JSONDecoder().decode(Document.self, from: data) else {
            return [:]
        }
        var out: [String: String] = [:]
        for (conversationID, entry) in doc.conversations {
            guard isValidConversationID(conversationID),
                  let normalized = normalizeWorkspacePath(entry.workspace) else { continue }
            out[conversationID] = normalized
        }
        return out
    }

    /// Hook 映射 + Antigravity 自带会话索引（`<brain 的上级目录>/conversation_summaries.db`）合并结果；
    /// 两者都有时以 Hook 记录为准。会话索引只读 `conversation_id` 与 `workspace_uris` 两列，不读标题、预览或正文。
    public static func load(path: String = defaultPath, roots: [String]) -> [String: String] {
        var merged = loadSummaries(roots: roots)
        for (conversationID, workspace) in load(path: path) { merged[conversationID] = workspace }
        return merged
    }

    /// 只读 Antigravity 的 `conversation_summaries.db`；库缺失、被锁或结构变化时返回已读到的部分（可能为空）。
    public static func loadSummaries(roots: [String]) -> [String: String] {
        var out: [String: String] = [:]
        var seen: Set<String> = []
        for root in roots {
            let dbPath = ((expandPath(root) as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent("conversation_summaries.db")
            guard seen.insert(dbPath).inserted, FileManager.default.fileExists(atPath: dbPath),
                  let conn = try? sqliteRO(dbPath),
                  let rows = try? conn.query("SELECT conversation_id, workspace_uris FROM conversation_summaries")
            else { continue }
            for row in rows {
                let conversationID = row.string("conversation_id")
                guard isValidConversationID(conversationID), out[conversationID] == nil,
                      let workspace = firstWorkspace(fromURIs: row.string("workspace_uris")) else { continue }
                out[conversationID] = workspace
            }
        }
        return out
    }

    /// 只读 Antigravity 的 `conversation_summaries.db` 实时运行状态与展示标题；
    /// 标题字段仅驻留内存供「实时读取」UI 展示，绝不持久化到 `usage.db`、缓存或日志。
    /// 库缺失、被锁或旧版表结构缺列时经 `PRAGMA table_info` 安全降级。
    public static func loadLiveStatuses(brainRoots: [String]) -> [String: AntigravityLiveStatus] {
        var out: [String: AntigravityLiveStatus] = [:]
        var seen: Set<String> = []
        for root in brainRoots {
            let dbPath = ((expandPath(root) as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent("conversation_summaries.db")
            guard seen.insert(dbPath).inserted, FileManager.default.fileExists(atPath: dbPath),
                  let conn = try? sqliteRO(dbPath),
                  let colRows = try? conn.query("PRAGMA table_info(conversation_summaries)")
            else { continue }

            let available = Set(colRows.map { $0.string("name") })
            guard available.contains("conversation_id") else { continue }

            let statusExpr = available.contains("status") ? "status" : "'' AS status"
            let idleExpr = available.contains("not_fully_idle") ? "not_fully_idle" : "0 AS not_fully_idle"
            let modExpr = available.contains("last_modified_time") ? "last_modified_time" : "'' AS last_modified_time"
            let dirExpr = available.contains("app_data_dir") ? "app_data_dir" : "'' AS app_data_dir"
            let titleExpr = available.contains("title") ? "title" : "'' AS title"
            let agentExpr = available.contains("agent_name") ? "agent_name" : "'' AS agent_name"
            let parentExpr = available.contains("parent_conversation_id") ? "parent_conversation_id" : "'' AS parent_conversation_id"
            let killedExpr = available.contains("killed") ? "killed" : "0 AS killed"

            let sql = "SELECT conversation_id, \(statusExpr), \(idleExpr), \(modExpr), \(dirExpr), \(titleExpr), \(agentExpr), \(parentExpr), \(killedExpr) FROM conversation_summaries"
            guard let rows = try? conn.query(sql) else { continue }

            for row in rows {
                let conversationID = row.string("conversation_id")
                guard isValidConversationID(conversationID) else { continue }
                let status = row.string("status")
                let notFullyIdle = parseSQLiteBool(row["not_fully_idle"])
                let lastModifiedMs = parseSummaryTimestampMs(row["last_modified_time"])
                let appDataDir = row.string("app_data_dir")
                let title = row.string("title")
                let agentName = row.string("agent_name")
                let parentConversationID = row.string("parent_conversation_id")
                let killed = parseSQLiteBool(row["killed"])
                let entry = AntigravityLiveStatus(
                    conversationID: conversationID,
                    status: status,
                    notFullyIdle: notFullyIdle,
                    lastModifiedMs: lastModifiedMs,
                    appDataDir: appDataDir,
                    title: title,
                    agentName: agentName,
                    parentConversationID: parentConversationID,
                    killed: killed
                )
                if let existing = out[conversationID] {
                    if entry.lastModifiedMs > existing.lastModifiedMs
                        || (entry.lastModifiedMs == existing.lastModifiedMs && entry.isRunning && !existing.isRunning)
                        || (entry.lastModifiedMs == existing.lastModifiedMs && existing.title.isEmpty && !entry.title.isEmpty) {
                        out[conversationID] = entry
                    }
                } else {
                    out[conversationID] = entry
                }
            }
        }
        return out
    }

    /// 为实时展示解析原始对话标题：
    /// 根会话直接返回清洗后的 `title`；子代理/Swarm worker 向上追溯 `parent_conversation_id`（最多 6 层且防环），
    /// 组合为 `"\(rootTitle) · \(agentName)"`（若根会话无标题则回退为 `agentName`）。仅用于内存 UI 展示。
    public static func resolveDisplayTitle(for id: String,
                                           in statuses: [String: AntigravityLiveStatus]) -> String {
        guard let entry = statuses[id] else { return "" }
        let ownTitle = cleanSessionTitle(entry.title)
        let ownAgent = cleanSessionTitle(entry.agentName)
        if !ownTitle.isEmpty {
            if !ownAgent.isEmpty && ownTitle != ownAgent {
                return cleanSessionTitle("\(ownTitle) · \(ownAgent)")
            }
            return ownTitle
        }

        var rootTitle = ""
        var visited: Set<String> = [id]
        var currentParent = entry.parentConversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        var depth = 0
        while !currentParent.isEmpty && depth < 6 && visited.insert(currentParent).inserted {
            guard let parent = statuses[currentParent] else { break }
            let candidate = cleanSessionTitle(parent.title)
            if !candidate.isEmpty {
                rootTitle = candidate
                break
            }
            currentParent = parent.parentConversationID.trimmingCharacters(in: .whitespacesAndNewlines)
            depth += 1
        }

        if !rootTitle.isEmpty && !ownAgent.isEmpty {
            return cleanSessionTitle("\(rootTitle) · \(ownAgent)")
        }
        if !rootTitle.isEmpty { return rootTitle }
        return ownAgent
    }

    private static func parseSQLiteBool(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? Int64 { return n != 0 }
        if let n = raw as? Int { return n != 0 }
        if let n = raw as? Double { return n != 0 }
        if let s = raw as? String {
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return low == "1" || low == "true"
        }
        return false
    }

    /// 解析 `conversation_summaries.last_modified_time`：兼容 ISO-8601、SQLite 空格分隔微秒时间戳及 Unix 秒/毫秒。
    static func parseSummaryTimestampMs(_ raw: Any?) -> Int64 {
        if let n = raw as? Int64, n > 0 { return n < 1_000_000_000_000 ? n * 1000 : n }
        if let n = raw as? Int, n > 0 { let v = Int64(n); return v < 1_000_000_000_000 ? v * 1000 : v }
        if let d = raw as? Double, d > 0 { return Int64(d < 1e12 ? d * 1000 : d) }
        guard let rawStr = raw as? String else { return 0 }
        let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        if let num = Double(trimmed), num > 0 {
            return Int64(num < 1e12 ? num * 1000 : num)
        }
        // SQLite datetime 格式如 "2026-12-12 12:05:28.908574+00:00"
        var iso = trimmed
        if iso.count >= 19, iso[iso.index(iso.startIndex, offsetBy: 10)] == " " {
            let idx = iso.index(iso.startIndex, offsetBy: 10)
            iso.replaceSubrange(idx...idx, with: "T")
        }
        if let parsed = parseISODateMs(iso) { return parsed > 0 ? parsed : 0 }
        // 若缺少时区后缀，按 UTC 补齐
        if !iso.hasSuffix("Z"), !iso.contains("+"), iso.lastIndex(of: "-").map({ $0 > iso.index(iso.startIndex, offsetBy: 10) }) != true {
            if let parsed = parseISODateMs(iso + "Z") { return parsed > 0 ? parsed : 0 }
        }
        // 截断超过 3 位的小数秒后重试
        if let dot = iso.firstIndex(of: ".") {
            let afterDot = iso.index(after: dot)
            var endFrac = afterDot
            while endFrac < iso.endIndex && iso[endFrac].isNumber {
                endFrac = iso.index(after: endFrac)
            }
            let frac = iso[afterDot..<endFrac]
            if frac.count > 3 {
                let shortFrac = frac.prefix(3)
                let shortened = String(iso[..<afterDot]) + shortFrac + String(iso[endFrac...])
                if let parsed = parseISODateMs(shortened) { return parsed > 0 ? parsed : 0 }
            }
        }
        return 0
    }

    /// `workspace_uris` 是 JSON 字符串数组（`file:///…`，百分号编码）；取第一个可用的本机绝对路径。
    static func firstWorkspace(fromURIs raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
        for case let item as String in list {
            let path: String?
            if item.hasPrefix("file://") {
                path = URL(string: item).flatMap { $0.isFileURL ? $0.path : nil }
            } else {
                path = item
            }
            if let path, let normalized = normalizeWorkspacePath(path) { return normalized }
        }
        return nil
    }

    /// 映射内容摘要：扫描器据此判断是否需要回填历史会话的项目归属。
    static func digest(_ map: [String: String]) -> String {
        var hasher = SHA256()
        for key in map.keys.sorted() {
            hasher.update(data: Data((key + "\u{1}" + (map[key] ?? "") + "\u{2}").utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 解析 Antigravity Hook 的 stdin JSON（camelCase protojson），仅提取 conversationId 与工作区路径。
    /// 刻意丢弃 lastUserInput、transcriptPath 等其他字段。
    public static func extractMapping(from data: Data) -> (conversationID: String, workspace: String)? {
        guard data.count <= TaskSocket.maximumFrame,
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawID = raw["conversationId"] as? String else {
            return nil
        }
        let conversationID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidConversationID(conversationID) else { return nil }

        var candidate: String?
        if let paths = raw["workspacePaths"] as? [Any] {
            for item in paths {
                if let path = item as? String, let normalized = normalizeWorkspacePath(path) {
                    candidate = normalized
                    break
                }
            }
        }
        if candidate == nil, let cwd = raw["cwd"] as? String {
            candidate = normalizeWorkspacePath(cwd)
        }
        guard let workspace = candidate else { return nil }
        return (conversationID, workspace)
    }

    /// 处理一条 Hook 负载并更新本地工作区映射文件。返回是否写入了有效映射。
    @discardableResult
    public static func recordHookPayload(_ data: Data, path: String = defaultPath,
                                         nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        guard let mapping = extractMapping(from: data) else { return false }
        return record(conversationID: mapping.conversationID,
                      workspace: mapping.workspace,
                      path: path,
                      nowMs: nowMs)
    }

    @discardableResult
    public static func record(conversationID: String, workspace: String,
                              path: String = defaultPath,
                              nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        let trimmedID = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidConversationID(trimmedID),
              let normalized = normalizeWorkspacePath(workspace) else {
            return false
        }
        let resolvedPath = expandPath(path)
        let dir = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent().path
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let lockPath = resolvedPath + ".lock"
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            flock(fd, LOCK_EX)
        }
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }

        var doc: Document
        if let data = FileManager.default.contents(atPath: resolvedPath),
           let decoded = try? JSONDecoder().decode(Document.self, from: data) {
            doc = decoded
        } else {
            doc = Document()
        }

        if let existing = doc.conversations[trimmedID], existing.workspace == normalized {
            return true
        }
        doc.conversations[trimmedID] = Entry(workspace: normalized, updatedAt: nowMs)
        if doc.conversations.count > maxEntries {
            let kept = doc.conversations
                .sorted { $0.value.updatedAt > $1.value.updatedAt }
                .prefix(maxEntries)
            doc.conversations = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let encoded = try? encoder.encode(doc) else { return false }
        let tempURL = URL(fileURLWithPath: resolvedPath + ".tmp-\(UUID().uuidString)")
        let targetURL = URL(fileURLWithPath: resolvedPath)
        do {
            try encoded.write(to: tempURL, options: .atomic)
            chmod(tempURL.path, 0o600)
            if FileManager.default.fileExists(atPath: resolvedPath) {
                _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: targetURL)
            }
            chmod(resolvedPath, 0o600)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
    }

    private static func isValidConversationID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && !value.contains("\0")
            && !value.contains("/") && !value.contains("\\")
    }

    private static func normalizeWorkspacePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), trimmed.utf8.count <= 1024, !trimmed.contains("\0") else {
            return nil
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// Antigravity 全局 `~/.gemini/config/hooks.json` 配置的预览、备份与原子合并。
/// 与 `TaskHookConfiguration` 保持相同安全边界：不静默改写，保留其他全部 Hook，写前校验原文未变并留备份。
public struct AntigravityHookConfiguration: Sendable {
    public let path: String
    public let original: Data?
    public let proposed: Data
    public var text: String { String(data: proposed, encoding: .utf8) ?? "" }

    public static var defaultPath: String {
        NSHomeDirectory() + "/.gemini/config/hooks.json"
    }

    public static func hookName(channel: String) -> String {
        channel == "development" ? "tokentracker-workspace-dev" : "tokentracker-workspace"
    }

    public static func isInstalled(path: String = defaultPath, channel: String) -> Bool {
        let resolved = expandPath(path)
        guard let data = FileManager.default.contents(atPath: resolved),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = root[hookName(channel: channel)] as? [String: Any] else {
            return false
        }
        if (entry["enabled"] as? Bool) == false { return false }
        let startHandlers = entry["SessionStart"] as? [[String: Any]] ?? []
        let stopHandlers = entry["Stop"] as? [[String: Any]] ?? []
        func hasCommand(_ list: [[String: Any]]) -> Bool {
            list.contains {
                ($0["type"] as? String ?? "command") == "command"
                    && ($0["command"] as? String)?.contains("antigravity-workspace") == true
            }
        }
        return hasCommand(startHandlers) && hasCommand(stopHandlers)
    }

    public static func preview(path: String = defaultPath, helper: String,
                               channel: String, installing: Bool) throws -> Self {
        let resolved = expandPath(path)
        let original = FileManager.default.contents(atPath: resolved)
        var root: [String: Any] = [:]
        if let original {
            guard let parsed = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw TaskBridgeError.invalidMessage
            }
            root = parsed
        }
        let key = hookName(channel: channel)
        if installing {
            let command = Resume.shlexQuote(helper) + " antigravity-workspace"
            let handler: [String: Any] = [
                "type": "command",
                "command": command,
                "timeout": 3,
            ]
            root[key] = [
                "SessionStart": [handler],
                "Stop": [handler],
            ]
        } else {
            root.removeValue(forKey: key)
        }
        let proposed = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return Self(path: resolved, original: original, proposed: proposed)
    }

    public func apply() throws {
        guard FileManager.default.contents(atPath: path) == original else {
            throw TaskBridgeError.invalidMessage
        }
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let original {
            let backup = path + ".tokentracker-backup-" + UUID().uuidString
            try original.write(to: URL(fileURLWithPath: backup), options: .atomic)
            chmod(backup, 0o600)
        }
        try proposed.write(to: url, options: .atomic)
        chmod(path, 0o600)
    }
}
