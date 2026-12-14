import XCTest
@testable import TokenTrackerCore

final class ReviewRegressionTests: XCTestCase {
    private func append(_ path: String, _ line: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    func testMissingIDsStayStableAcrossIncrementalAndFullScans() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        let claude = ClaudeScanner(root: tmp.path("claude"))
        let ag = AntigravityScanner(roots: [tmp.path("brain")], workspaceMapPath: tmp.path("map"))
        let a = tmp.path("claude/p/a.jsonl")
        let b = tmp.path("brain/b/.system_generated/logs/transcript.jsonl")
        writeJSONL(a, [["type": "user", "message": ["role": "user", "content": "测试"]]])
        writeJSONL(b, [["type": "USER_INPUT", "content": "测试"]])
        _ = try claude.scan(store, .default, full: false)
        _ = try ag.scan(store, .default, full: false)
        try append(a, #"{"type":"assistant","message":{"usage":{"input_tokens":42}}}"#)
        try append(b, #"{"type":"PLANNER_RESPONSE","input_tokens":17}"#)
        for full in [false, true, true] {
            _ = try claude.scan(store, .default, full: full)
            _ = try ag.scan(store, .default, full: full)
            XCTAssertEqual(try store.stats(tool: "claude").total.tokens, 42)
            XCTAssertEqual(try store.stats(tool: "antigravity").total.tokens, 17)
        }
    }

    func testPromptNeverStoredAsTitle() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        writeJSONL(tmp.path("p/a.jsonl"), [["type":"user","message":["role":"user","content":"private test prompt"]]])
        _ = try ClaudeScanner(root: tmp.url.path).scan(store, .default, full: false)
        XCTAssertEqual(try store.conn.scalarInt("SELECT COUNT(*) FROM session_meta"), 0)
    }

    func testSameCallIDInTwoSessions() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        let scanner = ClaudeScanner(root: tmp.url.path)
        for id in ["a","b"] {
            writeJSONL(tmp.path("p/\(id).jsonl"), [["type":"assistant","message":["content":[["type":"tool_use","id":"same","name":"Read"]]]]])
        }
        _ = try scanner.scan(store, .default, full: false)
        try append(tmp.path("p/a.jsonl"), #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"same"}]}}"#)
        _ = try scanner.scan(store, .default, full: false)
        XCTAssertEqual(try store.activityTimeline(sessionID: "a").first?.status, "success")
        XCTAssertEqual(try store.activityTimeline(sessionID: "b").first?.status, "unknown")
    }

    func testSharedPortCannotSignalUnrelatedListeners() {
        let scanner = PortScanner { args in
            args.contains("pcuLn") ? "p110\ncnode\nu501\nn127.0.0.1:3000\np220\ncother\nu502\nn[::1]:3000\n" : ""
        }
        let control = PortControl(signal: { _,_ in XCTFail("unexpected signal"); return 0 }, rescan: { scanner.scan() }, currentUID: 501, ownPID: 999)
        let ports = scanner.scan()
        XCTAssertEqual(ports.count, 1)
        XCTAssertFalse(ports.contains(where: control.canTerminate))
        XCTAssertEqual(control.terminate(ports, force: true), [110,220])
    }

    func testMissingPriceIsNotFree() throws {
        let tmp = try TempDir()
        let path = tmp.path("prices.json")
        for output in ["", #","output":0"#] {
            try #"{"models":{"gpt-test":{"input":2\#(output)}}}"#.write(toFile: path, atomically: true, encoding: .utf8)
            let prices = PriceTable.load(from: path)
            XCTAssertEqual(prices.quote(model:"gpt-test", input:1_000_000, output:0)?.cost, 2)
            XCTAssertEqual(prices.quote(model:"gpt-test", input:0, output:1_000_000)?.cost, output.isEmpty ? nil : 0)
        }
    }

    func testStreamingCountsKeepTiming() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        let scanner = ClaudeScanner(root: tmp.url.path)
        let path = tmp.path("p/c.jsonl")
        writeJSONL(path, [
            ["type":"api-request","timestamp":"2026-01-01T00:00:00Z"],
            ["type":"assistant","timestamp":"2026-01-01T00:00:03Z","thinkingDurationMs":2000,
             "message":["id":"stream","usage":["output_tokens":10]]]
        ])
        _ = try scanner.scan(store, .default, full: false)
        try append(path, #"{"type":"assistant","timestamp":"2026-01-01T00:00:05Z","message":{"id":"stream","usage":{"output_tokens":20}}}"#)
        _ = try scanner.scan(store, .default, full: false)
        let row = try XCTUnwrap(store.conn.queryOne("SELECT * FROM usage_events"))
        XCTAssertEqual(row.int("output"), 20)
        XCTAssertEqual(row.intOrNil("ttft_ms"), 1000)
        XCTAssertEqual(row.intOrNil("duration_ms"), 4000)
    }

    func testLegacyFallbackKeysMergeOnlyWhenSupportedBySource() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        let path = tmp.path("p/a.jsonl")
        try FileManager.default.createDirectory(atPath: tmp.path("p"), withIntermediateDirectories: true)
        let header = "{\"type\":\"user\",\"text\":\"测试\"}\r\n\n"
        try header.write(toFile: path, atomically: true, encoding: .utf8)
        try append(path, #"{"type":"assistant","message":{"usage":{"input_tokens":42}}}"#)
        let canonical = "a|a|b\(header.utf8.count)"
        for key in ["a|a|3", canonical] {
            try store.putEvent(tool: "claude", srcKey: key, sessionID: "a", input: 42)
        }
        try store.recordProjectPath(tool: "claude", srcKey: "a|a|3", path: "/fixture")
        _ = try ClaudeScanner(root: tmp.url.path).scan(store, .default, full: true)
        XCTAssertEqual(try store.stats().total.tokens, 42)
        XCTAssertEqual(try store.conn.queryOne("SELECT src_key FROM project_sources")?.string("src_key"), canonical)
    }

    func testListenerReplacementFailsClosed() {
        let before = ListeningPort(port: 3000, pids: [110], process: "node", uid: 501, user: "test",
                                   executable: "/opt/node")
        var replacement = before
        replacement.pids = [220]
        let current = replacement
        let control = PortControl(signal: { _, _ in XCTFail("stale listener"); return 0 },
                                  rescan: { [current] }, currentUID: 501, ownPID: 999)
        XCTAssertEqual(control.terminate([before]), [110])
    }

    func testVersionedCatalogRetainsMissingRatesAndAllowsRepricing() throws {
        let tmp = try TempDir()
        let path = tmp.path("catalog.json")
        let version = PriceVersion(id: "fixture", provider: "openai", model: "gpt-test",
                                   effectiveAtMs: 0, fetchedAtMs: 0, sourceURL: "fixture",
                                   rates: PriceRate(input: 2, cacheRead: 0))
        try JSONEncoder().encode(PriceCatalogDocument(versions: [version])).write(to: URL(fileURLWithPath: path))
        let prices = PriceTable.load(from: path)
        XCTAssertNil(prices.quote(model: "gpt-test", input: 1, output: 1))
        XCTAssertNil(prices.quote(model: "gpt-test", input: 1, output: 0, cacheWrite: 1))
        XCTAssertEqual(prices.quote(model: "gpt-test", input: 0, output: 0, cacheRead: 10)?.cost, 0)
        let store = try tmp.store()
        try store.putEvent(tool: "codex", srcKey: "test", model: "gpt-test", output: 1_000_000)
        XCTAssertEqual(try store.reprice(prices), 0)
        var complete = version
        complete.rates.output = 3
        XCTAssertEqual(try store.reprice(PriceTable(versions: [complete])), 1)
        XCTAssertEqual(try store.stats().total.cost, 3)
    }
}
