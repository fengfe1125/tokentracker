//
//  CodexScanner.swift
//  TokenTrackerCore
//
//  移植自 scanners/codex.py：rollout JSONL 优先，SQLite turn 遥测补缺。
//  input 归一化为不含缓存读/写。同 turn 优先 JSONL，SQLite 只补其缺少的
//  差额；没有可靠 turn 身份则按整个会话选择 JSONL。
//

import Foundation

public struct CodexScanner: ScannerAdapter {
    public let name = "codex"
    public let detail = "~/.codex/logs_2.sqlite 或 ~/.codex/sessions/"
    static let parserVersion = 6
    static let kindJSONL = "codex_jsonl"
    static let kindSQLite = "codex_sqlite"
    static let toolCallTypes: Set<String> = [
        "function_call", "custom_tool_call", "mcp_call", "local_shell_call",
        "shell_call", "computer_call", "apply_patch_call",
    ]
    static let toolOutputTypes: Set<String> = [
        "function_call_output", "custom_tool_call_output", "mcp_call_output",
        "local_shell_call_output", "shell_call_output", "computer_call_output",
        "apply_patch_call_output",
    ]
    private static let ignoredCompletedItemTypes: Set<String> = [
        "usermessage", "reasoning", "agentmessage", "assistantmessage",
        "message", "functioncalloutput", "contextcompaction", "compaction", "sleep",
    ]

    public let logsDB: String
    public let sessionsDir: String
    public let archivedSessionsDir: String?
    /// 测试可注入 zstd 解压器（默认调用系统 zstd）。
    public var zstdReader: (String) -> [(Int, [String: Any])] = iterZstdJSONL

