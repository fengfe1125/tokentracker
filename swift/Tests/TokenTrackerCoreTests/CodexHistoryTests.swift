import XCTest
@testable import TokenTrackerCore

final class CodexHistoryTests: XCTestCase {
    private func v10(_ tmp: TempDir, seed: (UsageStore) throws -> Void) throws {
        let db = try tmp.store()
        try seed(db)
        _ = try db.conn.execute("DROP TABLE codex_replay_duplicates")
        _ = try db.conn.execute("PRAGMA user_version=10")
        try db.conn.commit()
    }

    private func summary(_ db: UsageStore, id: Int = 1, input: Int64 = 30, cost: Double = 3,
                         end: Int64 = fixtureTSMs, session: String = "s") throws {
        try db.putEvent(tool: "codex", srcKey: "logs2|\(id)", sessionID: session, ts: end + 30,
                        model: "test-model", input: input, cost: cost, timeQuality: "unallocated",
                        costSource: "recomputed")
    }

    private func detail(_ db: UsageStore, line: Int, input: Int64, cost: Double? = nil,
                        ts: Int64 = fixtureTSMs, turn: String = "t", path: String = "fixture.jsonl") throws {
        try db.putEvent(tool: "codex", srcKey: "legacy|\(path)|\(line)", sessionID: "s", ts: ts,
                        model: "test-model", input: input, cost: cost, sourceKind: "codex_jsonl",
                        sourceScope: turn)
    }

    func testAdjacentCopiesAndSummaryStayRemovedOnFullAndIncrementalReplay() throws {
        let tmp = try TempDir()
        let path = tmp.path("sessions", "s.jsonl")
        let scanner = CodexScanner(logsDB: tmp.path("absent"), sessionsDir: tmp.path("sessions"))
        func write(_ amounts: [Int64]) {
            var events: [[String: Any]] = [
                ["type": "session_meta", "payload": ["id": "s"]],
                ["type": "turn_context", "payload": ["turn_id": "t", "model": "test-model"]]
            ]
            for amount in amounts {
                events.append(["type": "token_usage_record", "timestamp": fixtureTS,
                               "payload": ["usage": fixtureUsage(amount, 0, 0)]])
            }
            writeJSONL(path, events)
        }
        write([10, 10, 20, 20])
        try v10(tmp) { db in
            _ = try scanner.scan(db, testPrices, full: true)
            try summary(db, cost: 0.00006)
            try summary(db, id: 2, input: 0, cost: 0)
            XCTAssertEqual(try db.stats().total.tokens, 90)
        }
        let db = try tmp.store()
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/differential/expected.json")
        let expected = try JSONDecoder().decode(HistoryFixture.self, from: Data(contentsOf: fixture)).codex_v11
        for full in [true, false, true] {
            let outcome = try scanner.scan(db, .default, full: full)
            XCTAssertNil(outcome.warning)
            let stats = try db.stats().total
            XCTAssertEqual(stats.tokens, expected.tokens)
            XCTAssertEqual(stats.events, expected.events)
            XCTAssertEqual(stats.cost, expected.cost, accuracy: 1e-9)
            XCTAssertEqual(try db.conn.scalarInt("SELECT COUNT(*) FROM codex_replay_duplicates"), 2)
        }
        // A changed payload reusing an old line number must still be counted.
        write([11, 10, 20, 20, 5])
        _ = try scanner.scan(db, testPrices, full: false)
        XCTAssertEqual(try db.stats().total.tokens, 46)
    }

    private struct HistoryFixture: Decodable {
        struct Totals: Decodable { let tokens, events: Int64; let cost: Double }
        let codex_v11: Totals
    }

    func testShiftedBlockKeepsRealTimelineAndUniqueSteps() throws {
        let tmp = try TempDir()
        try v10(tmp) { db in
            try detail(db, line: 1, input: 10, cost: 1)
            try detail(db, line: 4, input: 20, cost: 2)
            try detail(db, line: 101, input: 10, cost: 1, ts: fixtureTSMs + 100)
            try detail(db, line: 104, input: 20, cost: 2, ts: fixtureTSMs + 200)
            try detail(db, line: 108, input: 40, cost: 4, ts: fixtureTSMs + 300)
            try summary(db, input: 70, cost: 7, end: fixtureTSMs + 300)
            try db.recordProjectPath(tool: "codex", srcKey: "legacy|fixture.jsonl|1", path: "/fixture")
        }
        let db = try tmp.store()
        XCTAssertEqual(try db.stats().total.tokens, 70)
        XCTAssertEqual(try db.stats().total.cost, 7)
        XCTAssertEqual(try db.conn.scalarInt("SELECT MIN(ts) FROM usage_events"), fixtureTSMs + 100)
        XCTAssertEqual(try db.conn.scalarInt("SELECT COUNT(*) FROM project_sources WHERE src_key='legacy|fixture.jsonl|1'"), 0)
        XCTAssertEqual(try db.conn.queryOne("SELECT path FROM project_sources WHERE src_key='legacy|fixture.jsonl|101'")?.string("path"), "/fixture")
        XCTAssertEqual(try db.conn.scalarInt("SELECT COUNT(*) FROM migration_history WHERE version=11"), 1)
        XCTAssertEqual(try tmp.store().stats().total.tokens, 70)
    }

