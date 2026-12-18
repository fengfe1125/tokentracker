//
//  LiveSessionMonitor.swift
//  TokenTrackerCore
//
//  轻量只读实时会话探测：只检查最近活跃窗口内被修改的日志文件尾部（不写 SQLite），
//  为首页「实时读取」窗口提供进行中的 Agent、阶段、耗时、Token、输出速度与首帧延迟。
//

import Foundation

public enum LiveSessionPhase: Equatable, Sendable {
    case waitingFirstToken
    case generating
    case runningTool(String)
    case recentlyActive

    public var isInProgress: Bool {
        switch self {
        case .waitingFirstToken, .generating, .runningTool: return true
        case .recentlyActive: return false
        }
    }
}

/// A settled output interval. Logs provide totals, not individual token timestamps.
public struct LiveOutputInterval: Equatable, Sendable {
    let endMs: Int64
    let durationMs: Int64
    let tokens: Int64

    var rate: Double { Double(tokens) * 1000 / Double(durationMs) }
}

public struct LiveSessionSnapshot: Identifiable, Equatable, Sendable {
    public var id: String { "\(tool)|\(sessionID)" }
    public var tool: String
    public var sessionID: String
    public var title: String
    public var project: String
    public var model: String
    public var phase: LiveSessionPhase
    public var stepStartedAtMs: Int64?
    public var lastActivityAtMs: Int64
    public var recentTokens: Int64
    public var recentOutputTokens: Int64
    public var lastSpeedTokPerSec: Double?
    public var lastTtftMs: Double?
    public var avgSpeedTokPerSec: Double?
    public var avgTtftMs: Double?
    public var timedSamples: Int
    public var ttftSamples: Int
    /// 最近有效步骤的输出速度，按日志顺序，每步一个样本。
    public var speedHistory: [Double]
    private let intervals: [LiveOutputInterval]
    public var isTtftEstimated: Bool

    /// Prorate partial steps and include idle time. Never extrapolate beyond
    /// a reported interval or treat a window with no observations as zero.
    public func rollingSpeed(atMs now: Int64) -> Double? {
        let cutoff = now - 10_000
        let earliest = max(cutoff, intervals.first.map { $0.endMs - $0.durationMs } ?? now)
        var tokens = 0.0
        for step in intervals where step.endMs > cutoff && step.endMs > 0 {
            let start = max(cutoff, step.endMs - step.durationMs)
            let end = min(now, step.endMs)
            guard end > start else { continue }
            tokens += step.rate * Double(end - start) / 1000
        }
        return tokens > 0 && now > earliest ? tokens * 1000 / Double(now - earliest) : nil
    }

    public func rollingTrace(atMs now: Int64) -> [Double?] {
        (0...60).map { rollingSpeed(atMs: now - Int64(60 - $0) * 1000) }
    }

    public var isInProgress: Bool { phase.isInProgress }

    public init(tool: String, sessionID: String, title: String, project: String,
                model: String, phase: LiveSessionPhase, stepStartedAtMs: Int64? = nil,
                lastActivityAtMs: Int64, recentTokens: Int64 = 0, recentOutputTokens: Int64 = 0,
                lastSpeedTokPerSec: Double? = nil, lastTtftMs: Double? = nil,
                avgSpeedTokPerSec: Double? = nil, avgTtftMs: Double? = nil,
                timedSamples: Int = 0, ttftSamples: Int = 0,
                speedHistory: [Double] = [], intervals: [LiveOutputInterval] = [], isTtftEstimated: Bool = false) {
        self.tool = tool
        self.sessionID = sessionID
        self.title = title
        self.project = project
        self.model = model
        self.phase = phase
        self.stepStartedAtMs = stepStartedAtMs
        self.lastActivityAtMs = lastActivityAtMs
        self.recentTokens = recentTokens
        self.recentOutputTokens = recentOutputTokens
        self.lastSpeedTokPerSec = lastSpeedTokPerSec
        self.lastTtftMs = lastTtftMs
        self.avgSpeedTokPerSec = avgSpeedTokPerSec
        self.avgTtftMs = avgTtftMs
        self.timedSamples = timedSamples
        self.ttftSamples = ttftSamples
        self.intervals = intervals
        self.speedHistory = speedHistory.isEmpty
            ? intervals.suffix(24).map(\.rate) : Array(speedHistory.suffix(24))
        self.isTtftEstimated = isTtftEstimated
    }
}

public enum LiveSessionProbe {
    /// 读取文件尾部的最大字节数（256 KB 足以覆盖最近若干轮请求与流式分块）。
    private static let tailMaxBytes: Int64 = 256 * 1024
    /// 按行流式读取文件头部以获取元数据（Codex CLI session_meta ~29 KB、turn_context ~190 KB）。
    private static let headMaxLines: Int = 32
    private static let headMaxBytes: Int64 = 512 * 1024

    /// 返回适合交由 FSEvents 监听的实时日志目录列表（复用 ScanRoots 的 CODEX_HOME 与 antigravity* 动态目录解析）。
    public static func watchedDirectories(roots: ScanRoots) -> [String] {
        var dirs: [String] = [
            roots.claude,
            roots.codexSessions,
            roots.codexArchivedSessions,
        ]
        let agRoots = effectiveAntigravityRoots(roots)
        dirs.append(contentsOf: agRoots)
        // 同时监听 Antigravity 同级 conversations 目录（含 .db-wal 实时写入）
        for root in agRoots {
            let parent = (expandPath(root) as NSString).deletingLastPathComponent
            let convs = (parent as NSString).appendingPathComponent("conversations")
            dirs.append(convs)
        }
        dirs.append(contentsOf: roots.piRoots)
        return LiveDirectoryWatcher.existingDirectories(from: dirs)
    }

    /// 扫描所有支持工具中最近活跃的会话（默认只看最近 90 秒内有写入的日志，正在运行态最多容忍 120 秒无新落盘）。
    public static func probe(roots: ScanRoots,
                             nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
                             inProgressWindowSec: TimeInterval = 120,
                             recentWindowSec: TimeInterval = 45) -> [LiveSessionSnapshot] {
        let maxAgeMs = Int64(max(inProgressWindowSec, recentWindowSec) * 1000)
        let recentAgeMs = Int64(recentWindowSec * 1000)
        var out: [LiveSessionSnapshot] = []

        out.append(contentsOf: probeClaude(root: roots.claude, nowMs: nowMs,
                                           maxAgeMs: maxAgeMs, recentAgeMs: recentAgeMs))
        out.append(contentsOf: probeCodex(sessionsDir: roots.codexSessions, nowMs: nowMs,
                                          maxAgeMs: maxAgeMs, recentAgeMs: recentAgeMs))
        out.append(contentsOf: probeAntigravity(roots: effectiveAntigravityRoots(roots),
                                                workspaceMapPath: roots.antigravityWorkspaceMap,
                                                nowMs: nowMs,
                                                maxAgeMs: maxAgeMs, recentAgeMs: recentAgeMs))
        out.append(contentsOf: probePi(roots: roots.piRoots, nowMs: nowMs,
                                       maxAgeMs: maxAgeMs, recentAgeMs: recentAgeMs))

        out.sort { lhs, rhs in
            if lhs.isInProgress != rhs.isInProgress { return lhs.isInProgress }
            return lhs.lastActivityAtMs > rhs.lastActivityAtMs
        }
        return out
    }

    // -------------------------------------------------------- 路径解析 ----

