//
//  CodexScannerTests.swift
//  TokenTrackerCoreTests
//
//  移植 tests/test_scanners.py 的 CodexScannerTest（JSONL+SQLite 双源补缺的
//  20 个用例）。结构对齐：rollout() / log() / scan() 助手与 Python 同名。
//

import XCTest
@testable import TokenTrackerCore

final class CodexScannerPortTests: XCTestCase {
    private var tmp: TempDir!
    private var store: UsageStore!
    private var logsPath: String!
    private var sessionsDir: String!

    override func setUp() async throws {
        tmp = try TempDir()
        store = try tmp.store()
        logsPath = tmp.path("logs.db")
        sessionsDir = tmp.path("sessions")
        try FileManager.default.createDirectory(atPath: sessionsDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        tmp = nil; store = nil; logsPath = nil; sessionsDir = nil
    }

    private func rows() throws -> [Row] {
        try store.conn.query("SELECT * FROM usage_events ORDER BY src_key")
    }

    private func scan(full: Bool = false) throws -> ScanOutcome {
        try CodexScanner(logsDB: logsPath, sessionsDir: sessionsDir)
            .scan(store, testPrices, full: full)
    }

    /// rollout()：session_meta + turn_context + events
    @discardableResult
    private func rollout(_ events: [[String: Any]], sid: String = "session-a") -> String {
        let path = (sessionsDir as NSString).appendingPathComponent("\(sid).jsonl")
        writeJSONL(path, [
            ["type": "session_meta", "timestamp": fixtureTS, "payload": ["id": sid, "cwd": "/fixture"]],
            ["type": "turn_context", "timestamp": fixtureTS, "payload": ["model": "test-model"]],
        ] + events)
        return path
    }

    private func tokenEvent(_ total: [String: Any], turn: String? = "turn-a",
                            last: [String: Any]? = nil) -> [String: Any] {
        var payload: [String: Any] = ["type": "token_count",
                                      "info": ["total_token_usage": total,
                                               "last_token_usage": last ?? total]]
        if let turn { payload["turn_id"] = turn }
        return ["timestamp": fixtureTS, "type": "event_msg", "payload": payload]
    }

    /// log()：INSERT 一行 turn 遥测
    private func log(_ rowId: Int64, tokens: [String: Any]? = nil,
                     sid: String = "session-a", turn: String? = "turn-a") throws {
        let tokens = tokens ?? fixtureUsage()
        var body = ["input_tokens", "output_tokens", "cached_input_tokens",
                    "cache_write_input_tokens"]
            .filter { tokens[$0] != nil }
            .map { "codex.turn.token_usage.\($0)=\(tokens[$0]!)" }
            .joined(separator: " ")
        body += " model=test-model thread.id=\(sid)"
        if let turn { body += " turn.id=\(turn)" }
        let conn = try SQLiteConnection(path: logsPath)
        _ = try conn.execute(
            "CREATE TABLE IF NOT EXISTS logs(id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER, feedback_log_body TEXT)")
        _ = try conn.execute("INSERT INTO logs VALUES (?, ?, 0, ?)",
                             [rowId, fixtureTSMs / 1000, body])
        try conn.commit()
    }

    // ---------------------------------------------------------- 用例 ----

    func testNumericTimestampRejectsOverflowAndPreservesSecondsAndMilliseconds() {
        let scanner = CodexScanner(logsDB: logsPath, sessionsDir: sessionsDir)
        XCTAssertEqual(scanner.timestamp(1_700_000_000.125), 1_700_000_000_125)
        XCTAssertEqual(scanner.timestamp(1_700_000_000_125.75), 1_700_000_000_125)
        XCTAssertEqual(scanner.timestamp(Int64.max), 0)
        XCTAssertEqual(scanner.timestamp(Int64.min), 0)
        XCTAssertEqual(scanner.timestamp(Double.infinity), 0)
        XCTAssertEqual(scanner.timestamp(Double.nan), 0)
    }

    func testSQLiteNormalizesCachedInputBeforePricing() throws {
        try log(1, tokens: fixtureUsage(1_000_000, 0, 800_000))
        _ = try scan()
        let row = try XCTUnwrap(rows().first)
        XCTAssertEqual(row.int("input"), 200_000)
        XCTAssertEqual(row.int("cache_read"), 800_000)
        XCTAssertEqual(row.double("cost"), 0.56, accuracy: 1e-9)
    }

    func testItemCompletedIsAuthoritativeAndDeduplicated() throws {
        func completed(_ item: [String: Any], _ itemID: String,
                       start: Int64 = fixtureTSMs + 10,
                       end: Int64 = fixtureTSMs + 35) -> [String: Any] {
            ["type": "event_msg", "timestamp": fixtureTS,
             "payload": ["type": "item_completed", "turn_id": "turn-a",
                          "started_at_ms": start, "completed_at_ms": end,
                          "item": ["id": itemID] .merging(item) { _, value in value }]]
        }

        rollout([
            ["type": "response_item", "timestamp": fixtureTS,
             "payload": ["type": "custom_tool_call", "id": "cmd-1", "call_id": "call-1",
                          "name": "exec", "input": "await tools.read_file({path: '/skills/research/SKILL.md'})"]],
            completed(["type": "CommandExecution", "status": "completed", "exit_code": 0,
                       "duration": ["secs": 0, "nanos": 25_000_000],
                       "parsed_cmd": [["type": "read", "cmd": "/workspace/skills/research/SKILL.md"]]], "cmd-1"),
            completed(["type": "FileChange", "status": "completed", "changes": [:]], "edit-1"),
            completed(["type": "McpToolCall", "server": "browser", "tool": "search",
                       "status": "completed", "duration": ["secs": 0, "nanos": 8_000_000]], "mcp-1"),
            completed(["type": "CollabAgentToolCall", "tool": "spawn_agent", "status": "completed",
                       "sender_thread_id": "session-a", "receiver_thread_ids": ["child"]], "agent-1"),
        ])

        _ = try scan()
        let events = try store.activityTimeline(agent: "codex", confidence: "all", limit: 100)
        let tools = events.filter { $0.eventKind == .tool }
        let skills = events.filter { $0.eventKind == .skill }
        let agents = events.filter { $0.eventKind == .agent }
        XCTAssertEqual(tools.count, 3)
        XCTAssertEqual(skills.count, 1)
        XCTAssertEqual(agents.count, 1)
        let command = try XCTUnwrap(tools.first { $0.rawName == "Read" })
        XCTAssertEqual(command.confidence, "exact")
        XCTAssertEqual(command.status, "success")
        XCTAssertEqual(command.durationMs, 25)
        XCTAssertEqual(command.eventLayer, .execution)
        XCTAssertEqual(skills.first?.skillName, "research")
        XCTAssertEqual(skills.first?.skillConfidence, "derived")
        XCTAssertEqual(skills.first?.parentCallID, "cmd-1")
        XCTAssertEqual(agents.first?.rawName, "spawn_agent")
        XCTAssertEqual(agents.first?.parentCallID, "session-a")
    }

    func testPairedResponseToolCallIsConfirmedAndUnmatchedRemainsFallbackUntilOutputArrives() throws {
        let path = rollout([
            ["type": "response_item", "timestamp": "2026-08-25T01:00:00Z",
             "payload": ["type": "function_call", "id": "fc-paired", "call_id": "call-paired",
                          "name": "wait", "arguments": "{}"]],
            ["type": "response_item", "timestamp": "2026-08-25T01:00:02Z",
             "payload": ["type": "function_call_output", "call_id": "call-paired",
                          "output": "{\"exit_code\": 0}"]],
            ["type": "response_item", "timestamp": "2026-08-25T01:00:03Z",
             "payload": ["type": "function_call", "id": "fc-orphan", "call_id": "call-orphan",
                          "name": "exec_command", "arguments": "{}"]],
        ], sid: "session-pair")

        _ = try scan()
        var events = try store.activityTimeline(agent: "codex", confidence: "all", limit: 20)
        let paired = try XCTUnwrap(events.first { $0.callID == "call-paired" })
        XCTAssertEqual(paired.confidence, "exact")
        XCTAssertEqual(paired.eventLayer, .execution)
        XCTAssertEqual(paired.status, "success")
        XCTAssertEqual(paired.durationMs, 2000)

        let orphan = try XCTUnwrap(events.first { $0.callID == "call-orphan" })
        XCTAssertEqual(orphan.confidence, "derived")
        XCTAssertEqual(orphan.eventLayer, .requestFallback)
        XCTAssertEqual(orphan.status, "unknown")

        // 后续输出到达并重扫后，未确认请求升级为已确认执行
        let outputLine: [String: Any] = [
            "type": "response_item", "timestamp": "2026-08-25T01:00:05Z",
            "payload": ["type": "function_call_output", "call_id": "call-orphan",
                        "output": ["is_error": true]],
        ]
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: try JSONSerialization.data(withJSONObject: outputLine) + Data("\n".utf8))
        try handle.close()

        _ = try scan()
        events = try store.activityTimeline(agent: "codex", confidence: "all", limit: 20)
        let upgraded = try XCTUnwrap(events.first { $0.callID == "call-orphan" })
        XCTAssertEqual(upgraded.confidence, "exact")
        XCTAssertEqual(upgraded.eventLayer, .execution)
        XCTAssertEqual(upgraded.status, "error")
        XCTAssertEqual(upgraded.durationMs, 2000)
    }

