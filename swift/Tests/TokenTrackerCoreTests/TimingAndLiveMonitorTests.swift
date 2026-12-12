//
//  TimingAndLiveMonitorTests.swift
//  TokenTrackerCoreTests
//
//  验证各扫描器对输出速度（tok/s）与首帧延迟（TTFT）的提取口径，以及
//  LiveSessionProbe 的实时会话探测（全部使用临时目录虚构日志）。
//

import XCTest
@testable import TokenTrackerCore

final class TimingAndLiveMonitorTests: XCTestCase {

    func testSanitizeRejectsOutOfRangeValues() {
        // 过短耗时或超出合理速度上限均应拒绝
        let jitter = UsageTiming.sanitize(durationMs: 10, ttftMs: -5, outputTokens: 500, quality: "derived")
        XCTAssertNil(jitter.durationMs)
        XCTAssertNil(jitter.ttftMs)
        XCTAssertEqual(jitter.quality, "")

        let impossibleSpeed = UsageTiming.sanitize(durationMs: 100, ttftMs: 800, outputTokens: 50_000, quality: "derived")
        XCTAssertNil(impossibleSpeed.durationMs)
        XCTAssertEqual(impossibleSpeed.ttftMs, 800)
        XCTAssertEqual(impossibleSpeed.quality, "derived")

        let valid = UsageTiming.sanitize(durationMs: 2_500, ttftMs: 1_200, outputTokens: 250, quality: "exact")
        XCTAssertEqual(valid.durationMs, 2_500)
        XCTAssertEqual(valid.ttftMs, 1_200)
        XCTAssertEqual(valid.quality, "exact")
    }

    func testClaudeScannerExtractsMultiBlockDurationAndTtft() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        let slugDir = tmp.path("claude/proj-a")
        try FileManager.default.createDirectory(atPath: slugDir, withIntermediateDirectories: true)
        let logPath = (slugDir as NSString).appendingPathComponent("sess-1.jsonl")
        let lines = [
            #"{"type":"user","timestamp":"2026-12-02T17:00:00.000Z","cwd":"/tmp/demo","message":{"role":"user","content":"Hello"}}"#,
            #"{"type":"api-request","timestamp":"2026-12-02T17:00:00.100Z"}"#,
            // thinking 结束于 17:00:03.600，thinkingDurationMs=2000 => 首字于 17:00:01.600 => TTFT = 1500ms
            #"{"type":"assistant","timestamp":"2026-12-02T17:00:03.600Z","thinkingDurationMs":2000,"cwd":"/tmp/demo","message":{"id":"msg_1","model":"claude-opus-5-5","stop_reason":"tool_use","content":[{"type":"thinking","thinking":"..."}],"usage":{"input_tokens":100,"output_tokens":400,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}"#,
            // 同 message.id 最后一个块结束于 17:00:05.600 => 生成总耗时 = 5.600 - 1.600 = 4000ms => 100 tok/s
            #"{"type":"assistant","timestamp":"2026-12-02T17:00:05.600Z","toolInputStreamMs":1900,"cwd":"/tmp/demo","message":{"id":"msg_1","model":"claude-opus-5-5","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Read","input":{}}],"usage":{"input_tokens":100,"output_tokens":400,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}"#,
        ]
        try lines.joined(separator: "\n").write(toFile: logPath, atomically: true, encoding: .utf8)

        let scanner = ClaudeScanner(root: tmp.path("claude"))
        let outcome = try scanner.scan(store, .default, full: true)
        XCTAssertEqual(outcome.added, 1)
        XCTAssertEqual(outcome.updated, 0)

        let row = try XCTUnwrap(store.conn.queryOne("SELECT duration_ms, ttft_ms, timing_quality FROM usage_events WHERE tool='claude'"))
        XCTAssertEqual(row.int("duration_ms"), 4000)
        XCTAssertEqual(row.int("ttft_ms"), 1500)
        XCTAssertEqual(row.string("timing_quality"), "derived")