    /// 委托给 `ScanRoots.resolvedAntigravityRoots()` 动态解析 `~/.gemini/antigravity*/brain` 与 T3 Code 目录，并按真实路径去重。
    static func effectiveAntigravityRoots(_ roots: ScanRoots) -> [String] {
        var seen = Set<String>()
        return roots.resolvedAntigravityRoots().map(expandPath).filter { path in
            seen.insert(realPath(path)).inserted
        }
    }

    // -------------------------------------------------------- 文件读取工具 ----

    private static func recentFiles(under root: String, suffix: String,
                                    nowMs: Int64, maxAgeMs: Int64) -> [(path: String, mtimeMs: Int64)] {
        let expanded = expandPath(root)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue,
              let enumerator = FileManager.default.enumerator(atPath: expanded) else { return [] }
        var found: [(path: String, mtimeMs: Int64)] = []
        let cutoffMs = nowMs - maxAgeMs
        for case let rel as String in enumerator {
            guard rel.hasSuffix(suffix) else { continue }
            let path = (expanded as NSString).appendingPathComponent(rel)
            guard let sk = StatKey(path: path) else { continue }
            let mtimeMs = sk.m / 1_000_000
            if mtimeMs >= cutoffMs {
                found.append((path: path, mtimeMs: mtimeMs))
            }
        }
        found.sort { $0.mtimeMs > $1.mtimeMs }
        return Array(found.prefix(8))
    }

    /// 按行流式读取文件头部（最多 `headMaxLines` 行或 `headMaxBytes` 字节），
    /// 避免 16 KB 固定截断破坏 Codex CLI 28+ KB 的首行 `session_meta` 与后移的 `turn_context`。
    private static func readHeadObjects(_ path: String) -> [[String: Any]] {
        guard let reader = ByteLineReader(path: path, offset: 0) else { return [] }
        var out: [[String: Any]] = []
        out.reserveCapacity(16)
        var linesRead = 0
        while linesRead < headMaxLines, let (offset, rawLine, _) = reader.readLine() {
            if linesRead > 0 && offset >= headMaxBytes { break }
            linesRead += 1
            if rawLine.count > Int(headMaxBytes) { continue }
            let payload = rawLine.last == 0x0A ? Data(rawLine.dropLast()) : rawLine
            let trimmed = String(decoding: payload, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
            else { continue }
            out.append(obj)
        }
        return out
    }

    private static func readTailObjects(_ path: String) -> [[String: Any]] {
        guard let sk = StatKey(path: path), sk.s > 0,
              let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let startOffset = max(Int64(0), sk.s - tailMaxBytes)
        if startOffset > 0 {
            do { try handle.seek(toOffset: UInt64(startOffset)) } catch { return [] }
        }
        let data = handle.readDataToEndOfFile()
        return parseJSONLines(data, dropFirstPartial: startOffset > 0)
    }

    private static func parseJSONLines(_ data: Data, dropFirstPartial: Bool) -> [[String: Any]] {
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if dropFirstPartial && !lines.isEmpty {
            lines.removeFirst()
        }
        var out: [[String: Any]] = []
        out.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
            else { continue }
            out.append(obj)
        }
        return out
    }

