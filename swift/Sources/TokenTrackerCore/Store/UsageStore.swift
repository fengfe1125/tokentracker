//
//  UsageStore.swift
//  TokenTrackerCore
//
//  移植自 tokentracker/db.py：SQLite 汇总库、事务式 schema 升级、
//  显式时间质量。token 四列互斥：非缓存输入 / 输出 / 缓存读 / 缓存写。
//  未知历史留在总量里；观察区间不强行归入其跨越的日期/小时。
//
//  时钟可注入（nowMs），差分测试与单测用固定时钟对齐 Python 侧
//  冻结 db.time.time 的行为。
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

public final class UsageStore {
    public static let schemaVersion: Int32 = Int32(TokenTrackerCore.schemaVersion)
    public static let migrationBackupsKept = 2
    /// Completion lookups otherwise scan an agent's whole history (or the whole
    /// table) for every tool result during a backfill.
    static let activityCallIndex =
        "CREATE INDEX IF NOT EXISTS idx_activity_call ON agent_activity_events(agent, call_id)"
    public static let tokenColumns = ["input", "output", "cache_read", "cache_write"]
    public static let tokensExpr = "(input+output+cache_read+cache_write)"

    static let schema = """
    CREATE TABLE IF NOT EXISTS usage_events (
        id INTEGER PRIMARY KEY, tool TEXT NOT NULL, session_id TEXT NOT NULL DEFAULT '',
        project TEXT NOT NULL DEFAULT '', ts INTEGER NOT NULL, model TEXT NOT NULL DEFAULT '',
        input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0,
        cache_read INTEGER NOT NULL DEFAULT 0, cache_write INTEGER NOT NULL DEFAULT 0,
        cost REAL, src_key TEXT NOT NULL,
        provider TEXT NOT NULL DEFAULT '', price_version_id TEXT,
        time_quality TEXT NOT NULL DEFAULT 'exact', interval_start INTEGER,
        cost_source TEXT NOT NULL DEFAULT 'estimate',
        source_kind TEXT NOT NULL DEFAULT '', source_scope TEXT NOT NULL DEFAULT '',
        duration_ms INTEGER, ttft_ms INTEGER, timing_quality TEXT NOT NULL DEFAULT '',
        UNIQUE(tool, src_key)
    );
    CREATE INDEX IF NOT EXISTS idx_events_tool_ts ON usage_events(tool, ts);
    CREATE INDEX IF NOT EXISTS idx_events_ts ON usage_events(ts);
    CREATE TABLE IF NOT EXISTS scan_state (tool TEXT PRIMARY KEY, cursor TEXT);
    CREATE TABLE IF NOT EXISTS aggregate_snapshots (
        tool TEXT NOT NULL, source_scope TEXT NOT NULL, identity TEXT NOT NULL,
        values_json TEXT NOT NULL, observed_at INTEGER NOT NULL, revision INTEGER NOT NULL,
        PRIMARY KEY(tool, source_scope, identity)
    );
    CREATE TABLE IF NOT EXISTS migration_history (
        version INTEGER NOT NULL, migrated_at INTEGER NOT NULL, event_id INTEGER,
        original_json TEXT NOT NULL, note TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS codex_replay_duplicates (
        src_key TEXT PRIMARY KEY, retained_key TEXT NOT NULL, ts INTEGER NOT NULL,
        session_id TEXT NOT NULL, source_scope TEXT NOT NULL, model TEXT NOT NULL,
        input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL, cache_write INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS session_meta (
        tool TEXT NOT NULL, session_id TEXT NOT NULL, title TEXT NOT NULL,
        updated_at INTEGER NOT NULL, PRIMARY KEY(tool, session_id)
    );
    CREATE TABLE IF NOT EXISTS agent_activity_events (
        id INTEGER PRIMARY KEY, agent TEXT NOT NULL,
        session_id TEXT NOT NULL DEFAULT '', turn_id TEXT NOT NULL DEFAULT '',
        raw_name TEXT NOT NULL, canonical_name TEXT NOT NULL,
        event_kind TEXT NOT NULL DEFAULT 'tool',
        event_layer TEXT NOT NULL DEFAULT 'execution',
        namespace TEXT NOT NULL DEFAULT '', call_id TEXT NOT NULL DEFAULT '',
        parent_call_id TEXT NOT NULL DEFAULT '', started_at INTEGER, ended_at INTEGER,
        duration_ms INTEGER, status TEXT NOT NULL DEFAULT 'unknown',
        source_kind TEXT NOT NULL DEFAULT '', confidence TEXT NOT NULL DEFAULT 'exact',
        skill_name TEXT NOT NULL DEFAULT '', skill_confidence TEXT NOT NULL DEFAULT '',
        src_key TEXT NOT NULL, UNIQUE(agent, src_key)
    );
    CREATE INDEX IF NOT EXISTS idx_activity_agent_time ON agent_activity_events(agent, started_at);
    CREATE INDEX IF NOT EXISTS idx_activity_session ON agent_activity_events(agent, session_id, started_at);
    CREATE INDEX IF NOT EXISTS idx_activity_tool ON agent_activity_events(canonical_name, started_at);
    CREATE INDEX IF NOT EXISTS idx_activity_skill ON agent_activity_events(skill_name, started_at);
    CREATE INDEX IF NOT EXISTS idx_activity_call ON agent_activity_events(agent, call_id);
    """

