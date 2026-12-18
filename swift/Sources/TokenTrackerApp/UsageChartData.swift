// 项目、模型和会话图表共用的展示数据。数值均来自查询快照。
import Foundation
import TokenTrackerCore

// ------------------------------------------------------------------ 数据模型 ----

/// 只在模型数据变化时汇总同一查询的各行。费用保持原始模型顺序相加，速度按计时样本加权。
struct ModelSummary {
    private(set) var primary: UsageStore.ModelRow?
    private(set) var totals = UsageTotals()
    private(set) var activeCount = 0
    let agentCount: Int

    init(rows: [UsageStore.ModelRow]) {
        var agents = Set<String>()
        for row in rows {
            let s = row.stats
            agents.insert(row.tool)
            if primary == nil || s.tokens > (primary?.stats.tokens ?? 0) { primary = row }
            if s.tokens > 0 { activeCount += 1 }
            totals.input += s.input
            totals.output += s.output
            totals.cacheRead += s.cacheRead
            totals.cacheWrite += s.cacheWrite
            totals.records += s.events
            totals.unpriced += s.unpriced
            totals.cost += s.cost
            totals.timedOutput += s.timedOutput
            totals.timedDurationMs += s.timedDurationMs
            totals.timedEvents += s.timedEvents
            totals.ttftSumMs += s.ttftSumMs
            totals.ttftEvents += s.ttftEvents
        }
        agentCount = agents.count
    }
}

enum UsageChartMetric: String, CaseIterable, Identifiable {
    case tokens
    case cost

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tokens: "Tokens"
        case .cost: L10n.text("费用")
        }
    }
}

struct UsageDonutSlice: Identifiable, Equatable {
    let id: String
    let label: String
    let subtitle: String?
    let value: Double
    let share: Double
    let tokens: Int64
    let costText: String
    /// 分类索引（0...5 为主题色板，-1 为中性灰，用于「其他」或「未归属」）。
    let colorIndex: Int
    let isOther: Bool
    /// 点击时的业务目标 ID（例如项目 ID 或模型名）；nil 表示不可点击（如「其他」）。
    let targetID: String?
}

struct UsageDonutData: Equatable {
    let slices: [UsageDonutSlice]
    let totalValue: Double
    let totalTokens: Int64
    let totalCost: Double
    let itemCount: Int
    let unpricedItemCount: Int
}

struct TokenMixItem: Identifiable, Equatable {
    let id: String
    let label: String
    let subtitle: String?
    let input: Int64
    let output: Int64
    let cacheRead: Int64
    let cacheWrite: Int64
    let costText: String
    let targetID: String?

    var tokens: Int64 { input + output + cacheRead + cacheWrite }
    var inputSideTokens: Int64 { input + cacheRead + cacheWrite }
    var cacheHitRate: Double? {
        guard inputSideTokens > 0 else { return nil }
        return Double(cacheRead) / Double(inputSideTokens) * 100
    }

    func value(for kind: TokenKind) -> Int64 {
        switch kind {
        case .cacheRead: cacheRead
        case .input: input
        case .cacheWrite: cacheWrite
        case .output: output
        }
    }
}

struct CacheHitItem: Identifiable, Equatable {
    let id: String
    let label: String
    let subtitle: String?
    let tool: String
    let hitRate: Double
    let cacheRead: Int64
    let inputSideTokens: Int64
    let targetID: String?
}

struct SessionAgentSlice: Identifiable, Equatable {
    let tool: String
    let sessions: Int
    let tokens: Int64
    let share: Double
    var id: String { tool }
}

// ------------------------------------------------------------------ 纯聚合逻辑 ----

/// 项目与模型共用同一套排名和合并规则。只为实际显示的行格式化名称和费用。
private protocol UsageChartRow {
    var chartTokens: Int64 { get }
    var chartCost: Double { get }
    var chartRecords: Int64 { get }
    var chartUnpriced: Int64 { get }
    var mixItem: TokenMixItem { get }
}

private extension UsageChartRow {
    var fullyUnpriced: Bool { chartRecords > 0 && chartRecords == chartUnpriced }
}

