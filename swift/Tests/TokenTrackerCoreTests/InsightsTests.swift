import XCTest
@testable import TokenTrackerCore

final class InsightsTests: XCTestCase {
    func testHealthPersistenceAndParserDiagnostics() throws {
        let store=try UsageStore(path:":memory:")
        ScanDiagnostics.begin()
        _ = parseJSONLine(Data("broken".utf8))
        try store.recordHealth(tool:"codex",outcome:ScanOutcome(),started:1000,finished:2000)
        let health=try store.health(now:2000)
        XCTAssertEqual(health.first?.state,"部分异常")
        XCTAssertEqual(health.first?.parseErrors,1)
        XCTAssertEqual(health.first?.succeededAt,2000)
        ScanDiagnostics.begin()
        try store.recordHealth(tool:"codex",outcome:ScanOutcome(),started:3000,finished:4000)
        XCTAssertEqual(try store.health(now:400000).first?.state,"过期")
    }
    func testAccountWriteStagesPreserveOldFileBeforeReplacement() throws {
        let temp=try TempDir(),path=temp.path("auth.json")
        try writeAccountJSON(path,["version":"old"])
        let original=try Data(contentsOf:URL(fileURLWithPath:path))
        for stage in [AccountWriteStage.encode,.create,.permissions,.replace] {
            XCTAssertThrowsError(try writeAccountJSON(path,["version":"new"],beforeStep:{ if $0 == stage { throw AccountPersistenceError.create } }))
            XCTAssertEqual(try Data(contentsOf:URL(fileURLWithPath:path)),original)
        }
        XCTAssertThrowsError(try writeAccountJSON(path,["version":"new"],beforeStep:{ if $0 == .verify { throw AccountPersistenceError.verify } }))
    }
    func testGitWorktreeGroupingAndStableDirectoryIdentity() throws {
        let temp=try TempDir(),root=temp.path("repo"),worktree=temp.path("worktree")
        func git(_ args:[String]) throws {
            let process=Process();process.executableURL=URL(fileURLWithPath:"/usr/bin/git");process.arguments=args
            process.standardOutput=FileHandle.nullDevice;process.standardError=FileHandle.nullDevice
            try process.run();process.waitUntilExit();XCTAssertEqual(process.terminationStatus,0)
        }
        try git(["init",root])
        try git(["-C",root,"-c","user.name=Fixture","-c","user.email=fixture@example.invalid","commit","--allow-empty","-m","fixture"])
        try git(["-C",root,"worktree","add","-b","fixture-worktree",worktree])
        let store=try UsageStore(path:":memory:")
        try store.putEvent(tool:"codex",srcKey:"a",project:root,input:1)
        try store.putEvent(tool:"pi",srcKey:"b",project:worktree,input:2)
        XCTAssertEqual(try store.projectSummaries(UsageQuery()).count,1)
        XCTAssertEqual(try store.projectSummaries(UsageQuery()).first?.totals.tokens,3)
    }
    func testHistoricalMetadataBackfillDoesNotChangeLedger() throws {
        let temp=try TempDir(),root=temp.path("sessions")
        try FileManager.default.createDirectory(atPath:root,withIntermediateDirectories:true)
        let object:[String:Any] = ["type":"session_meta","payload":["id":"fixture-session","cwd":"/imaginary/backfilled"]]
        var data=try JSONSerialization.data(withJSONObject:object);data.append(0x0a)
        try data.write(to:URL(fileURLWithPath:root+"/session.jsonl"))
        let store=try UsageStore(path:":memory:")
        try store.putEvent(tool:"codex",srcKey:"a",sessionID:"fixture-session",input:99)
        var roots=ScanRoots(environment:[:]);roots.codexSessions=root;roots.claude=temp.path("missing")
        let progress=try ProjectBackfill.runBatch(store:store,roots:roots)
        XCTAssertTrue(progress.complete)
        XCTAssertEqual(try store.usageTotals(UsageQuery()).tokens,99)
        XCTAssertEqual(try store.projectSummaries(UsageQuery()).first?.name,"backfilled")
        _ = try ProjectBackfill.runBatch(store:store,roots:roots)
        XCTAssertEqual(try store.conn.scalarInt("SELECT COUNT(*) FROM usage_events"),1)
    }
    func testHistoricalDirectoryAndGitRootShareProjectUsage() throws {
        let temp = try TempDir()
        let root = temp.path("repo")
        let child = root + "/subdir"
        let unrelated = temp.path("other/repo")
        for path in [child, unrelated] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let store = try UsageStore(path: ":memory:")
        try store.putEvent(tool: "codex", srcKey: "old", sessionID: "shared", project: root, input: 3, cost: 1)
        let oldID = try XCTUnwrap(store.projectSummaries(UsageQuery()).first?.id)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "--quiet", root]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        try store.putEvent(tool: "codex", srcKey: "new", sessionID: "shared", project: child, input: 7, cost: 2)
        try store.putEvent(tool: "pi", srcKey: "other", sessionID: "other", project: unrelated, input: 2)

