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
}