    func testRolloutCumulativeDeltaAndRepeatedNotifications() throws {
        rollout([tokenEvent(fixtureUsage()), tokenEvent(fixtureUsage()),
                 tokenEvent(fixtureUsage(150, 15, 30), turn: "turn-b",
                            last: fixtureUsage(50, 5, 10))])
        _ = try scan()
        _ = try scan(full: true)
        let rows = try rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("input") }, 120)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("output") }, 15)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("cache_read") }, 30)
        XCTAssertEqual(Set(rows.map { $0.int("ts") }), [fixtureTSMs])
        XCTAssertEqual(Set(rows.map { $0.string("session_id") }), ["session-a"])
        XCTAssertEqual(Set(rows.map { $0.string("project") }), ["/fixture"])
    }

    func testTurnContextAndTaskStartedSupplyMissingTurnID() throws {
        rollout([["type": "event_msg", "timestamp": fixtureTS,
                  "payload": ["type": "task_started", "turn_id": "turn-b"]],
                 tokenEvent(fixtureUsage(), turn: nil)])
        try log(1, turn: "turn-b")
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].string("source_scope"), "turn-b")
    }

    func testReplayedParentSessionMetaDoesNotStealAttribution() throws {
        // 子代理 rollout：自身 meta 在前，重放的父会话 meta 在后；
        // 用量必须记在子会话名下，同 turn 的 SQLite 遥测被 JSONL 覆盖去重。
        let path = (sessionsDir as NSString).appendingPathComponent("child.jsonl")
        writeJSONL(path, [
            ["type": "session_meta", "timestamp": fixtureTS,
             "payload": ["id": "child", "cwd": "/fixture", "forked_from_id": "parent"]],
            ["type": "session_meta", "timestamp": fixtureTS,
             "payload": ["id": "parent", "cwd": "/fixture"]],
            ["type": "turn_context", "timestamp": fixtureTS, "payload": ["model": "test-model"]],
            tokenEvent(fixtureUsage(), turn: "turn-child"),
        ])
        try log(1, sid: "child", turn: "turn-child")
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].string("session_id"), "child")
        XCTAssertEqual(rows[0].string("source_kind"), "codex_jsonl")
        XCTAssertEqual(rows[0].int("input"), 80)
    }

    func testPerUsageFallbackAndISOTimestamp() throws {
        let path = (sessionsDir as NSString).appendingPathComponent("fallback.jsonl")
        writeJSONL(path, [["usage": fixtureUsage(100, 10, 20, 5), "model": "test-model",
                           "session_id": "s", "timestamp": fixtureTS]])
        _ = try scan()
        let row = try XCTUnwrap(rows().first)
        XCTAssertEqual(row.int("input"), 75)
        XCTAssertEqual(row.int("cache_read"), 20)
        XCTAssertEqual(row.int("cache_write"), 5)
        XCTAssertEqual(row.int("ts"), fixtureTSMs)
        XCTAssertEqual(row.string("src_key"), "legacy|\(path)|1")
    }

    func testSQLiteSameTurnIsNotCountedPerLogLine() throws {
        try log(1)
        try log(2)
        _ = try scan()
        XCTAssertEqual(try rows().count, 1)
    }

    func testRolloutOverridesSameTurnButKeepsMissingTurn() throws {
        try log(1)
        try log(2, tokens: fixtureUsage(50, 5, 10), turn: "turn-b")
        rollout([tokenEvent(fixtureUsage())])
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("input") }, 120)
    }

    func testLaterRolloutReplacesExistingSQLiteWithoutDuplicates() throws {
        try log(1)
        try log(2, tokens: fixtureUsage(50, 5, 10), turn: "turn-b")
        _ = try scan()
        rollout([tokenEvent(fixtureUsage())])
        _ = try scan()
        _ = try scan(full: true)
        let rows = try rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("input") }, 120)
    }

    func testUnavailableRolloutHistorySurvivesLaterSQLite() throws {
        let path = rollout([tokenEvent(fixtureUsage())])
        _ = try scan()
        try FileManager.default.removeItem(atPath: path)
        try log(1)
        try log(2, tokens: fixtureUsage(50, 5, 10), turn: "turn-b")
        _ = try scan()
        XCTAssertEqual(try rows().count, 2)
    }

    func testUnknownTurnJSONLTakesSessionPrecedence() throws {
        try log(1, turn: nil)
        rollout([tokenEvent(fixtureUsage(), turn: nil)])
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].string("source_kind"), "codex_jsonl")
    }

    func testPartialRolloutKeepsSQLiteRemainderUntilItCatchesUp() throws {
        try log(1)
        _ = try scan()
        rollout([tokenEvent(fixtureUsage(50, 5, 10))])
        _ = try scan()
        XCTAssertEqual(try rows().reduce(0) { $0 + $1.int("input") }, 80)
        XCTAssertEqual(try rows().count, 2)
        rollout([tokenEvent(fixtureUsage(50, 5, 10)), tokenEvent(fixtureUsage())])
        _ = try scan()
        _ = try scan(full: true)
        XCTAssertEqual(try rows().reduce(0) { $0 + $1.int("input") }, 80)
        XCTAssertEqual(Set(try rows().map { $0.string("source_kind") }), ["codex_jsonl"])
    }

    func testLaterSQLiteSupplementsPartialKnownTurn() throws {
        rollout([tokenEvent(fixtureUsage(50, 5, 10))])
        _ = try scan()
        try log(1)
        _ = try scan()
        _ = try scan(full: true)
        XCTAssertEqual(try rows().reduce(0) { $0 + $1.int("input") }, 80)
        XCTAssertEqual(try rows().count, 2)
    }

    func testUnmappedOldHistoryIsRetainedWithWarning() throws {
        try store.putEvent(tool: "codex", srcKey: "logs2|99", sessionID: "session-a",
                           ts: fixtureTSMs, model: "test-model",
                           input: 40, output: 5, cost: 0.00013)
        rollout([tokenEvent(fixtureUsage())])
        let result = try scan()
        XCTAssertNotNil(result.warning)
        let rows = try rows()
        XCTAssertEqual(rows.count, 2)
        let old = try XCTUnwrap(rows.first { $0.string("src_key") == "logs2|99" })
        XCTAssertEqual(old.string("time_quality"), "unallocated")
    }

    func testLastUsageFallbackThenCumulativeDoesNotDoubleCount() throws {
        var event = tokenEvent(fixtureUsage(50, 5, 10))
        var payload = event["payload"] as! [String: Any]
        var info = payload["info"] as! [String: Any]
        info.removeValue(forKey: "total_token_usage")
        payload["info"] = info
        event["payload"] = payload
        rollout([event, event, tokenEvent(fixtureUsage())])
        _ = try scan()
        XCTAssertEqual(try rows().reduce(0) { $0 + $1.int("input") }, 80)
        XCTAssertEqual(try rows().count, 2)
    }

    func testCumulativeResetIsRebaselinedWithoutNegativeUsage() throws {
        rollout([tokenEvent(fixtureUsage()), tokenEvent(fixtureUsage(10, 1, 0)),
                 tokenEvent(fixtureUsage(30, 3, 5))])
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("input") }, 95)
        XCTAssertTrue(rows.allSatisfy { $0.int("input") >= 0 && $0.int("cache_read") >= 0 })
    }

    func testInitialInheritedTotalUsesLastUsage() throws {
        rollout([tokenEvent(fixtureUsage(1000, 100, 200), last: fixtureUsage())])
        _ = try scan()
        let row = try XCTUnwrap(rows().first)
        XCTAssertEqual(row.string("time_quality"), "exact")
        XCTAssertEqual(row.int("input"), 80)
        XCTAssertEqual(row.int("output"), 10)
        XCTAssertEqual(row.int("cache_read"), 20)
    }

    func testContinuationFileDoesNotRecountInheritedSessionTotal() throws {
        writeJSONL((sessionsDir as NSString).appendingPathComponent("a-original.jsonl"), [
            ["type": "session_meta", "timestamp": fixtureTS,
             "payload": ["id": "continued-session", "cwd": "/fixture"]],
            tokenEvent(fixtureUsage()),
        ])
        writeJSONL((sessionsDir as NSString).appendingPathComponent("b-continuation.jsonl"), [
            ["type": "session_meta", "timestamp": fixtureTS,
             "payload": ["id": "continued-session", "cwd": "/fixture"]],
            tokenEvent(fixtureUsage(1000, 100, 200), turn: "turn-b",
                       last: fixtureUsage()),
        ])
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("input") }, 160)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("output") }, 20)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("cache_read") }, 40)
    }

    func testAppendAfterEOFIsReadOnNextScan() throws {
        let path = rollout([tokenEvent(fixtureUsage())])
        _ = try scan()
        // 追加一条（模拟扫描间隙写入），下一轮增量必须读到
        let data = try JSONSerialization.data(
            withJSONObject: tokenEvent(fixtureUsage(150, 15, 30), turn: "turn-b"))
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: data + Data("\n".utf8))
        try handle.close()
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.int("input") }, 120)
    }

    func testInvalidRolloutNeverRemovesSQLiteHistory() throws {
        try log(1)
        _ = try scan()
        rollout([tokenEvent(["input_tokens": "invalid"])])
        _ = try scan()
        let rows = try rows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].int("input"), 80)
    }

    func testLegacyDatabaseRowIsCorrectedInPlace() throws {
        try log(1)
        try store.putEvent(tool: "codex", srcKey: "logs2|1", sessionID: "session-a",
                           ts: fixtureTSMs, model: "test-model",
                           input: 100, output: 10, cacheRead: 20, cost: 999)
        _ = try scan()
        let row = try XCTUnwrap(rows().first)
        XCTAssertEqual(row.string("src_key"), "logs2|1")
        XCTAssertEqual(row.int("input"), 80)
        XCTAssertNotEqual(row.double("cost"), 999)
    }

    func testUnavailableOldSQLiteHistoryIsPreserved() throws {
        try store.putEvent(tool: "codex", srcKey: "logs2|99", sessionID: "other-session",
                           ts: fixtureTSMs, model: "test-model",
                           input: 40, output: 5, cost: 0.00013)
        rollout([tokenEvent(fixtureUsage())])
        _ = try scan()
        XCTAssertEqual(try rows().count, 2)
    }

    func testFailureRollsBackSourceReplacement() throws {
        try log(1)
        _ = try scan()
        let before = try store.conn.query("SELECT * FROM usage_events ORDER BY src_key")
        rollout([tokenEvent(fixtureUsage())])
        struct Synthetic: Error {}
        store.putEventHook = { _, sourceKind in
            if sourceKind == "codex_jsonl" { throw Synthetic() }
        }
        XCTAssertThrowsError(try CodexScanner(logsDB: logsPath, sessionsDir: sessionsDir)
            .scan(store, testPrices, full: false))
        store.putEventHook = nil
        let after = try store.conn.query("SELECT * FROM usage_events ORDER BY src_key")
        XCTAssertEqual(after.count, before.count)
        let cols = ["tool", "src_key", "session_id", "project", "ts", "model",
                    "input", "output", "cache_read", "cache_write", "time_quality",
                    "cost_source", "source_kind", "source_scope"]
        for (index, pair) in zip(before, after).enumerated() {
            for col in cols {
                XCTAssertEqual(pair.0[col] as? Int64, pair.1[col] as? Int64, "行 \(index) 列 \(col)")
                XCTAssertEqual(pair.0[col] as? String, pair.1[col] as? String, "行 \(index) 列 \(col)")
            }
        }
    }

    private func compressZstd(from srcPath: String, to dstPath: String, removeSource: Bool = true) throws {
        let dir = (dstPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: findTool("zstd"))
        proc.arguments = ["-q", "-f", srcPath, "-o", dstPath]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "zstd 压缩失败")
        if removeSource {
            try FileManager.default.removeItem(atPath: srcPath)
        }
    }

    func testCompressedJsonlZstTransitionHasZeroDuplicationAndMigratesCursor() throws {
        let path = rollout([
            tokenEvent(fixtureUsage(100, 10, 20), turn: "turn-a"),
            tokenEvent(fixtureUsage(160, 18, 30), turn: "turn-b", last: fixtureUsage(60, 8, 10)),
            ["type": "event_msg", "timestamp": fixtureTS,
             "payload": ["type": "item_completed", "turn_id": "turn-a",
                          "item": ["type": "CommandExecution", "id": "cmd-z1", "status": "completed", "exit_code": 0]]],
        ], sid: "sess-zst")

        let first = try scan()
        XCTAssertEqual(first.added, 2)
        let beforeRows = try rows()
        let beforeActivities = try store.activityTimeline(agent: "codex", confidence: "all", limit: 50)
        XCTAssertEqual(beforeRows.count, 2)
        XCTAssertEqual(beforeActivities.count, 1)

        // 模拟 Codex 将已扫描的 .jsonl 压缩为 .jsonl.zst 并删除原 .jsonl
        let zstPath = path + ".zst"
        try compressZstd(from: path, to: zstPath, removeSource: true)

        let second = try scan()
        XCTAssertEqual(second.added, 0, "压缩后不得产生重复事件")
        XCTAssertEqual(second.updated, 2)
        let afterRows = try rows()
        let afterActivities = try store.activityTimeline(agent: "codex", confidence: "all", limit: 50)
        XCTAssertEqual(afterRows.count, beforeRows.count)
        XCTAssertEqual(afterRows.map { $0.string("src_key") }, beforeRows.map { $0.string("src_key") })
        XCTAssertEqual(afterRows.reduce(0) { $0 + $1.int("input") }, beforeRows.reduce(0) { $0 + $1.int("input") })
        XCTAssertEqual(afterRows.reduce(0) { $0 + $1.int("output") }, beforeRows.reduce(0) { $0 + $1.int("output") })
        XCTAssertEqual(afterActivities.count, beforeActivities.count)
        XCTAssertEqual(afterActivities.map(\.srcKey), beforeActivities.map(\.srcKey))

        // 游标应迁移到 .jsonl.zst 并移除失效的 .jsonl 键，且下一次增量扫描不再重复解压
        let cursor = try store.getScanCursor(tool: "codex")
        XCTAssertNotNil(cursor[zstPath])
        XCTAssertNil(cursor[path])

        let third = try scan()
        XCTAssertEqual(third.files, 0)
        XCTAssertEqual(third.added, 0)
        XCTAssertEqual(third.updated, 0)

        // 全量重扫同样零重复
        let fourth = try scan(full: true)
        XCTAssertEqual(fourth.added, 0)
        XCTAssertEqual(try rows().count, 2)
    }

    func testSinglePassZstdDecompressionPerChangedFile() throws {
        let plainPath = rollout([tokenEvent(fixtureUsage())], sid: "sess-single-pass")
        let zstPath = plainPath + ".zst"
        try compressZstd(from: plainPath, to: zstPath, removeSource: true)

        var readCount = 0
        var scanner = CodexScanner(logsDB: logsPath, sessionsDir: sessionsDir)
        scanner.zstdReader = { path in
            readCount += 1
            return iterZstdJSONL(path)
        }
        let outcome = try scanner.scan(store, testPrices, full: false)
        XCTAssertEqual(outcome.added, 1)
        XCTAssertEqual(readCount, 1, "每个变更的压缩 rollout 在单次扫描中只能解压一次")
    }

    func testArchivedSessionsScannedAndMovedRolloutDoesNotDuplicate() throws {
        let archivedDir = tmp.path("archived_sessions")
        try FileManager.default.createDirectory(atPath: archivedDir, withIntermediateDirectories: true)

        // 1. 先在 sessionsDir 扫描，再模拟 `codex archive` 移动到 archived_sessions 并压缩
        let activePath = rollout([tokenEvent(fixtureUsage(100, 10, 20))], sid: "sess-move")
        let scanner = CodexScanner(logsDB: logsPath, sessionsDir: sessionsDir, archivedSessionsDir: archivedDir)
        XCTAssertEqual(try scanner.scan(store, testPrices, full: false).added, 1)

        let movedZst = (archivedDir as NSString).appendingPathComponent("sess-move.jsonl.zst")
        try compressZstd(from: activePath, to: movedZst, removeSource: true)

        let afterMove = try scanner.scan(store, testPrices, full: false)
        XCTAssertEqual(afterMove.added, 0, "归档移动后不得重复计入")
        XCTAssertEqual(try rows().count, 1)

        // 2. 直接出现在 archived_sessions 的历史会话应被扫入
        let freshArchived = (archivedDir as NSString).appendingPathComponent("sess-archived-only.jsonl")
        writeJSONL(freshArchived, [
            ["type": "session_meta", "timestamp": fixtureTS, "payload": ["id": "sess-archived-only", "cwd": "/archived"]],
            ["type": "turn_context", "timestamp": fixtureTS, "payload": ["model": "test-model", "turn_id": "t-arch"]],
            tokenEvent(fixtureUsage(200, 20, 40), turn: "t-arch"),
        ])
        let afterFresh = try scanner.scan(store, testPrices, full: false)
        XCTAssertEqual(afterFresh.added, 1)
        XCTAssertEqual(try rows().count, 2)

        // 3. 仅有 archivedSessionsDir 时 detect() 亦应为 true
        let archivedOnlyScanner = CodexScanner(logsDB: tmp.path("missing.sqlite"),
                                               sessionsDir: tmp.path("missing-sessions"),
                                               archivedSessionsDir: archivedDir)
        XCTAssertTrue(archivedOnlyScanner.detect())
    }

    func testTokenUsageRecordFallbackAndDualEmitNoDoubleCount() throws {
        func tur(_ usage: [String: Any], threadTotal: [String: Any],
                 turn: String = "turn-a", responseID: String) -> [String: Any] {
            [
                "type": "token_usage_record",
                "timestamp": fixtureTS,
                "payload": [
                    "thread_id": "sess-tur",
                    "turn_id": turn,
                    "response_id": responseID,
                    "usage": usage,
                    "thread_token_usage": threadTotal,
                ],
            ]
        }

        // 文件 1：仅 token_usage_record（含一条重复 response_id）
        rollout([
            tur(fixtureUsage(100, 10, 20), threadTotal: fixtureUsage(100, 10, 20), responseID: "resp-1"),
            tur(fixtureUsage(100, 10, 20), threadTotal: fixtureUsage(100, 10, 20), responseID: "resp-1"),
            tur(fixtureUsage(50, 5, 10), threadTotal: fixtureUsage(150, 15, 30), responseID: "resp-2"),
        ], sid: "sess-tur-only")

        // 文件 2：同时含 token_usage_record 与 event_msg/token_count（现代 Codex 双发模式）
        rollout([
            tur(fixtureUsage(100, 10, 20), threadTotal: fixtureUsage(100, 10, 20), responseID: "resp-dual-1"),
            tokenEvent(fixtureUsage(100, 10, 20), turn: "turn-a"),
            tur(fixtureUsage(50, 5, 10), threadTotal: fixtureUsage(150, 15, 30), responseID: "resp-dual-2"),
            tokenEvent(fixtureUsage(150, 15, 30), turn: "turn-a", last: fixtureUsage(50, 5, 10)),
        ], sid: "sess-dual")

        let outcome = try scan()
        XCTAssertEqual(outcome.added, 4)
        let bySid = Dictionary(grouping: try rows(), by: { $0.string("session_id") })
        XCTAssertEqual(bySid["sess-tur-only"]?.count, 2)
        XCTAssertEqual(bySid["sess-tur-only"]?.reduce(0) { $0 + $1.int("input") }, 120)
        XCTAssertEqual(bySid["sess-dual"]?.count, 2)
        XCTAssertEqual(bySid["sess-dual"]?.reduce(0) { $0 + $1.int("input") }, 120)
    }

    func testItemCompletedFiltersNonToolItemsAndMapsExtensionWebSearch() throws {
        func completed(_ item: [String: Any]) -> [String: Any] {
            ["type": "event_msg", "timestamp": fixtureTS,
             "payload": ["type": "item_completed", "turn_id": "turn-a", "item": item]]
        }

        rollout([
            completed(["type": "UserMessage", "id": "u-1"]),
            completed(["type": "Reasoning", "id": "r-1"]),
            completed(["type": "AgentMessage", "id": "a-1"]),
            completed(["type": "FunctionCallOutput", "id": "f-1"]),
            completed(["type": "CommandExecution", "id": "cmd-1", "status": "completed", "exit_code": 0]),
            completed(["type": "Extension", "kind": "web.search", "id": "ext-1"]),
        ], sid: "sess-filter")

        _ = try scan()
        let events = try store.activityTimeline(agent: "codex", confidence: "all", limit: 50)
        XCTAssertEqual(events.count, 2)
        let rawNames = Set(events.map(\.rawName))
        XCTAssertEqual(rawNames, ["shell", "web_search"])
        XCTAssertEqual(events.first { $0.rawName == "web_search" }?.canonicalName, "web.search")
    }

    func testSQLiteCursorAdvancesToMaxIDWhenNoTokenUsageRowsMatch() throws {
        let conn = try SQLiteConnection(path: logsPath)
        _ = try conn.execute(
            "CREATE TABLE IF NOT EXISTS logs(id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER, feedback_log_body TEXT)")
        for id in 1...25 {
            _ = try conn.execute("INSERT INTO logs VALUES (?, ?, 0, ?)",
                                 [id, fixtureTSMs / 1000, "post sampling token usage total_usage_tokens=100"])
        }
        try conn.commit()

        let outcome = try scan()
        XCTAssertEqual(outcome.added, 0)
        let cursor = try store.getScanCursor(tool: "codex")
        XCTAssertEqual((cursor["logs2_last_id"] as? NSNumber)?.int64Value, 25)
    }

    func testScanRootsHonorsCodexHomeAndDynamicallyDiscoversAntigravityRoots() throws {
        let fakeHome = tmp.path("home")
        let customCodexHome = tmp.path("custom-codex/")
        let roots = ScanRoots(environment: ["CODEX_HOME": customCodexHome], home: fakeHome)
        XCTAssertEqual(roots.codexLogsDB, tmp.path("custom-codex/logs_2.sqlite"))
        XCTAssertEqual(roots.codexSessions, tmp.path("custom-codex/sessions"))
        XCTAssertEqual(roots.codexArchivedSessions, tmp.path("custom-codex/archived_sessions"))

        // 改写 codexSessions 时自动隔离默认的 codexArchivedSessions；显式赋值后保持独立
        var testRoots = ScanRoots(environment: [:], home: fakeHome)
        testRoots.codexSessions = tmp.path("isolated/sessions")
        XCTAssertEqual(testRoots.codexArchivedSessions, tmp.path("isolated/archived_sessions"))
        testRoots.codexArchivedSessions = tmp.path("explicit-archived")
        testRoots.codexSessions = tmp.path("other/sessions")
        XCTAssertEqual(testRoots.codexArchivedSessions, tmp.path("explicit-archived"))

        // 动态发现初始化后才新建的 ~/.gemini/antigravity-custom/brain
        let dynamicRoots = ScanRoots(environment: [:], home: fakeHome)
        let customBrain = tmp.path("home/.gemini/antigravity-custom/brain")
        XCTAssertFalse(dynamicRoots.resolvedAntigravityRoots().contains(customBrain))
        try FileManager.default.createDirectory(atPath: customBrain, withIntermediateDirectories: true)
        XCTAssertTrue(dynamicRoots.resolvedAntigravityRoots().contains(customBrain))

        // 显式指定 antigravityRoots 时不混入动态目录
        var pinned = ScanRoots(environment: [:], home: fakeHome)
        pinned.antigravityRoots = [tmp.path("only-this")]
        XCTAssertEqual(pinned.resolvedAntigravityRoots(), [tmp.path("only-this")])
    }
}
