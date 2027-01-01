import Foundation
import TokenTrackerCore

/// 与已返回的本机查询配套。切换筛选、搜索防抖或跨过午夜时，远端摘要也沿用同一次查询的范围。
struct UsageDisplayScope: Equatable {
    let range: String
    let tool: String?
    let search: String
    let day: Date
    let calendar: Calendar

    init(range: String, tool: String?, search: String, now: Date = Date(), calendar: Calendar = .current) {
        self.range = range
        self.tool = tool
        self.search = search
        self.day = calendar.startOfDay(for: now)
        self.calendar = calendar
    }

    func summaries(_ usage: [CloudUsageDay]) -> RemoteUsagePresentation {
        RemoteUsagePresentation(usage: usage, rangeKey: range, tool: tool, now: day, calendar: calendar)
    }
}

/// 同步层已排除本机并合并同日、同工具的设备快照。保留各设备上报的自然日标签，
/// 不把日汇总转换为本机某个时刻，也不向 SQLite 的会话或用量明细写入数据。
struct RemoteUsagePresentation {
    let rows: [CloudUsageDay]
    let isHourly: Bool
    let tokens: Int64

    init(usage: [CloudUsageDay], rangeKey: String, tool: String?,
         now: Date = Date(), calendar: Calendar = .current) {
        let period = UsagePeriod(key: rangeKey)
        isHourly = period?.span == .day
        guard !usage.isEmpty, let period else {
            rows = []
            tokens = 0
            return
        }

        let days: Range<String>?
        if period.span == .all {
            days = nil
        } else {
            guard let bounds = period.calendarBounds(now: now, calendar: calendar) else {
                rows = []
                tokens = 0
                return
            }
            func dayKey(_ date: Date) -> String {
                String(CachedFormatters.shared.sessionDateTime(date: date, timeZone: calendar.timeZone).prefix(10))
            }
            days = dayKey(bounds.lowerBound)..<dayKey(bounds.upperBound)
        }
        rows = usage.filter { row in
            (tool == nil || row.tool == tool) && (days?.contains(row.day) ?? true)
        }
        tokens = rows.reduce(0) { $0 + $1.tokens }
    }

    /// 本机总量和云端总量各自为非负 Int64。相加后保留完整整数供悬停查看。
    func combinedTokens(local: Int64) -> UInt64 {
        UInt64(clamping: local) + UInt64(clamping: tokens)
    }

    /// 任意源中有未计价事件时，已知小计不能代表全部设备的费用。
    func combinedCost(local: UsageStore.ToolStats) -> Double? {
        guard local.unpriced == 0 else { return nil }
        var amount = local.cost
        for row in rows {
            guard let price = row.cost else { return nil }
            amount += price
        }
        return amount
    }

    func trendPoints(local: [UsageStore.DailyRow]) -> [TrendPoint] {
        var buckets: [String: TrendPoint] = [:]
        for row in local {
            var point = buckets[row.day] ?? TrendPoint(empty: row.day)
            point.input += Double(row.stats.input)
            point.output += Double(row.stats.output)
            point.cacheRead += Double(row.stats.cacheRead)
            point.cacheWrite += Double(row.stats.cacheWrite)
            if row.stats.events > row.stats.unpriced {
                point.cost = (point.cost ?? 0) + row.stats.cost
            }
            if row.stats.unpriced > 0 { point.costIncomplete = true }
            buckets[row.day] = point
        }
        // 今天和历史单日均展示本机小时桶。其他设备只计入当天总计，不能摊入任何小时。
        if !isHourly {
            for row in rows {
                var point = buckets[row.day] ?? TrendPoint(empty: row.day)
                point.otherDeviceTokens = (point.otherDeviceTokens ?? 0) + Double(row.tokens)
                if let price = row.knownCost { point.cost = (point.cost ?? 0) + price }
                if row.cost == nil { point.costIncomplete = true }
                buckets[row.day] = point
            }
        }
        return buckets.values.sorted { $0.id < $1.id }
    }

