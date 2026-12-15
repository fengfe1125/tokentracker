import Foundation

/// v11: only reconcile an unscoped legacy summary against a single, independently
/// observed turn. A repeated token vector by itself is never proof of duplication.
extension UsageStore {
    private struct CodexTurnMatch {
        let retained: [Row]
        let pairs: [(duplicate: Row, retained: Row)]
    }

    private static func counters(_ row: Row) -> [Int64] {
        tokenColumns.map { row.int($0) }
    }

    private static func sumsMatch(_ rows: [Row], _ summary: Row) -> Bool {
        var remaining = counters(summary)
        for row in rows {
            for (index, value) in counters(row).enumerated() {
                guard value >= 0, value <= remaining[index] else { return false }
                remaining[index] -= value
            }
        }
        return remaining.allSatisfy { $0 == 0 }
    }

    private static func matchCodexTurn(_ rows: [Row], summary: Row) -> CodexTurnMatch? {
        guard let end = rows.map({ $0.int("ts") }).max(), end > 0,
              summary.int("ts") >= end, summary.int("ts") - end <= 1_000,
              rows.allSatisfy({ $0.string("model") == summary.string("model")
                  && $0.string("provider") == summary.string("provider")
                  && $0.string("time_quality") == "exact" && $0.int("ts") > 0 }) else { return nil }
        if sumsMatch(rows, summary) {
            return CodexTurnMatch(retained: rows, pairs: [])
        }

        // A replay either appears on adjacent lines at the same timestamp, or
        // as a block stamped at a single instant before the real timeline.
        var retained: [Row] = []
        var pairs: [(duplicate: Row, retained: Row)] = []
        var offset: Int?
        var path: String?
        for group in Dictionary(grouping: rows, by: counters).values {
            if group.count == 1 { retained.append(group[0]); continue }
            guard group.count == 2 else { return nil }
            func location(_ row: Row) -> (String, Int)? {
                let key = row.string("src_key")
                guard key.hasPrefix("legacy|"), let sep = key.lastIndex(of: "|"),
                      let number = Int(key[key.index(after: sep)...]), number > 0 else { return nil }
                return (String(key[..<sep]), number)
            }
            guard let a = location(group[0]), let b = location(group[1]),
                  a.0 == b.0, path == nil || a.0 == path,
                  a.1 != b.1, group[0].doubleOrNil("cost") == group[1].doubleOrNil("cost"),
                  group[0].string("project") == group[1].string("project") else { return nil }
            path = a.0
            let gap = abs(a.1 - b.1)
            guard offset == nil || offset == gap else { return nil }
            offset = gap
            let pair = a.1 < b.1 ? (group[0], group[1]) : (group[1], group[0])
            pairs.append(pair)
            retained.append(pair.1)
        }
        guard pairs.count >= 2, sumsMatch(retained, summary) else { return nil }
        if offset == 1 {
            guard pairs.allSatisfy({ $0.duplicate.int("ts") == $0.retained.int("ts") }) else { return nil }
        } else {
            guard Set(pairs.map { $0.duplicate.int("ts") }).count == 1,
                  Set(pairs.map { $0.retained.int("ts") }).count == pairs.count,
                  pairs.allSatisfy({ $0.duplicate.int("ts") < $0.retained.int("ts") }) else { return nil }
        }
        return CodexTurnMatch(retained: retained, pairs: pairs)
    }