    public init(logsDB: String, sessionsDir: String, archivedSessionsDir: String? = nil) {
        self.logsDB = expandPath(logsDB)
        self.sessionsDir = expandPath(sessionsDir)
        self.archivedSessionsDir = archivedSessionsDir.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : expandPath(trimmed)
        }
    }

    public func detect() -> Bool {
        FileManager.default.fileExists(atPath: logsDB)
            || isDirectory(sessionsDir)
            || (archivedSessionsDir.map(isDirectory) ?? false)
    }

    static func isRolloutFile(_ name: String) -> Bool {
        name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") || name.hasSuffix(".jsonl.zstd")
    }

    static func isCompressedRollout(_ path: String) -> Bool {
        path.hasSuffix(".jsonl.zst") || path.hasSuffix(".jsonl.zstd")
    }

    /// 剥离 `.zst` / `.zstd` 后缀，使压缩前后的 rollout 共享相同的规范 `.jsonl` 身份。
    static func canonicalRolloutPath(_ path: String) -> String {
        if path.hasSuffix(".jsonl.zst") {
            return String(path.dropLast(".zst".count))
        }
        if path.hasSuffix(".jsonl.zstd") {
            return String(path.dropLast(".zstd".count))
        }
        return path
    }

    /// 即使 `.jsonl` 已被压缩替换，仍通过父目录 `realPath` 还原与未压缩时一致的物理路径。
    static func canonicalRealPath(_ path: String) -> String {
        let canonical = canonicalRolloutPath(path)
        if FileManager.default.fileExists(atPath: canonical) {
            return realPath(canonical)
        }
        let ns = canonical as NSString
        let parent = realPath(ns.deletingLastPathComponent)
        return (parent as NSString).appendingPathComponent(ns.lastPathComponent)
    }

    static func fallbackSessionID(for path: String) -> String {
        let name = (canonicalRolloutPath(path) as NSString).lastPathComponent
        if name.hasSuffix(".jsonl") {
            return String(name.dropLast(".jsonl".count))
        }
        return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    private func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    // ------------------------------------------------------------ 解析 ----

    /// token_usage 字段正则（codex.turn.token_usage. 前缀可选，前面不能是词字符）。
    private static let fieldsRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?<![\w])(?:codex\.turn\.token_usage\.)?(input_tokens|cached_input_tokens|cache_write_input_tokens|output_tokens)=(\d+)"#)
    }()
    private static let modelRegex = try! NSRegularExpression(pattern: #"\bmodel=["']?([\w./:\-]+)"#)
    private static let threadRegex = try! NSRegularExpression(pattern: #"\bthread\.id=["']?([\w\-]+)"#)
    private static let turnRegex = try! NSRegularExpression(pattern: #"\bturn\.id=["']?([\w\-]+)"#)
    private static let spanRegex = try! NSRegularExpression(pattern: #"\bturn\{([^{}]*)\}"#)

    private static let aliases: [([String], Int)] = [
        (["input_tokens"], 0),
        (["output_tokens"], 1),
        (["cached_input_tokens"], 2),
        (["cache_write_input_tokens", "cache_creation_input_tokens", "cache_write"], 3),
    ]

    func timestamp(_ value: Any?) -> Int64 {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            let milliseconds = d < 1e12 ? d * 1000 : d
            return Int64(exactly: milliseconds.rounded(.towardZero)) ?? 0
        }
        if let s = value as? String { return parseISODateMs(s) ?? 0 }
        return 0
    }

    /// 校验计数器（严格非负 int、非 bool），无效返回 nil。
    func counts(_ raw: [String: Any]?) -> (Int64, Int64, Int64, Int64)? {
        guard let raw else { return nil }
        let allKeys = CodexScanner.aliases.flatMap { $0.0 }
        guard allKeys.contains(where: { raw[$0] != nil }) else { return nil }
        var values: [Int64] = []
        for (keys, _) in CodexScanner.aliases {
            let value = keys.compactMap { raw[$0] }.first
            guard let v = value.flatMap({ jsonStrictNonNegativeInt($0) }) ?? (value == nil ? 0 : nil)
            else { return nil }
            values.append(v)
        }
        return (values[0], values[1], values[2], values[3])
    }

    func normalized(_ c: (Int64, Int64, Int64, Int64)) -> (Int64, Int64, Int64, Int64) {
        (max(c.0 - c.2 - c.3, 0), c.1, c.2, c.3)
    }

    private func regexFirst(_ re: NSRegularExpression, _ body: String) -> String? {
        let range = NSRange(body.startIndex..., in: body)
        guard let match = re.firstMatch(in: body, range: range),
              let r = Range(match.range(at: 1), in: body) else { return nil }
        return String(body[r])
    }

    private func itemTime(_ value: Any?, fallback: Int64?) -> Int64? {
        let parsed = timestamp(value)
        return parsed > 0 ? parsed : fallback
    }

    private func itemDuration(_ item: [String: Any], started: Int64?, ended: Int64?) -> Int64? {
        if let duration = item["duration"] as? [String: Any] {
            let seconds = jsonInt(duration["secs"])
            let nanos = jsonInt(duration["nanos"])
            if seconds > 0 || nanos > 0 { return max(0, seconds * 1000 + nanos / 1_000_000) }
        }
        if let started, let ended { return max(0, ended - started) }
        return nil
    }

    private func itemStatus(_ item: [String: Any]) -> String {
        var status = ActivityNormalizer.status(item["status"])
        if status == "unknown", let success = item["success"] as? Bool {
            status = success ? "success" : "error"
        }
        if status == "unknown", let exitCode = item["exit_code"] as? NSNumber {
            status = exitCode.intValue == 0 ? "success" : "error"
        }
        return status == "unknown" ? "success" : status
    }

    private func commandName(_ item: [String: Any]) -> String {
        let parsed = item["parsed_cmd"] as? [[String: Any]] ?? []
        let kinds = Set(parsed.compactMap { ($0["type"] as? String)?.lowercased() })
        if kinds.count == 1, let kind = kinds.first {
            return ["read": "Read", "search": "Search", "list_files": "ListFiles"][kind] ?? "shell"
        }
        return "shell"
    }

    private func completedItem(_ item: [String: Any]) ->
        (rawName: String, kind: ActivityKind, parentCallID: String) {
        let itemType = item["type"] as? String ?? ""
        let normalizedType = itemType.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "_", with: "")
        if CodexScanner.ignoredCompletedItemTypes.contains(normalizedType) {
            return ("", .tool, "")
        }
        switch itemType {
        case "CommandExecution": return (commandName(item), .tool, "")
        case "FileChange": return ("apply_patch", .tool, "")
        case "McpToolCall":
            let server = (item["server"] as? String) ?? (item["server_name"] as? String) ?? ""
            let tool = (item["tool"] as? String) ?? (item["tool_name"] as? String)
                ?? (item["actionName"] as? String) ?? (item["name"] as? String) ?? ""
            let raw = server.isEmpty || tool.isEmpty ? (tool.isEmpty ? "mcp" : tool)
                : "mcp__\(server)__\(tool)"
            return (raw, .tool, "")
        case "DynamicToolCall":
            return ((item["tool"] as? String) ?? (item["name"] as? String) ?? "dynamic_tool", .tool, "")
        case "ImageView": return ("image_view", .tool, "")
        case "WebSearch": return ("web_search", .tool, "")
        case "Plan": return ("plan", .tool, "")
        case "Extension":
            let extKind = (item["kind"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if extKind == "web.search" || extKind == "web_search" {
                return ("web_search", .tool, "")
            }
            return (extKind.isEmpty ? "codex.extension" : extKind, .tool, "")
        case "CollabAgentToolCall":
            return ((item["tool"] as? String) ?? (item["name"] as? String) ?? "agent", .agent,
                    (item["sender_thread_id"] as? String)
                        ?? (item["parent_call_id"] as? String) ?? "")
        case "SubAgentActivity":
            let kind = (item["kind"] as? String) ?? "activity"
            return ("subagent.\(kind)", .agent, "")
        default:
            let fallback = itemType.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().replacingOccurrences(of: " ", with: "_")
            return ("codex.\(fallback.isEmpty ? "unknown_item" : fallback)", .tool, "")
        }
    }

    private func skillNames(_ item: [String: Any]) -> [String] {
        let parsed = item["parsed_cmd"] as? [[String: Any]] ?? []
        var names: [String] = []
        for row in parsed {
            // `cmd` is the structured command text. Passing it directly keeps
            // JSON object encoding details from hiding an explicit SKILL.md
            // path behind a dictionary bridge.
            let arguments = row["cmd"] ?? row["command"] ?? row
            let skill = ActivityNormalizer.skill(rawName: "skill_file", arguments: arguments,
                                                 allowPath: true)
            if skill.confidence == "derived", !skill.name.isEmpty, !names.contains(skill.name) {
                names.append(skill.name)
            }
        }
        return names
    }

    private func recordDerivedSkill(_ store: UsageStore, activityPath: String, sid: String,
                                    turn: String, parentID: String, started: Int64?,
                                    name: String, index: Int) throws -> (Int, Int) {
        try store.putActivityEvent(ActivityEvent(
            agent: self.name, sessionID: sid, turnID: turn, rawName: "skill_file",
            canonicalName: "skill.activate", namespace: "built-in", callID: "",
            parentCallID: parentID, startedAt: started, endedAt: started, durationMs: 0,
            status: "success", sourceKind: "codex_skill_file", confidence: "derived",
            skillName: name, skillConfidence: "derived",
            srcKey: "\(activityPath)|skill|\(parentID)|\(index)",
            eventKind: .skill, eventLayer: .execution))
    }

    // ------------------------------------------------------------ 落库 ----

    @discardableResult
    private func put(_ store: UsageStore, _ prices: PriceTable, key: String, sid: String,
                     turn: String, model: String, ts: Int64,
                     counts: (Int64, Int64, Int64, Int64), kind: String,
                     project: String = "", quality: String = "exact",
                     durationMs: Int64? = nil, ttftMs: Int64? = nil,
                     timingQuality: String = "") throws -> (Int, Int) {
        let n = normalized(counts)
        let quote = prices.quote(provider: "openai", model: model, input: n.0, output: n.1,
                                 cacheRead: n.2, cacheWrite: n.3, eventAtMs: ts)
        let existing = try store.conn.queryOne(
            "SELECT * FROM usage_events WHERE tool=? AND src_key=?", [name, key])
        // Don't erase a migrated historical price when the original catalog is
        // unavailable, or reprice just one part of a carried turn on a rescan.
        let preserve = existing.map { row in
            kind == Self.kindJSONL && row.string("source_kind") == kind &&
            row.string("session_id") == sid && row.string("source_scope") == turn &&
            row.string("model") == model && row.int("ts") == ts &&
            row.doubleOrNil("cost") != nil && (quote == nil || row.string("cost_source") == "recomputed") &&
            (row.int("input"), row.int("output"), row.int("cache_read"), row.int("cache_write")) == n
        } ?? false
        try store.putEvent(tool: name, srcKey: key, sessionID: sid, project: project,
                           ts: ts > 0 ? ts : 1, model: model,
                           input: n.0, output: n.1, cacheRead: n.2, cacheWrite: n.3,
                           cost: preserve ? existing?.doubleOrNil("cost") : quote?.cost, replace: true,
                           timeQuality: ts > 0 ? quality : "unallocated",
                           costSource: preserve ? (existing?.string("cost_source") ?? "estimate") : "estimate",
                           sourceKind: kind, sourceScope: turn, provider: quote?.provider ?? "openai",
                           priceVersionID: preserve ? existing?.stringOrNil("price_version_id") : quote?.priceVersionID,
                           durationMs: durationMs, ttftMs: ttftMs, timingQuality: timingQuality)
        return existing != nil ? (0, 1) : (1, 0)
    }

    private func coveredByJSONL(_ store: UsageStore, sid: String, turn: String) throws -> Bool {
        var sql = "SELECT 1 FROM usage_events WHERE tool=? AND session_id=? AND source_kind=?"
        var args: [Any?] = [name, sid, CodexScanner.kindJSONL]
        if !turn.isEmpty {
            sql += " AND (source_scope=? OR source_scope='')"
            args.append(turn)
        }
        return try store.conn.queryOne(sql + " LIMIT 1", args) != nil
    }

    private func jsonlCounts(_ store: UsageStore, sid: String, turn: String) throws -> (Int64, Int64, Int64, Int64) {
        let row = try store.conn.queryOne(
            "SELECT COALESCE(SUM(input+cache_read+cache_write),0) AS a,COALESCE(SUM(output),0) AS b,"
                + "COALESCE(SUM(cache_read),0) AS c,COALESCE(SUM(cache_write),0) AS d FROM usage_events "
                + "WHERE tool=? AND session_id=? AND source_kind=? AND source_scope=?",
            [name, sid, CodexScanner.kindJSONL, turn])
        return (row?.int("a") ?? 0, row?.int("b") ?? 0, row?.int("c") ?? 0, row?.int("d") ?? 0)
    }

    private func rawRow(_ row: Row) -> (Int64, Int64, Int64, Int64) {
        (row.int("input") + row.int("cache_read") + row.int("cache_write"),
         row.int("output"), row.int("cache_read"), row.int("cache_write"))
    }

    /// 减去四个互斥事件类别，而不是用包含缓存的 input 去减独立缓存计数。
    private func remaining(_ total: (Int64, Int64, Int64, Int64),
                           _ known: (Int64, Int64, Int64, Int64)) -> (Int64, Int64, Int64, Int64) {
        let tn = normalized(total), kn = normalized(known)
        let inp = max(tn.0 - kn.0, 0), out = max(tn.1 - kn.1, 0)
        let cached = max(tn.2 - kn.2, 0), written = max(tn.3 - kn.3, 0)
        return (inp + cached + written, out, cached, written)
    }

    /// 选取唯一填充的 span，绝不合并两个嵌套 turn。
    private func sqliteBody(_ body: String) -> String {
        let range = NSRange(body.startIndex..., in: body)
        let spans = CodexScanner.spanRegex.matches(in: body, range: range).compactMap {
            Range($0.range(at: 1), in: body).map { String(body[$0]) }
        }
        let candidates = spans.filter { $0.contains("codex.turn.token_usage.input_tokens=") }
        return candidates.last ?? body
    }

    // -------------------------------------------------------- SQLite 源 ----

    private func scanSQLite(_ store: UsageStore, _ prices: PriceTable,
                            cursor: inout [String: Any], full: Bool) throws -> (Int, Int, Int) {
        guard FileManager.default.fileExists(atPath: logsDB) else { return (0, 0, 0) }
        var added = 0, updated = 0
        let src = try sqliteRO(logsDB)

        var st = stat()
        guard stat(logsDB, &st) == 0 else { return (0, 0, 0) }
        let identity: [Any] = [Int64(st.st_dev), Int64(st.st_ino),
                               (logsDB as NSString).standardizingPath]
        let storedIdentity = cursor["logs2_identity"] as? [Any]
        let identityMatches: Bool
        if let storedIdentity, storedIdentity.count == 3 {
            identityMatches = (storedIdentity[0] as? NSNumber)?.int64Value == identity[0] as? Int64
                && (storedIdentity[1] as? NSNumber)?.int64Value == identity[1] as? Int64
                && (storedIdentity[2] as? String) == identity[2] as? String
        } else {
            identityMatches = false
        }
        var last: Int64 = (full || !identityMatches)
            ? 0 : ((cursor["logs2_last_id"] as? NSNumber)?.int64Value ?? 0)
        let maximum = try src.scalarInt("SELECT COALESCE(MAX(id),0) FROM logs")
        if maximum < last { last = 0 }
        let rows = try src.query(
            "SELECT id,ts,ts_nanos,feedback_log_body FROM logs WHERE id>? "
                + "AND feedback_log_body LIKE '%codex.turn.token_usage.input_tokens=%' ORDER BY id",
            [last])
        for row in rows {
            last = row.int("id")
            let body = sqliteBody(row.string("feedback_log_body"))
            let nsBody = body as NSString
            var fieldDict: [String: Any] = [:]
            for match in CodexScanner.fieldsRegex.matches(
                in: body, range: NSRange(body.startIndex..., in: body)) {
                let key = nsBody.substring(with: match.range(at: 1))
                let value = nsBody.substring(with: match.range(at: 2))
                fieldDict[key] = Int64(value) // Python dict 推导：后出现的覆盖先出现的
            }
            guard var parsedCounts = counts(fieldDict), parsedCounts != (0, 0, 0, 0) else { continue }
            let thread = regexFirst(CodexScanner.threadRegex, body)
            let turn = regexFirst(CodexScanner.turnRegex, body) ?? ""
            let sid = thread ?? (!turn.isEmpty ? turn : String(row.int("id")))
            let model = regexFirst(CodexScanner.modelRegex, body) ?? ""
            let tsRaw = row.int64OrZero("ts")
            var ts: Int64
            if tsRaw > Int64(1e14) {
                ts = tsRaw / 1_000_000
            } else {
                ts = timestamp(tsRaw == 0 ? nil : tsRaw)
                if tsRaw > 0 && tsRaw < Int64(1e11) {
                    ts += row.int("ts_nanos") / 1_000_000
                }
            }
            var key = "logs2|\(row.int("id"))"
            let old = try store.conn.queryOne(
                "SELECT * FROM usage_events WHERE tool=? AND src_key=?", [name, key])
            // 被替换的数据源可能复用了属于其他会话的行 ID。
            if let old, old.string("session_id") != sid
                || (!old.string("source_scope").isEmpty && old.string("source_scope") != turn) {
                key = "logs2|\(sid)|\(turn)|\(row.int("id"))"
            }
            if try coveredByJSONL(store, sid: sid, turn: turn) {
                let unscoped = try store.conn.queryOne(
                    "SELECT 1 FROM usage_events WHERE tool=? AND session_id=? AND source_kind=? AND source_scope='' LIMIT 1",
                    [name, sid, CodexScanner.kindJSONL]) != nil
                if turn.isEmpty || unscoped {
                    _ = try store.conn.execute(
                        "DELETE FROM usage_events WHERE tool=? AND src_key=? AND session_id=?",
                        [name, key, sid])
                    continue
                }
                // 还在增长的 rollout 可能只包含该 turn 的一部分；保留已核实的余额。
                parsedCounts = remaining(parsedCounts, try jsonlCounts(store, sid: sid, turn: turn))
                if parsedCounts == (0, 0, 0, 0) {
                    _ = try store.conn.execute(
                        "DELETE FROM usage_events WHERE tool=? AND session_id=? AND source_kind=? AND source_scope=?",
                        [name, sid, CodexScanner.kindSQLite, turn])
                    _ = try store.conn.execute(
                        "DELETE FROM usage_events WHERE tool=? AND src_key=? AND session_id=?",
                        [name, key, sid])
                    continue
                }
            }
            if !turn.isEmpty {
                if let same = try store.conn.queryOne(
                    "SELECT * FROM usage_events WHERE tool=? AND session_id=? AND source_kind=? AND source_scope=? ORDER BY id LIMIT 1",
                    [name, sid, CodexScanner.kindSQLite, turn]) {
                    // 多条日志行携带同一 turn 总量：复用首个 src_key，保留最大完整快照。
                    if same.string("src_key") != key {
                        _ = try store.conn.execute(
                            "DELETE FROM usage_events WHERE tool=? AND src_key=? AND session_id=?",
                            [name, key, sid])
                    }
                    key = same.string("src_key")
                    let existing = rawRow(same)
                    if parsedCounts.0 + parsedCounts.1 < existing.0 + existing.1 { continue }
                }
            }
            let (a, u) = try put(store, prices, key: key, sid: sid, turn: turn,
                                 model: model, ts: ts, counts: parsedCounts,
                                 kind: CodexScanner.kindSQLite)
            added += a
            updated += u
        }
        // 即使没有命中 token_usage 行，也推进游标至当前 MAX(id)，避免每次扫描重复扫全表增量。
        last = max(last, maximum)
        cursor["logs2_last_id"] = last
        cursor["logs2_identity"] = identity
        return (added, updated, 1)
    }

    // -------------------------------------------------------- JSONL 源 ----

    /// 从 logs_*.sqlite 读取每个 thread 的流式首个输出项到达时间（毫秒），用于推导 Codex TTFT。
    private func loadSQLiteStreamStarts() -> [String: [Int64]] {
        guard FileManager.default.fileExists(atPath: logsDB),
              let src = try? sqliteRO(logsDB),
              let rows = try? src.query(
                "SELECT thread_id,ts,ts_nanos FROM logs WHERE target='codex_core::stream_events_utils' "
                    + "AND thread_id IS NOT NULL AND thread_id!='' "
                    + "AND feedback_log_body LIKE '%try_run_sampling_request%Output item%' "
                    + "AND feedback_log_body NOT LIKE '%handle_output_item_done%' "
                    + "ORDER BY id")
        else { return [:] }
        var map: [String: [Int64]] = [:]
        for row in rows {
            let tid = row.string("thread_id")
            guard !tid.isEmpty else { continue }
            let tsRaw = row.int64OrZero("ts")
            guard tsRaw > 0 else { continue }
            let ms: Int64
            if tsRaw > Int64(1e14) {
                ms = tsRaw / 1_000_000
            } else if tsRaw < Int64(1e11) {
                ms = tsRaw * 1000 + row.int("ts_nanos") / 1_000_000
            } else {
                ms = tsRaw
            }
            map[tid, default: []].append(ms)
        }
        for key in map.keys { map[key]?.sort() }
        return map
    }

    private func firstStreamStart(in sorted: [Int64]?, after startMs: Int64, through endMs: Int64) -> Int64? {
        guard let sorted, !sorted.isEmpty, endMs > startMs else { return nil }
        // 二分查找首个 > startMs 且 <= endMs 的时间戳
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid] <= startMs { lo = mid + 1 } else { hi = mid }
        }
        guard lo < sorted.count, sorted[lo] <= endMs else { return nil }
        return sorted[lo]
    }

    struct RolloutEvent {
        var key: String
        var sid = ""
        var turn = ""
        var model = ""
        var ts: Int64 = 0
        var counts = (Int64(0), Int64(0), Int64(0), Int64(0))
        var project = ""
        var quality = "exact"
        var durationMs: Int64?
        var ttftMs: Int64?
        var timingQuality = ""
    }

    private func readRolloutEntries(_ path: String) -> [(Int, [String: Any])] {
        CodexScanner.isCompressedRollout(path) ? zstdReader(path) : iterJSONL(path)
    }

    private func rolloutEvents(canonicalPath: String,
                               entries: [(Int, [String: Any])],
                               streamStartsByThread: [String: [Int64]] = [:]) -> [RolloutEvent] {
        var events: [RolloutEvent] = []
        var sid = CodexScanner.fallbackSessionID(for: canonicalPath)
        var project = (canonicalPath as NSString).deletingLastPathComponent
        var model = "", turn = ""
        var sidFromMeta = false
        var previous: (Int64, Int64, Int64, Int64)?
        var stepStartTs: Int64?
        var pendingNextStartTs: Int64?
        var lastAssistantEndTs: Int64?
        struct FallbackKey: Hashable {
            let turn: String
            let ts: Int64
            let counts: (Int64, Int64, Int64, Int64)
            static func == (a: FallbackKey, b: FallbackKey) -> Bool {
                a.turn == b.turn && a.ts == b.ts && a.counts == b.counts
            }
            func hash(into hasher: inout Hasher) {
                hasher.combine(turn); hasher.combine(ts)
                hasher.combine(counts.0); hasher.combine(counts.1)
                hasher.combine(counts.2); hasher.combine(counts.3)
            }
        }
        var fallbackSeen = Set<FallbackKey>()
        var seenResponseIDs = Set<String>()

        // 新版 Codex 同时输出 token_usage_record 与 event_msg/token_count；
        // 只要 rollout 中存在有效的 token_count，就沿用它以免重复计数，仅在缺失时回退 token_usage_record。
        let hasTokenCount = entries.contains { _, obj in
            guard obj["type"] as? String == "event_msg",
                  let payload = obj["payload"] as? [String: Any],
                  payload["type"] as? String == "token_count",
                  let info = payload["info"] as? [String: Any] else { return false }
            return self.counts(info["total_token_usage"] as? [String: Any]) != nil
                || self.counts(info["last_token_usage"] as? [String: Any]) != nil
        }

        for (lineno, obj) in entries {
            let payload = obj["payload"] as? [String: Any] ?? [:]
            let kind = obj["type"] as? String
            let lineTs = timestamp(obj["timestamp"])
            if kind == "session_meta" {
                // 子代理/fork 的 rollout 会重放父会话的 session_meta：只有首条（自身）
                // 有权决定 sid，否则子会话用量记到父会话头上，且子会话的 SQLite
                // 遥测因找不到 JSONL 覆盖而把同一用量再算一遍。空串也回退。
                if !sidFromMeta, let id = payload["id"] as? String, !id.isEmpty {
                    sid = id
                    sidFromMeta = true
                }
                if let cwd = payload["cwd"] as? String, !cwd.isEmpty { project = cwd }
                continue
            }
            if kind == "turn_context" {
                if let m = payload["model"] as? String, !m.isEmpty { model = m }
                if let t = payload["turn_id"] as? String, !t.isEmpty { turn = t }
                if lineTs > 0 { stepStartTs = lineTs; pendingNextStartTs = nil; lastAssistantEndTs = nil }
                continue
            }
            if kind == "event_msg" && payload["type"] as? String == "task_started" {
                turn = (payload["turn_id"] as? String) ?? ""
                if lineTs > 0 && stepStartTs == nil { stepStartTs = lineTs }
                continue
            }
            if kind == "event_msg" && ["task_complete", "turn_aborted"].contains(payload["type"] as? String) {
                turn = ""
                stepStartTs = nil; pendingNextStartTs = nil; lastAssistantEndTs = nil
                continue
            }
            if kind == "response_item", lineTs > 0 {
                let itemType = payload["type"] as? String ?? ""
                let role = payload["role"] as? String ?? ""
                if CodexScanner.toolOutputTypes.contains(itemType) {
                    // 工具输出紧邻本步 token_count 之前到达：暂存为下一步的请求起点，不覆盖本步起点
                    pendingNextStartTs = lineTs
                } else if role == "user" {
                    stepStartTs = lineTs; pendingNextStartTs = nil; lastAssistantEndTs = nil
                } else if CodexScanner.toolCallTypes.contains(itemType)
                    || itemType == "reasoning"
                    || (itemType == "message" && role == "assistant") {
                    lastAssistantEndTs = lineTs
                }
            }
            let ts = lineTs
            let quality = "exact"
            let eventTurn = (payload["turn_id"] as? String) ?? (obj["turn_id"] as? String) ?? turn
            var counts: (Int64, Int64, Int64, Int64)?
            if kind == "event_msg" && payload["type"] as? String == "token_count" {
                guard let info = payload["info"] as? [String: Any] else { continue }
                let total = self.counts(info["total_token_usage"] as? [String: Any])
                let last = self.counts(info["last_token_usage"] as? [String: Any])
                if let total {
                    if previous == nil {
                        counts = total
                        // 续跑/分叉文件的首个 total 带着继承历史；只有 last
                        // 是这个文件中新发生、可以安全归因的调用。
                        if let last, last != total {
                            counts = last
                        }
                    } else if let prev = previous,
                              zip([total.0, total.1, total.2, total.3],
                                  [prev.0, prev.1, prev.2, prev.3]).contains(where: { $0 < $1 }) {
                        // compaction 可能重置计数器：建立新基线，不产生负差量。
                        previous = total
                        continue
                    } else if let prev = previous {
                        counts = (total.0 - prev.0, total.1 - prev.1, total.2 - prev.2, total.3 - prev.3)
                    }
                    previous = total
                } else if let last {
                    counts = last
                    let fingerprint = FallbackKey(turn: eventTurn, ts: ts, counts: last)
                    if fallbackSeen.contains(fingerprint) { continue }
                    fallbackSeen.insert(fingerprint)
                    // 之后的累计快照已包含这些调用。
                    let p = previous ?? (0, 0, 0, 0)
                    previous = (p.0 + last.0, p.1 + last.1, p.2 + last.2, p.3 + last.3)
                } else {
                    continue
                }
            } else if kind == "token_usage_record" {
                guard !hasTokenCount else { continue }
                if !sidFromMeta {
                    if let s = payload["thread_id"] as? String, !s.isEmpty { sid = s }
                    else if let s = payload["session_id"] as? String, !s.isEmpty { sid = s }
                }
                if let m = payload["model"] as? String, !m.isEmpty { model = m }
                if let responseID = payload["response_id"] as? String, !responseID.isEmpty,
                   !seenResponseIDs.insert(responseID).inserted {
                    continue
                }
                let step = self.counts(payload["usage"] as? [String: Any])
                let total = self.counts(payload["thread_token_usage"] as? [String: Any])
                if let step {
                    counts = step
                    if let total {
                        previous = total
                    } else {
                        let p = previous ?? (0, 0, 0, 0)
                        previous = (p.0 + step.0, p.1 + step.1, p.2 + step.2, p.3 + step.3)
                    }
                } else if let total {
                    if previous == nil {
                        counts = total
                    } else if let prev = previous,
                              zip([total.0, total.1, total.2, total.3],
                                  [prev.0, prev.1, prev.2, prev.3]).contains(where: { $0 < $1 }) {
                        previous = total
                        continue
                    } else if let prev = previous {
                        counts = (total.0 - prev.0, total.1 - prev.1, total.2 - prev.2, total.3 - prev.3)
                    }
                    previous = total
                } else {
                    continue
                }
            } else {
                let raw = (obj["tokens"] as? [String: Any]) ?? (obj["usage"] as? [String: Any])
                guard let c = self.counts(raw) else { continue }
                counts = c
                if let s = obj["thread_id"] as? String, !s.isEmpty { sid = s }
                else if let s = obj["session_id"] as? String, !s.isEmpty { sid = s }
                if let m = obj["model"] as? String, !m.isEmpty { model = m }
                else if let m = obj["modelId"] as? String, !m.isEmpty { model = m }
            }
            guard let finalCounts = counts,
                  finalCounts != (Int64(0), Int64(0), Int64(0), Int64(0)) else { continue }
            var durationMs: Int64?
            var ttftMs: Int64?
            var timingQuality = ""
            let endTs = lastAssistantEndTs ?? ts
            if let start = stepStartTs, endTs > start {
                if let firstStart = firstStreamStart(in: streamStartsByThread[sid], after: start, through: endTs) {
                    ttftMs = firstStart - start
                    let decodeMs = endTs - firstStart
                    durationMs = decodeMs >= UsageTiming.minDurationMs ? decodeMs : (endTs - start)
                    timingQuality = "derived"
                } else {
                    durationMs = endTs - start
                    timingQuality = "derived"
                }
            }
            if ts > 0 {
                stepStartTs = pendingNextStartTs ?? ts
            }
            pendingNextStartTs = nil
            lastAssistantEndTs = nil
            events.append(RolloutEvent(key: "legacy|\(canonicalPath)|\(lineno)", sid: sid,
                                       turn: eventTurn, model: model, ts: ts,
                                       counts: finalCounts, project: project, quality: quality,
                                       durationMs: durationMs, ttftMs: ttftMs, timingQuality: timingQuality))
        }
        return events
    }

    private func replaceSQLiteScope(_ store: UsageStore, _ prices: PriceTable,
                                    event: RolloutEvent,
                                    previousJSONL: (Int64, Int64, Int64, Int64)) throws {
        let sid = event.sid, turn = event.turn
        if turn.isEmpty {
            _ = try store.conn.execute(
                "DELETE FROM usage_events WHERE tool=? AND session_id=? AND source_kind=?",
                [name, sid, CodexScanner.kindSQLite])
            return
        }
        _ = try store.conn.execute(
            "DELETE FROM usage_events WHERE tool=? AND session_id=? AND source_kind=? AND source_scope=''",
            [name, sid, CodexScanner.kindSQLite])
        if let same = try store.conn.queryOne(
            "SELECT * FROM usage_events WHERE tool=? AND session_id=? AND source_kind=? AND source_scope=?",
            [name, sid, CodexScanner.kindSQLite, turn]) {
            let raw = rawRow(same)
            let total = (raw.0 + previousJSONL.0, raw.1 + previousJSONL.1,
                         raw.2 + previousJSONL.2, raw.3 + previousJSONL.3)
            let rest = remaining(total, try jsonlCounts(store, sid: sid, turn: turn))
            if rest != (0, 0, 0, 0) {
                _ = try put(store, prices, key: same.string("src_key"), sid: sid, turn: turn,
                            model: same.string("model"), ts: same.int("ts"), counts: rest,
                            kind: CodexScanner.kindSQLite, project: same.string("project"),
                            quality: same.string("time_quality"))
            } else {
                _ = try store.conn.execute("DELETE FROM usage_events WHERE tool=? AND src_key=?",
                                           [name, same.string("src_key")])
            }
        }
    }

    private func scanRolloutActivity(_ store: UsageStore, canonicalPath: String,
                                     entries: [(Int, [String: Any])]) throws -> (Int, Int) {
        let activityPath = CodexScanner.canonicalRealPath(canonicalPath)
        var sid = CodexScanner.fallbackSessionID(for: canonicalPath)
        for (_, obj) in entries {
            let payload = obj["payload"] as? [String: Any] ?? [:]
            if obj["type"] as? String == "session_meta",
               let value = payload["id"] as? String, !value.isEmpty {
                sid = value
                break
            }
        }
        var turns: [Int: String] = [:]
        var turn = ""
        var completedIDs = Set<String>()
        var toolOutputs: [String: (status: String, endedAt: Int64?)] = [:]
        for (lineno, obj) in entries {
            let payload = obj["payload"] as? [String: Any] ?? [:]
            let kind = obj["type"] as? String ?? ""
            if kind == "turn_context", let value = payload["turn_id"] as? String, !value.isEmpty {
                turn = value
            } else if kind == "event_msg", payload["type"] as? String == "task_started" {
                turn = payload["turn_id"] as? String ?? turn
            }
            turns[lineno] = (payload["turn_id"] as? String) ?? (obj["turn_id"] as? String) ?? turn
            if kind == "event_msg", payload["type"] as? String == "item_completed",
               let item = payload["item"] as? [String: Any] {
                if let id = item["id"] as? String, !id.isEmpty { completedIDs.insert(id) }
                for key in ["call_id", "callId"] {
                    if let id = item[key] as? String, !id.isEmpty { completedIDs.insert(id) }
                }
            } else if kind == "response_item",
                      let itemType = payload["type"] as? String,
                      CodexScanner.toolOutputTypes.contains(itemType) {
                let callID = jsonOrString(payload["call_id"], payload["callId"], payload["id"])
                if !callID.isEmpty {
                    let tsValue = timestamp(obj["timestamp"])
                    let ended: Int64? = tsValue == 0 ? nil : tsValue
                    toolOutputs[callID] = (responseOutputStatus(payload), ended)
                }
            }
        }

        var added = 0, updated = 0
        for (lineno, obj) in entries {
            let payload = obj["payload"] as? [String: Any] ?? [:]
            guard obj["type"] as? String == "event_msg",
                  payload["type"] as? String == "item_completed",
                  let item = payload["item"] as? [String: Any] else { continue }
            let descriptor = completedItem(item)
            guard !descriptor.rawName.isEmpty else { continue }
            let itemID = jsonIdentifier(item["id"], payload["item_id"], lineno)
            let base = timestamp(obj["timestamp"])
            let started = itemTime(payload["started_at_ms"] ?? item["started_at_ms"],
                                   fallback: base == 0 ? nil : base)
            let ended = itemTime(payload["completed_at_ms"] ?? item["completed_at_ms"],
                                 fallback: base == 0 ? nil : base)
            let callID = jsonIdentifier(item["call_id"], item["callId"], itemID)
            var parent = descriptor.parentCallID
            if parent.isEmpty { parent = jsonOrString(payload["parent_call_id"], descriptor.kind == .agent ? payload["thread_id"] : nil) }
            let change = try store.recordActivity(
                agent: name, srcKey: "\(activityPath)|execution|\(itemID)",
                rawName: descriptor.rawName, sessionID: sid, turnID: turns[lineno] ?? "",
                callID: callID, parentCallID: parent, startedAt: started, endedAt: ended,
                durationMs: itemDuration(item, started: started, ended: ended),
                status: itemStatus(item), sourceKind: "codex_item_completed",
                confidence: "exact", eventKind: descriptor.kind, eventLayer: .execution)
            added += change.added; updated += change.updated
            for (index, skillName) in skillNames(item).enumerated() {
                let skill = try recordDerivedSkill(store, activityPath: activityPath, sid: sid,
                    turn: turns[lineno] ?? "", parentID: itemID, started: started,
                    name: skillName, index: index)
                added += skill.0; updated += skill.1
            }
        }

        var pairedCallIDs = Set<String>()
        for (lineno, obj) in entries {
            let payload = obj["payload"] as? [String: Any] ?? [:]
            guard obj["type"] as? String == "response_item" else { continue }
            let itemType = payload["type"] as? String ?? ""
            let tsValue = timestamp(obj["timestamp"])
            let ts: Int64? = tsValue == 0 ? nil : tsValue
            let callID = jsonOrString(payload["call_id"], payload["callId"], payload["id"])
            if CodexScanner.toolCallTypes.contains(itemType) {
                let responseID = jsonIdentifier(payload["id"], callID, lineno)
                guard !completedIDs.contains(responseID), !completedIDs.contains(callID) else { continue }
                var rawName = payload["name"] as? String ?? ""
                if rawName.isEmpty {
                    if ["local_shell_call", "shell_call"].contains(itemType) { rawName = "shell" }
                    else if itemType == "apply_patch_call" { rawName = "apply_patch" }
                    else if itemType == "computer_call" { rawName = "computer" }
                }
                guard !rawName.isEmpty else { continue }
                let isSkill = ["skill", "skill_view"].contains(rawName.lowercased())
                let matchedOutput = !callID.isEmpty ? toolOutputs[callID] : nil
                if matchedOutput != nil { pairedCallIDs.insert(callID) }
                let confirmed = isSkill || matchedOutput != nil
                let duration: Int64? = {
                    guard let started = ts, let ended = matchedOutput?.endedAt else { return nil }
                    return max(0, ended - started)
                }()
                let change = try store.recordActivity(
                    agent: name, srcKey: "\(activityPath)|request|\(responseID)",
                    rawName: rawName, sessionID: sid, turnID: turns[lineno] ?? "",
                    callID: callID, startedAt: ts, endedAt: matchedOutput?.endedAt,
                    durationMs: duration,
                    status: matchedOutput?.status ?? "unknown",
                    sourceKind: confirmed ? (isSkill ? "codex_response_skill" : "codex_tool_call")
                        : "codex_request_fallback",
                    confidence: confirmed ? "exact" : "derived",
                    arguments: isSkill ? jsonOrAny(payload["arguments"], payload["input"]) : nil,
                    eventKind: isSkill ? .skill : .tool,
                    eventLayer: confirmed ? .execution : .requestFallback)
                added += change.added; updated += change.updated
            } else if CodexScanner.toolOutputTypes.contains(itemType) {
                guard !callID.isEmpty, !pairedCallIDs.contains(callID) else { continue }
                updated += try store.completeActivity(agent: name, sessionID: sid, callID: callID,
                                                       status: responseOutputStatus(payload),
                                                       endedAt: ts)
            }
        }
        return (added, updated)
    }

    private func responseOutputStatus(_ payload: [String: Any]) -> String {
        var status = ActivityNormalizer.status(payload["status"])
        if status == "unknown", let output = payload["output"] as? [String: Any] {
            if (output["is_error"] as? Bool) == true || output["error"] != nil {
                status = "error"
            } else if let exitCode = output["exit_code"] as? NSNumber {
                status = exitCode.intValue == 0 ? "success" : "error"
            } else {
                status = "success"
            }
        }
        if status == "unknown", let text = payload["output"] as? String,
           let data = text.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (parsed["is_error"] as? Bool) == true || parsed["error"] != nil {
                status = "error"
            } else if let exitCode = parsed["exit_code"] as? NSNumber {
                status = exitCode.intValue == 0 ? "success" : "error"
            } else {
                status = ActivityNormalizer.status(parsed["status"])
            }
        }
        return status == "unknown" ? "success" : status
    }

    private struct RolloutCandidate {
        let path: String
        let canonicalPath: String
        let isArchived: Bool
    }

    private func discoverRollouts() -> [RolloutCandidate] {
        var byCanonical: [String: RolloutCandidate] = [:]
        var activeBasenames = Set<String>()

        func collect(dir: String, isArchived: Bool) {
            guard isDirectory(dir),
                  let enumerator = FileManager.default.enumerator(atPath: dir) else { return }
            var paths: [String] = []
            for case let entry as String in enumerator where CodexScanner.isRolloutFile(entry) {
                paths.append((dir as NSString).appendingPathComponent(entry))
            }
            paths.sort()
            for path in paths {
                let canonical = CodexScanner.canonicalRolloutPath(path)
                let base = (canonical as NSString).lastPathComponent
                if isArchived && activeBasenames.contains(base) {
                    continue
                }
                if let existing = byCanonical[canonical] {
                    // 同一规范路径同时存在未压缩与压缩副本时，优先未压缩 `.jsonl`。
                    if CodexScanner.isCompressedRollout(existing.path) && !CodexScanner.isCompressedRollout(path) {
                        byCanonical[canonical] = RolloutCandidate(path: path, canonicalPath: canonical, isArchived: isArchived)
                    }
                } else {
                    byCanonical[canonical] = RolloutCandidate(path: path, canonicalPath: canonical, isArchived: isArchived)
                }
                if !isArchived {
                    activeBasenames.insert(base)
                }
            }
        }

        collect(dir: sessionsDir, isArchived: false)
        if let archived = archivedSessionsDir,
           archived != sessionsDir,
           realPath(archived) != realPath(sessionsDir) {
            collect(dir: archived, isArchived: true)
        }
        return byCanonical.values.sorted { $0.canonicalPath < $1.canonicalPath }
    }

    /// 归档文件若早先已在 `sessions/` 中扫描过，且原路径（含 `.zst`/`.zstd`）已消失，
    /// 复用原规范路径作为 `src_key` 前缀以原地覆盖更新，防止归档移动造成重复计数。
    private func resolvedArchivedCanonicalPath(_ store: UsageStore, candidate: RolloutCandidate,
                                               sid: String) throws -> String {
        guard candidate.isArchived else { return candidate.canonicalPath }
        let base = (candidate.canonicalPath as NSString).lastPathComponent
        let rows = try store.conn.query(
            "SELECT DISTINCT src_key FROM usage_events WHERE tool=? AND session_id=? AND source_kind=? "
                + "AND src_key LIKE ?",
            [name, sid, CodexScanner.kindJSONL, "legacy|%/\(base)|%"])
        for row in rows {
            let key = row.string("src_key")
            guard let oldPath = SessionSourceResolver.extractPrefixedSrcKeyPath(key, prefix: "legacy|"),
                  oldPath != candidate.canonicalPath else { continue }
            let oldExists = FileManager.default.fileExists(atPath: oldPath)
                || FileManager.default.fileExists(atPath: oldPath + ".zst")
                || FileManager.default.fileExists(atPath: oldPath + ".zstd")
            if !oldExists {
                return oldPath
            }
        }
        return candidate.canonicalPath
    }

    private func scanLegacy(_ store: UsageStore, _ prices: PriceTable,
                            cursor: inout [String: Any], full: Bool) throws -> (Int, Int, Int, Int, Int) {
        let allCandidates = discoverRollouts()
        guard !allCandidates.isEmpty else { return (0, 0, 0, 0, 0) }
        var added = 0, updated = 0, files = 0, activityAdded = 0, activityUpdated = 0
        let changedCandidates = allCandidates.filter { full || fingerprintChanged(cursor: cursor, path: $0.path) }
        let streamStartsByThread = changedCandidates.isEmpty ? [:] : loadSQLiteStreamStarts()
        // Avoid a second SQL lookup for every ordinary event during a full scan.
        let replayKeys: Set<String> = changedCandidates.isEmpty ? [] : Set(try store.conn
            .query("SELECT src_key FROM codex_replay_duplicates").map { $0.string("src_key") })
        for candidate in changedCandidates {
            let path = candidate.path
            guard let statKey = StatKey(path: path) else { continue }
            files += 1
            let entries = readRolloutEntries(path)
            var effectiveCanonical = candidate.canonicalPath
            if candidate.isArchived {
                var sid = CodexScanner.fallbackSessionID(for: candidate.canonicalPath)
                for (_, obj) in entries {
                    if obj["type"] as? String == "session_meta",
                       let payload = obj["payload"] as? [String: Any],
                       let id = payload["id"] as? String, !id.isEmpty {
                        sid = id
                        break
                    }
                }
                effectiveCanonical = try resolvedArchivedCanonicalPath(store, candidate: candidate, sid: sid)
            }
            for event in rolloutEvents(canonicalPath: effectiveCanonical, entries: entries,
                                       streamStartsByThread: streamStartsByThread) {
                let key = event.key
                if replayKeys.contains(key) {
                    let n = normalized(event.counts)
                    if try store.isMigratedCodexReplay(key: key, session: event.sid, turn: event.turn,
                                                      model: event.model, ts: event.ts, counts: n) { continue }
                }
                // 只有经过校验的非空 payload 才有权替换。
                let previousJSONL = try jsonlCounts(store, sid: event.sid, turn: event.turn)
                let (a, u) = try put(store, prices, key: key, sid: event.sid, turn: event.turn,
                                     model: event.model, ts: event.ts, counts: event.counts,
                                     kind: CodexScanner.kindJSONL, project: event.project,
                                     quality: event.quality,
                                     durationMs: event.durationMs, ttftMs: event.ttftMs,
                                     timingQuality: event.timingQuality)
                try replaceSQLiteScope(store, prices, event: event, previousJSONL: previousJSONL)
                added += a
                updated += u
            }
            let activity = try scanRolloutActivity(store, canonicalPath: effectiveCanonical, entries: entries)
            activityAdded += activity.0
            activityUpdated += activity.1
            cursor[path] = statKey.asDict
            // 压缩替换后清理失效的 `.jsonl` 游标键，避免游标持续膨胀。
            if path != candidate.canonicalPath,
               !FileManager.default.fileExists(atPath: candidate.canonicalPath) {
                cursor.removeValue(forKey: candidate.canonicalPath)
            }
        }
        return (added, updated, files, activityAdded, activityUpdated)
    }

    // ------------------------------------------------------------ 入口 ----

    public func scan(_ store: UsageStore, _ prices: PriceTable, full: Bool) throws -> ScanOutcome {
        var cursor = try store.getScanCursor(tool: name)
        let effectiveFull = full
            || (cursor["parser_version"] as? NSNumber)?.intValue != CodexScanner.parserVersion
            || activityNeedsBackfill(cursor)
            || UsageTiming.needsBackfill(cursor)
        // 数据源删除、插入、游标移动一起回滚（即使调用方捕获后继续其他工具）。
        _ = try store.conn.execute("SAVEPOINT codex_scan")
        do {
            // JSONL 先扫（主源），SQLite 后扫补缺：同一趟内去重查询就能看到
            // 最新的 JSONL 归因，归因变更无需等下一次全量扫描才收敛。
            let (a2, u2, f2, aa2, au2) = try scanLegacy(
                store, prices, cursor: &cursor, full: effectiveFull)
            let (a1, u1, f1) = try scanSQLite(store, prices, cursor: &cursor, full: effectiveFull)
            let ambiguous = try store.conn.query(
                "SELECT old.id FROM usage_events old WHERE old.tool=? AND old.source_kind='' "
                    + "AND old.src_key LIKE 'logs2|%' AND EXISTS "
                    + "(SELECT 1 FROM usage_events new WHERE new.tool=old.tool AND new.session_id=old.session_id AND new.source_kind=?)",
                [name, CodexScanner.kindJSONL])
            for row in ambiguous {
                _ = try store.conn.execute("UPDATE usage_events SET time_quality='unallocated' WHERE id=?",
                                           [row.int("id")])
            }
            cursor["parser_version"] = CodexScanner.parserVersion
            markActivityCurrent(&cursor)
            UsageTiming.markCurrent(&cursor)
            let cursorJSON = String(data: try JSONSerialization.data(withJSONObject: cursor),
                                    encoding: .utf8) ?? "{}"
            _ = try store.conn.execute("INSERT OR REPLACE INTO scan_state(tool,cursor) VALUES (?,?)",
                                       [name, cursorJSON])
            _ = try store.conn.execute("RELEASE SAVEPOINT codex_scan")
            var outcome = ScanOutcome(added: a1 + a2, updated: u1 + u2, files: f1 + f2,
                                      activityAdded: aa2, activityUpdated: au2)
            if !ambiguous.isEmpty {
                outcome.warning = "保留 \(ambiguous.count) 条无法核实与 JSONL 对应关系的旧 Codex 日志；已标记时间未知，可能存在重复历史。"
            }
            return outcome
        } catch {
            _ = try? store.conn.execute("ROLLBACK TO SAVEPOINT codex_scan")
            _ = try? store.conn.execute("RELEASE SAVEPOINT codex_scan")
            throw error
        }
    }
}

private extension Row {
    func int64OrZero(_ key: String) -> Int64 { int(key) }
}