    private static func parseAnyTS(_ raw: Any?) -> Int64 {
        if let s = raw as? String, let parsed = parseISODateMs(s) { return parsed }
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            if d > 0 { return Int64(d < 1e12 ? d * 1000 : d) }
        }
        return 0
    }

    private static func shortProjectName(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let cleaned = path.hasSuffix("/") ? String(path.dropLast()) : path
        let base = (cleaned as NSString).lastPathComponent
        return base.isEmpty ? cleaned : base
    }

    // -------------------------------------------------------- Claude Code ----

    /// 实时回退标题过滤：仅在 LiveSessionMonitor 内部跳过中继/唤醒/IDE 包装前缀，不影响历史扫描器与差分基线。
    private static let liveIgnoredUserPrefixes = [
        "<relay",
        "<wake",
        "<ide_",
    ]

    private static func liveFallbackUserText(_ obj: [String: Any]) -> String {
        let text = userText(obj)
        guard !text.isEmpty else { return "" }
        let lowered = text.lowercased()
        if liveIgnoredUserPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return ""
        }
        return text
    }

    /// Claude Code 显式标题记录优先级：`custom-title` > `ai-title` > `summary` > `agent-name`。
    private static func claudeRecordTitle(_ obj: [String: Any]) -> (priority: Int, title: String)? {
        guard let kind = obj["type"] as? String else { return nil }
        let raw: String?
        let priority: Int
        switch kind {
        case "custom-title":
            raw = obj["customTitle"] as? String
            priority = 4
        case "ai-title":
            raw = obj["aiTitle"] as? String
            priority = 3
        case "summary":
            raw = obj["summary"] as? String
            priority = 2
        case "agent-name":
            raw = obj["agentName"] as? String
            priority = 1
        default:
            return nil
        }
        guard let raw else { return nil }
        let cleaned = cleanSessionTitle(raw)
        return cleaned.isEmpty ? nil : (priority, cleaned)
    }

    private static func probeClaude(root: String, nowMs: Int64,
                                    maxAgeMs: Int64, recentAgeMs: Int64) -> [LiveSessionSnapshot] {
        let files = recentFiles(under: root, suffix: ".jsonl", nowMs: nowMs, maxAgeMs: maxAgeMs)
        var out: [LiveSessionSnapshot] = []
        for (path, mtimeMs) in files {
            let sessionID = String(((path as NSString).lastPathComponent).dropLast(".jsonl".count))
            let head = readHeadObjects(path)
            let tail = readTailObjects(path)
            guard !tail.isEmpty else { continue }

            var explicitTitle = ""
            var explicitTitlePriority = 0
            var fallbackTitle = ""
            var project = ""
            for obj in head {
                if let candidate = claudeRecordTitle(obj), candidate.priority >= explicitTitlePriority {
                    explicitTitlePriority = candidate.priority
                    explicitTitle = candidate.title
                }
                if fallbackTitle.isEmpty {
                    let t = liveFallbackUserText(obj)
                    if !t.isEmpty { fallbackTitle = t }
                }
                if project.isEmpty, let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                    project = shortProjectName(cwd)
                }
            }

            var model = ""
            var lastApiReqTs: Int64?
            var lastUserTs: Int64?
            var activePhase: LiveSessionPhase = .recentlyActive
            var stepStartTs: Int64?
            var lastEventTs: Int64 = mtimeMs
            var pendingToolName: String?

            struct MsgState {
                var reqTs: Int64?
                var isApiReq: Bool
                var firstTokenTs: Int64?
                var firstBlockTs: Int64
                var lastBlockTs: Int64
                var tokens: Int64
                var output: Int64
            }
            var msgOrder: [String] = []
            var turnMessageStart = 0
            var msgMap: [String: MsgState] = [:]

            for obj in tail {
                let kind = obj["type"] as? String ?? ""
                let ts = parseAnyTS(obj["timestamp"])
                if ts > 0 { lastEventTs = max(lastEventTs, ts) }
                if project.isEmpty, let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                    project = shortProjectName(cwd)
                }
                if let candidate = claudeRecordTitle(obj), candidate.priority >= explicitTitlePriority {
                    explicitTitlePriority = candidate.priority
                    explicitTitle = candidate.title
                }
                if kind == "api-request" {
                    if !activePhase.isInProgress { turnMessageStart = msgOrder.count }
                    if ts > 0 {
                        lastApiReqTs = ts
                        stepStartTs = ts
                    }
                    pendingToolName = nil
                    activePhase = .waitingFirstToken
                } else if kind == "user" {
                    // Claude also writes tool results as user messages within a turn.
                    let message = obj["message"] as? [String: Any]
                    let blocks = message?["content"] as? [[String: Any]]
                    if blocks?.contains(where: { $0["type"] as? String == "tool_result" }) != true,
                       obj["isMeta"] as? Bool != true {
                        turnMessageStart = msgOrder.count
                    }
                    if ts > 0 {
                        lastUserTs = ts
                        stepStartTs = ts
                    }
                    lastApiReqTs = nil
                    pendingToolName = nil
                    activePhase = .waitingFirstToken
                    if fallbackTitle.isEmpty {
                        let t = liveFallbackUserText(obj)
                        if !t.isEmpty { fallbackTitle = t }
                    }
                } else if kind == "assistant" {
                    let msg = obj["message"] as? [String: Any] ?? [:]
                    let m = jsonOrString(msg["model"], obj["model"])
                    if !m.isEmpty { model = m }
                    let usage = (msg["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) ?? [:]
                    let inp = jsonInt(usage["input_tokens"])
                    let outp = jsonInt(usage["output_tokens"])
                    let cr = jsonInt(usage["cache_read_input_tokens"])
                    let cw = jsonInt(usage["cache_creation_input_tokens"])
                    let totalTok = inp + outp + cr + cw

                    let mid = (msg["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "ts_\(ts)"
                    let thinkDur = (obj["thinkingDurationMs"] as? NSNumber)?.int64Value
                    let toolStreamDur = (obj["toolInputStreamMs"] as? NSNumber)?.int64Value
                    let candFirst: Int64? = {
                        guard ts > 0 else { return nil }
                        if let d = thinkDur, d > 0 { return ts - d }
                        if let d = toolStreamDur, d > 0 { return ts - d }
                        return nil
                    }()
                    if var existing = msgMap[mid] {
                        if ts > 0 {
                            existing.firstBlockTs = min(existing.firstBlockTs, ts)
                            existing.lastBlockTs = max(existing.lastBlockTs, ts)
                        }
                        if existing.firstTokenTs == nil, let candFirst { existing.firstTokenTs = candFirst }
                        existing.tokens = max(existing.tokens, totalTok)
                        existing.output = max(existing.output, outp)
                        msgMap[mid] = existing
                    } else {
                        let req = lastApiReqTs ?? lastUserTs
                        let isApi = lastApiReqTs != nil
                        lastApiReqTs = nil
                        lastUserTs = nil
                        msgOrder.append(mid)
                        msgMap[mid] = MsgState(
                            reqTs: req, isApiReq: isApi, firstTokenTs: candFirst,
                            firstBlockTs: ts, lastBlockTs: ts, tokens: totalTok, output: outp)
                    }

                    let stopReason = msg["stop_reason"] as? String
                    let content = msg["content"] as? [[String: Any]] ?? []
                    if let toolUse = content.last(where: { ($0["type"] as? String) == "tool_use" }),
                       let toolName = toolUse["name"] as? String, !toolName.isEmpty {
                        pendingToolName = toolName
                        activePhase = .runningTool(toolName)
                        if ts > 0 { stepStartTs = ts }
                    } else if stopReason == "end_turn" {
                        pendingToolName = nil
                        activePhase = .recentlyActive
                        stepStartTs = nil
                    } else {
                        activePhase = .generating
                        if stepStartTs == nil, ts > 0 { stepStartTs = ts }
                    }
                } else if kind == "system", (obj["subtype"] as? String) == "stop_hook_summary" {
                    pendingToolName = nil
                    activePhase = .recentlyActive
                    stepStartTs = nil
                }
            }

            let ageMs = nowMs - lastEventTs
            if !activePhase.isInProgress && ageMs > recentAgeMs { continue }
            if activePhase.isInProgress && ageMs > maxAgeMs { continue }

            var timedOut: Int64 = 0, timedDur: Int64 = 0, timedCount = 0
            var ttftSum: Int64 = 0, ttftCount = 0
            var speeds: [LiveOutputInterval] = []
            var lastTtft: Double?
            var totalRecentTokens: Int64 = 0
            var lastOut: Int64 = 0

            var turnSampleStart = 0
            for (index, mid) in msgOrder.enumerated() {
                guard let st = msgMap[mid] else { continue }
                totalRecentTokens += st.tokens
                lastOut = st.output
                var dur: Int64?
                var ttft: Int64?
                if let first = st.firstTokenTs {
                    let span = st.lastBlockTs - first
                    if span > 0 { dur = span }
                    if st.isApiReq, let req = st.reqTs, first > req { ttft = first - req }
                } else if let req = st.reqTs, st.lastBlockTs > req {
                    dur = st.lastBlockTs - req
                }
                let sanitized = UsageTiming.sanitize(durationMs: dur, ttftMs: ttft,
                                                     outputTokens: st.output, quality: "derived")
                if let d = sanitized.durationMs, st.output > 0 {
                    timedOut += st.output
                    timedDur += d
                    timedCount += 1
                    speeds.append(.init(endMs: st.lastBlockTs, durationMs: d, tokens: st.output))
                    if index < turnMessageStart { turnSampleStart = speeds.count }
                }
                lastTtft = nil
                if let t = sanitized.ttftMs {
                    ttftSum += t
                    ttftCount += 1
                    lastTtft = Double(t)
                }
            }

            let avgSpeed: Double? = timedDur > 0 ? Double(timedOut) * 1000.0 / Double(timedDur) : nil
            let avgTtft: Double? = ttftCount > 0 ? Double(ttftSum) / Double(ttftCount) : nil
            let resolvedTitle = explicitTitle.isEmpty ? fallbackTitle : explicitTitle
            let effectiveTitle = resolvedTitle.isEmpty ? (project.isEmpty ? sessionID : project) : resolvedTitle

            out.append(LiveSessionSnapshot(
                tool: "claude", sessionID: sessionID, title: effectiveTitle, project: project,
                model: model, phase: pendingToolName.map { .runningTool($0) } ?? activePhase,
                stepStartedAtMs: activePhase.isInProgress ? (stepStartTs ?? lastEventTs) : nil,
                lastActivityAtMs: lastEventTs,
                recentTokens: totalRecentTokens, recentOutputTokens: lastOut,
                lastSpeedTokPerSec: speeds.last?.rate, lastTtftMs: lastTtft,
                avgSpeedTokPerSec: avgSpeed, avgTtftMs: avgTtft,
                timedSamples: timedCount, ttftSamples: ttftCount,
                speedHistory: speeds.suffix(24).map(\.rate),
                intervals: Array(speeds.dropFirst(turnSampleStart)), isTtftEstimated: lastTtft != nil))
        }
        return out
    }

    // -------------------------------------------------------- Codex ----

    private static let codexCompletedToolItemTypes: Set<String> = [
        "CommandExecution", "FileChange", "McpToolCall", "DynamicToolCall",
        "ImageView", "WebSearch", "Plan", "CollabAgentToolCall", "SubAgentActivity",
    ]
    private static let codexCompletedActiveNonToolTypes: Set<String> = [
        "Reasoning", "AgentMessage",
    ]

    private static func codexToolCallDisplayName(itemType: String, payload: [String: Any]) -> String {
        if let name = payload["name"] as? String, !name.isEmpty { return name }
        if itemType == "local_shell_call" || itemType == "shell_call" { return "shell" }
        if itemType == "apply_patch_call" { return "apply_patch" }
        if itemType == "computer_call" { return "computer" }
        return itemType
    }

    private static func latestCodexStateDB(in codexHome: String) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: codexHome) else {
            return nil
        }
        var best: (version: Int, path: String)?
        for name in entries {
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite") else { continue }
            let mid = name.dropFirst("state_".count).dropLast(".sqlite".count)
            guard let ver = Int(mid) else { continue }
            let full = (codexHome as NSString).appendingPathComponent(name)
            if best == nil || ver > best!.version {
                best = (ver, full)
            }
        }
        if let best { return best.path }
        let fallback = (codexHome as NSString).appendingPathComponent("state.sqlite")
        return FileManager.default.fileExists(atPath: fallback) ? fallback : nil
    }

    /// 轻量只读 Codex 原始对话标题（仅驻留内存供实时读取 UI 使用）：
    /// 优先级 `threads.name` > `session_index.jsonl` `thread_name` > 清洗后的 `threads.title` > `threads.agent_nickname`。
    private static func loadCodexTitles(codexHome: String, sessionIDs: Set<String>) -> [String: String] {
        guard !sessionIDs.isEmpty else { return [:] }
        struct DBThreadTitles {
            var name: String
            var title: String
            var nickname: String
        }
        var dbEntries: [String: DBThreadTitles] = [:]
        if let dbPath = latestCodexStateDB(in: codexHome),
           let conn = try? sqliteRO(dbPath),
           let colRows = try? conn.query("PRAGMA table_info(threads)") {
            let available = Set(colRows.map { $0.string("name") })
            if available.contains("id") {
                let nameExpr = available.contains("name") ? "name" : "'' AS name"
                let titleExpr = available.contains("title") ? "title" : "'' AS title"
                let nickExpr = available.contains("agent_nickname") ? "agent_nickname" : "'' AS agent_nickname"
                let orderedIDs = Array(sessionIDs).sorted()
                let placeholders = Array(repeating: "?", count: orderedIDs.count).joined(separator: ",")
                let sql = "SELECT id, \(nameExpr), \(titleExpr), \(nickExpr) FROM threads WHERE id IN (\(placeholders))"
                let args: [Any?] = orderedIDs.map { $0 }
                if let rows = try? conn.query(sql, args) {
                    for row in rows {
                        let id = row.string("id")
                        guard !id.isEmpty else { continue }
                        dbEntries[id] = DBThreadTitles(
                            name: cleanSessionTitle(row.string("name")),
                            title: sessionTitle(fromUserText: row.string("title")) ?? "",
                            nickname: cleanSessionTitle(row.string("agent_nickname"))
                        )
                    }
                }
            }
        }

        // 若存在尚未命中 threads.name 的会话，再读 session_index.jsonl 作为回退
        let needsIndex = sessionIDs.contains { (dbEntries[$0]?.name ?? "").isEmpty }
        var indexNames: [String: String] = [:]
        if needsIndex {
            let indexPath = (codexHome as NSString).appendingPathComponent("session_index.jsonl")
            if let reader = ByteLineReader(path: indexPath, offset: 0) {
                while let (_, rawLine, _) = reader.readLine() {
                    let payload = rawLine.last == 0x0A ? Data(rawLine.dropLast()) : rawLine
                    guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
                          let id = obj["id"] as? String, sessionIDs.contains(id),
                          let rawName = obj["thread_name"] as? String else { continue }
                    let cleaned = cleanSessionTitle(rawName)
                    if !cleaned.isEmpty {
                        indexNames[id] = cleaned
                    }
                }
            }
        }

        var out: [String: String] = [:]
        for sid in sessionIDs {
            let db = dbEntries[sid]
            if let name = db?.name, !name.isEmpty {
                out[sid] = name
            } else if let idxName = indexNames[sid], !idxName.isEmpty {
                out[sid] = idxName
            } else if let title = db?.title, !title.isEmpty {
                out[sid] = title
            } else if let nick = db?.nickname, !nick.isEmpty {
                out[sid] = nick
            }
        }
        return out
    }

    private struct LiveSpeedSeries {
        private var output: Int64 = 0
        private var duration: Int64 = 0
        private(set) var samples: [LiveOutputInterval] = []

        var average: Double? {
            duration > 0 ? Double(output) * 1000 / Double(duration) : nil
        }

        mutating func record(output tokens: Int64, duration ms: Int64, endMs: Int64) {
            guard tokens > 0, let d = UsageTiming.sanitize(
                durationMs: ms, ttftMs: nil, outputTokens: tokens, quality: "derived"
            ).durationMs else { return }
            output += tokens
            duration += d
            samples.append(.init(endMs: endMs, durationMs: d, tokens: tokens))
        }
    }

    private static func probeCodex(sessionsDir: String, nowMs: Int64,
                                   maxAgeMs: Int64, recentAgeMs: Int64) -> [LiveSessionSnapshot] {
        let files = recentFiles(under: sessionsDir, suffix: ".jsonl", nowMs: nowMs, maxAgeMs: maxAgeMs)
        guard !files.isEmpty else { return [] }

        struct PendingCodexSnapshot {
            var sid: String
            var fallbackTitle: String
            var project: String
            var model: String
            var phase: LiveSessionPhase
            var stepStartedAtMs: Int64?
            var lastActivityAtMs: Int64
            var recentTokens: Int64
            var recentOutputTokens: Int64
            var lastSpeedTokPerSec: Double?
            var lastTtftMs: Double?
            var avgSpeedTokPerSec: Double?
            var avgTtftMs: Double?
            var timedSamples: Int
            var ttftSamples: Int
            var history: [Double]
            var intervals: [LiveOutputInterval]
            var isTtftEstimated: Bool
        }

        var pending: [PendingCodexSnapshot] = []
        for (path, mtimeMs) in files {
            let head = readHeadObjects(path)
            let tail = readTailObjects(path)
            guard !tail.isEmpty else { continue }

            var sid = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            var sidFromMeta = false
            var project = ""
            var title = ""
            var model = ""
            for obj in head {
                let kind = obj["type"] as? String ?? ""
                let payload = obj["payload"] as? [String: Any] ?? [:]
                if kind == "session_meta" {
                    if !sidFromMeta, let id = jsonOrString(payload["id"], payload["session_id"]) as String?, !id.isEmpty {
                        sid = id
                        sidFromMeta = true
                    }
                    if project.isEmpty, let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                        project = shortProjectName(cwd)
                    }
                } else if kind == "turn_context" {
                    if model.isEmpty, let m = payload["model"] as? String, !m.isEmpty { model = m }
                    if project.isEmpty, let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                        project = shortProjectName(cwd)
                    }
                }
                if title.isEmpty {
                    let t = userText(obj)
                    if !t.isEmpty { title = t }
                }
            }

            var turnOpen = false
            var sawTurnBoundary = false
            var phase: LiveSessionPhase = .recentlyActive
            var stepStartTs: Int64?
            var pendingNextStartTs: Int64?
            var lastAssistantEndTs: Int64?
            var lastEventTs = mtimeMs

            var totalSessionTokens: Int64 = 0
            var previousOutput: Int64?
            var previousTurnOutput: Int64?
            var lastOut: Int64 = 0
            var series = LiveSpeedSeries()
            var turnStart: Int64?
            var firstResponseSeen = false
            var lastTtft: Double?
            var estimated = false
            var ttftSum: Int64 = 0, ttftCount = 0
            var turnSampleStart = 0
            var turnOutput: Int64 = 0

            func beginTurn(_ ts: Int64) {
                turnOpen = true
                sawTurnBoundary = true
                phase = .waitingFirstToken
                turnStart = ts > 0 ? ts : nil
                stepStartTs = turnStart
                pendingNextStartTs = nil
                lastAssistantEndTs = nil
                firstResponseSeen = false
                lastTtft = nil
                estimated = false
                turnSampleStart = series.samples.count
                turnOutput = 0
                previousTurnOutput = 0 // 只有看到轮次起点，首个累计值才代表本轮输出
                lastOut = 0
            }

            // 两种用量事件通常双写，按线程累计输出去重。重复快照不能移动下一步起点。
            func consumeUsage(total: [String: Any]?, step: [String: Any]?, ts: Int64) {
                var output = jsonInt(step?["output_tokens"])
                if let total, total["output_tokens"] != nil {
                    let cumulative = jsonInt(total["output_tokens"])
                    totalSessionTokens = max(totalSessionTokens, jsonInt(total["input_tokens"]) + cumulative)
                    if let previousOutput {
                        guard cumulative > previousOutput else { return }
                        if step?["output_tokens"] == nil { output = cumulative - previousOutput }
                    }
                    previousOutput = cumulative
                } else if let step {
                    totalSessionTokens = max(totalSessionTokens, jsonInt(step["input_tokens"]) + output)
                }
                guard output > 0 else { return }
                lastOut = output
                turnOutput += output
                firstResponseSeen = true
                let end = lastAssistantEndTs ?? ts
                if let start = stepStartTs, end > start {
                    series.record(output: output, duration: end - start, endMs: end)
                }
                stepStartTs = pendingNextStartTs ?? (ts > 0 ? ts : nil)
                pendingNextStartTs = nil
                lastAssistantEndTs = nil
            }

            // 工具结果可能先于该步的用量落盘，保留原生成区间直至结算。
            func toolFinished(_ ts: Int64) {
                guard ts > 0 else { return }
                if lastAssistantEndTs != nil { pendingNextStartTs = ts }
                else { stepStartTs = ts }
            }

            for obj in tail {
                let kind = obj["type"] as? String ?? ""
                let payload = obj["payload"] as? [String: Any] ?? [:]
                let ts = parseAnyTS(obj["timestamp"])
                if ts > 0 { lastEventTs = max(lastEventTs, ts) }

                if kind == "session_meta" {
                    if !sidFromMeta, let id = jsonOrString(payload["id"], payload["session_id"]) as String?, !id.isEmpty {
                        sid = id
                        sidFromMeta = true
                    }
                    if project.isEmpty, let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                        project = shortProjectName(cwd)
                    }
                    continue
                }
                if title.isEmpty {
                    let t = userText(obj)
                    if !t.isEmpty { title = t }
                }

                if kind == "turn_context" {
                    if let m = payload["model"] as? String, !m.isEmpty { model = m }
                    if let cwd = payload["cwd"] as? String, !cwd.isEmpty { project = shortProjectName(cwd) }
                    if !turnOpen || turnStart == nil { beginTurn(ts) }
                } else if kind == "token_usage_record" {
                    if !sawTurnBoundary { turnOpen = true }
                    if !sidFromMeta, let id = jsonOrString(payload["thread_id"], payload["session_id"]) as String?, !id.isEmpty {
                        sid = id
                    }
                    var step = payload["usage"] as? [String: Any]
                    if let turn = payload["turn_token_usage"] as? [String: Any] {
                        let cumulative = jsonInt(turn["output_tokens"])
                        totalSessionTokens = max(totalSessionTokens, jsonInt(turn["input_tokens"]) + cumulative)
                        if turn["output_tokens"] != nil {
                            // 中间可能已有 token_count 结算过部分输出，不能重复计入。
                            if let previousTurnOutput {
                                let baseline = max(previousTurnOutput, turnOutput)
                                guard cumulative > baseline else { continue }
                                if step?["output_tokens"] == nil {
                                    step = ["output_tokens": cumulative - baseline]
                                }
                            }
                            previousTurnOutput = cumulative
                        }
                    }
                    consumeUsage(total: payload["thread_token_usage"] as? [String: Any], step: step, ts: ts)
                } else if kind == "event_msg" {
                    let evType = payload["type"] as? String ?? ""
                    if evType == "task_started" {
                        beginTurn(ts)
                    } else if evType == "task_complete" || evType == "turn_aborted" {
                        sawTurnBoundary = true
                        turnOpen = false
                        phase = .recentlyActive
                        stepStartTs = nil
                        if evType == "task_complete" {
                            let rawTtft = (payload["time_to_first_token_ms"] as? NSNumber).flatMap {
                                CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.int64Value
                            }
                            let rawDur = (payload["duration_ms"] as? NSNumber).flatMap {
                                CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.int64Value
                            }
                            let sanitizedTtft = UsageTiming.sanitize(durationMs: nil, ttftMs: rawTtft,
                                                                     outputTokens: 0, quality: "exact")
                            if let t = sanitizedTtft.ttftMs, rawDur.map({ t <= $0 }) ?? true {
                                ttftSum += t
                                ttftCount += 1
                                lastTtft = Double(t)
                                estimated = false
                            }
                            if series.samples.count == turnSampleStart, let d = rawDur, d > 0 {
                                series.record(output: turnOutput, duration: d - Int64(lastTtft ?? 0), endMs: ts)
                            }
                        }
                    } else if evType == "item_completed", let item = payload["item"] as? [String: Any] {
                        let itemType = item["type"] as? String ?? ""
                        if codexCompletedToolItemTypes.contains(itemType) {
                            if !sawTurnBoundary { turnOpen = true }
                            if turnOpen {
                                phase = .waitingFirstToken
                                let completedMs = parseAnyTS(payload["completed_at_ms"] ?? item["completed_at_ms"])
                                let doneTs = completedMs > 0 ? completedMs : ts
                                toolFinished(doneTs)
                            }
                        } else if codexCompletedActiveNonToolTypes.contains(itemType) {
                            if !sawTurnBoundary { turnOpen = true }
                            // 仅首个输出项的开始时间可作为估计，完成时间包含生成耗时。
                            if turnOpen, !firstResponseSeen, let start = turnStart {
                                let first = parseAnyTS(payload["started_at_ms"] ?? item["started_at_ms"])
                                if first > start, first <= ts, first - start <= UsageTiming.maxTtftMs {
                                    lastTtft = Double(first - start)
                                    estimated = true
                                }
                            }
                            firstResponseSeen = true
                            if turnOpen { phase = .generating }
                            if ts > 0 { lastAssistantEndTs = ts }
                        }
                    } else if evType == "token_count", let info = payload["info"] as? [String: Any] {
                        if !sawTurnBoundary { turnOpen = true }
                        consumeUsage(total: info["total_token_usage"] as? [String: Any],
                                     step: info["last_token_usage"] as? [String: Any], ts: ts)
                    }
                } else if kind == "response_item" {
                    let itemType = payload["type"] as? String ?? ""
                    let role = payload["role"] as? String ?? ""
                    if CodexScanner.toolCallTypes.contains(itemType) {
                        if !sawTurnBoundary { turnOpen = true }
                        let toolName = codexToolCallDisplayName(itemType: itemType, payload: payload)
                        phase = .runningTool(toolName)
                        firstResponseSeen = true
                        if ts > 0 { lastAssistantEndTs = ts }
                    } else if CodexScanner.toolOutputTypes.contains(itemType) {
                        if !sawTurnBoundary { turnOpen = true }
                        phase = turnOpen ? .waitingFirstToken : .recentlyActive
                        toolFinished(ts)
                    } else if role == "user" {
                        if !turnOpen || turnStart == nil || firstResponseSeen { beginTurn(ts) }
                    } else if itemType == "reasoning" || (itemType == "message" && role == "assistant") {
                        if !sawTurnBoundary { turnOpen = true }
                        firstResponseSeen = true
                        if turnOpen { phase = .generating }
                        if ts > 0 { lastAssistantEndTs = ts }
                    }
                }
            }

            let ageMs = nowMs - lastEventTs
            if !phase.isInProgress && ageMs > recentAgeMs { continue }
            if phase.isInProgress && ageMs > maxAgeMs { continue }

            let timedCount = series.samples.count
            let avgSpeed = series.average
            let avgTtft: Double? = ttftCount > 0 ? Double(ttftSum) / Double(ttftCount) : nil

            pending.append(PendingCodexSnapshot(
                sid: sid, fallbackTitle: title, project: project, model: model, phase: phase,
                stepStartedAtMs: phase.isInProgress ? (pendingNextStartTs ?? stepStartTs ?? lastEventTs) : nil,
                lastActivityAtMs: lastEventTs,
                recentTokens: totalSessionTokens, recentOutputTokens: lastOut,
                lastSpeedTokPerSec: series.samples.last?.rate, lastTtftMs: lastTtft,
                avgSpeedTokPerSec: avgSpeed, avgTtftMs: avgTtft,
                timedSamples: timedCount, ttftSamples: ttftCount,
                history: series.samples.suffix(24).map(\.rate),
                intervals: Array(series.samples.dropFirst(turnSampleStart)), isTtftEstimated: estimated))
        }
        guard !pending.isEmpty else { return [] }

        let codexHome = (expandPath(sessionsDir) as NSString).deletingLastPathComponent
        let codexTitles = loadCodexTitles(codexHome: codexHome, sessionIDs: Set(pending.map(\.sid)))

        return pending.map { item in
            let resolvedTitle = codexTitles[item.sid] ?? item.fallbackTitle
            let effectiveTitle = resolvedTitle.isEmpty
                ? (item.project.isEmpty ? item.sid : item.project)
                : resolvedTitle
            return LiveSessionSnapshot(
                tool: "codex", sessionID: item.sid, title: effectiveTitle, project: item.project,
                model: item.model, phase: item.phase,
                stepStartedAtMs: item.stepStartedAtMs,
                lastActivityAtMs: item.lastActivityAtMs,
                recentTokens: item.recentTokens, recentOutputTokens: item.recentOutputTokens,
                lastSpeedTokPerSec: item.lastSpeedTokPerSec, lastTtftMs: item.lastTtftMs,
                avgSpeedTokPerSec: item.avgSpeedTokPerSec, avgTtftMs: item.avgTtftMs,
                timedSamples: item.timedSamples, ttftSamples: item.ttftSamples,
                speedHistory: item.history, intervals: item.intervals, isTtftEstimated: item.isTtftEstimated)
        }
    }

    // -------------------------------------------------------- Antigravity ----

    /// 结束当前轮并使会话进入休眠等待的工具名（例如 Swarm worker 的 `swarm_wait`）。
    private static let antigravityParkingTools: Set<String> = [
        "swarm_wait",
    ]

    private static func antigravityConversationMtimeMs(brainRoot: String, sessionID: String) -> Int64 {
        let parent = (brainRoot as NSString).deletingLastPathComponent
        let convs = (parent as NSString).appendingPathComponent("conversations")
        let wal = (convs as NSString).appendingPathComponent("\(sessionID).db-wal")
        let db = (convs as NSString).appendingPathComponent("\(sessionID).db")
        var best: Int64 = 0
        // SQLite WAL 模式只读打开历史会话时会触碰 0 字节 .db-wal；仅当存在未刷盘页 (s > 0) 才视作实时写入。
        if let sk = StatKey(path: wal), sk.s > 0 { best = max(best, sk.m / 1_000_000) }
        if let sk = StatKey(path: db) { best = max(best, sk.m / 1_000_000) }
        return best
    }

    private static func probeAntigravity(roots: [String], workspaceMapPath: String,
                                         nowMs: Int64, maxAgeMs: Int64,
                                         recentAgeMs: Int64) -> [LiveSessionSnapshot] {
        let fm = FileManager.default
        let effectiveRoots = roots
        let cutoffMs = nowMs - maxAgeMs
        let recentCutoffMs = nowMs - recentAgeMs
        let runningMaxAgeMs = max(maxAgeMs, UsageTiming.maxDurationMs)
        let runningCutoffMs = nowMs - runningMaxAgeMs
        let liveStatuses = AntigravityWorkspaceMap.loadLiveStatuses(brainRoots: effectiveRoots)

        struct Candidate {
            let sessionID: String
            let path: String
            let transcriptMtimeMs: Int64
            let walMtimeMs: Int64
            let effectiveMtimeMs: Int64
            let liveStatus: AntigravityLiveStatus?
        }

        var candidates: [Candidate] = []
        var seen: Set<String> = []
        for expanded in effectiveRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: expanded) else { continue }
            for entry in entries where !entry.hasPrefix(".") {
                let transcript = (((expanded as NSString)
                    .appendingPathComponent(entry) as NSString)
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl"))
                guard let sk = StatKey(path: transcript) else { continue }
                let transcriptMtimeMs = sk.m / 1_000_000
                let liveStatus = liveStatuses[entry]
                let dbRunning = liveStatus?.isExplicitlyRunning == true
                let dbIdle = liveStatus?.isExplicitlyIdle == true
                let validSummaryMs = (liveStatus?.lastModifiedMs ?? 0) > 0 ? (liveStatus?.lastModifiedMs ?? 0) : 0
                // 对已明确 IDLE 或 killed 的会话，禁止用 .db / .db-wal mtime 将其从历史中复活。
                let walMtimeMs: Int64 = dbIdle
                    ? 0
                    : antigravityConversationMtimeMs(brainRoot: expanded, sessionID: entry)
                let effectiveMtimeMs: Int64 = dbIdle
                    ? transcriptMtimeMs
                    : max(transcriptMtimeMs, walMtimeMs, validSummaryMs)
                if dbRunning {
                    guard effectiveMtimeMs >= runningCutoffMs else { continue }
                } else if dbIdle {
                    guard transcriptMtimeMs >= recentCutoffMs else { continue }
                } else {
                    guard effectiveMtimeMs >= cutoffMs else { continue }
                }
                let resolved = realPath(transcript)
                guard seen.insert(resolved).inserted else { continue }
                candidates.append(Candidate(
                    sessionID: entry,
                    path: transcript,
                    transcriptMtimeMs: transcriptMtimeMs,
                    walMtimeMs: walMtimeMs,
                    effectiveMtimeMs: effectiveMtimeMs,
                    liveStatus: liveStatus
                ))
            }
        }
        guard !candidates.isEmpty else { return [] }
        candidates.sort { lhs, rhs in
            let lRun = lhs.liveStatus?.isExplicitlyRunning == true
            let rRun = rhs.liveStatus?.isExplicitlyRunning == true
            if lRun != rRun { return lRun }
            return lhs.effectiveMtimeMs > rhs.effectiveMtimeMs
        }
        let workspaceMap = AntigravityWorkspaceMap.load(path: expandPath(workspaceMapPath),
                                                        roots: effectiveRoots)

        var out: [LiveSessionSnapshot] = []
        for item in candidates.prefix(8) {
            let head = readHeadObjects(item.path)
            let tail = readTailObjects(item.path)
            guard !tail.isEmpty else { continue }

            let project = shortProjectName(workspaceMap[item.sessionID] ?? "")
            var title = AntigravityWorkspaceMap.resolveDisplayTitle(for: item.sessionID, in: liveStatuses)
            if title.isEmpty {
                for obj in head {
                    let t = userText(obj)
                    if !t.isEmpty { title = t; break }
                }
            }

            var model = ""
            var phase: LiveSessionPhase = .recentlyActive
            var stepStartTs: Int64?
            var lastEventTs = item.effectiveMtimeMs
            var totalTokens: Int64 = 0
            var lastOut: Int64 = 0
            var pendingPlanner: (ts: Int64, out: Int64)?
            var pendingTools: [String] = []
            var runningTools: [(stepID: String, name: String)] = []
            var lastToolName = ""
            var turnEndedByParkingTool = false
            var timedOut: Int64 = 0, timedDur: Int64 = 0, timedCount = 0
            var speeds: [LiveOutputInterval] = []
            var turnSampleStart = 0

            for obj in tail {
                let kind = obj["type"] as? String ?? ""
                let ts = parseAnyTS(jsonOrAny(obj["created_at"], obj["timestamp"]))
                if ts > 0 { lastEventTs = max(lastEventTs, ts) }

                if kind == "USER_INPUT" {
                    turnSampleStart = speeds.count
                    pendingPlanner = nil
                    pendingTools.removeAll()
                    runningTools.removeAll()
                    turnEndedByParkingTool = false
                    phase = .waitingFirstToken
                    stepStartTs = ts > 0 ? ts : item.effectiveMtimeMs
                    if title.isEmpty {
                        let t = userText(obj)
                        if !t.isEmpty { title = t }
                    }
                } else if kind == "SYSTEM_MESSAGE" {
                    turnSampleStart = speeds.count
                    pendingPlanner = nil
                    pendingTools.removeAll()
                    runningTools.removeAll()
                    turnEndedByParkingTool = false
                    phase = .waitingFirstToken
                    stepStartTs = ts > 0 ? ts : item.effectiveMtimeMs
                } else if kind == "CHECKPOINT" {
                    let usage = (obj["usage"] as? [String: Any]) ?? obj
                    let inp = jsonInt(usage["input_tokens"])
                    let outp = jsonInt(usage["output_tokens"])
                    let cr = jsonOrInt(usage["cache_read_tokens"], usage["cache_read_input_tokens"])
                    let cw = jsonOrInt(usage["cache_write_tokens"], usage["cache_creation_tokens"])
                    totalTokens += inp + outp + cr + cw
                    if outp > 0 { lastOut = outp }
                    if !phase.isInProgress {
                        turnSampleStart = speeds.count
                        phase = .waitingFirstToken
                        stepStartTs = ts > 0 ? ts : item.effectiveMtimeMs
                    }
                } else if kind == "ERROR_MESSAGE" {
                    pendingPlanner = nil
                    pendingTools.removeAll()
                    runningTools.removeAll()
                    turnEndedByParkingTool = false
                    phase = .recentlyActive
                    stepStartTs = nil
                } else if kind == "PLANNER_RESPONSE" {
                    pendingPlanner = nil
                    pendingTools.removeAll()
                    runningTools.removeAll()
                    turnEndedByParkingTool = false
                    let m = jsonOrString(obj["model"], obj["model_name"])
                    if !m.isEmpty { model = m }
                    let usage = (obj["usage"] as? [String: Any]) ?? obj
                    let inp = jsonInt(usage["input_tokens"])
                    let outp = jsonInt(usage["output_tokens"])
                    let cr = jsonOrInt(usage["cache_read_tokens"], usage["cache_read_input_tokens"])
                    let cw = jsonOrInt(usage["cache_write_tokens"], usage["cache_creation_tokens"])
                    totalTokens += inp + outp + cr + cw
                    lastOut = outp

                    let status = (obj["status"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    if status == "CANCELED" || status == "CANCELLED" || status == "ERROR" {
                        phase = .recentlyActive
                        stepStartTs = nil
                    } else {
                        let calls = obj["tool_calls"] as? [[String: Any]] ?? []
                        if !calls.isEmpty {
                            pendingTools = calls.map { call in
                                let name = (call["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                return name.isEmpty ? "tool" : name
                            }
                            lastToolName = pendingTools.first ?? "tool"
                            if ts > 0 && outp > 0 { pendingPlanner = (ts: ts, out: outp) }
                            phase = .runningTool(lastToolName)
                            stepStartTs = ts > 0 ? ts : item.effectiveMtimeMs
                        } else {
                            phase = .recentlyActive
                            stepStartTs = nil
                        }
                    }
                } else if kind == "GENERIC", (obj["source"] as? String) != "USER_EXPLICIT" {
                    if let planner = pendingPlanner {
                        pendingPlanner = nil
                        if ts > planner.ts {
                            let sanitized = UsageTiming.sanitize(durationMs: ts - planner.ts, ttftMs: nil,
                                                                 outputTokens: planner.out, quality: "derived")
                            if let d = sanitized.durationMs {
                                timedOut += planner.out
                                timedDur += d
                                timedCount += 1
                                speeds.append(.init(endMs: ts, durationMs: d, tokens: planner.out))
                            }
                        }
                    }
                    let status = (obj["status"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    let stepID = jsonIdentifier(obj["step_index"])
                    if status == "RUNNING" {
                        // 对齐 AntigravityScanner：按 step_index 跟踪正在执行的工具，避免同一步重复 RUNNING 或后续 DONE 双重弹出 pendingTools。
                        let currentTool: String
                        if !stepID.isEmpty, let existing = runningTools.first(where: { $0.stepID == stepID }) {
                            currentTool = existing.name
                        } else if !pendingTools.isEmpty {
                            currentTool = pendingTools.removeFirst()
                            runningTools.append((stepID: stepID, name: currentTool))
                        } else {
                            currentTool = lastToolName.isEmpty ? "tool" : lastToolName
                        }
                        if !currentTool.isEmpty { lastToolName = currentTool }
                        phase = .runningTool(currentTool.isEmpty ? "tool" : currentTool)
                        stepStartTs = ts > 0 ? ts : item.effectiveMtimeMs
                    } else {
                        let finishedTool: String
                        if !stepID.isEmpty, let idx = runningTools.firstIndex(where: { $0.stepID == stepID }) {
                            finishedTool = runningTools.remove(at: idx).name
                        } else if !pendingTools.isEmpty {
                            finishedTool = pendingTools.removeFirst()
                        } else if !runningTools.isEmpty {
                            finishedTool = runningTools.removeFirst().name
                        } else {
                            finishedTool = lastToolName
                        }
                        if !finishedTool.isEmpty { lastToolName = finishedTool }
                        if antigravityParkingTools.contains(finishedTool) {
                            turnEndedByParkingTool = true
                        }
                        if let nextTool = pendingTools.first ?? runningTools.first?.name {
                            // 并行工具调用仍有未完成或仍在执行中的工具：保持 runningTool
                            phase = .runningTool(nextTool)
                            if stepStartTs == nil { stepStartTs = ts > 0 ? ts : item.effectiveMtimeMs }
                        } else if turnEndedByParkingTool {
                            // 本轮以 swarm_wait 等休眠/结束工具收尾：进入刚完成态而非等待首帧
                            phase = .recentlyActive
                            stepStartTs = nil
                        } else {
                            // 所有本轮工具均已结束，等待下一轮模型响应
                            phase = .waitingFirstToken
                            stepStartTs = ts > 0 ? ts : item.effectiveMtimeMs
                        }
                    }
                }
            }

            let dbRunning = item.liveStatus?.isExplicitlyRunning == true
            let dbIdle = item.liveStatus?.isExplicitlyIdle == true
            if dbRunning {
                lastEventTs = max(lastEventTs, item.effectiveMtimeMs)
                if !phase.isInProgress {
                    turnSampleStart = speeds.count
                    phase = .waitingFirstToken
                    stepStartTs = stepStartTs ?? lastEventTs
                }
            } else if dbIdle {
                // DB 明确报告 CASCADE_RUN_STATUS_IDLE 或 killed：收敛为 recentlyActive，并以 transcript 真实修改时间为准
                phase = .recentlyActive
                stepStartTs = nil
                lastEventTs = item.transcriptMtimeMs
            }

            let ageMs = nowMs - lastEventTs
            if dbRunning {
                if ageMs > runningMaxAgeMs { continue }
            } else {
                if !phase.isInProgress && ageMs > recentAgeMs { continue }
                if phase.isInProgress && ageMs > maxAgeMs { continue }
            }

            let avgSpeed: Double? = timedDur > 0 ? Double(timedOut) * 1000.0 / Double(timedDur) : nil
            let effectiveTitle = title.isEmpty ? (project.isEmpty ? item.sessionID : project) : title

            out.append(LiveSessionSnapshot(
                tool: "antigravity", sessionID: item.sessionID, title: effectiveTitle, project: project,
                model: model, phase: phase,
                stepStartedAtMs: phase.isInProgress ? (stepStartTs ?? lastEventTs) : nil,
                lastActivityAtMs: lastEventTs,
                recentTokens: totalTokens, recentOutputTokens: lastOut,
                lastSpeedTokPerSec: speeds.last?.rate, lastTtftMs: nil,
                avgSpeedTokPerSec: avgSpeed, avgTtftMs: nil,
                timedSamples: timedCount, ttftSamples: 0,
                speedHistory: speeds.suffix(24).map(\.rate),
                intervals: Array(speeds.dropFirst(turnSampleStart))))
        }
        return out
    }

    // -------------------------------------------------------- Pi ----

    private static func probePi(roots: [String], nowMs: Int64,
                                maxAgeMs: Int64, recentAgeMs: Int64) -> [LiveSessionSnapshot] {
        var out: [LiveSessionSnapshot] = []
        for root in roots {
            let files = recentFiles(under: root, suffix: ".jsonl", nowMs: nowMs, maxAgeMs: maxAgeMs)
            for (path, mtimeMs) in files {
                let head = readHeadObjects(path)
                let tail = readTailObjects(path)
                guard !tail.isEmpty else { continue }
                var sid = ""
                var project = ""
                var explicitTitle = ""
                var fallbackTitle = ""
                for obj in head {
                    let kind = obj["type"] as? String ?? ""
                    if kind == "session" {
                        sid = obj["id"] as? String ?? ""
                        project = shortProjectName(obj["cwd"] as? String ?? "")
                    } else if kind == "session_info", let rawName = obj["name"] as? String {
                        let cleaned = cleanSessionTitle(rawName)
                        if !cleaned.isEmpty { explicitTitle = cleaned }
                    }
                    if fallbackTitle.isEmpty {
                        let t = userText(obj)
                        if !t.isEmpty { fallbackTitle = t }
                    }
                }
                if sid.isEmpty {
                    sid = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                }
                var model = ""
                var phase: LiveSessionPhase = .recentlyActive
                var stepStartTs: Int64?
                var lastEventTs = mtimeMs
                var totalTokens: Int64 = 0
                var lastOut: Int64 = 0
                var timedOut: Int64 = 0, timedDur: Int64 = 0, timedCount = 0
                var speeds: [LiveOutputInterval] = []
                var turnSampleStart = 0

                for obj in tail {
                    let ts = parseAnyTS(obj["timestamp"])
                    if ts > 0 { lastEventTs = max(lastEventTs, ts) }
                    let kind = obj["type"] as? String ?? ""
                    if kind == "session_info", let rawName = obj["name"] as? String {
                        let cleaned = cleanSessionTitle(rawName)
                        if !cleaned.isEmpty { explicitTitle = cleaned }
                        continue
                    }
                    guard kind == "message",
                          let msg = obj["message"] as? [String: Any] else { continue }
                    let role = msg["role"] as? String ?? ""
                    if role == "user" || role == "toolResult" {
                        if role == "user" { turnSampleStart = speeds.count }
                        phase = .waitingFirstToken
                        stepStartTs = ts > 0 ? ts : mtimeMs
                        if role == "user", fallbackTitle.isEmpty {
                            let t = userText(obj)
                            if !t.isEmpty { fallbackTitle = t }
                        }
                    } else if role == "assistant" {
                        let m = jsonOrString(msg["model"], obj["modelId"])
                        if !m.isEmpty { model = m }
                        if let usage = msg["usage"] as? [String: Any] {
                            let inp = jsonInt(usage["input"])
                            let outp = jsonInt(usage["output"])
                            let cr = jsonInt(usage["cacheRead"])
                            let cw = jsonInt(usage["cacheWrite"])
                            totalTokens += inp + outp + cr + cw
                            lastOut = outp
                            let dur = (msg["durationMs"] as? NSNumber)?.int64Value
                            let sanitized = UsageTiming.sanitize(durationMs: dur, ttftMs: nil,
                                                                 outputTokens: outp, quality: "exact")
                            if let d = sanitized.durationMs, outp > 0 {
                                timedOut += outp
                                timedDur += d
                                timedCount += 1
                                speeds.append(.init(endMs: ts, durationMs: d, tokens: outp))
                            }
                        }
                        let stopReason = (msg["stopReason"] as? String ?? "").lowercased()
                        if stopReason == "tooluse" || stopReason == "tool_calls" {
                            phase = .runningTool("tool")
                            stepStartTs = ts > 0 ? ts : mtimeMs
                        } else {
                            phase = .recentlyActive
                            stepStartTs = nil
                        }
                    }
                }
                let ageMs = nowMs - lastEventTs
                if !phase.isInProgress && ageMs > recentAgeMs { continue }
                if phase.isInProgress && ageMs > maxAgeMs { continue }
                let avgSpeed: Double? = timedDur > 0 ? Double(timedOut) * 1000.0 / Double(timedDur) : nil
                let resolvedTitle = explicitTitle.isEmpty ? fallbackTitle : explicitTitle
                out.append(LiveSessionSnapshot(
                    tool: "pi", sessionID: sid,
                    title: resolvedTitle.isEmpty ? (project.isEmpty ? sid : project) : resolvedTitle,
                    project: project, model: model, phase: phase,
                    stepStartedAtMs: phase.isInProgress ? (stepStartTs ?? lastEventTs) : nil,
                    lastActivityAtMs: lastEventTs,
                    recentTokens: totalTokens, recentOutputTokens: lastOut,
                    lastSpeedTokPerSec: speeds.last?.rate, lastTtftMs: nil,
                    avgSpeedTokPerSec: avgSpeed, avgTtftMs: nil,
                    timedSamples: timedCount, ttftSamples: 0,
                    speedHistory: speeds.suffix(24).map(\.rate),
                    intervals: Array(speeds.dropFirst(turnSampleStart))))
            }
        }
        return out
    }
}