    public let conn: SQLiteConnection
    public let path: String
    /// 测试缝：putEvent 写入前调用（可抛错模拟写入失败，验证回滚路径）。
    public var putEventHook: ((_ tool: String, _ sourceKind: String) throws -> Void)?
    /// 注入时钟（毫秒）。测试冻结；生产为系统时间。
    public var nowMs: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// 迁移重定价用的价格表（App 层注入真实价格表；默认内置）。
    public var priceTableForMigration: PriceTable = .default

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
            if !FileManager.default.fileExists(atPath: dir) {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
        }
        conn = try SQLiteConnection(path: path)
        // 库里有项目路径与来源提供的会话标题，只允许本人读写。
        // SQLite 的日志文件沿用库文件权限。
        // 首次收紧（旧版本建的 0644 库）时，一并收紧同目录的迁移备份。
        if path != ":memory:", Self.restrictToOwner(path) { restrictMigrationBackups() }
        let version = Int32(try conn.scalarInt("PRAGMA user_version"))
        let missingIndex = try version == UsageStore.schemaVersion && conn.queryOne(
            "SELECT 1 FROM sqlite_master WHERE type='index' AND name='idx_activity_call'") == nil
        if version != UsageStore.schemaVersion || missingIndex {
            if path == ":memory:" {
                try upgrade()
            } else {
                let lockPath = path + ".migrate.lock"
                let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
                if fd >= 0 {
                    flock(fd, LOCK_EX)
                    defer { flock(fd, LOCK_UN); close(fd) }
                    try upgrade()
                } else {
                    try upgrade()
                }
            }
        }
    }

    deinit { try? conn.commit() }

    // ------------------------------------------------------------ 迁移 ----

    private func upgrade() throws {
        // Re-read under the migration lock: another process may have finished
        // the upgrade while this one waited.
        let version = Int32(try conn.scalarInt("PRAGMA user_version"))
        if version > UsageStore.schemaVersion {
            throw UsageStoreError.newerSchema(found: Int(version), supported: Int(UsageStore.schemaVersion))
        }
        if version == UsageStore.schemaVersion {
            // Same-version indexes stay readable by older builds, so they need
            // no version bump or backup.
            _ = try conn.execute(UsageStore.activityCallIndex)
            return
        }
        let legacy = try conn.queryOne(
            "SELECT 1 FROM sqlite_master WHERE name='usage_events'") != nil
        if legacy {
            // Wall-clock nanoseconds, matching Python's time.time_ns().
            let stamp = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
            let backupPath = "\(path).v\(version).backup-\(stamp).db"
            let backup = try SQLiteConnection(path: backupPath)
            Self.restrictToOwner(backupPath)
            try conn.backup(to: backup)
        }
        if version < 3 { try validateResidualActivityTable() }
        try conn.beginImmediate()
        do {
            if legacy && version < 1 {
                let columns: [(String, String)] = [
                    ("time_quality", "TEXT NOT NULL DEFAULT 'exact'"),
                    ("interval_start", "INTEGER"),
                    ("cost_source", "TEXT NOT NULL DEFAULT 'estimate'"),
                    ("source_kind", "TEXT NOT NULL DEFAULT ''"),
                    ("source_scope", "TEXT NOT NULL DEFAULT ''"),
                ]
                for (column, declaration) in columns {
                    _ = try conn.execute("ALTER TABLE usage_events ADD COLUMN \(column) \(declaration)")
                }
            }
            for statement in (UsageStore.schema + UsageStore.insightsSchema).split(separator: ";") {
                let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { _ = try conn.execute(trimmed) }
            }
            if version < 4 {
                let columns = Set(try conn.query("PRAGMA table_info(agent_activity_events)")
                    .map { $0.string("name") })
                if !columns.contains("event_kind") {
                    _ = try conn.execute(
                        "ALTER TABLE agent_activity_events ADD COLUMN event_kind TEXT NOT NULL DEFAULT 'tool'")
                }
                if !columns.contains("event_layer") {
                    _ = try conn.execute(
                        "ALTER TABLE agent_activity_events ADD COLUMN event_layer TEXT NOT NULL DEFAULT 'execution'")
                }
                _ = try conn.execute("""
                    UPDATE agent_activity_events
                    SET event_kind=CASE WHEN lower(raw_name) IN ('skill','skill_view')
                                        OR (skill_confidence='exact' AND skill_name!='')
                                        THEN 'skill' ELSE 'tool' END,
                        event_layer=CASE WHEN agent='codex'
                                          AND source_kind IN ('codex_rollout','codex_exec_payload')
                                          THEN 'request_fallback' ELSE 'execution' END
                    """)
            }
            // v3 tables do not have event_kind until the ALTER block above;
            // create the new index only after both columns exist.
            _ = try conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_activity_kind_time "
                    + "ON agent_activity_events(event_kind, started_at)")
            let eventColumns = Set(try conn.query("PRAGMA table_info(usage_events)")
                .map { $0.string("name") })
            if !eventColumns.contains("provider") {
                _ = try conn.execute("ALTER TABLE usage_events ADD COLUMN provider TEXT NOT NULL DEFAULT ''")
            }
            if !eventColumns.contains("price_version_id") {
                _ = try conn.execute("ALTER TABLE usage_events ADD COLUMN price_version_id TEXT")
            }
            if !eventColumns.contains("duration_ms") {
                _ = try conn.execute("ALTER TABLE usage_events ADD COLUMN duration_ms INTEGER")
            }
            if !eventColumns.contains("ttft_ms") {
                _ = try conn.execute("ALTER TABLE usage_events ADD COLUMN ttft_ms INTEGER")
            }
            if !eventColumns.contains("timing_quality") {
                _ = try conn.execute("ALTER TABLE usage_events ADD COLUMN timing_quality TEXT NOT NULL DEFAULT ''")
            }
            if legacy && version < 10 {
                // These scanners previously used the first message as the title.
                _ = try conn.execute("""
                    DELETE FROM session_meta
                    WHERE tool IN ('claude','codex','pi','kimi','antigravity')
                    """)
            }
            if legacy && version < 6 {
                _ = try conn.execute("UPDATE usage_events SET provider='anthropic' WHERE tool='claude' AND provider=''")
                _ = try conn.execute("UPDATE usage_events SET provider='openai' WHERE tool='codex' AND provider=''")
                _ = try conn.execute("UPDATE usage_events SET provider='moonshot' WHERE tool='kimi' AND provider=''")
                _ = try conn.execute("UPDATE usage_events SET provider='deepseek' WHERE tool='dsh' AND provider='' AND lower(model) LIKE 'deepseek-%'")
            }
            if legacy && version < 7 {
                try pruneSnapshotRoundingNoise()
            }
            if legacy && version < 8 {
                try deduplicateWeeklyReports()
            }
            if legacy && version < 1 {
                for row in try conn.query(
                    "SELECT * FROM usage_events WHERE tool IN ('codex','opencode','hermes')") {
                    let original = row.values.compactMapValues { $0 }
                    let originalJSON = (try? String(data: JSONSerialization.data(
                        withJSONObject: original), encoding: .utf8)) ?? "{}"
                    _ = try conn.execute("INSERT INTO migration_history VALUES (?,?,?,?,?)", [
                        Int64(UsageStore.schemaVersion), nowMs(), row.intOrNil("id") as Any,
                        originalJSON,
                        "Preserved original counters and cost as an unversioned historical estimate.",
                    ])
                    if row.string("tool") == "codex" {
                        let inp = max(0, row.int("input") - row.int("cache_read") - row.int("cache_write"))
                        let quality = row.string("src_key").hasPrefix("legacy|") ? "unallocated" : "exact"
                        _ = try conn.execute(
                            "UPDATE usage_events SET input=?,cost_source='legacy_unversioned',time_quality=? WHERE id=?",
                            [inp, quality, row.int("id")])
                    } else {
                        _ = try conn.execute(
                            "UPDATE usage_events SET time_quality='unallocated',cost_source='legacy_unversioned' WHERE id=?",
                            [row.int("id")])
                    }
                }
            }
            if legacy && version < 11 {
                try reconcileCodexHistory()
            }
            _ = try conn.execute("PRAGMA user_version=\(UsageStore.schemaVersion)")
            try conn.commit()
        } catch {
            try conn.rollback()
            throw error
        }
        if legacy { pruneMigrationBackups() }
    }

    /// v7：v6 及以前，快照 native_cost 经 JSON 往返后差几个 ulp，每次扫描都会写一条
    /// 0 token、|cost|≤1e-9 的事件，把会话最后时间刷成扫描时刻。这类行不含用量，
    /// 按工具留一条汇总到 migration_history 后删除；native_adjustment 等真实对账不受影响。
    private func pruneSnapshotRoundingNoise() throws {
        let noise = """
            source_kind='aggregate_snapshot' AND input=0 AND output=0 AND cache_read=0
            AND cache_write=0 AND cost IS NOT NULL AND abs(cost)<=1e-9
            """
        for row in try conn.query(
            "SELECT tool,COUNT(*) AS n,SUM(cost) AS cost FROM usage_events WHERE \(noise) GROUP BY tool") {
            let summary: [String: Any] = ["tool": row.string("tool"), "rows": row.int("n"),
                                          "cost": row.double("cost")]
            _ = try conn.execute("INSERT INTO migration_history VALUES (?,?,?,?,?)", [
                Int64(7), nowMs(), nil,
                String(data: try JSONSerialization.data(withJSONObject: summary), encoding: .utf8) ?? "{}",
                "Removed zero-token snapshot events caused by native cost rounding noise.",
            ])
        }
        _ = try conn.execute("DELETE FROM usage_events WHERE \(noise)")
    }

    /// v8：v7 及以前，周报主键包含时区名（`<TimeZone>:<startMs>`），系统时区切换会导致
    /// 同一个自然周（周一至周日）写入多份重复快照。升级时按规范自然周键 `week:yyyy-MM-dd`
    /// 去重并统一主键（保留最新生成的一份），汇总记录写入 `migration_history`。
    private func deduplicateWeeklyReports() throws {
        guard try conn.queryOne(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='weekly_reports'") != nil
        else { return }
        let rows = try conn.query(
            "SELECT id, generated_at, payload FROM weekly_reports ORDER BY generated_at DESC, id DESC")
        guard !rows.isEmpty else { return }

        struct Entry {
            var id: String
            var generatedAt: Int64
            var payload: String
            var tokens: Int64
        }
        var kept: [String: Entry] = [:]
        var unparseable: [(id: String, generatedAt: Int64, payload: String)] = []
        var changed = false

        for row in rows {
            let oldID = row.string("id")
            let generatedAt = row.int("generated_at")
            let payload = row.string("payload")
            guard var report = try? JSONDecoder().decode(WeeklyReport.self, from: Data(payload.utf8)) else {
                unparseable.append((oldID, generatedAt, payload))
                continue
            }
            let canonical = report.canonicalWeekID
            if oldID != canonical || report.id != canonical { changed = true }
            report.id = canonical
            let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
            let candidate = Entry(id: canonical, generatedAt: generatedAt, payload: encoded,
                                  tokens: report.totals.tokens)
            if let existing = kept[canonical] {
                changed = true
                if candidate.generatedAt > existing.generatedAt
                    || (candidate.generatedAt == existing.generatedAt && candidate.tokens > existing.tokens) {
                    kept[canonical] = candidate
                }
            } else {
                kept[canonical] = candidate
            }
        }
        guard changed else { return }

        let beforeCount = rows.count
        let afterCount = kept.count + unparseable.count
        let removed = max(0, beforeCount - afterCount)
        let summary: [String: Any] = ["before": beforeCount, "after": afterCount, "removed": removed]
        _ = try conn.execute("INSERT INTO migration_history VALUES (?,?,?,?,?)", [
            Int64(8), nowMs(), nil,
            String(data: try JSONSerialization.data(withJSONObject: summary), encoding: .utf8) ?? "{}",
            "Consolidated duplicate weekly reports across timezones into canonical calendar week IDs.",
        ])
        _ = try conn.execute("DELETE FROM weekly_reports")
        for entry in kept.values {
            _ = try conn.execute("INSERT INTO weekly_reports VALUES (?,?,?)",
                                 [entry.id, entry.generatedAt, entry.payload])
        }
        for raw in unparseable {
            _ = try conn.execute("INSERT OR IGNORE INTO weekly_reports VALUES (?,?,?)",
                                 [raw.id, raw.generatedAt, raw.payload])
        }
    }

    /// Keep only the newest automatic backups once an upgrade has committed.
    /// Manually named copies never match the pattern and are left alone.
    /// 去掉组/其他用户的读写位；只处理本人拥有的普通文件，失败不影响使用。
    /// 返回是否实际收紧了权限。
    @discardableResult
    static func restrictToOwner(_ file: String) -> Bool {
        var info = stat()
        guard lstat(file, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 != 0 else { return false }
        return chmod(file, info.st_mode & 0o700) == 0
    }

    private func migrationBackups() -> [String] {
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent().path
        let name = NSRegularExpression.escapedPattern(for: url.lastPathComponent)
        guard let pattern = try? NSRegularExpression(pattern: "^\(name)\\.v\\d+\\.backup-\\d+\\.db$"),
              let files = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return files.filter {
            pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
        }.map { (directory as NSString).appendingPathComponent($0) }
    }

    private func restrictMigrationBackups() {
        migrationBackups().forEach { Self.restrictToOwner($0) }
    }

    private func pruneMigrationBackups() {
        let backups = migrationBackups()
        func modified(_ file: String) -> Date {
            ((try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date) ?? .distantPast
        }
        let sorted = backups.sorted(by: { modified($0) > modified($1) })
        for old in sorted.dropFirst(UsageStore.migrationBackupsKept) {
            try? FileManager.default.removeItem(atPath: old)
        }
        sorted.prefix(UsageStore.migrationBackupsKept).forEach { Self.restrictToOwner($0) }
    }

    /// Some rollback builds reset user_version to 2 while leaving the complete
    /// v3 activity table behind. Preserve that table, but never guess how to
    /// migrate a malformed residual schema.
    private func validateResidualActivityTable() throws {
        guard try conn.queryOne(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='agent_activity_events'") != nil
        else { return }
        let expected: Set<String> = [
            "id", "agent", "session_id", "turn_id", "raw_name", "canonical_name",
            "namespace", "call_id", "parent_call_id", "started_at", "ended_at",
            "duration_ms", "status", "source_kind", "confidence", "skill_name",
            "skill_confidence", "src_key",
        ]
        let expectedV4 = expected.union(["event_kind", "event_layer"])
        let columns = Set(try conn.query("PRAGMA table_info(agent_activity_events)")
            .map { $0.string("name") })
        guard columns == expected || columns == expectedV4 else {
            throw SQLiteError(message: "Existing agent_activity_events schema is incompatible")
        }
        var hasIdentityConstraint = false
        for index in try conn.query("PRAGMA index_list(agent_activity_events)")
            where index.int("unique") == 1 {
            let escaped = index.string("name").replacingOccurrences(of: "\"", with: "\"\"")
            let names = try conn.query("PRAGMA index_info(\"\(escaped)\")")
                .sorted { $0.int("seqno") < $1.int("seqno") }
                .map { $0.string("name") }
            if names == ["agent", "src_key"] {
                hasIdentityConstraint = true
                break
            }
        }
        guard hasIdentityConstraint else {
            throw SQLiteError(message: "Existing agent_activity_events lacks UNIQUE(agent,src_key)")
        }
    }

    // ------------------------------------------------------------ 写入 ----

    /// INSERT OR IGNORE（replace=true 时 OR REPLACE）。返回实际写入行数。
    @discardableResult
    public func putEvent(tool: String, srcKey: String, sessionID: String = "",
                         project: String = "", ts input0: Int64 = 0, model: String = "",
                         input: Int64 = 0, output: Int64 = 0,
                         cacheRead: Int64 = 0, cacheWrite: Int64 = 0,
                         cost: Double? = nil, replace: Bool = false,
                         timeQuality: String = "exact", intervalStart: Int64? = nil,
                         costSource: String = "estimate", sourceKind: String = "",
                         sourceScope: String = "", provider inputProvider: String = "",
                         priceVersionID: String? = nil,
                         durationMs: Int64? = nil, ttftMs: Int64? = nil,
                         timingQuality: String = "") throws -> Int {
        var quality = timeQuality
        var ts = input0
        if let putEventHook { try putEventHook(tool, sourceKind) }
        guard ["exact", "observed", "unallocated"].contains(quality) else {
            throw SQLiteError(message: "Unknown time quality: \(quality)")
        }
        if quality == "observed" && (intervalStart == nil || intervalStart! > ts) {
            quality = "unallocated"
        }
        if ts <= 0 { ts = nowMs() }
        var provider = PriceTable.normalizeProvider(inputProvider)
        if provider.isEmpty {
            provider = ["claude": "anthropic", "codex": "openai", "kimi": "moonshot"][tool] ?? ""
            if tool == "dsh" && model.lowercased().hasPrefix("deepseek-") { provider = "deepseek" }
            if tool == "antigravity" { provider = AntigravityScanner.inferredProvider(for: model) }
        }
        let timing = UsageTiming.sanitize(durationMs: durationMs, ttftMs: ttftMs,
                                          outputTokens: output, quality: timingQuality)
        let verb = replace ? "INSERT OR REPLACE" : "INSERT OR IGNORE"
        let changed = try conn.execute(
            "\(verb) INTO usage_events (tool,src_key,session_id,project,ts,model,input,output,cache_read,cache_write,cost,"
                + "time_quality,interval_start,cost_source,source_kind,source_scope,provider,price_version_id,"
                + "duration_ms,ttft_ms,timing_quality) "
                + "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            [tool, srcKey, sessionID, project, ts, model, input, output, cacheRead, cacheWrite,
             cost as Any, quality, intervalStart as Any, costSource, sourceKind, sourceScope,
             provider, priceVersionID as Any,
             timing.durationMs as Any, timing.ttftMs as Any, timing.quality])
        if !replace && changed == 0 && (timing.durationMs != nil || timing.ttftMs != nil) {
            try updateEventTiming(tool: tool, srcKey: srcKey, outputTokens: output,
                                  durationMs: timing.durationMs, ttftMs: timing.ttftMs,
                                  timingQuality: timing.quality)
        }
        if ["codex", "pi", "dsh", "kimi", "antigravity"].contains(tool), project.hasPrefix("/"), !srcKey.hasPrefix("cli|") {
            try recordProjectPath(tool: tool, srcKey: srcKey, path: project)
        }
        return changed
    }

    /// 仅补充或升级既有事件的计时信息（不改变 Token/成本与 added/updated 计数）。
    /// 不以 derived 覆盖已有的 exact；允许同质量下更新更大的 duration_ms（如流式多块追加）。
    public func updateEventTiming(tool: String, srcKey: String, outputTokens: Int64,
                                  durationMs: Int64?, ttftMs: Int64?,
                                  timingQuality: String) throws {
        let timing = UsageTiming.sanitize(durationMs: durationMs, ttftMs: ttftMs,
                                          outputTokens: outputTokens, quality: timingQuality)
        guard timing.durationMs != nil || timing.ttftMs != nil else { return }
        _ = try conn.execute("""
            UPDATE usage_events
            SET duration_ms=CASE
                    WHEN ? IS NOT NULL AND (duration_ms IS NULL OR timing_quality!='exact' OR ?='exact') THEN ?
                    ELSE duration_ms END,
                ttft_ms=CASE
                    WHEN ? IS NOT NULL AND (ttft_ms IS NULL OR timing_quality!='exact' OR ?='exact') THEN ?
                    ELSE ttft_ms END,
                timing_quality=CASE
                    WHEN timing_quality='exact' THEN 'exact'
                    WHEN ?!='' THEN ?
                    ELSE timing_quality END
            WHERE tool=? AND src_key=?
            """, [timing.durationMs as Any, timing.quality, timing.durationMs as Any,
                  timing.ttftMs as Any, timing.quality, timing.ttftMs as Any,
                  timing.quality, timing.quality,
                  tool, srcKey])
    }

    @discardableResult
    public func putActivityEvent(_ event: ActivityEvent) throws -> (added: Int, updated: Int) {
        guard ["success", "error", "denied", "unknown"].contains(event.status),
              ["exact", "derived"].contains(event.confidence),
              event.skillConfidence.isEmpty || ["exact", "derived"].contains(event.skillConfidence),
              ["tool", "skill", "agent"].contains(event.eventKind.rawValue),
              ["execution", "request_fallback", "lifecycle"].contains(event.eventLayer.rawValue),
              !event.agent.isEmpty, !event.srcKey.isEmpty, !event.rawName.isEmpty else {
            throw SQLiteError(message: "Invalid activity event")
        }
        let before = try conn.queryOne(
            "SELECT status,ended_at,duration_ms,event_kind,event_layer,confidence,source_kind FROM agent_activity_events WHERE agent=? AND src_key=?",
            [event.agent, event.srcKey])
        _ = try conn.execute("""
            INSERT INTO agent_activity_events (
              agent,session_id,turn_id,raw_name,canonical_name,event_kind,event_layer,namespace,call_id,parent_call_id,
              started_at,ended_at,duration_ms,status,source_kind,confidence,
              skill_name,skill_confidence,src_key
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(agent,src_key) DO UPDATE SET
              session_id=CASE WHEN excluded.session_id!='' THEN excluded.session_id ELSE session_id END,
              turn_id=CASE WHEN excluded.turn_id!='' THEN excluded.turn_id ELSE turn_id END,
              event_kind=excluded.event_kind,
              event_layer=CASE WHEN excluded.event_layer!='request_fallback' THEN excluded.event_layer ELSE event_layer END,
              ended_at=COALESCE(excluded.ended_at,ended_at),
              duration_ms=COALESCE(excluded.duration_ms,duration_ms),
              status=CASE WHEN excluded.status!='unknown' THEN excluded.status ELSE status END,
              source_kind=CASE WHEN excluded.confidence='exact' AND excluded.source_kind!='' THEN excluded.source_kind ELSE source_kind END,
              confidence=CASE WHEN excluded.confidence='exact' THEN 'exact' ELSE confidence END,
              skill_name=CASE WHEN excluded.skill_name!='' THEN excluded.skill_name ELSE skill_name END,
              skill_confidence=CASE WHEN excluded.skill_confidence!='' THEN excluded.skill_confidence ELSE skill_confidence END
            """, [event.agent, event.sessionID, event.turnID, event.rawName, event.canonicalName,
                   event.eventKind.rawValue, event.eventLayer.rawValue, event.namespace, event.callID,
                   event.parentCallID, event.startedAt as Any,
                   event.endedAt as Any, event.durationMs as Any, event.status, event.sourceKind,
                   event.confidence, event.skillName, event.skillConfidence, event.srcKey])
        let after = try conn.queryOne(
            "SELECT status,ended_at,duration_ms,event_kind,event_layer,confidence,source_kind FROM agent_activity_events WHERE agent=? AND src_key=?",
            [event.agent, event.srcKey])
        let changed = before != nil && (before?.string("status") != after?.string("status")
            || before?.intOrNil("ended_at") != after?.intOrNil("ended_at")
            || before?.intOrNil("duration_ms") != after?.intOrNil("duration_ms")
            || before?.string("event_kind") != after?.string("event_kind")
            || before?.string("event_layer") != after?.string("event_layer")
            || before?.string("confidence") != after?.string("confidence")
            || before?.string("source_kind") != after?.string("source_kind"))
        return (before == nil ? 1 : 0, changed ? 1 : 0)
    }

    /// Activity metadata is rebuildable; token history remains untouched.
    @discardableResult
    public func clearActivityEvents(agent: String) throws -> Int {
        guard !agent.isEmpty else { return 0 }
        return try conn.execute("DELETE FROM agent_activity_events WHERE agent=?", [agent])
    }

    @discardableResult
    public func completeActivity(agent: String, sessionID: String, callID: String, status: String = "success",
                                 endedAt: Int64? = nil, durationMs inputDuration: Int64? = nil) throws -> Int {
        guard !callID.isEmpty, ["success", "error", "denied", "unknown"].contains(status),
              let row = try conn.queryOne(
                "SELECT id,started_at,status,ended_at,duration_ms FROM agent_activity_events "
                    + "WHERE agent=? AND session_id=? AND call_id=? ORDER BY id DESC LIMIT 1", [agent, sessionID, callID]) else { return 0 }
        return try applyActivityCompletion(row: row, status: status, endedAt: endedAt, inputDuration: inputDuration)
    }

    @discardableResult
    public func completeActivityBySrcKey(agent: String, srcKey: String, status: String = "success",
                                         endedAt: Int64? = nil, durationMs inputDuration: Int64? = nil) throws -> Int {
        guard !srcKey.isEmpty, ["success", "error", "denied", "unknown"].contains(status),
              let row = try conn.queryOne(
                "SELECT id,started_at,status,ended_at,duration_ms FROM agent_activity_events "
                    + "WHERE agent=? AND src_key=? LIMIT 1", [agent, srcKey]) else { return 0 }
        return try applyActivityCompletion(row: row, status: status, endedAt: endedAt, inputDuration: inputDuration)
    }

    private func applyActivityCompletion(row: Row, status: String, endedAt: Int64?,
                                         inputDuration: Int64?) throws -> Int {
        var duration = inputDuration
        if duration == nil, let endedAt, let started = row.intOrNil("started_at") {
            duration = max(0, endedAt - started)
        }
        let effectiveEnded = endedAt ?? row.intOrNil("ended_at")
        let effectiveDuration = duration ?? row.intOrNil("duration_ms")
        let changed = row.string("status") != status || row.intOrNil("ended_at") != effectiveEnded
            || row.intOrNil("duration_ms") != effectiveDuration
        _ = try conn.execute("UPDATE agent_activity_events SET status=?,ended_at=COALESCE(?,ended_at),"
            + "duration_ms=COALESCE(?,duration_ms) WHERE id=?",
            [status, endedAt as Any, duration as Any, row.int("id")])
        return changed ? 1 : 0
    }

    public func setScanCursor(tool: String, cursor: [String: Any]) throws {
        let json = String(data: try JSONSerialization.data(withJSONObject: cursor), encoding: .utf8) ?? "{}"
        _ = try conn.execute("INSERT OR REPLACE INTO scan_state(tool,cursor) VALUES (?,?)", [tool, json])
        try conn.commit()
    }

    public func getScanCursor(tool: String) throws -> [String: Any] {
        guard let row = try conn.queryOne("SELECT cursor FROM scan_state WHERE tool=?", [tool]),
              let text = row.stringOrNil("cursor"),
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let dict = object as? [String: Any] else { return [:] }
        return dict
    }

    /// 仅用于来源提供的独立会话标题，禁止传入用户消息。只在内容变化时更新，幂等。
    /// onlyIfMissing：增量扫描只看到会话的后半段，不能用后面的消息顶掉首条消息的标题。
    public func setSessionTitle(tool: String, sessionID: String, title: String,
                                onlyIfMissing: Bool = false) throws {
        let cleaned = collapseWhitespace(title)
        guard !cleaned.isEmpty, !sessionID.isEmpty else { return }
        if onlyIfMissing {
            _ = try conn.execute("INSERT OR IGNORE INTO session_meta VALUES (?,?,?,?)",
                                 [tool, sessionID, cleaned, nowMs()])
            return
        }
        _ = try conn.execute("""
            INSERT INTO session_meta VALUES (?,?,?,?)
            ON CONFLICT(tool, session_id) DO UPDATE SET title=excluded.title,
            updated_at=excluded.updated_at WHERE session_meta.title != excluded.title
            """, [tool, sessionID, cleaned, nowMs()])
    }

    private static let titleRepairKey = "session_title_repair"
    private static let titleRepairVersion = "1"

    /// 一次性修复旧版本存下的标题：按当前规则重新清洗，不是用户输入的整条删除
    /// （界面回退到项目名，之后的扫描会补上真正的首条消息）。返回改动的行数。
    @discardableResult
    public func repairSessionTitles() throws -> Int {
        let done = try conn.queryOne("SELECT value FROM insight_state WHERE key=?", [Self.titleRepairKey])?
            .string("value")
        guard done != Self.titleRepairVersion else { return 0 }
        var changed = 0
        for row in try conn.query("SELECT tool,session_id,title FROM session_meta") {
            let title = row.string("title")
            let cleaned = sessionTitle(fromUserText: title)
            if cleaned == title { continue }
            if let cleaned {
                changed += try conn.execute(
                    "UPDATE session_meta SET title=?,updated_at=? WHERE tool=? AND session_id=?",
                    [cleaned, nowMs(), row.string("tool"), row.string("session_id")])
            } else {
                changed += try conn.execute("DELETE FROM session_meta WHERE tool=? AND session_id=?",
                                            [row.string("tool"), row.string("session_id")])
            }
        }
        _ = try conn.execute("INSERT OR REPLACE INTO insight_state VALUES (?,?)",
                             [Self.titleRepairKey, Self.titleRepairVersion])
        return changed
    }

    // ---------------------------------------------------- 聚合快照引擎 ----

    /// 持久化一次累计观测，只入库其差量（不 commit）。
    /// 首次观测没有可靠事件时间；不变的观测也会推进区间下界；
    /// 计数器下降则建立新基线，不产生负事件。
    @discardableResult
    public func putSnapshot(tool: String, sourceScope: String, identity: String,
                            sessionID: String, project: String, model: String,
                            input: Int64 = 0, output: Int64 = 0,
                            cacheRead: Int64 = 0, cacheWrite: Int64 = 0,
                            nativeCost: Double? = nil, costSource: String = "native",
                            prices: PriceTable = .default, legacyKey: String? = nil,
                            observedAt: Int64? = nil, provider: String = "") throws -> (added: Int, counterResets: Int) {
        if !conn.inTransaction { try conn.beginImmediate() }
        let now = observedAt ?? nowMs()
        let digest = sha256Hex(pythonJSONDumps([sourceScope, identity]))
        var values: [String: Any?] = [
            "input": max(0, input), "output": max(0, output),
            "cache_read": max(0, cacheRead), "cache_write": max(0, cacheWrite),
            "native_cost": nativeCost as Any,
            "native_source": nativeCost != nil ? costSource : nil,
        ]

        let row = try conn.queryOne(
            "SELECT * FROM aggregate_snapshots WHERE tool=? AND source_scope=? AND identity=?",
            [tool, sourceScope, identity])
        var previous: [String: Any?]?
        var start: Int64?
        var revision: Int64 = -1
        if let row {
            previous = decodeSnapshotValues(row.string("values_json"))
            start = row.intOrNil("observed_at")
            revision = row.int("revision")
        } else if let legacyKey {
            let legacy = try conn.queryOne(
                "SELECT * FROM usage_events WHERE tool=? AND src_key=? AND source_scope=''",
                [tool, legacyKey])
            if let legacy {
                var prev: [String: Any?] = [:]
                for k in UsageStore.tokenColumns { prev[k] = legacy.int(k) }
                prev["accounted_cost"] = legacy.doubleOrNil("cost") ?? 0
                let legacySource = legacy.string("cost_source")
                let legacyNative = (legacySource == "native" || legacySource == "provider_estimate") ? legacySource : nil
                prev["native_source"] = legacyNative as Any
                prev["native_cost"] = (legacyNative != nil ? legacy.doubleOrNil("cost") : nil) as Any
                prev["legacy_key"] = legacyKey
                _ = try conn.execute(
                    "UPDATE usage_events SET time_quality='unallocated',source_kind='aggregate_snapshot',source_scope=? WHERE id=?",
                    [sourceScope, legacy.int("id")])
                previous = prev
            }
        }
        let adoptedKey = (previous?["legacy_key"] as? String) ?? legacyKey

        let ledgerWhere = "tool=? AND (src_key LIKE ? OR (src_key=? AND source_scope=?))"
        let ledgerArgs: [Any?] = [tool, "aggregate|\(digest)|%", adoptedKey ?? "", sourceScope]
        func ledgerCost() throws -> Double {
            try conn.queryOne("SELECT COALESCE(SUM(cost),0) FROM usage_events WHERE \(ledgerWhere)",
                              ledgerArgs)?.double("COALESCE(SUM(cost),0)") ?? 0
        }
        let costOffset = (previous?["cost_offset"] as? Double)
            ?? ((previous?["cost_offset"] as? Int64).map(Double.init) ?? 0)
        var accounted: Double
        if let prev = previous, prev.keys.contains("accounted_cost") {
            accounted = (prev["accounted_cost"] as? Double)
                ?? ((prev["accounted_cost"] as? Int64).map(Double.init) ?? 0)
        } else {
            // 兼容成本账本出现之前的快照：用真实账本减去旧纪元留存。
            accounted = try ledgerCost() - costOffset
        }

        func prevInt(_ key: String) -> Int64 {
            (previous?[key] as? Int64) ?? ((previous?[key] as? Double).map(Int64.init) ?? 0)
        }
        let reset = previous != nil && UsageStore.tokenColumns.contains {
            ((values[$0] as? Int64) ?? 0) < prevInt($0)
        }
        var delta: [String: Int64] = [:]
        for k in UsageStore.tokenColumns {
            delta[k] = ((values[k] as? Int64) ?? 0) - (previous != nil ? prevInt(k) : 0)
        }
        let inferredProvider = provider.isEmpty
            ? prices.quote(model: model, input: 0, output: 0, eventAtMs: now)?.provider : nil
        let storedProvider = provider.isEmpty ? (inferredProvider ?? "") : provider

        var added = 0
        func emit(_ counters: [String: Int64], _ cost: Double?, _ origin: String, _ quality: String,
                  _ versionID: String? = nil, _ resolvedProvider: String? = nil) throws {
            revision += 1
            added += try putEvent(
                tool: tool, srcKey: "aggregate|\(digest)|\(revision)",
                sessionID: sessionID, project: project, ts: now, model: model,
                input: counters["input"] ?? 0, output: counters["output"] ?? 0,
                cacheRead: counters["cache_read"] ?? 0, cacheWrite: counters["cache_write"] ?? 0,
                cost: cost, timeQuality: quality,
                intervalStart: quality == "observed" ? start : nil,
                costSource: origin, sourceKind: "aggregate_snapshot", sourceScope: sourceScope,
                provider: resolvedProvider ?? storedProvider, priceVersionID: versionID)
        }

        if !reset {
            let prevNative = previous?["native_cost"] as? Double
            let continuousNative = previous != nil && nativeCost != nil && prevNative != nil
                && (previous?["native_source"] as? String) == costSource
                && nativeCost! >= prevNative!
            if previous != nil && nativeCost != nil && !continuousNative {
                // 观测之间 reprice 可能已回填 NULL 成本；对账真实账本，
                // 并减去旧纪元留存的开销。
                accounted = try ledgerCost() - costOffset
            }
            let cost: Double?
            let origin: String
            let versionID: String?
            let resolvedProvider: String?
            if nativeCost != nil && (previous == nil || continuousNative) {
                cost = nativeCost! - (prevNative ?? 0)
                origin = costSource
                versionID = nil
                resolvedProvider = storedProvider
            } else {
                let quote = prices.quote(provider: provider.isEmpty ? nil : provider,
                    model: model, input: delta["input"] ?? 0, output: delta["output"] ?? 0,
                    cacheRead: delta["cache_read"] ?? 0, cacheWrite: delta["cache_write"] ?? 0,
                    eventAtMs: now, intervalStartMs: start)
                cost = quote?.cost
                versionID = quote?.priceVersionID
                resolvedProvider = quote?.provider
                origin = "estimate"
            }
            // 快照经 JSON 往返后 native_cost 会差几个 ulp（0.04252111 → 0.042521109999999994），
            // 不能把这种噪声当成新用量，否则每次扫描都写一条 0 token 事件、刷新会话时间。
            if delta.values.contains(where: { $0 != 0 }) || (cost.map { abs($0) > 1e-9 } ?? false) {
                try emit(delta, cost, origin, start != nil ? "observed" : "unallocated",
                         versionID, resolvedProvider)
                accounted += cost ?? 0
            }
            if previous != nil && nativeCost != nil && !continuousNative {
                // 首个权威累计成本（或来源切换）对账历史，不落入当前时间桶。
                let correction = nativeCost! - accounted
                if abs(correction) > 1e-9 {
                    try emit(Dictionary(uniqueKeysWithValues: UsageStore.tokenColumns.map { ($0, Int64(0)) }),
                             correction, "native_adjustment", "unallocated")
                }
                accounted = nativeCost!
                // 这些未知单价已并入累计调整；后续 reprice 不得重复收费。
                _ = try conn.execute(
                    "UPDATE usage_events SET cost=0,cost_source='native_included' WHERE \(ledgerWhere) AND cost IS NULL",
                    ledgerArgs)
            }
        } else {
            revision += 1
            // 计数器重启：未来 native 成本相对此基线，而非旧纪元留存。
            if let nativeCost {
                accounted = nativeCost
            } else {
                accounted = prices.quote(provider: provider.isEmpty ? nil : provider,
                    model: model, input: values["input"] as? Int64 ?? 0,
                    output: values["output"] as? Int64 ?? 0,
                    cacheRead: values["cache_read"] as? Int64 ?? 0,
                    cacheWrite: values["cache_write"] as? Int64 ?? 0,
                    eventAtMs: now)?.cost ?? 0
            }
            let ledger = try ledgerCost()
            values["cost_offset"] = ledger - accounted
        }
        if !reset {
            values["cost_offset"] = costOffset
        }
        values["accounted_cost"] = accounted
        values["legacy_key"] = adoptedKey as Any

        let valuesJSON = String(data: try JSONSerialization.data(
            withJSONObject: values.compactMapValues { $0 }), encoding: .utf8) ?? "{}"
        _ = try conn.execute("INSERT OR REPLACE INTO aggregate_snapshots VALUES (?,?,?,?,?,?)",
                             [tool, sourceScope, identity, valuesJSON, now, revision])
        return (added, reset ? 1 : 0)
    }

    private func decodeSnapshotValues(_ text: String) -> [String: Any?] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let dict = object as? [String: Any] else { return [:] }
        return dict.mapValues { $0 is NSNull ? nil : $0 }
    }

    // ------------------------------------------------------------ 查询 ----

    static let aggSelect = UsageStore.tokenColumns.map { "COALESCE(SUM(\($0)),0) AS \($0)" }.joined(separator: ", ")
        + ", COALESCE(SUM(\(UsageStore.tokensExpr)),0) AS tokens, COUNT(*) AS events,"
        + " COALESCE(SUM(CASE WHEN cost IS NULL THEN 1 ELSE 0 END),0) AS unpriced,"
        + " COALESCE(SUM(CASE WHEN time_quality='observed' THEN \(UsageStore.tokensExpr) ELSE 0 END),0) AS estimated_tokens,"
        + " COALESCE(SUM(CASE WHEN time_quality='unallocated' THEN \(UsageStore.tokensExpr) ELSE 0 END),0) AS unallocated_tokens,"
        + " COALESCE(SUM(cost),0) AS cost,"
        + " COALESCE(SUM(CASE WHEN duration_ms > 0 AND output > 0 THEN output ELSE 0 END),0) AS timed_output,"
        + " COALESCE(SUM(CASE WHEN duration_ms > 0 AND output > 0 THEN duration_ms ELSE 0 END),0) AS timed_duration_ms,"
        + " COALESCE(SUM(CASE WHEN duration_ms > 0 AND output > 0 THEN 1 ELSE 0 END),0) AS timed_events,"
        + " COALESCE(SUM(CASE WHEN ttft_ms > 0 THEN ttft_ms ELSE 0 END),0) AS ttft_sum_ms,"
        + " COALESCE(SUM(CASE WHEN ttft_ms > 0 THEN 1 ELSE 0 END),0) AS ttft_events"

    /// 测试可覆盖范围边界（对齐 Python 测试 patch db._range_bounds）。
    public var rangeBoundsOverride: (Int64, Int64)?

    public func rangeBounds(_ rangeKey: String, calendar: Calendar = .current) -> (Int64, Int64) {
        if let override = rangeBoundsOverride { return override }
        let now = Date(timeIntervalSince1970: TimeInterval(nowMs()) / 1000)
        let openEnd = Int64((now.timeIntervalSince1970 + 1) * 1000)
        guard let period = UsagePeriod(key: rangeKey),
              let bounds = period.calendarBounds(now: now, calendar: calendar) else { return (0, openEnd) }
        return (Int64(bounds.lowerBound.timeIntervalSince1970 * 1000),
                period.offset == 0 ? openEnd : Int64(bounds.upperBound.timeIntervalSince1970 * 1000))
    }

    private func countable(_ lo: Int64, _ hi: Int64) -> (String, [Any?]) {
        ("(time_quality='exact' OR (time_quality='observed' AND interval_start>=?)) AND ts>=? AND ts<?",
         [lo, lo, hi])
    }

    private func filter(_ rangeKey: String, tool: String? = nil, modelPrefix: String? = nil) -> (String, [Any?]) {
        var sql: String
        var args: [Any?]
        if rangeKey == "all" {
            sql = "1"; args = []
        } else {
            let (start, end) = rangeBounds(rangeKey)
            (sql, args) = countable(start, end)
        }
        if let tool { sql += " AND tool=?"; args.append(tool) }
        if let modelPrefix { sql += " AND model LIKE ?"; args.append(modelPrefix + "%") }
        return (sql, args)
    }

    private func scope(_ sql: String, _ args: [Any?], tool: String? = nil, modelPrefix: String? = nil) -> (String, [Any?]) {
        var sql = sql; var args = args
        if let tool { sql += " AND tool=?"; args.append(tool) }
        if let modelPrefix { sql += " AND model LIKE ?"; args.append(modelPrefix + "%") }
        return (sql, args)
    }

    private func bucketExpr(_ column: String, _ bucket: String) -> String {
        let fmt = bucket == "hour" ? "%Y-%m-%d %H" : "%Y-%m-%d"
        return "strftime('\(fmt)', \(column)/1000, 'unixepoch', 'localtime')"
    }

    private func bucketFilter(_ bucket: String) -> String {
        "(time_quality='exact' OR (time_quality='observed' AND \(bucketExpr("interval_start", bucket))=\(bucketExpr("ts", bucket))))"
    }

    public struct TimeSummary: Equatable, Sendable {
        public var unallocatedTokens: Int64
        public var unallocatedCost: Double
        public var unallocatedEvents: Int64
        public var estimatedTokens: Int64

        public init(unallocatedTokens: Int64, unallocatedCost: Double,
                    unallocatedEvents: Int64, estimatedTokens: Int64) {
            self.unallocatedTokens = unallocatedTokens
            self.unallocatedCost = unallocatedCost
            self.unallocatedEvents = unallocatedEvents
            self.estimatedTokens = estimatedTokens
        }
    }

    public func timeSummary(rangeKey: String = "all", bucket: String? = nil,
                            tool: String? = nil) throws -> TimeSummary {
        var (whereSQL, args) = filter(rangeKey, tool: tool)
        if let bucket { whereSQL += " AND " + bucketFilter(bucket) }
        let estimate = try conn.queryOne(
            "SELECT COALESCE(SUM(\(UsageStore.tokensExpr)),0) FROM usage_events WHERE \(whereSQL) AND time_quality='observed'",
            args)?.int("COALESCE(SUM(\(UsageStore.tokensExpr)),0)") ?? 0

        var excluded: String
        var excludedArgs: [Any?]
        if rangeKey == "all" {
            excluded = "time_quality='unallocated'"
            excludedArgs = []
            if let bucket { excluded += " OR (time_quality='observed' AND NOT " + bucketFilter(bucket) + ")" }
        } else {
            let (lo, hi) = rangeBounds(rangeKey)
            var (included, includedArgs) = countable(lo, hi)
            if let bucket { included += " AND " + bucketFilter(bucket) }
            // 未知历史可能属于任何范围；区间仅在重叠时才相关。
            excluded = "time_quality='unallocated' OR (time_quality='observed' AND ts>=? AND interval_start<? AND NOT (\(included)))"
            excludedArgs = [lo, hi] + includedArgs
        }
        (excluded, excludedArgs) = scope("(\(excluded))", excludedArgs, tool: tool)
        let row = try conn.queryOne(
            "SELECT COALESCE(SUM(\(UsageStore.tokensExpr)),0) AS tokens,COALESCE(SUM(cost),0) AS cost,COUNT(*) AS events FROM usage_events WHERE \(excluded)",
            excludedArgs)
        return TimeSummary(unallocatedTokens: row?.int("tokens") ?? 0,
                           unallocatedCost: row?.double("cost") ?? 0,
                           unallocatedEvents: row?.int("events") ?? 0,
                           estimatedTokens: estimate)
    }

    public struct ToolStats: Equatable, Sendable {
        public var tool = ""
        public var sessions: Int64 = 0
        public var input: Int64 = 0, output: Int64 = 0
        public var cacheRead: Int64 = 0, cacheWrite: Int64 = 0
        public var tokens: Int64 = 0, events: Int64 = 0, unpriced: Int64 = 0
        public var estimatedTokens: Int64 = 0, unallocatedTokens: Int64 = 0
        public var cost: Double = 0
        public var timedOutput: Int64 = 0, timedDurationMs: Int64 = 0, timedEvents: Int64 = 0
        public var ttftSumMs: Int64 = 0, ttftEvents: Int64 = 0

        /// 缓存命中只属于输入侧；模型输出不能进入命中率分母。
        public var inputSideTokens: Int64 { input + cacheRead + cacheWrite }

        /// 缓存命中只属于输入侧；模型输出不能进入命中率分母。
        public var cacheHitRate: Double? {
            let inputSide = inputSideTokens
            guard inputSide > 0 else { return nil }
            return Double(cacheRead) / Double(inputSide) * 100
        }

        /// 加权平均输出速度（tokens / 秒）；无有效计时样本时返回 nil。
        public var outputTokensPerSecond: Double? {
            guard timedDurationMs > 0, timedOutput > 0 else { return nil }
            return Double(timedOutput) * 1000.0 / Double(timedDurationMs)
        }

        /// 平均首帧/首字延迟（毫秒）；无有效 TTFT 样本时返回 nil。
        public var averageTtftMs: Double? {
            guard ttftEvents > 0, ttftSumMs > 0 else { return nil }
            return Double(ttftSumMs) / Double(ttftEvents)
        }

        init(row: Row) {
            tool = row.string("tool")
            sessions = row.int("sessions")
            input = row.int("input"); output = row.int("output")
            cacheRead = row.int("cache_read"); cacheWrite = row.int("cache_write")
            tokens = row.int("tokens"); events = row.int("events"); unpriced = row.int("unpriced")
            estimatedTokens = row.int("estimated_tokens")
            unallocatedTokens = row.int("unallocated_tokens")
            cost = row.double("cost")
            timedOutput = row.int("timed_output")
            timedDurationMs = row.int("timed_duration_ms")
            timedEvents = row.int("timed_events")
            ttftSumMs = row.int("ttft_sum_ms")
            ttftEvents = row.int("ttft_events")
        }
        public init() {}
    }

    public func stats(rangeKey: String = "all", tool: String? = nil) throws
        -> (rows: [ToolStats], total: ToolStats, summary: TimeSummary) {
        let (whereSQL, args) = filter(rangeKey, tool: tool)
        let rows = try conn.query(
            "SELECT tool,COUNT(DISTINCT session_id) AS sessions,\(UsageStore.aggSelect) FROM usage_events WHERE \(whereSQL) GROUP BY tool ORDER BY tokens DESC",
            args).map(ToolStats.init(row:))
        var total = ToolStats()
        total.tool = "__total__"
        for row in rows {
            total.sessions += row.sessions
            total.input += row.input; total.output += row.output
            total.cacheRead += row.cacheRead; total.cacheWrite += row.cacheWrite
            total.tokens += row.tokens; total.events += row.events
            total.unpriced += row.unpriced
            total.estimatedTokens += row.estimatedTokens
            total.unallocatedTokens += row.unallocatedTokens
            total.cost += row.cost
            total.timedOutput += row.timedOutput
            total.timedDurationMs += row.timedDurationMs
            total.timedEvents += row.timedEvents
            total.ttftSumMs += row.ttftSumMs
            total.ttftEvents += row.ttftEvents
        }
        total.cost = roundHalfEven(total.cost, 6)
        return (rows, total, try timeSummary(rangeKey: rangeKey, tool: tool))
    }

    public struct DailyRow: Equatable, Sendable {
        public var tool: String
        public var day: String
        public var stats: ToolStats
    }

    public func daily(rangeKey: String = "all") throws -> [DailyRow] {
        let bucket = UsagePeriod(key: rangeKey)?.span == .day ? "hour" : "day"
        let label = bucket == "hour"
            ? "strftime('%H:00', ts/1000, 'unixepoch', 'localtime')"
            : bucketExpr("ts", bucket)
        let (whereSQL, args) = filter(rangeKey)
        return try conn.query(
            "SELECT tool,\(label) AS d,\(UsageStore.aggSelect) FROM usage_events WHERE \(whereSQL) AND \(bucketFilter(bucket)) GROUP BY d,tool ORDER BY d",
            args).map { row in
                var s = ToolStats(row: row)
                s.tool = row.string("tool")
                return DailyRow(tool: row.string("tool"), day: row.string("d"), stats: s)
            }
    }

    /// 生成跨设备同步用的脱敏按天摘要。
    /// 不包含项目路径、会话 ID、标题、模型名、prompt 或原始日志内容。
    public func cloudUsageSnapshot(sinceMs: Int64? = nil, beforeMs: Int64? = nil) throws -> [CloudUsageDay] {
        // 与 daily() 一致。跨日观察区间没有可靠的归属日期，不能把全部用量挪到结束日。
        var whereSQL = bucketFilter("day")
        var args: [Any?] = []
        if let sinceMs {
            whereSQL += " AND ts>=?"
            args.append(sinceMs)
        }
        if let beforeMs {
            whereSQL += " AND ts<?"
            args.append(beforeMs)
        }
        let tools = ScannerRegistry.all
        whereSQL += " AND tool IN (" + tools.map { _ in "?" }.joined(separator: ",") + ")"
        args.append(contentsOf: tools)
        let tokensExpression = UsageStore.tokensExpr
        let rows = try conn.query("""
            SELECT date(ts/1000,'unixepoch','localtime') AS day,
                   tool,
                   SUM(\(tokensExpression)) AS tokens,
                   SUM(cost) AS cost,
                   COUNT(*) AS event_count,
                   COUNT(cost) AS priced_count
            FROM usage_events
            WHERE \(whereSQL)
            GROUP BY day,tool
            ORDER BY day,tool
            """, args)
        return rows.map { row in
            let cost: Double? = row.int("event_count") == row.int("priced_count")
                ? row.double("cost") : nil
            return CloudUsageDay(day: row.string("day"), tool: row.string("tool"),
                                 tokens: row.int("tokens"), cost: cost)
        }
    }

    /// Local calendar hours in [start, end), including both occurrences of a repeated DST hour.
    /// Reuses the same containment rule as daily(): never spread observed intervals.
    /// Each row's `day` is the hour's start in epoch milliseconds.
    public func heatmapHours(from start: Date, to end: Date, calendar: Calendar = .current) throws -> [DailyRow] {
        let firstHour = calendar.dateInterval(of: .hour, for: start)!.start
        guard firstHour < end else { return [] }
        var lastEnd = firstHour
        while lastEnd < end {
            lastEnd = calendar.date(byAdding: .hour, value: 1, to: lastEnd)!
        }
        let originMs = Int64(firstHour.timeIntervalSince1970 * 1000)
        let endMs = Int64(lastEnd.timeIntervalSince1970 * 1000)
        let hourMs: Int64 = 3_600_000
        let bucket = "((ts - ?) / \(hourMs))"
        let startBucket = "((interval_start - ?) / \(hourMs))"
        let sql = """
            SELECT tool, \(bucket) AS b, \(Self.aggSelect)
            FROM usage_events
            WHERE ts >= ? AND ts < ?
              AND (time_quality='exact'
                   OR (time_quality='observed' AND interval_start >= ? AND \(startBucket) = \(bucket)))
            GROUP BY b, tool
            ORDER BY b
            """
        return try conn.query(sql, [originMs, originMs, endMs, originMs, originMs, originMs]).map { row in
            var stats = ToolStats(row: row)
            stats.tool = row.string("tool")
            let lo = originMs + row.int("b") * hourMs
            return DailyRow(tool: stats.tool, day: String(lo), stats: stats)
        }
    }

    public struct ModelRow: Equatable, Sendable, Identifiable {
        public var tool: String
        public var model: String
        public var stats: ToolStats

        // Match the query's GROUP BY tool,model: model names can span tools.
        public var id: [String] { [tool, model] }
    }

    public func models(rangeKey: String = "all", tool: String? = nil) throws -> [ModelRow] {
        let (whereSQL, args) = filter(rangeKey, tool: tool)
        return try conn.query(
            "SELECT tool,model,\(UsageStore.aggSelect) FROM usage_events WHERE \(whereSQL) GROUP BY tool,model ORDER BY tokens DESC",
            args).map { ModelRow(tool: $0.string("tool"), model: $0.string("model"),
                                  stats: ToolStats(row: $0)) }
    }

    /// 窗口内可计数用量（usd=true 时返回成本）。
    public func windowUsage(startMs: Int64, tool: String? = nil, modelPrefix: String? = nil,
                            includeCache: Bool = false, usd: Bool = false) throws -> Double {
        let now = nowMs() + 1000
        var (sql, args) = countable(startMs, now)
        (sql, args) = scope(sql, args, tool: tool, modelPrefix: modelPrefix)
        let expr = usd ? "cost" : (includeCache ? UsageStore.tokensExpr : "input+output")
        let row = try conn.queryOne("SELECT COALESCE(SUM(\(expr)),0) FROM usage_events WHERE \(sql)", args)
        return usd ? (row?.double("COALESCE(SUM(\(expr)),0)") ?? 0)
                   : Double(row?.int("COALESCE(SUM(\(expr)),0)") ?? 0)
    }

    /// 昨日截至与当前时刻相同已过时长的可计数总 Token（用于概览「今天」的同刻对比）。
    /// 使用本地日历计算昨日零点，跨夏令时按昨日零点起算同一已过时长并封顶在今日零点。
    public func yesterdaySameTimeTokens(tool: String? = nil, calendar: Calendar = .current) throws -> Int64 {
        let now = Date(timeIntervalSince1970: Double(nowMs()) / 1000)
        let todayStart = calendar.startOfDay(for: now)
        guard let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) else { return 0 }
        let elapsed = max(0, now.timeIntervalSince(todayStart))
        let yesterdayCutoff = min(todayStart, yesterdayStart.addingTimeInterval(elapsed + 1))
        let lo = Int64(yesterdayStart.timeIntervalSince1970 * 1000)
        let hi = Int64(yesterdayCutoff.timeIntervalSince1970 * 1000)
        guard hi > lo else { return 0 }
        var (sql, args) = countable(lo, hi)
        (sql, args) = scope(sql, args, tool: tool)
        let row = try conn.queryOne(
            "SELECT COALESCE(SUM(\(UsageStore.tokensExpr)),0) AS tokens FROM usage_events WHERE \(sql)",
            args)
        return row?.int("tokens") ?? 0
    }

    public func windowUnallocated(startMs: Int64, tool: String? = nil, modelPrefix: String? = nil,
                                  includeCache: Bool = false, usd: Bool = false) throws -> Double {
        var (sql, args) = ("(time_quality='unallocated' OR (time_quality='observed' AND ts>=? AND interval_start<?))",
                           [startMs, startMs] as [Any?])
        (sql, args) = scope(sql, args, tool: tool, modelPrefix: modelPrefix)
        let expr = usd ? "cost" : (includeCache ? UsageStore.tokensExpr : "input+output")
        let row = try conn.queryOne("SELECT COALESCE(SUM(\(expr)),0) FROM usage_events WHERE \(sql)", args)
        return usd ? (row?.double("COALESCE(SUM(\(expr)),0)") ?? 0)
                   : Double(row?.int("COALESCE(SUM(\(expr)),0)") ?? 0)
    }

    public func quotaUsage(rangeKey: String, tool: String? = nil, modelPrefix: String? = nil,
                           includeCache: Bool = false) throws -> (tokens: Int64, cost: Double) {
        let (whereSQL, args) = filter(rangeKey, tool: tool, modelPrefix: modelPrefix)
        let expr = includeCache ? UsageStore.tokensExpr : "input+output"
        let row = try conn.queryOne(
            "SELECT COALESCE(SUM(\(expr)),0) AS t,COALESCE(SUM(cost),0) AS c FROM usage_events WHERE \(whereSQL)", args)
        return (row?.int("t") ?? 0, row?.double("c") ?? 0)
    }

    /// 用价格表回填 NULL 成本（不覆盖已有成本）。
    @discardableResult
    public func reprice(_ prices: PriceTable) throws -> Int {
        var n = 0
        for row in try conn.query("SELECT * FROM usage_events WHERE cost IS NULL AND price_version_id IS NULL "
                                  + "AND cost_source IN ('estimate','priced')") {
            let provider = row.string("provider")
            let quote = prices.quote(provider: provider.isEmpty ? nil : provider,
                model: row.string("model"), input: row.int("input"), output: row.int("output"),
                cacheRead: row.int("cache_read"), cacheWrite: row.int("cache_write"),
                eventAtMs: row.int("ts"),
                intervalStartMs: row.string("time_quality") == "observed" ? row.intOrNil("interval_start") : nil)
            if let quote {
                _ = try conn.execute("UPDATE usage_events SET cost=?,cost_source='estimate',provider=?,price_version_id=? WHERE id=?",
                                     [quote.cost, quote.provider, quote.priceVersionID, row.int("id")])
                n += 1
            }
        }
        try conn.commit()
        return n
    }

    public struct ActivitySummaryRow: Equatable, Sendable {
        public var name: String
        public var calls: Int64
        public var sessions: Int64
        public var agents: Int64 = 0
        public var success: Int64
        public var errors: Int64
        public var denied: Int64
        public var unknown: Int64
        public var exact: Int64
        public var derived: Int64
        public var lastUsed: Int64
    }

    private func activityFilter(rangeKey: String, agent: String?, confidence: String,
                                sessionID: String?, skill: Bool,
                                eventKind: ActivityKind? = nil,
                                status: String? = nil) throws -> (String, [Any?]) {
        guard UsagePeriod(key: rangeKey) != nil,
              ["exact", "derived", "all"].contains(confidence) else {
            throw SQLiteError(message: "Invalid activity filter")
        }
        if let status, !["success", "error", "denied", "unknown"].contains(status) {
            throw SQLiteError(message: "Invalid activity status")
        }
        var clauses: [String] = []
        var args: [Any?] = []
        if rangeKey != "all" {
            let bounds = rangeBounds(rangeKey)
            clauses.append("COALESCE(started_at,ended_at,0)>=? AND COALESCE(started_at,ended_at,0)<?")
            args.append(contentsOf: [bounds.0, bounds.1])
        }
        if let agent { clauses.append("agent=?"); args.append(agent) }
        if let sessionID { clauses.append("session_id=?"); args.append(sessionID) }
        if let eventKind {
            clauses.append("event_kind=?")
            args.append(eventKind.rawValue)
        }
        if let status {
            clauses.append("status=?")
            args.append(status)
        }
        if confidence != "all" {
            clauses.append((skill ? "skill_confidence" : "confidence") + "=?")
            args.append(confidence)
        }
        if skill { clauses.append("event_kind='skill' AND skill_name!=''") }
        return (clauses.isEmpty ? "1=1" : clauses.joined(separator: " AND "), args)
    }

    public func activitySummary(rangeKey: String = "all", agent: String? = nil,
                                group: String = "tool", confidence: String = "all",
                                sessionID: String? = nil,
                                kind: ActivityKind? = nil) throws -> [ActivitySummaryRow] {
        guard ["agent", "tool", "skill"].contains(group) else {
            throw SQLiteError(message: "Invalid activity group")
        }
        let skill = group == "skill"
        let defaultKind: ActivityKind? = group == "tool" ? .tool : (skill ? .skill : nil)
        let (whereSQL, args) = try activityFilter(rangeKey: rangeKey, agent: agent,
            confidence: confidence, sessionID: sessionID, skill: skill,
            eventKind: kind ?? defaultKind)
        let name = group == "agent" ? "agent"
            : (skill ? "skill_name" : (agent == nil ? "canonical_name" : "raw_name"))
        let evidence = skill ? "skill_confidence" : "confidence"
        return try conn.query("""
            SELECT \(name) AS name,COUNT(*) AS calls,COUNT(DISTINCT session_id) AS sessions,
              COUNT(DISTINCT agent) AS agents,
              SUM(CASE WHEN status='success' THEN 1 ELSE 0 END) AS success,
              SUM(CASE WHEN status='error' THEN 1 ELSE 0 END) AS error,
              SUM(CASE WHEN status='denied' THEN 1 ELSE 0 END) AS denied,
              SUM(CASE WHEN status='unknown' THEN 1 ELSE 0 END) AS unknown,
              SUM(CASE WHEN \(evidence)='exact' THEN 1 ELSE 0 END) AS exact,
              SUM(CASE WHEN \(evidence)='derived' THEN 1 ELSE 0 END) AS derived,
              MAX(COALESCE(ended_at,started_at,0)) AS last_used
            FROM agent_activity_events WHERE \(whereSQL)
            GROUP BY \(name) ORDER BY calls DESC,name
            """, args).map { row in
                ActivitySummaryRow(name: row.string("name"), calls: row.int("calls"),
                    sessions: row.int("sessions"), agents: row.int("agents"),
                    success: row.int("success"),
                    errors: row.int("error"), denied: row.int("denied"),
                    unknown: row.int("unknown"), exact: row.int("exact"),
                    derived: row.int("derived"), lastUsed: row.int("last_used"))
            }
    }

    /// Agent × canonical tool 矩阵的一次性聚合，替代逐 Agent 重复查询。
    public func activityMatrixSummary(rangeKey: String = "all", confidence: String = "all") throws
        -> [String: [ActivitySummaryRow]] {
        let (whereSQL, args) = try activityFilter(rangeKey: rangeKey, agent: nil,
            confidence: confidence, sessionID: nil, skill: false, eventKind: .tool)
        let rows = try conn.query("""
            SELECT agent,canonical_name AS name,COUNT(*) AS calls,
              COUNT(DISTINCT session_id) AS sessions,
              COUNT(DISTINCT agent) AS agents,
              SUM(CASE WHEN status='success' THEN 1 ELSE 0 END) AS success,
              SUM(CASE WHEN status='error' THEN 1 ELSE 0 END) AS error,
              SUM(CASE WHEN status='denied' THEN 1 ELSE 0 END) AS denied,
              SUM(CASE WHEN status='unknown' THEN 1 ELSE 0 END) AS unknown,
              SUM(CASE WHEN confidence='exact' THEN 1 ELSE 0 END) AS exact,
              SUM(CASE WHEN confidence='derived' THEN 1 ELSE 0 END) AS derived,
              MAX(COALESCE(ended_at,started_at,0)) AS last_used
            FROM agent_activity_events WHERE \(whereSQL)
            GROUP BY agent,canonical_name ORDER BY agent,calls DESC,name
            """, args)
        var matrix: [String: [ActivitySummaryRow]] = [:]
        for row in rows {
            matrix[row.string("agent"), default: []].append(ActivitySummaryRow(
                name: row.string("name"), calls: row.int("calls"),
                sessions: row.int("sessions"), agents: row.int("agents"),
                success: row.int("success"),
                errors: row.int("error"), denied: row.int("denied"),
                unknown: row.int("unknown"), exact: row.int("exact"),
                derived: row.int("derived"), lastUsed: row.int("last_used")))
        }
        return matrix
    }

    public struct ActivityTimelinePage: Equatable, Sendable {
        public var rows: [ActivityEvent]
        public var nextBefore: Int64?
        public var nextBeforeID: Int64?

        public init(rows: [ActivityEvent] = [], nextBefore: Int64? = nil,
                    nextBeforeID: Int64? = nil) {
            self.rows = rows
            self.nextBefore = nextBefore
            self.nextBeforeID = nextBeforeID
        }
    }

    public func activityTimeline(rangeKey: String = "all", agent: String? = nil, sessionID: String? = nil,
                                 confidence: String = "all", limit: Int = 200,
                                 before: Int64? = nil, beforeID: Int64? = nil,
                                 kind: ActivityKind? = nil, query: String? = nil,
                                 status: String? = nil) throws -> [ActivityEvent] {
        try activityTimelinePage(rangeKey: rangeKey, agent: agent, sessionID: sessionID,
                                 confidence: confidence, limit: limit, before: before,
                                 beforeID: beforeID, kind: kind, query: query, status: status).rows
    }

    public func activityTimelinePage(rangeKey: String = "all", agent: String? = nil,
                                     sessionID: String? = nil, confidence: String = "all",
                                     limit: Int = 200, before: Int64? = nil,
                                     beforeID: Int64? = nil,
                                     kind: ActivityKind? = nil,
                                     query: String? = nil,
                                     status: String? = nil) throws -> ActivityTimelinePage {
        var (whereSQL, args) = try activityFilter(rangeKey: rangeKey, agent: agent,
            confidence: confidence, sessionID: sessionID, skill: kind == .skill,
            eventKind: kind, status: status)
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = "%\(trimmed)%"
            whereSQL += " AND (agent LIKE ? OR session_id LIKE ? OR raw_name LIKE ? OR "
                + "canonical_name LIKE ? OR skill_name LIKE ?)"
            args.append(contentsOf: Array(repeating: pattern, count: 5))
        }
        if let before {
            if let beforeID {
                whereSQL += " AND (COALESCE(started_at,ended_at,0)<? OR (COALESCE(started_at,ended_at,0)=? AND id<?))"
                args.append(contentsOf: [before, before, beforeID])
            } else {
                whereSQL += " AND COALESCE(started_at,ended_at,0)<?"
                args.append(before)
            }
        }
        let safeLimit = max(1, min(limit, 1000))
        args.append(safeLimit)
        let rows = try conn.query("SELECT * FROM agent_activity_events WHERE \(whereSQL) "
            + "ORDER BY COALESCE(started_at,ended_at,0) DESC,id DESC LIMIT ?", args).map { row in
            ActivityEvent(agent: row.string("agent"), sessionID: row.string("session_id"),
                turnID: row.string("turn_id"), rawName: row.string("raw_name"),
                canonicalName: row.string("canonical_name"), namespace: row.string("namespace"),
                callID: row.string("call_id"), parentCallID: row.string("parent_call_id"),
                startedAt: row.intOrNil("started_at"), endedAt: row.intOrNil("ended_at"),
                durationMs: row.intOrNil("duration_ms"), status: row.string("status"),
                sourceKind: row.string("source_kind"), confidence: row.string("confidence"),
                skillName: row.string("skill_name"), skillConfidence: row.string("skill_confidence"),
                srcKey: row.string("src_key"),
                eventKind: ActivityKind(rawValue: row.string("event_kind")) ?? .tool,
                eventLayer: ActivityLayer(rawValue: row.string("event_layer")) ?? .execution)
        }
        guard rows.count == safeLimit, let last = rows.last else {
            return ActivityTimelinePage(rows: rows)
        }
        let timestamp = last.startedAt ?? last.endedAt ?? 0
        let id = try conn.queryOne("SELECT id FROM agent_activity_events WHERE agent=? AND src_key=?",
                                   [last.agent, last.srcKey])?.int("id")
        return ActivityTimelinePage(rows: rows, nextBefore: timestamp, nextBeforeID: id)
    }

    public struct ObservationInterval: Equatable, Sendable {
        public var intervalStart: Int64?
        public var ts: Int64
        public var tokens: Int64
    }

    public struct SessionDetail: Equatable, Sendable {
        public var project: String = ""
        public var workspacePath: String = ""
        public var workspaceExists: Bool = false
        public var filePath: String = ""
        public var fileExists: Bool = false
        public var total = ToolStats()
        public var firstTs: Int64?
        public var lastTs: Int64?
        public var models: [ModelRow] = []
        public var observationIntervals: [ObservationInterval] = []
        public var activity: [ActivityEvent] = []
        public var activitySummary: [ActivitySummaryRow] = []
    }

    public func sessionDetail(tool: String, sessionID: String,
                              roots: ScanRoots? = nil) throws -> SessionDetail {
        let args: [Any?] = [tool, sessionID]
        let times = "MIN(CASE WHEN time_quality!='unallocated' THEN COALESCE(interval_start,ts) END) AS first_ts,"
            + "MAX(CASE WHEN time_quality!='unallocated' THEN ts END) AS last_ts"
        let modelRows = try conn.query(
            "SELECT model,\(UsageStore.aggSelect),\(times) FROM usage_events WHERE tool=? AND session_id=? GROUP BY model ORDER BY tokens DESC",
            args).map { ModelRow(tool: tool, model: $0.string("model"), stats: ToolStats(row: $0)) }
        let totalRow = try conn.queryOne("""
            SELECT COALESCE(MAX(NULLIF(project,'')),'') AS project,
                   COALESCE((SELECT ps.path FROM usage_events u2
                             JOIN project_sources ps ON ps.tool=u2.tool AND ps.src_key=u2.src_key
                             WHERE u2.tool=? AND u2.session_id=? AND ps.path!='' LIMIT 1), '') AS workspace_path,
                   COALESCE(MAX(CASE WHEN source_scope LIKE '/%' THEN source_scope ELSE '' END), '') AS source_scope_path,
                   COALESCE(MAX(CASE WHEN src_key LIKE 'legacy|%' OR src_key LIKE 'cli|%' THEN src_key ELSE '' END), '') AS path_src_key,
                   COALESCE(MAX(CASE WHEN src_key LIKE '%.jsonl|%' THEN src_key ELSE '' END), '') AS file_src_key,
                   COALESCE(MAX(CASE WHEN source_kind='codex_sqlite' OR src_key LIKE 'logs2|%' THEN 1 ELSE 0 END), 0) AS has_codex_sqlite,
                   \(UsageStore.aggSelect),\(times)
            FROM usage_events WHERE tool=? AND session_id=?
            """, [tool, sessionID, tool, sessionID])
        let intervals = try conn.query(
            "SELECT interval_start,ts,\(UsageStore.tokensExpr) AS tokens FROM usage_events WHERE tool=? AND session_id=? AND time_quality='observed' ORDER BY ts",
            args)
        var detail = SessionDetail()
        detail.project = totalRow?.string("project") ?? ""
        if let totalRow { detail.total = ToolStats(row: totalRow) }
        detail.firstTs = totalRow?.intOrNil("first_ts")
        detail.lastTs = totalRow?.intOrNil("last_ts")
        detail.models = modelRows
        detail.observationIntervals = intervals.map {
            ObservationInterval(intervalStart: $0.intOrNil("interval_start"),
                                ts: $0.int("ts"), tokens: $0.int("tokens"))
        }
        detail.activity = try activityTimeline(agent: tool, sessionID: sessionID, limit: 500)
        detail.activitySummary = try activitySummary(agent: tool, group: "tool", sessionID: sessionID)
        let activityPath: String = {
            guard tool == "pi",
                  let srcKey = detail.activity.first(where: { $0.srcKey.hasPrefix("/") })?.srcKey,
                  let range = srcKey.range(of: "|tool|") else { return "" }
            return String(srcKey[..<range.lowerBound])
        }()
        let hints = SessionSourceResolver.SessionHints(
            tool: tool,
            sessionID: sessionID,
            project: detail.project,
            workspacePath: totalRow?.string("workspace_path") ?? "",
            sourceScopePath: totalRow?.string("source_scope_path") ?? "",
            pathSrcKey: totalRow?.string("path_src_key") ?? "",
            fileSrcKey: totalRow?.string("file_src_key") ?? "",
            hasCodexSQLite: (totalRow?.int("has_codex_sqlite") ?? 0) != 0,
            activitySrcKeyPath: activityPath)
        let cursor = SessionSourceResolver.CursorIndex.load(from: self, tools: [tool], roots: roots)
        let filePath = SessionSourceResolver.resolveFilePath(
            hints: hints, cursor: cursor, roots: roots, allowDiskWalk: true)
        detail.filePath = filePath
        detail.fileExists = SessionSourceResolver.fileExists(filePath)
        let workspacePath = SessionSourceResolver.resolveWorkspacePath(
            hints: hints, filePath: filePath, cursor: cursor, roots: roots)
        detail.workspacePath = workspacePath
        detail.workspaceExists = SessionSourceResolver.isExistingDirectory(workspacePath)
        return detail
    }

    public struct SessionRow: Equatable, Sendable {
        public var speedSamples: [Double] = []
        public var tool: String
        public var sessionID: String
        public var project: String
        public var workspacePath: String = ""
        public var workspaceExists: Bool = false
        public var filePath: String = ""
        public var fileExists: Bool = false
        public var lastSeen: String?
        public var firstTs: Int64? = nil
        public var ts: Int64?
        public var model: String
        public var models: [String] = []
        public var title: String?
        public var stats: ToolStats
        public var activityExact: Int64 = 0
        public var activityDerived: Int64 = 0
        public var skills: Int64 = 0

        public init(tool: String, sessionID: String, project: String,
                    workspacePath: String = "", workspaceExists: Bool = false,
                    filePath: String = "", fileExists: Bool = false,
                    lastSeen: String? = nil, firstTs: Int64? = nil, ts: Int64? = nil,
                    model: String, models: [String] = [], title: String? = nil,
                    stats: ToolStats, activityExact: Int64 = 0,
                    activityDerived: Int64 = 0, skills: Int64 = 0) {
            self.tool = tool; self.sessionID = sessionID; self.project = project
            self.workspacePath = workspacePath; self.workspaceExists = workspaceExists
            self.filePath = filePath; self.fileExists = fileExists
            self.lastSeen = lastSeen; self.firstTs = firstTs; self.ts = ts
            self.model = model; self.models = models; self.title = title
            self.stats = stats; self.activityExact = activityExact
            self.activityDerived = activityDerived; self.skills = skills
        }
    }

    public func sessions(rangeKey: String = "all", tool: String? = nil,
                         limit: Int = 300, query: String? = nil,
                         roots: ScanRoots? = nil,
                         includeMetadata: Bool = true, includeSpeedSamples: Bool = false) throws -> [SessionRow] {
        let (whereSQL, filterArgs) = filter(rangeKey, tool: tool)
        let base = """
            SELECT tool,session_id,MAX(project) AS project,
            COALESCE((SELECT ps.path FROM usage_events u2
                      JOIN project_sources ps ON ps.tool=u2.tool AND ps.src_key=u2.src_key
                      WHERE u2.tool=usage_events.tool AND u2.session_id=usage_events.session_id
                        AND ps.path!='' LIMIT 1), '') AS workspace_path,
            COALESCE(MAX(CASE WHEN source_scope LIKE '/%' THEN source_scope ELSE '' END), '') AS source_scope_path,
            COALESCE(MAX(CASE WHEN src_key LIKE 'legacy|%' OR src_key LIKE 'cli|%' THEN src_key ELSE '' END), '') AS path_src_key,
            COALESCE(MAX(CASE WHEN src_key LIKE '%.jsonl|%' THEN src_key ELSE '' END), '') AS file_src_key,
            COALESCE(MAX(CASE WHEN source_kind='codex_sqlite' OR src_key LIKE 'logs2|%' THEN 1 ELSE 0 END), 0) AS has_codex_sqlite,
            GROUP_CONCAT(DISTINCT NULLIF(model,'')) AS all_models,
            datetime(MAX(CASE WHEN time_quality!='unallocated' THEN ts END)/1000,'unixepoch','localtime') AS last_seen,
            MIN(CASE WHEN time_quality!='unallocated' THEN COALESCE(interval_start,ts) END) AS first_ts,
            MAX(CASE WHEN time_quality!='unallocated' THEN ts END) AS ts,MAX(model) AS model,\(UsageStore.aggSelect)
            FROM usage_events WHERE \(whereSQL) GROUP BY tool,session_id ORDER BY ts DESC
            """
        var sql = "SELECT s.*, m.title FROM (\(base)) s LEFT JOIN session_meta m ON m.tool=s.tool AND m.session_id=s.session_id"
        var args = filterArgs
        if let query, !query.isEmpty {
            sql += " WHERE (m.title LIKE ? OR s.project LIKE ? OR s.workspace_path LIKE ? OR s.session_id LIKE ? OR COALESCE(s.all_models,s.model) LIKE ?)"
            args.append(contentsOf: Array(repeating: "%\(query)%" as Any?, count: 5))
        }
        sql += " ORDER BY s.ts DESC LIMIT ?"
        args.append(limit)
        let rawRows = try conn.query(sql, args)
        var rows: [SessionRow] = []
        var hintsByIndex: [SessionSourceResolver.SessionHints] = []
        rows.reserveCapacity(rawRows.count)
        hintsByIndex.reserveCapacity(rawRows.count)
        for row in rawRows {
            let item = SessionRow(
                tool: row.string("tool"),
                sessionID: row.string("session_id"),
                project: row.string("project"),
                workspacePath: row.string("workspace_path"),
                lastSeen: row.stringOrNil("last_seen"),
                firstTs: row.intOrNil("first_ts"),
                ts: row.intOrNil("ts"),
                model: row.string("model"),
                title: row.stringOrNil("title"),
                stats: ToolStats(row: row))
            rows.append(item)
            if includeMetadata {
                hintsByIndex.append(SessionSourceResolver.SessionHints(
                    tool: item.tool,
                    sessionID: item.sessionID,
                    project: item.project,
                    workspacePath: item.workspacePath,
                    sourceScopePath: row.string("source_scope_path"),
                    pathSrcKey: row.string("path_src_key"),
                    fileSrcKey: row.string("file_src_key"),
                    hasCodexSQLite: row.int("has_codex_sqlite") != 0))
            }
        }

        guard includeMetadata, !rows.isEmpty else { return rows }

        let modelRows = try conn.query("""
            SELECT tool,session_id,model,COALESCE(SUM(\(UsageStore.tokensExpr)),0) AS tokens
            FROM usage_events WHERE \(whereSQL) AND model!=''
            GROUP BY tool,session_id,model
            ORDER BY tokens DESC,model ASC
            """, filterArgs)
        var modelsByKey: [String: [String]] = [:]
        for mRow in modelRows {
            let key = "\(mRow.string("tool"))\u{0}\(mRow.string("session_id"))"
            modelsByKey[key, default: []].append(mRow.string("model"))
        }
        // 仅会话管理请求曲线，按时间取最近 32 条有计时的输出，缺失不补零。
        if includeSpeedSamples, rows.contains(where: { $0.stats.timedEvents > 0 }) {
            let samples = try conn.query("""
                SELECT tool, session_id, speed FROM (
                    SELECT tool, session_id, output * 1000.0 / duration_ms AS speed,
                           ROW_NUMBER() OVER (PARTITION BY tool, session_id ORDER BY ts DESC, id DESC) AS n
                    FROM usage_events WHERE \(whereSQL) AND duration_ms > 0 AND output > 0
                ) WHERE n <= 32 ORDER BY n DESC
                """, filterArgs)
            let indices = Dictionary(uniqueKeysWithValues: rows.indices.map {
                ("\(rows[$0].tool)\u{0}\(rows[$0].sessionID)", $0)
            })
            for sample in samples {
                let key = "\(sample.string("tool"))\u{0}\(sample.string("session_id"))"
                if let index = indices[key] { rows[index].speedSamples.append(sample.double("speed")) }
            }
        }
        let cursor = SessionSourceResolver.CursorIndex.load(
            from: self, tools: Set(rows.map(\.tool)), roots: roots)
        for index in rows.indices {
            let key = "\(rows[index].tool)\u{0}\(rows[index].sessionID)"
            if let ranked = modelsByKey[key], !ranked.isEmpty {
                rows[index].models = ranked
                rows[index].model = ranked[0]
            } else if !rows[index].model.isEmpty {
                rows[index].models = [rows[index].model]
            }
            let filePath = SessionSourceResolver.resolveFilePath(
                hints: hintsByIndex[index], cursor: cursor, roots: roots, allowDiskWalk: false)
            rows[index].filePath = filePath
            rows[index].fileExists = SessionSourceResolver.fileExists(filePath)
            let workspacePath = SessionSourceResolver.resolveWorkspacePath(
                hints: hintsByIndex[index], filePath: filePath, cursor: cursor, roots: roots)
            rows[index].workspacePath = workspacePath
            rows[index].workspaceExists = SessionSourceResolver.isExistingDirectory(workspacePath)
        }

        let bounds = rangeBounds(rangeKey)
        let rangeClause = rangeKey == "all" ? "1=1" :
            "COALESCE(started_at,ended_at,0)>=\(bounds.0) AND COALESCE(started_at,ended_at,0)<\(bounds.1)"
        let counts = try conn.query("""
            SELECT agent,session_id,
              SUM(CASE WHEN confidence='exact' THEN 1 ELSE 0 END) AS activity_exact,
              SUM(CASE WHEN confidence='derived' THEN 1 ELSE 0 END) AS activity_derived,
              COUNT(DISTINCT CASE WHEN skill_name!='' THEN skill_name END) AS skills
            FROM agent_activity_events WHERE \(rangeClause) GROUP BY agent,session_id
            """)
        let byKey = Dictionary(uniqueKeysWithValues: counts.map {
            ("\($0.string("agent"))\u{0}\($0.string("session_id"))", $0)
        })
        for index in rows.indices {
            if let count = byKey["\(rows[index].tool)\u{0}\(rows[index].sessionID)"] {
                rows[index].activityExact = count.int("activity_exact")
                rows[index].activityDerived = count.int("activity_derived")
                rows[index].skills = count.int("skills")
            }
        }
        return rows
    }
}

/// 打开用量库时可识别的失败原因（App 据此给出可操作的提示，而不是直接崩溃）。
public enum UsageStoreError: Error, CustomStringConvertible, Equatable {
    /// 库由更新版本的 TokenTracker 写入（例如从测试版降级）；旧版不能安全读写。
    case newerSchema(found: Int, supported: Int)

    public var description: String {
        switch self {
        case let .newerSchema(found, supported):
            return "Database version \(found) is newer than supported \(supported)"
        }
    }
}

/// UsageStore 的连接以 SQLITE_OPEN_FULLMUTEX 打开（连接级串行化），跨线程安全。
extension UsageStore: @unchecked Sendable {}

/// Python " ".join(text.split())：按空白折叠。
public func collapseWhitespace(_ text: String) -> String {
    text.components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}

/// Python text[:120]：截断到 120 个字符（按 grapheme，标题用途足够）。
public func truncate120(_ text: String) -> String {
    String(text.prefix(120))
}

/// session 标题清洗：折叠空白 + 截断（对齐 set_session_title）。
public func cleanSessionTitle(_ title: String) -> String {
    truncate120(collapseWhitespace(title))
}