    /// Called inside the schema migration transaction, after the consistent backup.
    func reconcileCodexHistory() throws {
        let summaries = try conn.query("""
            SELECT * FROM usage_events WHERE tool='codex' AND source_kind='' AND source_scope=''
            AND src_key GLOB 'logs2|[0-9]*' AND session_id!='' AND model!=''
            AND time_quality='unallocated' AND cost_source='recomputed'
            """)
        var removed = 0, duplicates = 0, carried = 0
        func remove(_ row: Row) throws {
            _ = try conn.execute("DELETE FROM project_sources WHERE tool='codex' AND src_key=?", [row.string("src_key")])
            _ = try conn.execute("DELETE FROM usage_events WHERE id=?", [row.int("id")])
        }
        for (session, legacy) in Dictionary(grouping: summaries, by: { $0.string("session_id") }) {
            let rows = try conn.query("""
                SELECT * FROM usage_events WHERE tool='codex' AND session_id=?
                AND source_kind='codex_jsonl' AND source_scope!='' ORDER BY ts,id
                """, [session])
            guard !rows.isEmpty else { continue }
            let turns = Dictionary(grouping: rows, by: { $0.string("source_scope") })
            var matches: [String: [(Row, CodexTurnMatch)]] = [:]
            for old in legacy {
                guard UInt64(old.string("src_key").dropFirst(6)) != nil else { continue }
                if Self.counters(old).allSatisfy({ $0 == 0 }) {
                    if old.doubleOrNil("cost") == 0 { try remove(old); removed += 1 }
                    continue
                }
                let candidates = turns.values.compactMap { Self.matchCodexTurn($0, summary: old) }
                guard candidates.count == 1, let match = candidates.first,
                      let turn = match.retained.first?.string("source_scope") else { continue }
                matches[turn, default: []].append((old, match))
            }
            for options in matches.values where options.count == 1 {
                let (old, match) = options[0]
                let kept = match.retained.sorted { $0.int("id") < $1.int("id") }
                let prices = kept.compactMap { $0.doubleOrNil("cost") }
                if let cost = old.doubleOrNil("cost") {
                    guard cost.isFinite, cost >= 0 else { continue }
                    if prices.isEmpty {
                        // The legacy source priced the whole turn. Allocate only
                        // that amount, with the last row taking the rounding remainder.
                        let total = Self.counters(old).reduce(0.0) { $0 + Double($1) }
                        var remainder = cost
                        for (index, row) in kept.enumerated() {
                            let weight = Self.counters(row).reduce(0.0) { $0 + Double($1) }
                            let amount = index == kept.count - 1 ? remainder : cost * (weight / total)
                            _ = try conn.execute("""
                                UPDATE usage_events SET cost=?, cost_source='recomputed', price_version_id=NULL WHERE id=?
                                """, [amount, row.int("id")])
                            remainder -= amount
                        }
                        carried += 1
                    } else {
                        guard prices.count == kept.count, abs(prices.reduce(0, +) - cost) < 0.000001 else { continue }
                    }
                }
                for (duplicate, retained) in match.pairs {
                    _ = try conn.execute("""
                        INSERT INTO codex_replay_duplicates
                        SELECT src_key,?,ts,session_id,source_scope,model,input,output,cache_read,cache_write
                        FROM usage_events WHERE id=?
                        """, [retained.string("src_key"), duplicate.int("id")])
                    _ = try conn.execute("""
                        UPDATE OR IGNORE project_sources SET src_key=? WHERE tool='codex' AND src_key=?
                        """, [retained.string("src_key"), duplicate.string("src_key")])
                    try remove(duplicate)
                    duplicates += 1
                }
                try remove(old)
                removed += 1
            }
        }
        if removed > 0 {
            let data = try JSONSerialization.data(withJSONObject: [
                "summaries": removed, "duplicates": duplicates, "carried_turns": carried
            ])
            _ = try conn.execute("INSERT INTO migration_history VALUES (11,?,NULL,?,?)",
                [nowMs(), String(decoding: data, as: UTF8.self), "Reconciled legacy Codex summaries and JSONL replays."])
        }
    }

    /// A reused line number alone must not hide new usage. The original
    /// fingerprint and the matching retained entry must both still exist.
    func isMigratedCodexReplay(key: String, session: String, turn: String, model: String, ts: Int64,
                               counts: (Int64, Int64, Int64, Int64)) throws -> Bool {
        try conn.queryOne("""
            SELECT 1 FROM codex_replay_duplicates d
            JOIN usage_events u ON u.tool='codex' AND u.src_key=d.retained_key AND u.source_kind='codex_jsonl'
            AND u.session_id=d.session_id AND u.source_scope=d.source_scope AND u.model=d.model
            AND u.input=d.input AND u.output=d.output AND u.cache_read=d.cache_read AND u.cache_write=d.cache_write
            WHERE d.src_key=? AND d.session_id=? AND d.source_scope=? AND d.model=? AND d.ts=?
            AND d.input=? AND d.output=? AND d.cache_read=? AND d.cache_write=?
            """, [key, session, turn, model, ts, counts.0, counts.1, counts.2, counts.3]) != nil
    }
}
