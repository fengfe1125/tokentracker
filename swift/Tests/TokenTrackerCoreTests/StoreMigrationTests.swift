//
//  StoreMigrationTests.swift
//  TokenTrackerCoreTests
//
//  移植 tests/test_db_migrations.py：临时 SQLite fixture、token 记账一致性、
//  旧库升级可回滚。
//

import XCTest
@testable import TokenTrackerCore

final class StoreMigrationTests: XCTestCase {
    func testV10RemovesMessageTitlesOnlyAfterBackup() throws {
        let tmp = try TempDir()
        do {
            let old = try tmp.store()
            for tool in ["claude", "codex", "antigravity", "pi", "kimi", "opencode", "hermes"] {
                try old.setSessionTitle(tool: tool, sessionID: "test", title: "fixture")
            }
            try old.putEvent(tool: "claude", srcKey: "test", input: 42)
            _ = try old.conn.execute("PRAGMA user_version=9")
            try old.conn.commit()
        }
        let upgraded = try tmp.store()
        XCTAssertEqual(try upgraded.conn.scalarInt("PRAGMA user_version"), Int64(UsageStore.schemaVersion))
        XCTAssertEqual(try upgraded.stats().total.tokens, 42)
        XCTAssertEqual(try upgraded.conn.query("SELECT tool FROM session_meta ORDER BY tool").map { $0.string("tool") },
                       ["hermes", "opencode"])
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .first { $0.hasPrefix("usage.db.v9.backup-") && $0.hasSuffix(".db") })
        let original = try SQLiteConnection(path: tmp.path(backup))
        XCTAssertEqual(try original.scalarInt("SELECT COUNT(*) FROM session_meta"), 7)
        XCTAssertEqual(try original.scalarInt("PRAGMA user_version"), 9)
    }

    func testV11BackupAndRollbackOnReconciliationFailure() throws {
        let tmp = try TempDir()
        do {
            let old = try tmp.store()
            try old.putEvent(tool: "codex", srcKey: "logs2|9", sessionID: "a", ts: 1001, model: "m",
                             input: 42, cost: 2, timeQuality: "unallocated", costSource: "recomputed")
            try old.putEvent(tool: "codex", srcKey: "legacy|a|3", sessionID: "a", ts: 1000, model: "m",
                             input: 42, sourceKind: "codex_jsonl", sourceScope: "turn")
            _ = try old.conn.execute("DROP TABLE codex_replay_duplicates")
            _ = try old.conn.execute("PRAGMA user_version=10")
            _ = try old.conn.execute("""
                CREATE TRIGGER fail_v11 BEFORE DELETE ON usage_events
                BEGIN SELECT RAISE(ABORT,'simulated failure'); END
                """)
            try old.conn.commit()
        }
        XCTAssertThrowsError(try tmp.store())
        do {
            let raw = try SQLiteConnection(path: tmp.path("usage.db"))
            XCTAssertEqual(try raw.scalarInt("PRAGMA user_version"), 10)
            XCTAssertEqual(try raw.scalarInt("SELECT COUNT(*) FROM usage_events"), 2)
            XCTAssertEqual(try raw.scalarInt("SELECT COUNT(cost) FROM usage_events"), 1)
            XCTAssertEqual(try raw.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name='codex_replay_duplicates'"), 0)
            _ = try raw.execute("DROP TRIGGER fail_v11")
            try raw.commit()
        }
        let db = try tmp.store()
        XCTAssertEqual(try db.conn.scalarInt("PRAGMA user_version"), 11)
        XCTAssertEqual(try db.stats().total.tokens, 42)
        XCTAssertEqual(try db.stats().total.cost, 2)
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .first { $0.hasPrefix("usage.db.v10.backup-") && $0.hasSuffix(".db") })
        let original = try SQLiteConnection(path: tmp.path(backup))
        XCTAssertEqual(try original.scalarInt("PRAGMA user_version"), 10)
        XCTAssertEqual(try original.scalarInt("SELECT SUM(input) FROM usage_events"), 84)
    }

    private let oldSchema = """
    CREATE TABLE usage_events (
     id INTEGER PRIMARY KEY, tool TEXT NOT NULL, session_id TEXT DEFAULT '',
     project TEXT DEFAULT '', ts INTEGER NOT NULL, model TEXT DEFAULT '',
     input INTEGER DEFAULT 0, output INTEGER DEFAULT 0, cache_read INTEGER DEFAULT 0,
     cache_write INTEGER DEFAULT 0, cost REAL, src_key TEXT NOT NULL, UNIQUE(tool,src_key));
    CREATE TABLE scan_state(tool TEXT PRIMARY KEY, cursor TEXT);
    """

    /// 对齐 test_four_classes_sum_inside_each_row：四种 token 在每行内部互斥相加。
    func testFourClassesSumInsideEachRow() throws {
        let tmp = try TempDir()
        let store = try tmp.store()
        try store.putEvent(tool: "t", srcKey: "a", sessionID: "s",
                           input: 100, output: 20, cacheRead: 30, cacheWrite: 10)
        try store.putEvent(tool: "t", srcKey: "b", sessionID: "s",
                           input: 100, output: 20, cacheRead: 50, cacheWrite: 10)
        XCTAssertEqual(try store.windowUsage(startMs: 0, includeCache: true), 340)
        XCTAssertEqual(try store.quotaUsage(rangeKey: "all", includeCache: true).tokens, 340)
        XCTAssertEqual(try store.stats().total.tokens, 340)
        XCTAssertEqual(try store.models().first?.stats.tokens, 340)
        XCTAssertEqual(try store.sessions().first?.stats.tokens, 340)
        XCTAssertEqual(try store.sessionDetail(tool: "t", sessionID: "s").total.tokens, 340)
        XCTAssertEqual(try store.daily().first?.stats.tokens, 340)
    }

    func testCacheHitRateUsesInputSideOnly() throws {
        var stats = UsageStore.ToolStats()
        stats.input = 100
        stats.output = 900
        stats.cacheRead = 300
        stats.cacheWrite = 100
        XCTAssertEqual(try XCTUnwrap(stats.cacheHitRate), 60, accuracy: 1e-9)
    }

    /// 概览的“输入总量”必须包含三类输入侧 token。完全命中缓存时，
    /// 非缓存 input 可以为 0，但用户实际送入模型的上下文不能显示成 0。
    func testInputSideTokensIncludesCachedInputWhenFreshInputIsZero() {
        var stats = UsageStore.ToolStats()
        stats.input = 0
        stats.output = 50
        stats.cacheRead = 9_000
        stats.cacheWrite = 1_000
        XCTAssertEqual(stats.inputSideTokens, 10_000)
    }

    private func makeOldDatabase(at path: String, fail: Bool = false) throws {
        let conn = try SQLiteConnection(path: path)
        for statement in oldSchema.split(separator: ";") {
            let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { _ = try conn.execute(trimmed) }
        }
        _ = try conn.execute(
            "INSERT INTO usage_events(tool,session_id,ts,model,input,output,cache_read,cost,src_key) VALUES ('opencode','s',1,'m',1000,0,0,2,'s')")
        _ = try conn.execute(
            "INSERT INTO usage_events(tool,session_id,ts,model,input,output,cache_read,cost,src_key) VALUES ('codex','c',1,'gpt-5',1000000,0,800000,1.35,'legacy|x|1')")
        if fail {
            _ = try conn.execute(
                "CREATE TRIGGER reject_upgrade BEFORE UPDATE ON usage_events BEGIN SELECT RAISE(ABORT,'synthetic failure'); END")
        }
        try conn.commit()
    }

    /// 对齐 test_legacy_upgrade_backed_up_and_repeatable。
    func testLegacyUpgradeBackedUpAndRepeatable() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        try makeOldDatabase(at: path)

        let store = try UsageStore(path: path)
        XCTAssertGreaterThan(try store.conn.scalarInt("PRAGMA user_version"), 0)

        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.hasPrefix("usage.db.v0.backup-") }
        XCTAssertEqual(backups.count, 1)
        let backup = try SQLiteConnection(path: tmp.path(backups[0]))
        XCTAssertEqual(try backup.scalarInt("SELECT SUM(input) FROM usage_events"), 1_001_000)

        XCTAssertEqual(try store.stats(rangeKey: "all", tool: "opencode").total.tokens, 1000)
        XCTAssertEqual(try store.stats(rangeKey: "day", tool: "opencode").total.tokens, 0)
        XCTAssertEqual(try store.stats(rangeKey: "day", tool: "opencode").summary.unallocatedTokens, 1000)

        let codex = try XCTUnwrap(store.conn.queryOne(
            "SELECT * FROM usage_events WHERE tool='codex'"))
        XCTAssertEqual(codex.int("input"), 200_000)
        XCTAssertEqual(codex.double("cost"), 1.35, accuracy: 1e-9)
        XCTAssertEqual(codex.string("cost_source"), "legacy_unversioned")
        XCTAssertEqual(codex.string("provider"), "openai")
        XCTAssertNil(codex.stringOrNil("price_version_id"))
        XCTAssertEqual(codex.string("time_quality"), "unallocated")

        // 重复打开不重复迁移/备份
        let again = try UsageStore(path: path)
        XCTAssertEqual(try again.stats().total.tokens, 1_001_000)
        let backups2 = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.hasPrefix("usage.db.v0.backup-") }
        XCTAssertEqual(backups2.count, 1)
    }

    /// 更新版本写入的库：打开时报可识别的错误，且不改动库内容、不生成备份。
    func testNewerSchemaIsRejectedWithTypedErrorAndLeftUntouched() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        let future = Int(UsageStore.schemaVersion) + 1
        _ = try UsageStore(path: path).conn.execute("PRAGMA user_version=\(future)")
        XCTAssertThrowsError(try UsageStore(path: path)) { error in
            XCTAssertEqual(error as? UsageStoreError,
                           .newerSchema(found: future, supported: Int(UsageStore.schemaVersion)))
        }
        XCTAssertEqual(try SQLiteConnection(path: path, readOnly: true).scalarInt("PRAGMA user_version"), Int64(future))
        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.contains(".backup-") }
        XCTAssertEqual(backups, [])
    }

    /// 库文件含项目路径与会话标题：新建与已有的库都只留本人读写。
    func testDatabaseFileIsOwnerOnly() throws {
        let tmp = try TempDir()
        let fresh = tmp.path("nested", "usage.db")
        _ = try UsageStore(path: fresh)
        func mode(_ path: String) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        XCTAssertEqual(try mode(fresh) & 0o077, 0)
        XCTAssertEqual(try mode(tmp.path("nested")) & 0o077, 0, "新建的数据目录也只给本人")

        let existing = tmp.path("old.db")
        _ = try UsageStore(path: existing)
        chmod(existing, 0o644)
        let oldBackup = tmp.path("old.db.v7.backup-1.db")
        FileManager.default.createFile(atPath: oldBackup, contents: Data(), attributes: [.posixPermissions: 0o644])
        let unrelated = tmp.path("notes.txt")
        FileManager.default.createFile(atPath: unrelated, contents: Data(), attributes: [.posixPermissions: 0o644])
        _ = try UsageStore(path: existing)
        XCTAssertEqual(try mode(existing), 0o600)
        XCTAssertEqual(try mode(oldBackup), 0o600, "旧版本留下的迁移备份一并收紧")
        XCTAssertEqual(try mode(unrelated), 0o644, "不动同目录的其他文件")
    }

    /// 对齐 test_current_version_gains_call_index_without_backup。
    func testCurrentVersionGainsCallIndexWithoutBackup() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        _ = try UsageStore(path: path).conn.execute("DROP INDEX idx_activity_call")
        let store = try UsageStore(path: path)
        XCTAssertEqual(try store.conn.scalarInt("PRAGMA user_version"), Int64(UsageStore.schemaVersion))
        let plan = try store.conn.query(
            "EXPLAIN QUERY PLAN SELECT id FROM agent_activity_events "
                + "WHERE agent='codex' AND call_id='c' ORDER BY id DESC LIMIT 1")
            .map { $0.string("detail") }.joined(separator: " ")
        XCTAssertTrue(plan.contains("idx_activity_call"), plan)
        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.contains(".backup-") }
        XCTAssertEqual(backups, [])
    }

    /// 对齐 test_upgrade_keeps_only_newest_migration_backups。
    func testUpgradeKeepsOnlyNewestMigrationBackups() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        try makeOldDatabase(at: path)
        let stale = ["usage.db.v5.backup-3.db", "usage.db.v4.backup-2.db", "usage.db.v3.backup-1.db"]
        for (age, name) in stale.enumerated() {
            FileManager.default.createFile(atPath: tmp.path(name), contents: Data())
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_000_000 - Double(age + 1))],
                ofItemAtPath: tmp.path(name))
        }
        let manual = tmp.path("usage.db.bak-manual")
        FileManager.default.createFile(atPath: manual, contents: Data())
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: manual)

        _ = try UsageStore(path: path)
        let kept = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.hasPrefix("usage.db.v") && $0.contains(".backup-") }
        XCTAssertEqual(kept.count, UsageStore.migrationBackupsKept)
        XCTAssertTrue(kept.contains("usage.db.v5.backup-3.db"))
        XCTAssertTrue(kept.contains { $0.hasPrefix("usage.db.v0.backup-") })
        for name in kept {
            let mode = (try FileManager.default.attributesOfItem(atPath: tmp.path(name))[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual((mode ?? -1) & 0o077, 0, "迁移备份同样只给本人：\(name)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: manual))
    }

    /// v6→v7：删除快照成本舍入噪声行，保留真实快照差量与 native 对账。
    func testV7PrunesSnapshotRoundingNoise() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        do {
            let store = try UsageStore(path: path)
            func put(_ key: String, input: Int64, cost: Double?, costSource: String, ts: Int64,
                     quality: String = "observed") throws {
                _ = try store.putEvent(tool: "opencode", srcKey: key, sessionID: "s", ts: ts,
                                       input: input, cost: cost, timeQuality: quality,
                                       intervalStart: quality == "observed" ? ts - 500 : nil,
                                       costSource: costSource, sourceKind: "aggregate_snapshot",
                                       sourceScope: "fixture.db")
            }
            try put("aggregate|d|0", input: 100, cost: 0.01, costSource: "native", ts: 1_000)
            try put("aggregate|d|1", input: 0, cost: 2e-17, costSource: "native", ts: 2_000)
            try put("aggregate|d|2", input: 0, cost: 2e-19, costSource: "native", ts: 3_000)
            try put("aggregate|d|3", input: 0, cost: 0.5, costSource: "native_adjustment", ts: 4_000,
                    quality: "unallocated")
            _ = try store.putEvent(tool: "claude", srcKey: "c", sessionID: "c", ts: 5_000, cost: 0)
            _ = try store.conn.execute("PRAGMA user_version=6")
            try store.conn.commit()
        }
        let store = try UsageStore(path: path)
        XCTAssertEqual(try store.conn.scalarInt("PRAGMA user_version"), Int64(UsageStore.schemaVersion))
        let kept = try store.conn.query("SELECT src_key FROM usage_events ORDER BY src_key")
            .map { $0.string("src_key") }
        XCTAssertEqual(kept, ["aggregate|d|0", "aggregate|d|3", "c"])
        let history = try XCTUnwrap(store.conn.queryOne(
            "SELECT original_json FROM migration_history WHERE version=7"))
        XCTAssertTrue(history.string("original_json").contains("\"rows\":2"))
        XCTAssertEqual(try store.sessions().first { $0.tool == "opencode" }?.ts, 1_000)
        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.hasPrefix("usage.db.v6.backup-") }
        XCTAssertEqual(backups.count, 1)
    }

    /// v7→v8：把同一自然周在不同时区生成的重复周报合并为规范键 `week:yyyy-MM-dd`，保留最新快照。
    func testV8DeduplicatesTimezoneWeeklyReports() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        do {
            let store = try UsageStore(path: path)
            func insertLegacy(id: String, generatedAt: Int64, startMs: Int64, endMs: Int64,
                              tz: String, tokens: Int64) throws {
                var totals = UsageTotals()
                totals.input = tokens
                let report = WeeklyReport(
                    id: id, generatedAt: generatedAt,
                    query: UsageQuery(start: startMs, end: endMs, timeZoneID: tz),
                    totals: totals, previous: UsageTotals(), projects: [],
                    models: [], costSources: [], budgets: [], health: [], activityCount: 0)
                let payload = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
                _ = try store.conn.execute("INSERT INTO weekly_reports VALUES (?,?,?)",
                                           [id, generatedAt, payload])
            }
            // 2026-11-09 ~ 2026-11-15 在 4 个时区的重复周报
            try insertLegacy(id: "Asia/Shanghai:1794153600000", generatedAt: 1000,
                             startMs: 1_794_153_600_000, endMs: 1_794_758_400_000,
                             tz: "Asia/Shanghai", tokens: 100)
            try insertLegacy(id: "Asia/Taipei:1794153600000", generatedAt: 2000,
                             startMs: 1_794_153_600_000, endMs: 1_794_758_400_000,
                             tz: "Asia/Taipei", tokens: 200)
            try insertLegacy(id: "America/Los_Angeles:1794211200000", generatedAt: 3000,
                             startMs: 1_794_211_200_000, endMs: 1_794_816_000_000,
                             tz: "America/Los_Angeles", tokens: 300)
            try insertLegacy(id: "Asia/Ho_Chi_Minh:1794157200000", generatedAt: 4000,
                             startMs: 1_794_157_200_000, endMs: 1_794_762_000_000,
                             tz: "Asia/Ho_Chi_Minh", tokens: 400)
            // 上一周（2026-11-02 ~ 2026-11-08）
            try insertLegacy(id: "Asia/Shanghai:1793548800000", generatedAt: 500,
                             startMs: 1_793_548_800_000, endMs: 1_794_153_600_000,
                             tz: "Asia/Shanghai", tokens: 50)
            _ = try store.conn.execute("PRAGMA user_version=7")
            try store.conn.commit()
        }
        let store = try UsageStore(path: path)
        XCTAssertEqual(try store.conn.scalarInt("PRAGMA user_version"), Int64(UsageStore.schemaVersion))
        let reports = try store.weeklyReports()
        XCTAssertEqual(reports.map(\.id), ["week:2026-11-09", "week:2026-11-02"])
        XCTAssertEqual(reports[0].totals.tokens, 400)
        XCTAssertEqual(reports[1].totals.tokens, 50)
        let history = try XCTUnwrap(store.conn.queryOne(
            "SELECT original_json FROM migration_history WHERE version=8"))
        XCTAssertTrue(history.string("original_json").contains("\"removed\":3"))
        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.hasPrefix("usage.db.v7.backup-") }
        XCTAssertEqual(backups.count, 1)
    }

    func testV8ToV9AddsTimingColumnsAndPreservesWeeklyReports() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        // 手动构造不含 v9 计时列的 v8 数据库以及旧版周报 JSON
        do {
            let conn = try SQLiteConnection(path: path)
            _ = try conn.execute("""
                CREATE TABLE usage_events (
                    id INTEGER PRIMARY KEY, tool TEXT NOT NULL, session_id TEXT NOT NULL DEFAULT '',
                    project TEXT NOT NULL DEFAULT '', ts INTEGER NOT NULL, model TEXT NOT NULL DEFAULT '',
                    input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0,
                    cache_read INTEGER NOT NULL DEFAULT 0, cache_write INTEGER NOT NULL DEFAULT 0,
                    cost REAL, src_key TEXT NOT NULL,
                    provider TEXT NOT NULL DEFAULT '', price_version_id TEXT,
                    time_quality TEXT NOT NULL DEFAULT 'exact', interval_start INTEGER,
                    cost_source TEXT NOT NULL DEFAULT 'estimate',
                    source_kind TEXT NOT NULL DEFAULT '', source_scope TEXT NOT NULL DEFAULT '',
                    UNIQUE(tool, src_key)
                )
                """)
            for stmt in UsageStore.insightsSchema.split(separator: ";") {
                let s = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { _ = try conn.execute(s) }
            }
            _ = try conn.execute(
                "INSERT INTO usage_events(tool,session_id,ts,model,input,output,src_key) VALUES ('claude','s1',1796230800000,'claude-opus-5-5',1000,200,'k1')")
            let legacyReportJSON = """
                {"id":"week:2026-11-09","generatedAt":1000,"ruleVersion":1,"query":{"start":1794153600000,"end":1794758400000,"timeZoneID":"Asia/Shanghai"},"totals":{"input":100,"output":50,"cacheRead":0,"cacheWrite":0,"records":1,"sessions":1,"unpriced":0,"estimatedTokens":0,"cost":0.1,"unallocatedTokens":0,"unallocatedCost":0},"previous":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"records":0,"sessions":0,"unpriced":0,"estimatedTokens":0,"cost":0,"unallocatedTokens":0,"unallocatedCost":0},"projects":[],"models":[],"costSources":[],"budgets":[],"health":[],"activityCount":0}
                """
            _ = try conn.execute("INSERT INTO weekly_reports VALUES ('week:2026-11-09', 1000, ?)", [legacyReportJSON])
            _ = try conn.execute("PRAGMA user_version=8")
            try conn.commit()
        }

        let store = try UsageStore(path: path)
        XCTAssertEqual(try store.conn.scalarInt("PRAGMA user_version"), Int64(UsageStore.schemaVersion))
        let cols = Set(try store.conn.query("PRAGMA table_info(usage_events)").map { $0.string("name") })
        XCTAssertTrue(cols.contains("duration_ms"))
        XCTAssertTrue(cols.contains("ttft_ms"))
        XCTAssertTrue(cols.contains("timing_quality"))

        let reports = try store.weeklyReports()
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports[0].totals.tokens, 150)
        XCTAssertNil(reports[0].totals.outputTokensPerSecond)

        // 写入带计时事件，验证加权输出速度与首帧延迟聚合
        try store.putEvent(tool: "claude", srcKey: "k2", sessionID: "s1", ts: 1_796_230_805_000,
                           model: "claude-opus-5-5", input: 500, output: 300,
                           durationMs: 3_000, ttftMs: 1_500, timingQuality: "derived")
        try store.putEvent(tool: "claude", srcKey: "k3", sessionID: "s1", ts: 1_796_230_815_000,
                           model: "claude-opus-5-5", input: 500, output: 100,
                           durationMs: 1_000, ttftMs: 500, timingQuality: "derived")
        let stats = try store.stats().total
        // (300 + 100) / (3s + 1s) = 100 tok/s，k1 无计时不进入分母
        XCTAssertEqual(try XCTUnwrap(stats.outputTokensPerSecond), 100.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(stats.averageTtftMs), 1000.0, accuracy: 1e-6)
        XCTAssertEqual(stats.timedEvents, 2)
        XCTAssertEqual(stats.ttftEvents, 2)
        XCTAssertEqual(stats.events, 3)

        let totals = try store.usageTotals(UsageQuery())
        XCTAssertEqual(try XCTUnwrap(totals.outputTokensPerSecond), 100.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(totals.averageTtftMs), 1000.0, accuracy: 1e-6)

        let backups = try FileManager.default.contentsOfDirectory(atPath: tmp.url.path)
            .filter { $0.hasPrefix("usage.db.v8.backup-") }
        XCTAssertEqual(backups.count, 1)
    }

    /// 对齐 test_failed_upgrade_rolls_back_schema_and_values。
    func testFailedUpgradeRollsBack() throws {
        let tmp = try TempDir()
        let path = tmp.path("usage.db")
        try makeOldDatabase(at: path, fail: true)
        XCTAssertThrowsError(try UsageStore(path: path))
        let conn = try SQLiteConnection(path: path)
        XCTAssertEqual(try conn.scalarInt("PRAGMA user_version"), 0)
    }
}