        let summaries = try store.projectSummaries(UsageQuery(), search: "repo")
        XCTAssertEqual(summaries.count, 2)
        let merged = try XCTUnwrap(summaries.first)
        XCTAssertTrue(merged.id.hasPrefix("git:"))
        XCTAssertEqual(merged.totals.tokens, 10)
        XCTAssertEqual(merged.totals.cost, 3)
        XCTAssertEqual(merged.totals.sessions, 1)
        XCTAssertEqual(try store.projectRegistry().map(\.id).sorted(), summaries.map(\.id).sorted())
        try store.saveBudget(BudgetRule(projectID: oldID, limit: 100))
        XCTAssertEqual(try store.budgets().first?.projectID, merged.id)
        for id in [merged.id, oldID] {
            let query = UsageQuery(projectID: id)
            XCTAssertEqual(try store.usageTotals(query).tokens, 10)
            XCTAssertEqual(try store.projectSessions(query).map { $0.totals.tokens }, [10])
        }
        try store.renameProject(merged.id, name: "Renamed repository")
        XCTAssertEqual(try store.projectSummaries(UsageQuery(), search: "Renamed").first?.totals.tokens, 10)
        try store.assignDirectory(root, projectID: summaries.last?.id)
        XCTAssertEqual(try store.usageTotals(UsageQuery(projectID: merged.id)).tokens, 7)
        try store.assignDirectory(root, projectID: nil)
        try store.renameProject(oldID, name: "Custom directory")
        XCTAssertEqual(try store.usageTotals(UsageQuery(projectID: merged.id)).tokens, 7)
        XCTAssertEqual(try store.usageTotals(UsageQuery(projectID: oldID)).tokens, 3)
    }
    func testProjectConservationOverridesAndUnpriced() throws {
        let store=try UsageStore(path:":memory:")
        try store.putEvent(tool:"codex",srcKey:"a",sessionID:"s",project:"/imaginary/alpha",ts:1000,input:100)
        try store.putEvent(tool:"pi",srcKey:"b",sessionID:"s",project:"/imaginary/beta",ts:2000,output:20,cost:0)
        try store.putEvent(tool:"hermes",srcKey:"c",sessionID:"h",project:"a title",ts:3000,cacheRead:30,cost:1)
        let query=UsageQuery(start:1,end:4000)
        let projects=try store.projectSummaries(query)
        XCTAssertEqual(projects.count,3)
        XCTAssertEqual(projects.reduce(0){$0+$1.totals.tokens},try store.usageTotals(query).tokens)
        let alpha=projects.first{$0.name=="alpha"}!.id
        try store.assignSession(tool:"pi",sessionID:"s",projectID:alpha)
        XCTAssertEqual(try store.projectSummaries(query).first{$0.id==alpha}!.totals.tokens,120)
        try store.assignSession(tool:"pi",sessionID:"s",projectID:nil)
        XCTAssertEqual(try store.projectSummaries(query).count,3)
        XCTAssertEqual(try store.usageTotals(UsageQuery(start:1,end:1500)).costLabel,"未计价")
        XCTAssertEqual(try store.usageTotals(query).unpriced,1)
    }
    func testObservedIntervalNotAssignedAcrossBoundary() throws {
        let store=try UsageStore(path:":memory:")
        try store.putEvent(tool:"x",srcKey:"a",ts:200,input:100,timeQuality:"observed",intervalStart:50)
        let totals=try store.usageTotals(UsageQuery(start:100,end:300))
        XCTAssertEqual(totals.tokens,0);XCTAssertEqual(totals.unallocatedTokens,100)
        XCTAssertEqual(try store.usageTotals(UsageQuery(start:1,end:300)).tokens,100)
    }
    func testBudgetThresholdAndPersistentDedup() throws {
        let store=try UsageStore(path:":memory:")
        let now=Date(timeIntervalSince1970:1700000000)
        try store.putEvent(tool:"x",srcKey:"a",ts:Int64(now.timeIntervalSince1970*1000)-1000,input:95)
        try store.saveBudget(BudgetRule(limit:100))
        let risk=try store.budgetRisks(now:now)[0]
        XCTAssertEqual(risk.level,90)
        XCTAssertTrue(try store.shouldNotify(risk,now:10000))
        try store.markNotified(risk,now:10000)
        XCTAssertFalse(try store.shouldNotify(risk,now:4000000))
        var critical=risk;critical.level=100
        XCTAssertTrue(try store.shouldNotify(critical,now:10001))
        XCTAssertThrowsError(try store.saveBudget(BudgetRule(limit:Double.nan)))
    }
    func testQuotaRisksIgnoreLatePreviousAccountSamples() throws {
        let dir = try TempDir()
        let store = try UsageStore(path: dir.path("usage.db"))
        let now = store.nowMs()
        try store.recordQuota(QuotaSample(identity:"codex:previous:weekly",at:now,pct:99,resetsAt:now+3600000))
        try store.recordQuota(QuotaSample(identity:"codex:active:weekly",at:now,pct:20,resetsAt:now+3600000))
        let risks = try store.quotaRisks(now:now,codexAccountID:"active")
        XCTAssertEqual(risks.count,1)
        XCTAssertEqual(risks.first?.pct,20)
        XCTAssertTrue(try store.quotaRisks(now:now,codexAccountID:"unknown").isEmpty)
    }

    func testQuotaPredictionResetStalenessAndMinimumSamples() throws {
        let store=try UsageStore(path:":memory:")
        let now:Int64=2000000,reset:Int64=4000000
        for i in 0..<4 { try store.recordQuota(QuotaSample(identity:"a",at:now-900000+Int64(i)*300000,pct:Double(20+i*15),resetsAt:reset)) }
        let risks=try store.quotaRisks(now:now)
        XCTAssertEqual(risks.first?.level,1)
        XCTAssertTrue(risks.first?.detail.contains("估算") == true)
        XCTAssertTrue(try store.quotaRisks(now:now+300001).isEmpty)
        try store.recordQuota(QuotaSample(identity:"a",at:now+1000,pct:10,resetsAt:reset))
        XCTAssertEqual(try store.quotaRisks(now:now+1000).first?.level,0)
    }
    func testUnknownQuotaCycleHasThresholdButNoForecast() throws {
        let store=try UsageStore(path:":memory:")
        let now=store.nowMs()
        for i in 0..<4 { try store.recordQuota(QuotaSample(identity:"unknown-cycle",at:now-900000+Int64(i)*300000,pct:Double(50+i*15),resetsAt:0)) }
        let risk=try XCTUnwrap(store.quotaRisks(now:now).first)
        XCTAssertEqual(risk.level,90)
        XCTAssertFalse(risk.detail.contains("分钟"))
    }
    func testWeeklyNaturalWeekAndImmutableSnapshot() throws {
        let store=try UsageStore(path:":memory:")
        let now=ISO8601DateFormatter().date(from:"2026-01-05T12:00:00Z")!
        let report=try store.generateWeeklyReport(now:now,timeZone:TimeZone(secondsFromGMT:0)!)
        XCTAssertEqual(report.query.end!-report.query.start!,7*86400000)
        XCTAssertTrue(report.markdown.contains("2025-12-29 00:00 — 2026-01-05 00:00"))
        let dst=try store.generateWeeklyReport(now:ISO8601DateFormatter().date(from:"2026-03-09T18:00:00Z")!,timeZone:TimeZone(identifier:"America/Los_Angeles")!)
        XCTAssertEqual(dst.query.end!-dst.query.start!,Int64(167*3600000))
        try store.putEvent(tool:"x",srcKey:"a",ts:report.query.start!+1000,input:100)
        XCTAssertEqual(try store.generateWeeklyReport(now:now,timeZone:TimeZone(secondsFromGMT:0)!).totals.tokens,0)
        XCTAssertEqual(try store.generateWeeklyReport(now:now,timeZone:TimeZone(secondsFromGMT:0)!,regenerate:true).totals.tokens,100)
    }
    func testWeeklyReportsDeduplicateAcrossTimezonesSortByWeekAndDelete() throws {
        let store = try UsageStore(path: ":memory:")
        let iso = ISO8601DateFormatter()
        let nov17 = iso.date(from: "2026-11-17T10:00:00Z")! // 上一完整周 2026-11-09 ~ 11-15
        let nov10 = iso.date(from: "2026-11-10T10:00:00Z")! // 上一完整周 2026-11-02 ~ 11-08

        let shanghai = try store.generateWeeklyReport(now: nov17, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        let taipei = try store.generateWeeklyReport(now: nov17, timeZone: TimeZone(identifier: "Asia/Taipei")!)
        let la = try store.generateWeeklyReport(now: nov17, timeZone: TimeZone(identifier: "America/Los_Angeles")!)
        XCTAssertEqual(shanghai.id, "week:2026-11-09")
        XCTAssertEqual(taipei.id, shanghai.id)
        XCTAssertEqual(la.id, shanghai.id)
        XCTAssertEqual(try store.weeklyReports().count, 1)

        // 生成更早一周后重新生成该旧周，列表顺序仍应按自然周倒序（新周在前）
        let older = try store.generateWeeklyReport(now: nov10, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        XCTAssertEqual(older.id, "week:2026-11-02")
        _ = try store.generateWeeklyReport(now: older.regenerationReferenceDate,
                                           timeZone: TimeZone(identifier: "Asia/Ho_Chi_Minh")!,
                                           regenerate: true)
        XCTAssertEqual(try store.weeklyReports().map(\.id), ["week:2026-11-09", "week:2026-11-02"])

        XCTAssertEqual(try store.deleteWeeklyReport(id: "week:2026-11-02"), 1)
        XCTAssertEqual(try store.weeklyReports().map(\.id), ["week:2026-11-09"])
    }
    func testExportPaginationPrivacyAndCancellation() throws {
        let temp=try TempDir(),store=try UsageStore(path:":memory:")
        try store.conn.beginImmediate()
        for i in 0..<620 { try store.putEvent(tool:"codex",srcKey:String(i),sessionID:"PRIVATE_SESSION",project:"/PRIVATE_PATH",ts:Int64(i+1),input:1,cost:0) }
        try store.conn.commit()
        let url=URL(fileURLWithPath:temp.path("export.json"))
        try InsightExporter.export(store:store,query:UsageQuery(),kind:.usage,format:.json,destination:url)
        let data=try Data(contentsOf:url),text=String(decoding:data,as:UTF8.self)
        XCTAssertFalse(text.contains("PRIVATE_PATH"));XCTAssertFalse(text.contains("PRIVATE_SESSION"))
        let object=try JSONSerialization.jsonObject(with:data) as! [String:Any]
        XCTAssertEqual((object["rows"] as! [Any]).count,620)
        let cancellation=ExportCancellation();cancellation.cancel()
        XCTAssertThrowsError(try InsightExporter.export(store:store,query:UsageQuery(),kind:.usage,format:.csv,destination:url,cancellation:cancellation))
        XCTAssertEqual(try Data(contentsOf:url),data)
        XCTAssertEqual(InsightExporter.csvField("=SUM(1,2)"),"\"'=SUM(1,2)\"")
    }
    func testCorruptAccountCannotBeOverwrittenAndWriteFailurePropagates() throws {
        let temp=try TempDir(),path=temp.path("accounts.json")
        try Data("broken".utf8).write(to:URL(fileURLWithPath:path))
        let store=CodexAccountStore(path:path)
        XCTAssertThrowsError(try store.loadChecked())
        XCTAssertThrowsError(try store.upsert(CodexAccount(id:"a",name:"a",bundle:[:])))
        XCTAssertEqual(try String(contentsOfFile:path,encoding:.utf8),"broken")
        XCTAssertThrowsError(try writeAccountJSON(path+"/child",["a":1]))
    }
    func testV4MigrationRetainsLedgerAndCreatesInsightTables() throws {
        let temp=try TempDir(),path=temp.path("usage.db")
        do {
            let conn=try SQLiteConnection(path:path)
            for sql in UsageStore.schema.split(separator:";") where !sql.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { try conn.execute(String(sql)) }
            try conn.execute("PRAGMA user_version=4")
            try conn.execute("INSERT INTO usage_events(tool,src_key,ts,input) VALUES ('x','a',1000,77)")
            try conn.commit()
        }
        let store=try UsageStore(path:path)
        XCTAssertEqual(try store.conn.scalarInt("PRAGMA user_version"),Int64(UsageStore.schemaVersion))
        XCTAssertEqual(try store.usageTotals(UsageQuery()).tokens,77)
        XCTAssertTrue(try store.budgets().isEmpty)
    }

    func testSteppingBackUsesContiguousLocalPeriods() throws {
        let calendar = Calendar.current
        func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
        }
        func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

        let now = date(2026, 12, 2, 15)
        let store = try UsageStore(path: ":memory:")
        store.nowMs = { ms(now) }
        let cases: [(current: String, first: String, second: String, firstStart: Date, secondStart: Date)] = [
            ("day", "day@1", "day@2", date(2026, 12, 1), date(2026, 11, 30)),
            ("week", "prevWeek", "week@2", date(2026, 11, 19), date(2026, 11, 12)),
            ("month", "lastMonth", "month@2", date(2026, 11, 1), date(2026, 10, 1)),
        ]
        for item in cases {
            XCTAssertEqual(UsagePeriod(key: item.current)?.previousKey, item.first)
            XCTAssertEqual(UsagePeriod(key: item.first)?.previousKey, item.second)
            let bounds = store.rangeBounds(item.second)
            XCTAssertEqual(bounds.0, ms(item.secondStart))
            XCTAssertEqual(bounds.1, ms(item.firstStart))
            let query = UsageQuery.period(item.second, now: now, timeZone: calendar.timeZone)
            XCTAssertEqual(query.start, bounds.0)
            XCTAssertEqual(query.end, bounds.1)
        }
        XCTAssertNil(UsagePeriod(key: "all")?.previousKey)

        try store.putEvent(tool: "claude", srcKey: "nov30", sessionID: "older",
                           ts: ms(date(2026, 11, 30, 21)), input: 800)
        try store.putEvent(tool: "claude", srcKey: "dec1", sessionID: "newer",
                           ts: ms(date(2026, 12, 1)), input: 100)
        try store.recordActivity(agent: "claude", srcKey: "older", rawName: "Read",
                                 startedAt: ms(date(2026, 11, 30, 21)))
        try store.recordActivity(agent: "claude", srcKey: "newer", rawName: "Read",
                                 startedAt: ms(date(2026, 12, 1)))
        XCTAssertEqual(try store.stats(rangeKey: "day@2").total.tokens, 800)
        XCTAssertEqual(try store.daily(rangeKey: "day@2").map(\.day), ["21:00"])
        XCTAssertEqual(try store.sessions(rangeKey: "day@2", includeMetadata: false).map(\.sessionID), ["older"])
        XCTAssertEqual(try store.activitySummary(rangeKey: "day@2").first?.calls, 1)
    }

    func testPrevWeekAndLastMonthBoundsMatchAcrossUsageStoreAndUsageQuery() throws {
        var calendar = Calendar(identifier: .gregorian)
        let tz = TimeZone.current
        calendar.timeZone = tz
        calendar.firstWeekday = 2

        // Case 1: 2026-12-02 14:30 -> week starts Nov 26, prevWeek is [Nov 19, Nov 26), lastMonth is [Nov 1, Dec 1)
        let dec2 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 14, minute: 30))!
        let store = try UsageStore(path: ":memory:")
        store.nowMs = { Int64(dec2.timeIntervalSince1970 * 1000) }

        func ms(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Int64 {
            Int64(calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!.timeIntervalSince1970 * 1000)
        }

        let prevBounds = store.rangeBounds("prevWeek", calendar: calendar)
        XCTAssertEqual(prevBounds.0, ms(2026, 11, 19))
        XCTAssertEqual(prevBounds.1, ms(2026, 11, 26))
        XCTAssertEqual(store.rangeBounds("week", calendar: calendar).0, prevBounds.1)

        let lastMonthBounds = store.rangeBounds("lastMonth", calendar: calendar)
        XCTAssertEqual(lastMonthBounds.0, ms(2026, 11, 1))
        XCTAssertEqual(lastMonthBounds.1, ms(2026, 12, 1))
        XCTAssertEqual(store.rangeBounds("month", calendar: calendar).0, lastMonthBounds.1)

        let prevQuery = UsageQuery.period("prevWeek", now: dec2, timeZone: tz)
        XCTAssertEqual(prevQuery.start, prevBounds.0)
        XCTAssertEqual(prevQuery.end, prevBounds.1)
        let lastMonthQuery = UsageQuery.period("lastMonth", now: dec2, timeZone: tz)
        XCTAssertEqual(lastMonthQuery.start, lastMonthBounds.0)
        XCTAssertEqual(lastMonthQuery.end, lastMonthBounds.1)

        // Verify exact [lo, hi) filtering in both UsageStore and InsightsStore (no boundary leakage)
        try store.putEvent(tool: "claude", srcKey: "oct31-late", sessionID: "oct31", ts: ms(2026, 10, 31, 23, 59), input: 1)
        try store.putEvent(tool: "claude", srcKey: "nov1-start", sessionID: "nov1", ts: ms(2026, 11, 1, 0, 0), input: 10)
        try store.putEvent(tool: "claude", srcKey: "nov18-late", sessionID: "nov18", ts: ms(2026, 11, 18, 23, 59), input: 20)
        try store.putEvent(tool: "claude", srcKey: "nov19-start", sessionID: "nov19", ts: ms(2026, 11, 19, 0, 0), input: 30)
        try store.putEvent(tool: "claude", srcKey: "nov25-late", sessionID: "nov25", ts: ms(2026, 11, 25, 23, 59), input: 40)
        try store.putEvent(tool: "claude", srcKey: "nov26-start", sessionID: "nov26", ts: ms(2026, 11, 26, 0, 0), input: 50)
        try store.putEvent(tool: "claude", srcKey: "dec1-start", sessionID: "dec1", ts: ms(2026, 12, 1, 0, 0), input: 60)

        try store.recordActivity(agent: "claude", srcKey: "act-nov19", rawName: "Read", startedAt: ms(2026, 11, 19, 0, 0))
        try store.recordActivity(agent: "claude", srcKey: "act-nov26", rawName: "Read", startedAt: ms(2026, 11, 26, 0, 0))
        try store.recordActivity(agent: "claude", srcKey: "act-nov1", rawName: "Bash", startedAt: ms(2026, 11, 1, 0, 0))
        try store.recordActivity(agent: "claude", srcKey: "act-dec1", rawName: "Bash", startedAt: ms(2026, 12, 1, 0, 0))

        XCTAssertEqual(try store.usageTotals(prevQuery).tokens, 70)
        XCTAssertEqual(try store.usageTotals(lastMonthQuery).tokens, 150)

        XCTAssertEqual(try store.stats(rangeKey: "prevWeek").total.tokens, 70)
        XCTAssertEqual(try store.stats(rangeKey: "lastMonth").total.tokens, 150)
        XCTAssertEqual(try store.activitySummary(rangeKey: "prevWeek").first?.calls, 1)
        XCTAssertEqual(try store.activitySummary(rangeKey: "lastMonth").reduce(0) { $0 + $1.calls }, 3)
        XCTAssertEqual(try store.sessions(rangeKey: "prevWeek", includeMetadata: false).map(\.sessionID), ["nov25", "nov19"])
        XCTAssertEqual(try store.sessions(rangeKey: "lastMonth", includeMetadata: false).map(\.sessionID),
                       ["nov26", "nov25", "nov19", "nov18", "nov1"])

        // Case 2: Cross-year (Jan 5 -> Dec of previous year) and leap year (Mar 10, 2024 -> Feb 2024)
        let jan5 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 5, hour: 10))!
        store.nowMs = { Int64(jan5.timeIntervalSince1970 * 1000) }
        let decBounds = store.rangeBounds("lastMonth", calendar: calendar)
        XCTAssertEqual(decBounds.0, ms(2025, 12, 1))
        XCTAssertEqual(decBounds.1, ms(2026, 1, 1))
        XCTAssertEqual(UsageQuery.period("lastMonth", now: jan5, timeZone: tz).start, decBounds.0)
        XCTAssertEqual(UsageQuery.period("lastMonth", now: jan5, timeZone: tz).end, decBounds.1)

        let mar10 = calendar.date(from: DateComponents(year: 2024, month: 3, day: 10, hour: 10))!
        store.nowMs = { Int64(mar10.timeIntervalSince1970 * 1000) }
        let febBounds = store.rangeBounds("lastMonth", calendar: calendar)
        XCTAssertEqual(febBounds.0, ms(2024, 2, 1))
        XCTAssertEqual(febBounds.1, ms(2024, 3, 1))
    }
}