        let stats = try store.stats().total
        XCTAssertEqual(try XCTUnwrap(stats.outputTokensPerSecond), 100.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(stats.averageTtftMs), 1500.0, accuracy: 1e-6)
    }

    func testDshScannerExtractsExactStreamSpeedAndTtft() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        let dir = tmp.path("dsh/ws/s1")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let dummy = (dir as NSString).appendingPathComponent("session.jsonl.zstd")
        FileManager.default.createFile(atPath: dummy, contents: Data("x".utf8))

        var scanner = DshScanner(root: tmp.path("dsh"))
        scanner.reader = { _ in
            [
                (1, ["type": "session", "id": "dsh-1", "cwd": "/tmp/ws"]),
                (2, ["type": "step/start", "time": 1_795_704_500_000, "data": ["turn": 1, "step": 1]]),
                (3, [
                    "type": "assistant/message",
                    "time": 1_795_704_506_200,
                    "data": [
                        "turn": 1,
                        "step": 1,
                        "message": ["source": ["model": "deepseek-chat"]],
                        "usage": ["inputTokens": 500, "outputTokens": 400, "cacheReadTokens": 0, "cacheWriteTokens": 0],
                        "stream": [
                            ["type": "chunk", "time": 1_795_704_502_000, "chunk": ["type": "block-start"]],
                            ["type": "chunk", "time": 1_795_704_506_000, "chunk": ["type": "finish"]],
                        ],
                    ],
                ]),
            ]
        }
        let outcome = try scanner.scan(store, .default, full: true)
        XCTAssertEqual(outcome.added, 1)

        let row = try XCTUnwrap(store.conn.queryOne("SELECT duration_ms, ttft_ms, timing_quality FROM usage_events WHERE tool='dsh'"))
        XCTAssertEqual(row.int("duration_ms"), 4000)
        XCTAssertEqual(row.int("ttft_ms"), 2000)
        XCTAssertEqual(row.string("timing_quality"), "exact")
    }

    func testPiAndAntigravityTimingBoundaries() throws {
        let tmp = try TempDir()
        let store = try tmp.store()

        // Pi: 有 exact durationMs，无 TTFT
        let piDir = tmp.path("pi/proj")
        try FileManager.default.createDirectory(atPath: piDir, withIntermediateDirectories: true)
        let piLog = (piDir as NSString).appendingPathComponent("s.jsonl")
        let piLines = [
            #"{"type":"session","id":"pi-1","cwd":"/tmp/pi","timestamp":"2026-12-02T17:00:00.000Z"}"#,
            #"{"type":"message","id":"m1","timestamp":"2026-12-02T17:00:04.000Z","message":{"role":"assistant","model":"gpt-6.1","durationMs":2000,"timestamp":1796230802000,"usage":{"input":100,"output":200,"cacheRead":0,"cacheWrite":0}}}"#,
        ]
        try piLines.joined(separator: "\n").write(toFile: piLog, atomically: true, encoding: .utf8)
        _ = try PiScanner(roots: [tmp.path("pi")]).scan(store, .default, full: true)

        let piRow = try XCTUnwrap(store.conn.queryOne("SELECT duration_ms, ttft_ms, timing_quality FROM usage_events WHERE tool='pi'"))
        XCTAssertEqual(piRow.int("duration_ms"), 2000)
        XCTAssertNil(piRow.intOrNil("ttft_ms"))
        XCTAssertEqual(piRow.string("timing_quality"), "exact")

        // Antigravity: 带 tool_calls 的步由紧随 GENERIC 推导耗时；纯文本回复步不伪造耗时
        let agDir = tmp.path("ag/conv-1/.system_generated/logs")
        try FileManager.default.createDirectory(atPath: agDir, withIntermediateDirectories: true)
        let agLog = (agDir as NSString).appendingPathComponent("transcript.jsonl")
        let agLines = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"2026-12-02T17:00:00Z","content":"hi"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"2026-12-02T17:00:00Z","model":"gemini-4-neon","input_tokens":1000,"output_tokens":500,"tool_calls":[{"name":"read_file","args":{}}]}"#,
            #"{"step_index":2,"type":"GENERIC","source":"MODEL","status":"DONE","created_at":"2026-12-02T17:00:05Z","content":"ok"}"#,
            #"{"step_index":3,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"2026-12-02T17:00:06Z","model":"gemini-4-neon","input_tokens":1200,"output_tokens":300}"#,
            #"{"step_index":4,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"2026-12-02T17:05:00Z","content":"next"}"#,
        ]
        try agLines.joined(separator: "\n").write(toFile: agLog, atomically: true, encoding: .utf8)
        _ = try AntigravityScanner(roots: [tmp.path("ag")]).scan(store, .default, full: true)

        let agStep1 = try XCTUnwrap(store.conn.queryOne("SELECT duration_ms, ttft_ms FROM usage_events WHERE tool='antigravity' AND src_key='conv-1|step_1'"))
        XCTAssertEqual(agStep1.int("duration_ms"), 5000)
        XCTAssertNil(agStep1.intOrNil("ttft_ms"))
        let agStep3 = try XCTUnwrap(store.conn.queryOne("SELECT duration_ms, ttft_ms FROM usage_events WHERE tool='antigravity' AND src_key='conv-1|step_3'"))
        XCTAssertNil(agStep3.intOrNil("duration_ms"))
        XCTAssertNil(agStep3.intOrNil("ttft_ms"))
    }

    func testLiveSessionProbeDetectsInProgressAndIgnoresStale() throws {
        let tmp = try TempDir()
        var roots = ScanRoots(environment: [:])
        roots.claude = tmp.path("claude")
        roots.codexSessions = tmp.path("codex")
        roots.antigravityRoots = [tmp.path("ag")]
        roots.antigravityWorkspaceMap = tmp.path("ag/ws.json")
        roots.piRoots = [tmp.path("pi")]

        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let clDir = tmp.path("claude/myproj")
        try FileManager.default.createDirectory(atPath: clDir, withIntermediateDirectories: true)
        let clFile = (clDir as NSString).appendingPathComponent("live-claude.jsonl")
        let t0 = iso.string(from: now.addingTimeInterval(-10))
        let t1 = iso.string(from: now.addingTimeInterval(-8))
        let t2 = iso.string(from: now.addingTimeInterval(-4))
        let t3 = iso.string(from: now.addingTimeInterval(-2))
        let clLines = [
            #"{"type":"user","timestamp":"\#(t0)","cwd":"/tmp/myproj","message":{"role":"user","content":"Fix login bug"}}"#,
            #"{"type":"api-request","timestamp":"\#(t1)"}"#,
            #"{"type":"assistant","timestamp":"\#(t2)","thinkingDurationMs":2500,"cwd":"/tmp/myproj","message":{"id":"m1","model":"claude-opus-5-5","stop_reason":"tool_use","content":[{"type":"thinking","thinking":"x"}],"usage":{"input_tokens":200,"output_tokens":300,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0}}}"#,
            #"{"type":"api-request","timestamp":"\#(t3)"}"#,
        ]
        try clLines.joined(separator: "\n").write(toFile: clFile, atomically: true, encoding: .utf8)

        let agDir = tmp.path("ag/live-ag/.system_generated/logs")
        try FileManager.default.createDirectory(atPath: agDir, withIntermediateDirectories: true)
        let agFile = (agDir as NSString).appendingPathComponent("transcript.jsonl")
        let agLines = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"\#(t0)","content":"Run tests"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"\#(t1)","model":"gemini-4-neon","input_tokens":2000,"output_tokens":400,"tool_calls":[{"name":"run_command","args":{}}]}"#,
            #"{"step_index":2,"type":"GENERIC","source":"MODEL","status":"RUNNING","created_at":"\#(t3)","content":""}"#,
        ]
        try agLines.joined(separator: "\n").write(toFile: agFile, atomically: true, encoding: .utf8)

        let live = LiveSessionProbe.probe(roots: roots, nowMs: nowMs)
        XCTAssertEqual(live.count, 2)

        let clSnap = try XCTUnwrap(live.first { $0.tool == "claude" })
        XCTAssertEqual(clSnap.phase, .waitingFirstToken)
        XCTAssertTrue(clSnap.isInProgress)
        XCTAssertEqual(clSnap.title, "Fix login bug")
        XCTAssertEqual(try XCTUnwrap(clSnap.lastSpeedTokPerSec), 120.0, accuracy: 1.0)
        XCTAssertEqual(try XCTUnwrap(clSnap.lastTtftMs), 1500.0, accuracy: 50.0)

        let agSnap = try XCTUnwrap(live.first { $0.tool == "antigravity" })
        XCTAssertEqual(agSnap.phase, .runningTool("run_command"))
        XCTAssertTrue(agSnap.isInProgress)
        XCTAssertEqual(agSnap.model, "gemini-4-neon")
        XCTAssertNil(agSnap.lastTtftMs)

        // 把时间戳往后推 5 分钟，两者均应视为过期并清空
        let expired = LiveSessionProbe.probe(roots: roots, nowMs: nowMs + 300_000)
        XCTAssertTrue(expired.isEmpty)
    }

    func testCodexLiveProbeLargeHeaderMidTurnAndTaskCompleteTiming() throws {
        let tmp = try TempDir()
        var roots = ScanRoots(environment: [:])
        roots.claude = tmp.path("empty-claude")
        roots.codexSessions = tmp.path("codex/sessions")
        roots.antigravityRoots = [tmp.path("empty-ag")]
        roots.antigravityWorkspaceMap = tmp.path("empty-ag/ws.json")
        roots.piRoots = [tmp.path("empty-pi")]

        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let dayDir = tmp.path("codex/sessions/2026/12/12")
        try FileManager.default.createDirectory(atPath: dayDir, withIntermediateDirectories: true)

        // 1) 超大头部 (>30KB session_meta + >200KB developer preamble) 且总长 >300KB，
        //    确保 tail (256KB) 不包含 task_started / turn_context / user，验证头读与 mid-turn 推断。
        let liveFile = (dayDir as NSString).appendingPathComponent("rollout-2026-12-12T10-00-00-uuid-live-codex.jsonl")
        let bigInstructions = String(repeating: "x", count: 32_000)
        let bigDevMsg = String(repeating: "d", count: 60_000)
        let bigTailPad = String(repeating: "p", count: 70_000)
        let t0 = iso.string(from: now.addingTimeInterval(-30))
        let t1 = iso.string(from: now.addingTimeInterval(-20))
        let t2 = iso.string(from: now.addingTimeInterval(-10))
        let t3 = iso.string(from: now.addingTimeInterval(-6))
        let t4 = iso.string(from: now.addingTimeInterval(-2))

        let liveLines: [String] = [
            #"{"timestamp":"\#(t0)","type":"session_meta","payload":{"id":"01a2670e-5dc3-7fa1-9b3d-938853f68889","cwd":"/tmp/codex-live-proj","base_instructions":"\#(bigInstructions)"}}"#,
            #"{"timestamp":"\#(t0)","type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1"}}"#,
            #"{"timestamp":"\#(t0)","type":"response_item","payload":{"type":"message","role":"developer","content":"\#(bigDevMsg)"}}"#,
            #"{"timestamp":"\#(t0)","type":"response_item","payload":{"type":"message","role":"developer","content":"\#(bigDevMsg)"}}"#,
            #"{"timestamp":"\#(t0)","type":"response_item","payload":{"type":"message","role":"developer","content":"\#(bigDevMsg)"}}"#,
            #"{"timestamp":"\#(t0)","type":"turn_context","payload":{"model":"gpt-6.2-sol","cwd":"/tmp/codex-live-proj","turn_id":"turn-1"}}"#,
            #"{"timestamp":"\#(t0)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Refactor live watcher"}]}}"#,
            // 超过 256 KB 之后才进入尾部窗口
            #"{"timestamp":"\#(t1)","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"text","text":"\#(bigTailPad)"}]}}"#,
            #"{"timestamp":"\#(t1)","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"text","text":"\#(bigTailPad)"}]}}"#,
            #"{"timestamp":"\#(t2)","type":"response_item","payload":{"type":"custom_tool_call","name":"exec_command","call_id":"c1"}}"#,
            #"{"timestamp":"\#(t3)","type":"token_usage_record","payload":{"thread_id":"01a2670e-5dc3-7fa1-9b3d-938853f68889","usage":{"input_tokens":5000,"output_tokens":400},"thread_token_usage":{"input_tokens":5000,"output_tokens":400}}}"#,
            #"{"timestamp":"\#(t3)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"output_tokens":400},"last_token_usage":{"input_tokens":5000,"output_tokens":400}}}}"#,
            #"{"timestamp":"\#(t4)","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"ok"}}"#,
        ]
        try liveLines.joined(separator: "\n").write(toFile: liveFile, atomically: true, encoding: .utf8)

        // 2) 仅含 token_usage_record（无 token_count）+ task_complete 带 time_to_first_token_ms & duration_ms
        let doneFile = (dayDir as NSString).appendingPathComponent("rollout-2026-12-12T10-01-00-uuid-done-codex.jsonl")
        let doneLines: [String] = [
            #"{"timestamp":"\#(t1)","type":"session_meta","payload":{"id":"01a2670e-done-0000-0000-000000000002","cwd":"/tmp/codex-done-proj"}}"#,
            #"{"timestamp":"\#(t1)","type":"turn_context","payload":{"model":"gpt-6.2-sol","cwd":"/tmp/codex-done-proj","turn_id":"turn-2"}}"#,
            #"{"timestamp":"\#(t1)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Check TTFT"}]}}"#,
            #"{"timestamp":"\#(t3)","type":"token_usage_record","payload":{"thread_id":"01a2670e-done-0000-0000-000000000002","usage":{"input_tokens":1200,"output_tokens":300},"thread_token_usage":{"input_tokens":1200,"output_tokens":300}}}"#,
            #"{"timestamp":"\#(t4)","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-2","duration_ms":4200,"time_to_first_token_ms":1200}}"#,
        ]
        try doneLines.joined(separator: "\n").write(toFile: doneFile, atomically: true, encoding: .utf8)

        let snapshots = LiveSessionProbe.probe(roots: roots, nowMs: nowMs)
        XCTAssertEqual(snapshots.count, 2)

        let liveSnap = try XCTUnwrap(snapshots.first { $0.sessionID == "01a2670e-5dc3-7fa1-9b3d-938853f68889" })
        XCTAssertEqual(liveSnap.project, "codex-live-proj")
        XCTAssertEqual(liveSnap.model, "gpt-6.2-sol")
        XCTAssertEqual(liveSnap.title, "Refactor live watcher")
        XCTAssertEqual(liveSnap.phase, .waitingFirstToken, "Mid-turn tool output past 256 KB must remain in-progress")
        XCTAssertTrue(liveSnap.isInProgress)
        XCTAssertEqual(liveSnap.recentTokens, 5400)

        let doneSnap = try XCTUnwrap(snapshots.first { $0.sessionID == "01a2670e-done-0000-0000-000000000002" })
        XCTAssertEqual(doneSnap.phase, .recentlyActive)
        XCTAssertEqual(doneSnap.recentTokens, 1500)
        XCTAssertEqual(doneSnap.ttftSamples, 1)
        XCTAssertEqual(try XCTUnwrap(doneSnap.lastTtftMs), 1200.0, accuracy: 1.0)
        XCTAssertNotNil(doneSnap.lastSpeedTokPerSec)
    }

    func testAntigravityLiveProbeParallelToolsCheckpointAndDBRunningFallback() throws {
        let tmp = try TempDir()
        var roots = ScanRoots(environment: [:])
        roots.claude = tmp.path("empty-claude")
        roots.codexSessions = tmp.path("empty-codex")
        let agBase = tmp.path("antigravity-cli")
        let agBrain = (agBase as NSString).appendingPathComponent("brain")
        roots.antigravityRoots = [agBrain]
        roots.antigravityWorkspaceMap = tmp.path("ag-ws.json")
        roots.piRoots = [tmp.path("empty-pi")]

        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        // 1) 并行 3 个 tool_calls：第 1 个 DONE 后应保持 runningTool("grep_search")；CHECKPOINT 累加 token
        let convParallel = (agBrain as NSString).appendingPathComponent("conv-parallel/.system_generated/logs")
        try FileManager.default.createDirectory(atPath: convParallel, withIntermediateDirectories: true)
        let t0 = iso.string(from: now.addingTimeInterval(-20))
        let t1 = iso.string(from: now.addingTimeInterval(-12))
        let t2 = iso.string(from: now.addingTimeInterval(-8))
        let t3 = iso.string(from: now.addingTimeInterval(-4))
        let parallelLines = [
            #"{"step_index":0,"type":"SYSTEM_MESSAGE","source":"SYSTEM","status":"DONE","created_at":"\#(t0)","content":"<SYSTEM_MESSAGE>start</SYSTEM_MESSAGE>"}"#,
            #"{"step_index":1,"type":"CHECKPOINT","source":"SYSTEM","status":"DONE","created_at":"\#(t1)","input_tokens":1000,"cache_read_tokens":500,"output_tokens":100}"#,
            #"{"step_index":2,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"\#(t2)","model":"gemini-4-neon-high","input_tokens":2000,"output_tokens":300,"tool_calls":[{"name":"read_file","args":{}},{"name":"grep_search","args":{}},{"name":"run_command","args":{}}]}"#,
            #"{"step_index":3,"type":"GENERIC","source":"MODEL","status":"DONE","created_at":"\#(t3)","content":"ok"}"#,
        ]
        try parallelLines.joined(separator: "\n").write(
            toFile: (convParallel as NSString).appendingPathComponent("transcript.jsonl"),
            atomically: true, encoding: .utf8)

        // 2) CANCELED / ERROR_MESSAGE 回到 recentlyActive
        let convCanceled = (agBrain as NSString).appendingPathComponent("conv-canceled/.system_generated/logs")
        try FileManager.default.createDirectory(atPath: convCanceled, withIntermediateDirectories: true)
        let canceledLines = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"\#(t1)","content":"Cancel me"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"CANCELED","created_at":"\#(t3)","model":"gemini-4-neon-high","input_tokens":100,"output_tokens":10,"tool_calls":[{"name":"run_command","args":{}}]}"#,
        ]
        try canceledLines.joined(separator: "\n").write(
            toFile: (convCanceled as NSString).appendingPathComponent("transcript.jsonl"),
            atomically: true, encoding: .utf8)

        // 3) 长时间思考 (>120s 无新 transcript 行) 但 conversation_summaries.db 报告 CASCADE_RUN_STATUS_RUNNING
        let convLong = (agBrain as NSString).appendingPathComponent("conv-long-think/.system_generated/logs")
        try FileManager.default.createDirectory(atPath: convLong, withIntermediateDirectories: true)
        let oldTime = iso.string(from: now.addingTimeInterval(-240))
        let longTranscript = (convLong as NSString).appendingPathComponent("transcript.jsonl")
        let longLines = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"\#(oldTime)","content":"Deep reasoning task"}"#,
        ]
        try longLines.joined(separator: "\n").write(toFile: longTranscript, atomically: true, encoding: .utf8)
        let oldDate = now.addingTimeInterval(-240)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: longTranscript)

        let summariesDB = (agBase as NSString).appendingPathComponent("conversation_summaries.db")
        let conn = try SQLiteConnection(path: summariesDB)
        _ = try conn.execute("""
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                workspace_uris TEXT NOT NULL DEFAULT '[]',
                status TEXT NOT NULL DEFAULT '',
                not_fully_idle NUMERIC NOT NULL DEFAULT 0,
                last_modified_time DATETIME NOT NULL DEFAULT '',
                app_data_dir TEXT NOT NULL DEFAULT ''
            );
            """)
        let recentSQLiteTS = iso.string(from: now.addingTimeInterval(-5))
            .replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: "Z", with: "123+00:00")
        _ = try conn.execute(
            "INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?)",
            ["conv-long-think", #"["file:///tmp/ag-cli-repo"]"#, "CASCADE_RUN_STATUS_RUNNING", 1, recentSQLiteTS, "antigravity-cli"]
        )
        try conn.commit()

        let statuses = AntigravityWorkspaceMap.loadLiveStatuses(brainRoots: [agBrain])
        let longStatus = try XCTUnwrap(statuses["conv-long-think"])
        XCTAssertTrue(longStatus.isRunning)
        XCTAssertEqual(longStatus.appDataDir, "antigravity-cli")
        XCTAssertGreaterThan(longStatus.lastModifiedMs, nowMs - 20_000)

        let live = LiveSessionProbe.probe(roots: roots, nowMs: nowMs)
        let parallelSnap = try XCTUnwrap(live.first { $0.sessionID == "conv-parallel" })
        XCTAssertEqual(parallelSnap.phase, .runningTool("grep_search"))
        XCTAssertEqual(parallelSnap.recentTokens, 3900)

        let canceledSnap = try XCTUnwrap(live.first { $0.sessionID == "conv-canceled" })
        XCTAssertEqual(canceledSnap.phase, .recentlyActive)
        XCTAssertFalse(canceledSnap.isInProgress)

        let longSnap = try XCTUnwrap(live.first { $0.sessionID == "conv-long-think" })
        XCTAssertTrue(longSnap.isInProgress)
        XCTAssertEqual(longSnap.phase, .waitingFirstToken)
        XCTAssertEqual(longSnap.project, "ag-cli-repo")
        XCTAssertEqual(longSnap.title, "Deep reasoning task")
    }

    func testAntigravityParallelRunningDoesNotDoublePopPendingTools() throws {
        let tmp = try TempDir()
        let agBrain = tmp.path("antigravity/brain")
        var roots = ScanRoots(environment: [:])
        roots.claude = tmp.path("empty-claude")
        roots.codexSessions = tmp.path("empty-codex")
        roots.piRoots = []
        roots.antigravityRoots = [agBrain]
        roots.antigravityWorkspaceMap = tmp.path("missing-map.json")

        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let t0 = iso.string(from: now.addingTimeInterval(-10))
        let t1 = iso.string(from: now.addingTimeInterval(-8))
        let t2 = iso.string(from: now.addingTimeInterval(-6))
        let t3 = iso.string(from: now.addingTimeInterval(-4))
        let t4 = iso.string(from: now.addingTimeInterval(-2))

        // 场景 A: 工具 1 先 RUNNING、重复 RUNNING、再同 step_index DONE，此时工具 2 仍在 pendingTools 中，不能误切到 waitingFirstToken
        let convA = (agBrain as NSString).appendingPathComponent("conv-running-done/.system_generated/logs")
        try FileManager.default.createDirectory(atPath: convA, withIntermediateDirectories: true)
        let linesA = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"\#(t0)","content":"Parallel running test"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"\#(t1)","model":"gemini-4-neon-high","input_tokens":500,"output_tokens":100,"tool_calls":[{"name":"run_command","args":{}},{"name":"grep_search","args":{}}]}"#,
            #"{"step_index":2,"type":"GENERIC","source":"MODEL","status":"RUNNING","created_at":"\#(t2)","content":"running 1"}"#,
            #"{"step_index":2,"type":"GENERIC","source":"MODEL","status":"RUNNING","created_at":"\#(t3)","content":"running 2"}"#,
            #"{"step_index":2,"type":"GENERIC","source":"MODEL","status":"DONE","created_at":"\#(t4)","content":"done"}"#,
        ]
        try linesA.joined(separator: "\n").write(
            toFile: (convA as NSString).appendingPathComponent("transcript.jsonl"),
            atomically: true, encoding: .utf8)

        // 场景 B: 工具 1 RUNNING（step_index=2）期间，工具 2 直接 DONE（step_index=3），工具 1 仍在 runningTools 中
        let convB = (agBrain as NSString).appendingPathComponent("conv-sibling-done/.system_generated/logs")
        try FileManager.default.createDirectory(atPath: convB, withIntermediateDirectories: true)
        let linesB = [
            #"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","created_at":"\#(t0)","content":"Sibling done test"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"\#(t1)","model":"gemini-4-neon-high","input_tokens":500,"output_tokens":100,"tool_calls":[{"name":"run_command","args":{}},{"name":"read_file","args":{}}]}"#,
            #"{"step_index":2,"type":"GENERIC","source":"MODEL","status":"RUNNING","created_at":"\#(t2)","content":"bg running"}"#,
            #"{"step_index":3,"type":"GENERIC","source":"MODEL","status":"DONE","created_at":"\#(t4)","content":"read ok"}"#,
        ]
        try linesB.joined(separator: "\n").write(
            toFile: (convB as NSString).appendingPathComponent("transcript.jsonl"),
            atomically: true, encoding: .utf8)

        let live = LiveSessionProbe.probe(roots: roots, nowMs: nowMs)
        let snapA = try XCTUnwrap(live.first { $0.sessionID == "conv-running-done" })
        XCTAssertEqual(snapA.phase, .runningTool("grep_search"))
        XCTAssertTrue(snapA.isInProgress)

        let snapB = try XCTUnwrap(live.first { $0.sessionID == "conv-sibling-done" })
        XCTAssertEqual(snapB.phase, .runningTool("run_command"))
        XCTAssertTrue(snapB.isInProgress)
    }

    func testLiveDirectoryWatcherDetectsFileChangeAndStopsCleanly() throws {
        let tmp = try TempDir()
        let dir = tmp.path("watch-dir")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        final class FlagBox: @unchecked Sendable {
            let lock = NSLock()
            var fired = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !fired else { return false }
                fired = true
                return true
            }
        }
        let fired = expectation(description: "FSEvents watcher fires on file write")
        let flag = FlagBox()
        let watcher = LiveDirectoryWatcher(directories: [dir, tmp.path("nonexistent")],
                                           latency: 0.1, debounceInterval: 0.1) { paths in
            guard !paths.isEmpty, flag.claim() else { return }
            fired.fulfill()
        }
        XCTAssertEqual(watcher.watchedDirectories.count, 1)
        watcher.start()
        XCTAssertTrue(watcher.isRunning)
        defer { watcher.stop() }

        let target = (dir as NSString).appendingPathComponent("session.jsonl")
        try #"{"type":"user"}"#.write(toFile: target, atomically: true, encoding: .utf8)

        wait(for: [fired], timeout: 3.0)
        watcher.stop()
        XCTAssertFalse(watcher.isRunning)
    }

    func testWatchedDirectoriesHonorsCodexHomeAndDynamicAntigravityRoots() throws {
        let tmp = try TempDir()
        let home = tmp.path("home")
        let codexHome = tmp.path("custom-codex")
        let codexSessions = (codexHome as NSString).appendingPathComponent("sessions")
        let codexArchived = (codexHome as NSString).appendingPathComponent("archived_sessions")
        let agCliBrain = "\(home)/.gemini/antigravity-cli/brain"
        let agCliConvs = "\(home)/.gemini/antigravity-cli/conversations"
        let agCustomBrain = "\(home)/.gemini/antigravity-nightly/brain"
        let agCustomConvs = "\(home)/.gemini/antigravity-nightly/conversations"
        for dir in [codexSessions, codexArchived, agCliBrain, agCliConvs, agCustomBrain, agCustomConvs] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        let roots = ScanRoots(environment: ["CODEX_HOME": codexHome], home: home)
        let watched = Set(LiveSessionProbe.watchedDirectories(roots: roots).map(realPath))

        XCTAssertTrue(watched.contains(realPath(codexSessions)))
        XCTAssertTrue(watched.contains(realPath(codexArchived)))
        XCTAssertTrue(watched.contains(realPath(agCliBrain)))
        XCTAssertTrue(watched.contains(realPath(agCliConvs)))
        XCTAssertTrue(watched.contains(realPath(agCustomBrain)))
        XCTAssertTrue(watched.contains(realPath(agCustomConvs)))
    }
}