extension ProjectSummary: UsageChartRow {
    fileprivate var chartTokens: Int64 { totals.tokens }
    fileprivate var chartCost: Double { totals.cost }
    fileprivate var chartRecords: Int64 { totals.records }
    fileprivate var chartUnpriced: Int64 { totals.unpriced }
    fileprivate var mixItem: TokenMixItem {
        TokenMixItem(id: id, label: projectDisplayName(self), subtitle: L10n.text("\(totals.sessions) 个会话"),
                     input: totals.input, output: totals.output, cacheRead: totals.cacheRead,
                     cacheWrite: totals.cacheWrite, costText: UIFormat.costLabel(totals), targetID: id)
    }
}

extension UsageStore.ModelRow: UsageChartRow {
    fileprivate var chartTokens: Int64 { stats.tokens }
    fileprivate var chartCost: Double { stats.cost }
    fileprivate var chartRecords: Int64 { stats.events }
    fileprivate var chartUnpriced: Int64 { stats.unpriced }
    fileprivate var mixItem: TokenMixItem {
        TokenMixItem(id: "\(tool)|\(model)", label: UIFormat.modelDisplayName(model), subtitle: toolDisplayName(tool),
                     input: stats.input, output: stats.output, cacheRead: stats.cacheRead,
                     cacheWrite: stats.cacheWrite, costText: UIFormat.sessionCost(stats), targetID: model)
    }
}

enum UsageChartBuilder {
    static func projectDonut(projects: [ProjectSummary], metric: UsageChartMetric,
                             maxSlices: Int = 5) -> UsageDonutData {
        donut(projects, metric: metric, maxSlices: maxSlices)
    }

    static func modelDonut(rows: [UsageStore.ModelRow], metric: UsageChartMetric,
                           maxSlices: Int = 5) -> UsageDonutData {
        donut(rows, metric: metric, maxSlices: maxSlices)
    }

    private static func donut<Row: UsageChartRow>(_ rows: [Row], metric: UsageChartMetric,
                                                   maxSlices: Int) -> UsageDonutData {
        var unpriced = 0
        var ranked = rows.filter { row in
            guard row.chartTokens > 0 else { return false }
            if row.fullyUnpriced { unpriced += 1 }
            return metric == .tokens || (!row.fullyUnpriced && row.chartCost > 0)
        }
        switch metric {
        case .tokens: ranked.sort { $0.chartTokens > $1.chartTokens }
        case .cost: ranked.sort { $0.chartCost > $1.chartCost }
        }
        let totalTokens = ranked.reduce(Int64(0)) { $0 + $1.chartTokens }
        let totalCost = ranked.reduce(0.0) { $0 + $1.chartCost }
        let total = metric == .tokens ? Double(totalTokens) : totalCost
        // 只剩一项时完整展示。合并尾部不生成可点击的目标，也不把未计价画成零费用。
        let limit = max(0, maxSlices)
        let split = ranked.count - limit > 1 ? limit : ranked.count
        var palette = 0
        var slices = ranked.prefix(split).map { row in
            let item = row.mixItem
            let value = metric == .tokens ? Double(row.chartTokens) : row.chartCost
            let neutral = item.id == "unassigned"
            defer { if !neutral { palette += 1 } }
            return UsageDonutSlice(id: item.id, label: item.label, subtitle: item.subtitle,
                                   value: value, share: value / total, tokens: row.chartTokens,
                                   costText: item.costText, colorIndex: neutral ? -1 : palette,
                                   isOther: false, targetID: item.targetID)
        }
        let tail = ranked.dropFirst(split)
        if !tail.isEmpty {
            let tokens = tail.reduce(Int64(0)) { $0 + $1.chartTokens }
            let cost = tail.reduce(0.0) { $0 + $1.chartCost }
            let value = metric == .tokens ? Double(tokens) : cost
            let priced = tail.contains { $0.chartRecords > 0 && !$0.fullyUnpriced }
            slices.append(UsageDonutSlice(id: "__other__", label: L10n.text("其他 (\(tail.count))"),
                subtitle: nil, value: value, share: value / total, tokens: tokens,
                costText: priced ? UIFormat.cost(cost) : L10n.text("未计价"),
                colorIndex: -1, isOther: true, targetID: nil))
        }
        return UsageDonutData(slices: slices, totalValue: total, totalTokens: totalTokens,
                              totalCost: totalCost, itemCount: ranked.count, unpricedItemCount: unpriced)
    }