    func testCarriesOnlyTheExistingFeeAcrossRepricingAndRescans() throws {
        let tmp = try TempDir()
        let path = tmp.path("sessions", "review.jsonl")
        writeJSONL(path, [
            ["type": "session_meta", "payload": ["id": "s"]],
            ["type": "turn_context", "payload": ["turn_id": "t", "model": "test-model"]],
            ["type": "token_usage_record", "timestamp": fixtureTS, "payload": ["usage": fixtureUsage(10, 0, 0)]],
            ["type": "token_usage_record", "timestamp": fixtureTS, "payload": ["usage": fixtureUsage(20, 0, 0)]]
        ])
        let scanner = CodexScanner(logsDB: tmp.path("missing"), sessionsDir: tmp.path("sessions"))
        try v10(tmp) { db in
            _ = try scanner.scan(db, .default, full: true)
            try summary(db)
        }
        let db = try tmp.store()
        for prices in [PriceTable.default, testPrices] {
            _ = try scanner.scan(db, prices, full: true)
            XCTAssertEqual(try db.reprice(prices), 0)
            let stats = try db.stats().total
            XCTAssertEqual(stats.tokens, 30)
            XCTAssertEqual(stats.cost, 3)
            XCTAssertEqual(stats.unpriced, 0)
            XCTAssertEqual(stats.unallocatedTokens, 0)
        }
    }

    func testManyTurnsAcrossSessionsKeepAllFourCountersAndHistoricalFees() throws {
        let tmp = try TempDir()
        // Synthetic data reproduces both replay shapes and the number of old
        // summaries. No original paths, IDs, timestamps or prices are needed.
        try v10(tmp) { db in
            for index in 1...87 {
                let sid = "review-\(index % 11)"
                let ts = fixtureTSMs + Int64(index * 3000)
                try db.putEvent(tool: "codex", srcKey: "legacy|review|\(index)", sessionID: sid,
                                ts: ts, model: "review", input: 5, output: 1, cacheRead: 20, cacheWrite: 2,
                                sourceKind: "codex_jsonl", sourceScope: "turn-\(index)")
                try db.putEvent(tool: "codex", srcKey: "logs2|\(index)", sessionID: sid, ts: ts + 20,
                                model: "review", input: 5, output: 1, cacheRead: 20, cacheWrite: 2,
                                cost: 0.01, timeQuality: "unallocated", costSource: "recomputed")
            }
            try summary(db, id: 88, input: 0, cost: 0, session: "review-0")
            for (index, count) in [22, 26, 31, 73, 163, 198, 186].enumerated() {
                let sid = "fixture-\(index)"
                let end = fixtureTSMs + Int64(count)
                for step in 1...count {
                    let ts = fixtureTSMs + Int64(step)
                    for copy in 0...1 {
                        let line = index < 3 ? step * 2 + copy : step + copy * 500
                        try db.putEvent(tool: "codex", srcKey: "legacy|\(sid)|\(line)", sessionID: sid,
                                        ts: index >= 3 && copy == 0 ? fixtureTSMs : ts, model: "test-model",
                                        input: Int64(step), output: 1, cacheRead: 10, cacheWrite: 3, cost: 0.1,
                                        sourceKind: "codex_jsonl", sourceScope: "same-turn-id")
                    }
                }
                try db.putEvent(tool: "codex", srcKey: "logs2|\(89 + index)", sessionID: sid, ts: end + 30,
                                model: "test-model", input: Int64(count * (count + 1) / 2), output: Int64(count),
                                cacheRead: Int64(count * 10), cacheWrite: Int64(count * 3),
                                cost: Double(count) * 0.1, timeQuality: "unallocated", costSource: "recomputed")
            }
        }
        let db = try tmp.store()
        let totals = try db.stats().total
        XCTAssertEqual(totals.events, 699 + 87)
        XCTAssertEqual(totals.output, 786)
        XCTAssertEqual(totals.cacheRead, 8730)
        XCTAssertEqual(totals.cacheWrite, 2271)
        XCTAssertEqual(totals.cost, 70.77, accuracy: 1e-8)
        XCTAssertEqual(try db.conn.scalarInt("SELECT COUNT(*) FROM usage_events WHERE src_key LIKE 'logs2|%'"), 0)
        XCTAssertEqual(try db.conn.scalarInt("SELECT COUNT(*) FROM codex_replay_duplicates"), 699)
    }

    func testAmbiguityAndConflictingAmountsAreNeverSilentlyRemoved() throws {
        for reason in ["time", "session", "counts", "split", "price", "turn", "twoSummaries", "zeroWithFee"] {
            let tmp = try TempDir()
            try v10(tmp) { db in
                try detail(db, line: 1, input: 10, cost: 1)
                try detail(db, line: 2, input: 20, cost: reason == "split" ? nil : 2)
                if reason == "turn" { try detail(db, line: 3, input: 30, cost: 3, turn: "other") }
                if reason == "twoSummaries" { try summary(db, id: 2) }
                try summary(db, input: reason == "counts" ? 31 : reason == "zeroWithFee" ? 0 : 30,
                            cost: reason == "price" ? 4 : 3,
                            end: fixtureTSMs + (reason == "time" ? 2000 : 0),
                            session: reason == "session" ? "other" : "s")
            }
            let db = try tmp.store()
            XCTAssertEqual(try db.conn.scalarInt("SELECT COUNT(*) FROM usage_events WHERE src_key LIKE 'logs2|%'"),
                           reason == "twoSummaries" ? 2 : 1, reason)
        }
    }

    func testEqualCountersWithoutConsistentReplayEvidenceSurvive() throws {
        let tmp = try TempDir()
        try v10(tmp) { db in
            try detail(db, line: 1, input: 10, cost: 1)
            try detail(db, line: 3, input: 10, cost: 1)
            try detail(db, line: 5, input: 20, cost: 2)
            try detail(db, line: 9, input: 20, cost: 2)
            try summary(db)
        }
        XCTAssertEqual(try tmp.store().stats().total.events, 5)
    }
}