    func matching(_ search: String) -> [CloudUsageDay] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !rows.isEmpty,
              !L10n.text("云端摘要").localizedCaseInsensitiveContains(query),
              !L10n.text("按天汇总").localizedCaseInsensitiveContains(query),
              !L10n.text("其他设备").localizedCaseInsensitiveContains(query) else { return rows }
        let tools = Set(rows.map(\.tool)).filter {
            $0.localizedCaseInsensitiveContains(query) || toolDisplayName($0).localizedCaseInsensitiveContains(query)
        }
        return rows.filter { tools.contains($0.tool) || $0.day.contains(query) }
    }
}

private extension TrendPoint {
    init(empty day: String) {
        self.init(id: day, day: day, input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: nil)
    }
}

/// 云端摘要与真实会话只共享排序和展示。仅 .local 才有会话 ID、恢复命令和明细。
enum SessionListRow: Identifiable {
    case local(SessionRowModel)
    case remote(CloudUsageDay)

    struct TimeKey: Comparable {
        let day: String
        let timestamp: Int64?

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.day != rhs.day { return lhs.day < rhs.day }
            // 默认倒序时将当日摘要排在本机会话前方，不给它编造小时或分钟。
            switch (lhs.timestamp, rhs.timestamp) {
            case let (.some(left), .some(right)): return left < right
            case (.some, nil): return true
            default: return false
            }
        }
    }

    var localSession: SessionRowModel? {
        if case let .local(row) = self { return row }
        return nil
    }
    var id: String {
        switch self {
        case let .local(row): row.id
        case let .remote(row): "cloud:\(row.id)"
        }
    }
    var title: String {
        switch self {
        case let .local(row): row.title
        case let .remote(row): toolDisplayName(row.tool)
        }
    }
    var toolName: String { localSession?.toolName ?? title }
    var sortTime: TimeKey {
        switch self {
        case let .local(row): TimeKey(day: row.sortDay, timestamp: row.sortTs)
        case let .remote(row): TimeKey(day: row.day, timestamp: nil)
        }
    }
    var tokens: Int64 {
        switch self {
        case let .local(row): row.tokens
        case let .remote(row): row.tokens
        }
    }
    var sortCost: Double {
        switch self {
        case let .local(row): row.sortCost
        case let .remote(row): row.cost ?? -1
        }
    }
    var costLabel: String {
        switch self {
        case let .local(row): row.costLabel
        case let .remote(row): row.cost.map(UIFormat.cost) ?? L10n.text("未计价")
        }
    }
    var sortSpeed: Double { localSession?.sortSpeed ?? -1 }
    var sortTtft: Double { localSession?.sortTtft ?? -1 }
    var activityExact: Int64 { localSession?.activityExact ?? -1 }
}

struct SessionListContent {
    let rows: [SessionListRow]
    let local: [SessionRowModel]
    var cloudCount: Int { rows.count - local.count }

    /// AppKit 在替换表内容后可能仍回传前一批行的选择，尤其是退出账号或清空搜索结果时。
    func summarySelection(_ id: String?) -> String? {
        guard cloudCount > 0, let id, rows.contains(where: { $0.id == id && $0.localSession == nil }) else {
            return nil
        }
        return id
    }

    init(sessions: [UsageStore.SessionRow], cloud: [CloudUsageDay], removedIDs: Set<String>, removed: Bool,
         order: [KeyPathComparator<SessionListRow>], today: String = UIFormat.todayString) {
        self.init(models: sessions.map { SessionRowModel(row: $0, today: today) },
                  cloud: cloud, removedIDs: removedIDs, removed: removed, order: order)
    }

    init(models: [SessionRowModel], cloud: [CloudUsageDay], removedIDs: Set<String>, removed: Bool,
         order: [KeyPathComparator<SessionListRow>]) {
        var items: [SessionListRow] = models.compactMap { session in
            removedIDs.contains(session.id) == removed ? .local(session) : nil
        }
        if !removed {
            items.append(contentsOf: cloud.map(SessionListRow.remote))
        }
        items.sort(using: order)
        rows = items
        local = items.compactMap(\.localSession)
    }
}
