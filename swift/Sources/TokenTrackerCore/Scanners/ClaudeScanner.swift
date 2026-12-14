//
//  ClaudeScanner.swift
//  TokenTrackerCore
//
//  移植自 scanners/claude.py：~/.claude/projects/<slug>/*.jsonl。
//  以 message.id 为幂等键；增量按字节游标，截断/轮转回退全量，统一用字节偏移兜底。
//

import Foundation

public struct ClaudeScanner: ScannerAdapter {
    public let name = "claude"
    public let detail = "~/.claude/projects/**/*.jsonl"
    public let root: String
    static let parserVersion = 2

    public init(root: String) {
        self.root = expandPath(root)
    }

    public func detect() -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: root, isDirectory: &isDir) && isDir.boolValue
    }

    private func ms(fromTS ts: String?, fallback: Int64) -> Int64 {
        if let ts, let ms = parseISODateMs(ts) { return ms }
        return fallback
    }

    private struct MessageTiming: Codable {
        var requestTs: Int64?
        var requestIsApiRequest: Bool
        var firstTokenTs: Int64?
        var firstBlockTs: Int64
        var lastBlockTs: Int64
    }

    private struct TimingTracker {
        var lastApiRequestTs: Int64?
        var lastUserTriggerTs: Int64?
        var messages: [String: MessageTiming] = [:]
        var latestKey: String?

        // Keep only the active response across scans, never its text or tool arguments.
        mutating func restore(_ cursor: [String: Any]) {
            lastApiRequestTs = (cursor["last_req_ts"] as? NSNumber)?.int64Value
            lastUserTriggerTs = (cursor["last_user_ts"] as? NSNumber)?.int64Value
            if let key = cursor["timing_key"] as? String,
               let value = cursor["timing_state"] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: value),
               let state = try? JSONDecoder().decode(MessageTiming.self, from: data) {
                messages[key] = state
                latestKey = key
            }
        }

        func save(into cursor: inout [String: Any]) throws {
            cursor["last_req_ts"] = lastApiRequestTs
            cursor["last_user_ts"] = lastUserTriggerTs
            if let key = latestKey, let state = messages[key] {
                cursor["timing_key"] = key
                cursor["timing_state"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
            }
        }

        mutating func observeNonUsage(type: String, ts: Int64) {
            guard ts > 0 else { return }
            if type == "api-request" {
                lastApiRequestTs = ts
            } else if type == "user" {
                lastUserTriggerTs = ts
                lastApiRequestTs = nil
            }
        }

        mutating func recordAssistant(sourceKey: String, ts: Int64,
                                      thinkingDurationMs: Int64?,
                                      toolInputStreamMs: Int64?) -> (durationMs: Int64?, ttftMs: Int64?, quality: String) {
            let candidateFirst: Int64? = {
                if let td = thinkingDurationMs, td > 0 { return ts - td }
                if let tsMs = toolInputStreamMs, tsMs > 0 { return ts - tsMs }
                return nil
            }()
            var state: MessageTiming
            if var existing = messages[sourceKey] {
                existing.firstBlockTs = min(existing.firstBlockTs, ts)
                existing.lastBlockTs = max(existing.lastBlockTs, ts)
                if existing.firstTokenTs == nil, let candidateFirst {
                    existing.firstTokenTs = candidateFirst
                }
                state = existing
            } else {
                let reqTs = lastApiRequestTs ?? lastUserTriggerTs
                let isApi = lastApiRequestTs != nil
                lastApiRequestTs = nil
                lastUserTriggerTs = nil
                state = MessageTiming(
                    requestTs: reqTs,
                    requestIsApiRequest: isApi,
                    firstTokenTs: candidateFirst,
                    firstBlockTs: ts,
                    lastBlockTs: ts)
            }
            messages[sourceKey] = state
            latestKey = sourceKey

            var durationMs: Int64?
            var ttftMs: Int64?
            if let firstTokenTs = state.firstTokenTs {
                let span = state.lastBlockTs - firstTokenTs
                if span > 0 { durationMs = span }
                if state.requestIsApiRequest, let req = state.requestTs, firstTokenTs > req {
                    ttftMs = firstTokenTs - req
                }
            } else if let req = state.requestTs, state.lastBlockTs > req {
                durationMs = state.lastBlockTs - req
            } else if state.lastBlockTs > state.firstBlockTs {
                durationMs = state.lastBlockTs - state.firstBlockTs
            }
            let quality = (durationMs != nil || ttftMs != nil) ? "derived" : ""
            return (durationMs, ttftMs, quality)
        }
    }

    /// 解析一行，记录用量与活动。
    private func scanLine(_ obj: [String: Any], fallbackKey: String, sessionID: String,
                          slug: String, mtimeMs: Int64, prices: PriceTable,
                          store: UsageStore,
                          timing: inout TimingTracker) throws -> (Int, Int, Int, Int) {
        let msg = obj["message"] as? [String: Any] ?? [:]
        let rawLineType = obj["type"] as? String ?? ""
        let parsedTs = (obj["timestamp"] as? String).flatMap(parseISODateMs)
        let ts = parsedTs ?? mtimeMs
        if rawLineType == "api-request" || rawLineType == "user" {
            timing.observeNonUsage(type: rawLineType, ts: parsedTs ?? 0)
        }
        var activityAdded = 0, activityUpdated = 0
        for (index, value) in (msg["content"] as? [Any] ?? []).enumerated() {
            guard let part = value as? [String: Any] else { continue }
            if part["type"] as? String == "tool_use", let rawName = part["name"] as? String {
                let callID = part["id"] as? String ?? ""
                let key = "\(sessionID)|tool|\(callID.isEmpty ? "\(fallbackKey)|\(index)" : callID)"
                let change = try store.recordActivity(
                    agent: name, srcKey: key, rawName: rawName, sessionID: sessionID,
                    callID: callID, startedAt: ts, sourceKind: "claude_jsonl",
                    arguments: part["input"])
                activityAdded += change.added; activityUpdated += change.updated
            } else if part["type"] as? String == "tool_result" {
                var status = (part["is_error"] as? Bool) == true ? "error" : ActivityNormalizer.status(part["status"])
                if status == "unknown" { status = "success" }
                activityUpdated += try store.completeActivity(
                    agent: name, sessionID: sessionID, callID: jsonOrString(part["tool_use_id"], part["toolUseId"]),
                    status: status, endedAt: ts)
            }
        }
        var usage = msg["usage"] as? [String: Any]
        if usage == nil { usage = obj["usage"] as? [String: Any] }
        guard let usage else { return (0, 0, activityAdded, activityUpdated) }
        var inp = jsonInt(usage["input_tokens"])
        var outp = jsonInt(usage["output_tokens"])
        var cr = jsonInt(usage["cache_read_input_tokens"])
        var cw = jsonInt(usage["cache_creation_input_tokens"])
        if inp + outp + cr + cw == 0 {
            return (0, 0, activityAdded, activityUpdated)
        }
        let model = jsonOrString(msg["model"], obj["model"])
        let key = (msg["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(sessionID)|\(fallbackKey)"
        let sourceKey = "\(sessionID)|\(key)"
        let thinkingDur = (obj["thinkingDurationMs"] as? NSNumber)?.int64Value
        let toolStreamDur = (obj["toolInputStreamMs"] as? NSNumber)?.int64Value
        var measured = parsedTs != nil
            ? timing.recordAssistant(sourceKey: sourceKey, ts: parsedTs!,
                                     thinkingDurationMs: thinkingDur,
                                     toolInputStreamMs: toolStreamDur)
            : (durationMs: nil as Int64?, ttftMs: nil as Int64?, quality: "")
        if let cwd = obj["cwd"] as? String {
            try store.recordProjectPath(tool: name, srcKey: sourceKey, path: cwd)
        }
        let old = try store.conn.queryOne(
            "SELECT input,output,cache_read,cache_write,duration_ms,ttft_ms,timing_quality FROM usage_events WHERE tool=? AND src_key=?",
            [name, sourceKey])
        if let old {
            // 增量读取可能从同一响应的后续块开始，沿用已有首帧和生成起点。
            let previousDuration = old.intOrNil("duration_ms")
            let previousTTFT = old.intOrNil("ttft_ms")
            if old.string("timing_quality") == "exact" {
                measured = (previousDuration, previousTTFT, "exact")
            } else if previousDuration != nil || previousTTFT != nil {
                if let duration = previousDuration {
                    measured.durationMs = max(measured.durationMs ?? 0, duration)
                }
                measured.ttftMs = previousTTFT ?? measured.ttftMs
                measured.quality = "derived"
            }
            // 同一 message.id 会随着流式输出出现多条 usage 快照；保留每个
            // 计数器的完整值，而不是让首个不完整快照锁死统计。
            inp = max(inp, old.int("input"))
            outp = max(outp, old.int("output"))
            cr = max(cr, old.int("cache_read"))
            cw = max(cw, old.int("cache_write"))
            if (inp, outp, cr, cw) == (old.int("input"), old.int("output"),
                                       old.int("cache_read"), old.int("cache_write")) {
                if measured.durationMs != nil || measured.ttftMs != nil {
                    try store.updateEventTiming(tool: name, srcKey: sourceKey, outputTokens: outp,
                                                durationMs: measured.durationMs, ttftMs: measured.ttftMs,
                                                timingQuality: measured.quality)
                }
                return (0, 0, activityAdded, activityUpdated)
            }
        }
        let quote = prices.quote(provider: "anthropic", model: model, input: inp, output: outp,
                                 cacheRead: cr, cacheWrite: cw, eventAtMs: ts)
        let added = try store.putEvent(tool: name, srcKey: sourceKey,
                                       sessionID: sessionID, project: slug, ts: ts,
                                       model: model, input: inp, output: outp,
                                       cacheRead: cr, cacheWrite: cw, cost: quote?.cost,
                                       replace: old != nil,
                                       provider: quote?.provider ?? "anthropic", priceVersionID: quote?.priceVersionID,
                                       durationMs: measured.durationMs, ttftMs: measured.ttftMs,
                                       timingQuality: measured.quality)
        return old == nil
            ? (added, 0, activityAdded, activityUpdated)
            : (0, 1, activityAdded, activityUpdated)
    }

    public func scan(_ store: UsageStore, _ prices: PriceTable, full: Bool) throws -> ScanOutcome {
        var cursor = try store.getScanCursor(tool: name)
        let effectiveFull = full || (cursor["parser_version"] as? NSNumber)?.intValue != Self.parserVersion
            || activityNeedsBackfill(cursor)
            || UsageTiming.needsBackfill(cursor)
        var outcome = ScanOutcome()
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { return outcome }
        // 收集 (dirpath, filename)；os.walk 跨目录顺序无关（结果集按 src_key 落库后排序导出），
        // 目录内文件名排序对齐 sorted(names)。
        var files: [(dir: String, fileName: String)] = []
        for case let entry as String in enumerator {
            let dir = (entry as NSString).deletingLastPathComponent
            let fileName = (entry as NSString).lastPathComponent
            files.append((dir, fileName))
        }
        files.sort { $0.dir == $1.dir ? $0.fileName < $1.fileName : $0.dir < $1.dir }

        for (relDir, fileName) in files {
            let dirpath = relDir.isEmpty ? root : (root as NSString).appendingPathComponent(relDir)
            if dirpath == root { continue }  // slug 目录在下一层
            guard fileName.hasSuffix(".jsonl") else { continue }
            let dirBase = (dirpath as NSString).lastPathComponent
            let slug = dirBase == "projects"
                ? ((dirpath as NSString).deletingLastPathComponent as NSString).lastPathComponent
                : (dirBase.isEmpty ? dirpath : dirBase)
            let path = (dirpath as NSString).appendingPathComponent(fileName)
            if !effectiveFull && !fingerprintChanged(cursor: cursor, path: path) { continue }
            guard let statKey = StatKey(path: path) else { continue }
            outcome.files += 1

            let sessionID = String(fileName.dropLast(".jsonl".count))
            let mtimeMs = statKey.m / 1_000_000
            let prevOffset: Int64 = effectiveFull ? 0 : ((cursor[path] as? [String: Any])
                .flatMap { ($0["o"] as? NSNumber)?.int64Value } ?? 0)
            var newOffset: Int64 = 0
            var delta: [(Int64, [String: Any])]?
            if prevOffset > 0 {
                let (items, offset) = readJSONLDelta(path: path, offset: prevOffset)
                if offset < 0 {
                    delta = nil            // 截断/轮转/偏移失效 → 全量
                } else {
                    delta = items
                    newOffset = offset
                }
            }
            var timing = TimingTracker()
            if delta == nil {
                newOffset = try scanJSONLWithOffsets(path) { lineno, lineOffset, obj in
                    if ((obj["message"] as? [String: Any])?["id"] as? String ?? "").isEmpty,
                       obj["usage"] != nil || (obj["message"] as? [String: Any])?["usage"] != nil {
                        try store.migrateFallbackKey(tool: name, prefix: "\(sessionID)|\(sessionID)|",
                                                     line: lineno, offset: lineOffset)
                    }
                    let (a, u, aa, au) = try scanLine(obj, fallbackKey: "b\(lineOffset)",
                                              sessionID: sessionID, slug: slug,
                                              mtimeMs: mtimeMs, prices: prices, store: store,
                                              timing: &timing)
                    outcome.added += a; outcome.updated += u
                    outcome.activityAdded += aa; outcome.activityUpdated += au
                }
            } else if let delta {
                timing.restore(cursor[path] as? [String: Any] ?? [:])
                // 增量解析：字节偏移兜底键（仅追加文件中稳定）
                for (lineOffset, obj) in delta {
                    let (a, u, aa, au) = try scanLine(obj, fallbackKey: "b\(lineOffset)",
                                              sessionID: sessionID, slug: slug,
                                              mtimeMs: mtimeMs, prices: prices, store: store,
                                              timing: &timing)
                    outcome.added += a; outcome.updated += u
                    outcome.activityAdded += aa; outcome.activityUpdated += au
                }
            }
            var snapshot: [String: Any] = statKey.asDict
            snapshot["o"] = newOffset
            try timing.save(into: &snapshot)
            cursor[path] = snapshot
        }
        cursor["parser_version"] = Self.parserVersion
        markActivityCurrent(&cursor)
        UsageTiming.markCurrent(&cursor)
        try store.setScanCursor(tool: name, cursor: cursor)
        return outcome
    }
}