    static func projectMix(projects: [ProjectSummary], limit: Int = 6) -> [TokenMixItem] {
        mix(projects, limit: limit)
    }

    static func modelMix(rows: [UsageStore.ModelRow], limit: Int = 6) -> [TokenMixItem] {
        mix(rows, limit: limit)
    }

    private static func mix<Row: UsageChartRow>(_ rows: [Row], limit: Int) -> [TokenMixItem] {
        rows.filter { $0.chartTokens > 0 }.sorted { $0.chartTokens > $1.chartTokens }
            .prefix(max(0, limit)).map(\.mixItem)
    }

    /// 仅包含存在输入侧 Token 的模型；缺失输入侧的模型不伪造 0% 命中率。
    static func cacheHitItems(rows: [UsageStore.ModelRow], limit: Int = 6) -> [CacheHitItem] {
        rows
            .filter { $0.stats.inputSideTokens > 0 }
            .sorted { $0.stats.tokens > $1.stats.tokens }
            .prefix(limit)
            .compactMap { row -> CacheHitItem? in
                guard let rate = row.stats.cacheHitRate else { return nil }
                return CacheHitItem(
                    id: "\(row.tool)|\(row.model)",
                    label: UIFormat.modelDisplayName(row.model),
                    subtitle: toolDisplayName(row.tool),
                    tool: row.tool,
                    hitRate: rate,
                    cacheRead: row.stats.cacheRead,
                    inputSideTokens: row.stats.inputSideTokens,
                    targetID: row.model
                )
            }
            .sorted { $0.hitRate > $1.hitRate }
    }

    /// 按顺时针 12 点起始的极坐标命中测试（匹配 Swift Charts SectorMark）。
    static func sliceID(at point: CGPoint, in size: CGSize,
                        slices: [UsageDonutSlice],
                        innerRatio: CGFloat = 0.56) -> String? {
        guard !slices.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let radius = min(size.width, size.height) / 2
        let dx = point.x - size.width / 2
        let dy = point.y - size.height / 2
        let dist = hypot(dx, dy)
        guard dist >= radius * innerRatio, dist <= radius else { return nil }

        let total = slices.reduce(0.0) { $0 + max($1.value, 0) }
        guard total > 0 else { return nil }

        var angle = atan2(dy, dx) + .pi / 2
        if angle < 0 { angle += 2 * .pi }
        let fraction = Double(angle / (2 * .pi))

        var cursor = 0.0
        for slice in slices {
            let next = cursor + max(slice.value, 0) / total
            if fraction < next || slice.id == slices.last?.id {
                return slice.id
            }
            cursor = next
        }
        return slices.last?.id
    }

    /// 会话页按 Agent 汇总占比。
    static func sessionAgentSummary(rows: [SessionRowModel]) -> [SessionAgentSlice] {
        var counts: [String: (sessions: Int, tokens: Int64)] = [:]
        var totalTokens: Int64 = 0
        for row in rows {
            let cur = counts[row.tool] ?? (0, 0)
            counts[row.tool] = (cur.sessions + 1, cur.tokens + row.tokens)
            totalTokens += row.tokens
        }
        let totalSessions = max(rows.count, 1)
        return counts.map { tool, agg in
            let share = totalTokens > 0
                ? Double(agg.tokens) / Double(totalTokens)
                : Double(agg.sessions) / Double(totalSessions)
            return SessionAgentSlice(tool: tool, sessions: agg.sessions, tokens: agg.tokens, share: share)
        }
        .sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.sessions > $1.sessions }
    }

    /// 会话页汇总指标，严格区分未计价与零值。
    static func sessionTotals(rows: [SessionRowModel]) -> (tokens: Int64, costText: String) {
        let tokens = rows.reduce(Int64(0)) { $0 + $1.tokens }
        let events = rows.reduce(Int64(0)) { $0 + $1.stats.events }
        let unpriced = rows.reduce(Int64(0)) { $0 + $1.stats.unpriced }
        let cost = rows.reduce(0.0) { $0 + $1.cost }
        let costText: String
        if events == 0 {
            costText = "—"
        } else if unpriced == events {
            costText = L10n.text("未计价")
        } else {
            costText = UIFormat.cost(cost)
        }
        return (tokens, costText)
    }
}
