//
//  TrendChart.swift
//  TokenTrackerApp
//
//  使用趋势：每个时间桶一根堆叠柱（Token 四类），成本折线走右轴。
//  桶是离散的小时 / 天，柱形不在两个桶之间虚构过渡值。
//  「今天」按固定 24 小时槽展示（带「此刻」锚线与未到来时段区分），
//  悬停显示该桶的合计、四类明细与成本。
//

import Charts
import SwiftUI
import TokenTrackerCore

/// 每个时间桶跨工具聚合后的用量点
struct TrendPoint: Identifiable, Equatable {
    let id: String
    let day: String
    var input: Double, output: Double
    var cacheRead: Double, cacheWrite: Double
    /// 已计价部分的费用。没有任何可用价格时为 nil，零元仍为有效样本。
    var cost: Double?
    /// 云端仅给出当天总量，单独堆叠，不计入四种本机 Token 的任一种。
    var otherDeviceTokens: Double? = nil
    /// 当天或当小时还有无法计价的用量，不能把小计标为总费用。
    var costIncomplete = false
    /// 「今天」24 小时固定槽中尚未到来的小时。非小时图恒为 false。
    var isFuture: Bool = false
    /// 「今天」24 小时固定槽中当前正在进行的小时。非小时图恒为 false。
    var isCurrent: Bool = false

    var localTokens: Double { input + output + cacheRead + cacheWrite }
    var tokens: Double { localTokens + (otherDeviceTokens ?? 0) }
    var showsLocalBreakdown: Bool { otherDeviceTokens == nil || localTokens > 0 }

    var costTitle: String {
        costIncomplete && cost != nil ? L10n.text("已计价小计") : L10n.text("成本")
    }

    var costDescription: String {
        guard let cost else { return L10n.text("未计价") }
        let value = UIFormat.costPrecise(cost)
        return costIncomplete ? costTitle + " " + value : value
    }

    func value(_ kind: TokenKind) -> Double {
        switch kind {
        case .cacheRead: cacheRead
        case .input: input
        case .cacheWrite: cacheWrite
        case .output: output
        }
    }

    /// Swift Charts 会在每个桶内对折线与圆点的绘图坐标求均值。读屏只使用原始用量与美元费用。
    func accessibilitySummary(isHourly: Bool) -> String {
        let label = isHourly ? TodayTrendBuilder.hourRangeLabel(id) : id
        if isFuture { return label + " · " + L10n.text("未到") }
        func count(_ value: Double) -> String {
            let number = value.formatted(.number.precision(.fractionLength(0)).locale(L10n.locale))
            return L10n.text("\(number) Token")
        }
        var details = [label, count(tokens)]
        if let cost, tokens > 0 || cost > 0 || otherDeviceTokens != nil {
            let amount = cost.formatted(.number.grouping(.never).precision(.fractionLength(2...8)).locale(L10n.locale))
            let dollars = cost > 0 && cost < 1e-8 ? "<$0.00000001" : "$" + amount
            details.append(costTitle + " " + dollars)
        }
        if costIncomplete {
            details.append(L10n.text("未计价"))
        } else if tokens == 0 && (cost ?? 0) == 0 && otherDeviceTokens == nil {
            details.append(L10n.text("无已记录用量"))
        }
        if let remote = otherDeviceTokens {
            details.append(L10n.text("其他设备") + " " + count(remote))
            if tokens > 0 {
                let percent = remote / tokens * 100
                let share = percent > 0 && percent < 0.1 ? "<0.1%" : String(format: "%.1f%%", percent)
                details.append(L10n.text("占比 \(share)"))
            }
        }
        return details.joined(separator: " · ")
    }
}

/// 概览「今天」的纯数据整理与切换规则（无 UI 依赖，便于单元测试）。
enum TodayTrendBuilder {
    /// 将非空小时桶补齐为固定 24 小时槽，只有今天标记当前与未来时段。
    static func daySlots(from points: [TrendPoint],
                         now: Date = Date(),
                         calendar: Calendar = .current,
                         completeDay: Bool = false) -> [TrendPoint] {
        let currentHour = completeDay ? nil : calendar.component(.hour, from: now)
        let byID = Dictionary(points.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        return (0..<24).map { hour in
            let id = String(format: "%02d:00", hour)
            if var existing = byID[id] {
                existing.isFuture = false
                existing.isCurrent = hour == currentHour
                return existing
            }
            return TrendPoint(
                id: id, day: id,
                input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: nil,
                isFuture: currentHour.map { hour > $0 } ?? false,
                isCurrent: hour == currentHour
            )
        }
    }

    /// 只要今天存在已归入小时的用量数据，默认常驻展示脉冲面板（用户仍可手动切到 24 小时柱图）。
    static func shouldUsePulsePanel(activeHourPoints: [TrendPoint]) -> Bool {
        activeHourPoints.contains { $0.tokens > 0 }
    }

    /// 将起止小时桶转为区间标签（如 "00:00" 与 "17:00" → "00:00–18:00"）。
    static func hourSpanLabel(firstBucket: String, lastBucket: String) -> String {
        guard firstBucket.count == 5, firstBucket.hasSuffix(":00"),
              lastBucket.count == 5, lastBucket.hasSuffix(":00"),
              let firstHour = Int(firstBucket.prefix(2)), (0..<24).contains(firstHour),
              let lastHour = Int(lastBucket.prefix(2)), (0..<24).contains(lastHour) else {
            return "\(firstBucket)–\(lastBucket)"
        }
        return String(format: "%02d:00–%02d:00", firstHour, (lastHour + 1) % 24)
    }

    /// 较昨日同刻的整数百分比变化；昨日同刻无数据则返回 nil（不伪造 0% 或 +∞%）。
    static func yesterdayDeltaPercent(todayTokens: Int64, yesterdaySameTimeTokens: Int64?) -> Int? {
        guard let yesterday = yesterdaySameTimeTokens, yesterday > 0 else { return nil }
        let delta = Double(todayTokens - yesterday) / Double(yesterday) * 100
        return Int(exactly: delta.rounded())
    }

    /// 带正负号的百分比文本（如 "+23%"、"-18%"、"0%"）。
    static func signedPercentText(_ percent: Int) -> String {
        if percent > 0 { return "+\(percent)%" }
        return "\(percent)%"
    }

    /// 将 "HH:00" 转为 "HH:00–(HH+1):00" 区间标签。
    static func hourRangeLabel(_ bucket: String) -> String {
        guard bucket.count == 5, bucket.hasSuffix(":00"),
              let hour = Int(bucket.prefix(2)), (0..<24).contains(hour) else { return bucket }
        return String(format: "%02d:00–%02d:00", hour, (hour + 1) % 24)
    }

    /// 当前本地时刻标签（"HH:mm"）。
    static func currentTimeLabel(now: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

/// 跨天周期趋势（近 7 天 / 上 7 天 / 本月 / 上个月 / 全部 / 项目趋势）的纯数据整理与单日判定（无 UI 依赖，便于单元测试）。
enum PeriodTrendBuilder {
    /// 按自然日补齐七天和月度周期的趋势槽位。
    static func calendarDaySlots(from points: [TrendPoint],
                                 rangeKey: String,
                                 now: Date = Date(),
                                 calendar: Calendar = .current) -> [TrendPoint] {
        guard let period = UsagePeriod(key: rangeKey), period.span != .day,
              let bounds = period.calendarBounds(now: now, calendar: calendar) else { return points }

        let byID = Dictionary(points.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        var slots: [TrendPoint] = []
        var generatedIDs = Set<String>()
        var cursor = bounds.lowerBound
        while cursor < bounds.upperBound {
            let id = UIFormat.dayKey(cursor, calendar: calendar)
            generatedIDs.insert(id)
            if let existing = byID[id] {
                slots.append(existing)
            } else {
                slots.append(TrendPoint(
                    id: id, day: id,
                    input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: nil
                ))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }

        let extras = points.filter { !generatedIDs.contains($0.id) }
        if extras.isEmpty { return slots }
        return (slots + extras).sorted { $0.id < $1.id }
    }

    /// 是否存在至少一个 Token > 0 的时间桶。
    static func hasActiveData(in points: [TrendPoint]) -> Bool {
        points.contains { $0.tokens > 0 }
    }

    /// 恰好只有 1 个活跃时间桶（Token > 0）时返回该桶；0 个或 ≥ 2 个返回 nil。
    static func singleActivePoint(in points: [TrendPoint]) -> TrendPoint? {
        var single: TrendPoint?
        for point in points where point.tokens > 0 {
            if single != nil { return nil }
            single = point
        }
        return single
    }

    /// 将 "yyyy-MM-dd" 裁成 "MM-dd"，短标签原样保留。
    static func shortDateLabel(_ id: String) -> String {
        id.count >= 5 ? String(id.suffix(5)) : id
    }

    /// 活动轨底部的起 / 中 / 止日期刻度；不足 2 槽返回 nil。
    static func railAxisLabels(for slots: [TrendPoint]) -> (start: String, mid: String?, end: String)? {
        guard slots.count >= 2, let first = slots.first, let last = slots.last else { return nil }
        let start = shortDateLabel(first.id)
        let end = shortDateLabel(last.id)
        let mid = slots.count >= 5 ? shortDateLabel(slots[slots.count / 2].id) : nil
        return (start, mid, end)
    }
}

/// 坐标轴取整与刻度文字（纯函数，便于测试）。
enum TrendScale {
    /// 对图表数值直接使用紧凑格式。Double(Int64.max) 向上舍入，转回 Int64 会越界。
    static func compactTokens(_ value: Double, yi: Bool) -> String {
        MenuBarFmt.fmtTokens(value, yi: yi && !L10n.isEnglish)
    }

    /// 向上取到 4 等分后仍是整齐数字的上限。
    static func niceCeiling(_ value: Double) -> Double {
        guard value > 0, value.isFinite else { return 1 }
        let magnitude = pow(10, floor(log10(value)))
        let steps: [Double] = [1, 1.2, 1.6, 2, 2.4, 3.2, 4, 6, 8, 10]
        let normalized = value / magnitude
        let step = steps.first { $0 >= normalized - 1e-9 } ?? 10
        return step * magnitude
    }

    static func ticks(top: Double) -> [Double] {
        (0...4).map { top * Double($0) / 4 }
    }

    /// 轴上的 Token 刻度：中文开启「亿」时用 万 / 亿，其余用 K / M / B；去掉多余的 0。
    static func tokenLabel(_ value: Double, yi: Bool) -> String {
        func trimmed(_ x: Double) -> String {
            let text = String(format: "%.1f", x)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }
        if value <= 0 { return "0" }
        if yi && !L10n.isEnglish {
            if value >= 1e8 { return trimmed(value / 1e8) + "亿" }
            if value >= 1e4 { return trimmed(value / 1e4) + "万" }
            return trimmed(value)
        }
        if value >= 1e9 { return trimmed(value / 1e9) + "B" }
        if value >= 1e6 { return trimmed(value / 1e6) + "M" }
        if value >= 1e3 { return trimmed(value / 1e3) + "K" }
        return trimmed(value)
    }

    static func costLabel(_ value: Double) -> String {
        value <= 0 ? "$0" : String(format: "$%g", value)
    }
}

/// 有价格依据的桶连成小计线。不跨过完全缺价或没有记录的桶，单独的样本保留为点。
struct TrendCostSeries {
    struct Sample: Identifiable {
        let id: String
        let cost: Double
        let group: Int
    }
    private(set) var lines = [Sample]()
    private(set) var dots = [Sample]()
    private(set) var maximum: Double = 0
    var hasSamples: Bool { !lines.isEmpty || !dots.isEmpty }

    static func legendTitle(for points: [TrendPoint]) -> String? {
        guard points.contains(where: { $0.cost != nil }) else { return nil }
        return points.contains(where: \.costIncomplete) ? L10n.text("已计价小计") : L10n.text("成本")
    }

    init(points: [TrendPoint], fixedDay: Bool) {
        for (group, run) in points.split(whereSeparator: { $0.cost == nil }).enumerated() {
            for point in run {
                guard let cost = point.cost else { continue }
                maximum = max(maximum, cost)
                let sample = Sample(id: point.id, cost: cost, group: group)
                if run.count > 1 { lines.append(sample) }
                if fixedDay || points.count <= 31 || run.count == 1 { dots.append(sample) }
            }
        }
    }
}

struct TrendChart: View, Equatable {
    @ObservedObject private var language = LanguageManager.shared
    let points: [TrendPoint]
    /// 小时粒度（今天）x 标签保留 "HH:00"；天粒度裁成 "MM-dd"
    let isHourly: Bool
    let yi: Bool
    /// 「今天」24 小时固定槽的当前时刻标签（如 "00:12"）；非今天为 nil。
    var currentTimeLabel: String? = nil

    nonisolated static func == (lhs: TrendChart, rhs: TrendChart) -> Bool {
        lhs.points == rhs.points
            && lhs.isHourly == rhs.isHourly
            && lhs.yi == rhs.yi
            && lhs.currentTimeLabel == rhs.currentTimeLabel
    }

    @State private var hoverID: String?

    private struct Segment: Identifiable {
        let id: String
        let bucket: String
        let color: Color
        let value: Double
    }

    private var isFixedDayTimeline: Bool {
        isHourly && points.count == 24
    }

    nonisolated static func barWidthDimension(count: Int, isFixedDayTimeline: Bool) -> MarkDimension {
        if isFixedDayTimeline { return .ratio(0.66) }
        switch count {
        case ...2: return .fixed(44)
        case 3: return .fixed(40)
        case 4: return .fixed(36)
        case 5: return .fixed(32)
        default: return .ratio(0.62)
        }
    }

    private func label(_ bucket: String) -> String {
        isHourly ? bucket : String(bucket.suffix(5))
    }

    /// x 轴：固定 24 小时用整齐 4 小时刻度；其他 8 个桶以内全部标注，更多均分 6 个。
    private var axisBuckets: [String] {
        if isFixedDayTimeline {
            return ["00:00", "04:00", "08:00", "12:00", "16:00", "20:00", "23:00"]
        }
        let n = points.count
        guard n > 8 else { return points.map(\.id) }
        return (0..<6).map { points[$0 * (n - 1) / 5].id }
    }

    private var currentBoundaryID: String? {
        guard isFixedDayTimeline, currentTimeLabel != nil else { return nil }
        return points.first(where: \.isCurrent)?.id ?? points.last(where: { !$0.isFuture })?.id
    }

    var body: some View {
        let fixedDay = isFixedDayTimeline
        if !fixedDay && !PeriodTrendBuilder.hasActiveData(in: points) {
            EmptyTrendPanel(title: L10n.text("暂无数据"), slots: points)
        } else if !fixedDay, let only = PeriodTrendBuilder.singleActivePoint(in: points),
                  only.otherDeviceTokens == nil {
            SingleBucketTrendView(point: only, periodSlots: points, yi: yi)
        } else {
            chartBody(fixedDay: fixedDay)
                .accessibilityRepresentation {
                    // 一根柱对应一个辅助功能元素，位置与时间顺序一致。仅替换语义树，保留原图和悬停区域。
                    HStack(spacing: 0) {
                        ForEach(points) { point in
                            Rectangle()
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(Text(verbatim: point.accessibilitySummary(isHourly: isHourly)))
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text(L10n.text("使用趋势")))
                }
        }
    }

    @ViewBuilder
    private func chartBody(fixedDay: Bool) -> some View {
        let elapsed = fixedDay ? points.filter { !$0.isFuture } : points
        let segSource = fixedDay ? elapsed.filter { $0.tokens > 0 } : points
        let segments: [Segment] = segSource.flatMap { point in
            var values = TokenKind.allCases.map {
                Segment(id: "\(point.id)|\($0.rawValue)", bucket: point.id,
                        color: $0.color, value: point.value($0))
            }
            if let remote = point.otherDeviceTokens {
                values.append(Segment(id: "\(point.id)|cloud", bucket: point.id,
                                      color: .teal, value: remote))
            }
            return values
        }
        let top = TrendScale.niceCeiling(elapsed.map(\.tokens).max() ?? 0)
        let costs = TrendCostSeries(points: elapsed, fixedDay: fixedDay)
        let costTop = TrendScale.niceCeiling(costs.maximum)
        let hasCost = costs.hasSamples
        let axisValues = axisBuckets
        let visibleAxisSet = Set(axisValues)
        let domain = points.map(\.id)
        let pointByID = Dictionary(points.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let barWidth = Self.barWidthDimension(count: points.count, isFixedDayTimeline: fixedDay)

        Chart {
            ForEach(segments) { segment in
                BarMark(x: .value("bucket", segment.bucket),
                        y: .value("tokens", segment.value),
                        width: barWidth)
                    .foregroundStyle(segment.color.opacity(
                        hoverID == nil || hoverID == segment.bucket ? 0.9 : 0.42))
            }
            if hasCost {
                ForEach(costs.lines) { sample in
                    LineMark(x: .value("bucket", sample.id),
                             y: .value("cost", sample.cost / costTop * top),
                             series: .value("series", sample.group))
                        .foregroundStyle(Color.costSeries)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                }
                ForEach(costs.dots) { point in
                    PointMark(x: .value("bucket", point.id),
                              y: .value("cost", point.cost / costTop * top))
                        .foregroundStyle(Color.costSeries)
                        .symbolSize(hoverID == point.id ? 46 : (costs.dots.count == 1 ? 34 : 18))
                }
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: 0...top)
        .chartLegend(.hidden)
        .chartXAxis {
            AxisMarks(values: axisValues) { value in
                if let bucket = value.as(String.self), visibleAxisSet.contains(bucket) {
                    // 密集日期的首尾只有半个槽的外侧空间，沿图内方向排版完整标签。
                    let anchor: UnitPoint = points.count <= 8 ? .top
                        : bucket == axisValues.first ? .topLeading
                        : bucket == axisValues.last ? .topTrailing : .top
                    AxisValueLabel(anchor: anchor) {
                        Text(label(bucket)).font(.caption2).fixedSize()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: TrendScale.ticks(top: top)) { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                AxisValueLabel {
                    if let v = value.as(Double.self) {
                        Text(TrendScale.tokenLabel(v, yi: yi)).font(.caption2)
                    }
                }
            }
            if hasCost {
                AxisMarks(position: .trailing, values: costs.maximum == 0 ? [0.0] : TrendScale.ticks(top: top)) { value in
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(TrendScale.costLabel(v / top * costTop))
                                .font(.caption2)
                                .foregroundStyle(Color.costSeries)
                        }
                    }
                }
            }
        }
        .chartBackground { proxy in
            if fixedDay {
                GeometryReader { geo in
                    dayTimelineBackdrop(proxy: proxy, geo: geo)
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    if fixedDay {
                        nowPillOverlay(proxy: proxy, geo: geo)
                            .allowsHitTesting(false)
                    }
                    TrendChartHoverOverlay(
                        proxy: proxy,
                        geo: geo,
                        pointByID: pointByID,
                        isHourly: isHourly,
                        yi: yi,
                        hoverID: $hoverID
                    )
                }
            }
        }
        .padding(.top, fixedDay ? 14 : 0)
        .frame(height: 220)
        // 桶是离散的小时 / 天：禁止隐式柱形/轴插值，切换「今天 ↔ 近 7 天」单帧直出不卡顿。
        .transaction { $0.animation = nil }
        .onChange(of: points) { _, _ in
            if hoverID != nil { hoverID = nil }
        }
    }

    // ------------------------------------------------------ 24h 辅助层 ----

    @ViewBuilder
    private func dayTimelineBackdrop(proxy: ChartProxy, geo: GeometryProxy) -> some View {
        if let plotAnchor = proxy.plotFrame {
            let frame = geo[plotAnchor]
            let boundaryX: CGFloat? = currentBoundaryID.flatMap { id in
                proxy.positionRange(forX: id).map { frame.origin.x + $0.upperBound }
            }
            ZStack(alignment: .topLeading) {
                // 未到来时段的极淡底色（位于当前小时槽右侧，不切割当前柱体）
                if let boundaryX, points.contains(where: \.isFuture), boundaryX < frame.maxX {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.025))
                        .frame(width: max(0, frame.maxX - boundaryX), height: frame.height)
                        .offset(x: boundaryX, y: frame.minY)
                }

                // 0 用量已过小时与未来小时的底部基线刻度
                ForEach(points) { point in
                    if point.tokens <= 0, let range = proxy.positionRange(forX: point.id) {
                        let slotW = max(2, (range.upperBound - range.lowerBound) * 0.66)
                        let midX = frame.origin.x + (range.lowerBound + range.upperBound) / 2
                        Capsule()
                            .fill(point.isFuture ? Color.primary.opacity(0.05) : Color.primary.opacity(0.09))
                            .frame(width: slotW, height: point.isFuture ? 2.5 : 1.5)
                            .offset(x: midX - slotW / 2, y: frame.maxY - (point.isFuture ? 2.5 : 1.5))
                    }
                }

                // 「此刻」竖向虚线
                if let boundaryX {
                    let clampedX = min(max(boundaryX, frame.minX + 1), frame.maxX - 1)
                    Path { path in
                        path.move(to: CGPoint(x: clampedX, y: frame.minY))
                        path.addLine(to: CGPoint(x: clampedX, y: frame.maxY))
                    }
                    .stroke(Color.brand.opacity(0.7),
                            style: StrokeStyle(lineWidth: 1.2, dash: [3, 2.5]))
                }
            }
        }
    }

    @ViewBuilder
    private func nowPillOverlay(proxy: ChartProxy, geo: GeometryProxy) -> some View {
        if let plotAnchor = proxy.plotFrame,
           let boundaryID = currentBoundaryID,
           let range = proxy.positionRange(forX: boundaryID),
           let timeText = currentTimeLabel {
            let frame = geo[plotAnchor]
            let labelText = L10n.text("此刻 \(timeText)")
            let pillWidth: CGFloat = max(56, CGFloat(labelText.count) * 7.5 + 14)
            let maxX = max(frame.minX, frame.maxX - pillWidth)
            let targetX = frame.origin.x + range.upperBound - pillWidth / 2
            let clampedX = min(max(targetX, frame.minX), maxX)
            Text(labelText)
                .font(.system(size: 9.5, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(Color.brand)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.brand.opacity(0.14), in: Capsule())
                .offset(x: clampedX, y: max(-14, frame.minY - 17))
        }
    }
}

/// 独立的悬停捕获与浮卡层：hoverLocation 只在此子视图内变化，绝不触发父级 Swift Charts 重建；
/// 窗口滚动期间直接屏蔽悬停更新，避免 120Hz 滚动帧中反复重算图表与浮卡。
private struct TrendChartHoverOverlay: View {
    let proxy: ChartProxy
    let geo: GeometryProxy
    let pointByID: [String: TrendPoint]
    let isHourly: Bool
    let yi: Bool
    @Binding var hoverID: String?

    @State private var hoverLocation: CGPoint = .zero
    @State private var tokenBox = HoverTokenBox()

    private func label(_ bucket: String) -> String {
        isHourly ? bucket : String(bucket.suffix(5))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        guard !ScrollActivity.shared.isScrolling else { return }
                        guard let frame = proxy.plotFrame.map({ geo[$0] }) else { return }
                        let nextID: String?
                        if let bucket = proxy.value(atX: location.x - frame.origin.x, as: String.self),
                           let pt = pointByID[bucket],
                           !pt.isFuture {
                            nextID = bucket
                        } else {
                            nextID = nil
                        }
                        if hoverID != nextID { hoverID = nextID }
                        if nextID != nil {
                            if abs(location.x - hoverLocation.x) >= 1 || abs(location.y - hoverLocation.y) >= 1 {
                                hoverLocation = location
                            }
                            tokenBox.setActive(true) {
                                if hoverID != nil { hoverID = nil }
                            }
                        } else {
                            tokenBox.unregister()
                        }
                    case .ended:
                        tokenBox.unregister()
                        if hoverID != nil { hoverID = nil }
                    }
                }
                .onDisappear {
                    tokenBox.unregister()
                }
            if let hoverID, let point = pointByID[hoverID], !point.isFuture {
                tooltip(for: point, in: geo.size)
            }
        }
    }

    private func tooltip(for point: TrendPoint, in size: CGSize) -> some View {
        let cardWidth: CGFloat = 176
        let cardHeight: CGFloat = point.otherDeviceTokens == nil ? 138 : 158
        let x = min(max(hoverLocation.x + 14, 4), max(size.width - cardWidth - 4, 4))
        let y = min(max(hoverLocation.y - cardHeight - 10, 4),
                    max(size.height - cardHeight - 4, 4))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(isHourly ? TodayTrendBuilder.hourRangeLabel(point.id) : label(point.id))
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 8)
                Text(TrendScale.compactTokens(point.tokens, yi: yi))
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            Divider()
            if point.showsLocalBreakdown {
                ForEach(TokenKind.allCases) { kind in
                    tooltipRow(kind.title, color: kind.color,
                               value: TrendScale.compactTokens(point.value(kind), yi: yi))
                }
            }
            if let remote = point.otherDeviceTokens {
                tooltipRow(L10n.text("其他设备"), color: .teal, value: TrendScale.compactTokens(remote, yi: yi))
            }
            if let cost = point.cost {
                tooltipRow(point.costTitle, color: .costSeries, value: UIFormat.costPrecise(cost))
            } else if point.costIncomplete {
                tooltipRow(point.costTitle, color: .costSeries, value: L10n.text("未计价"))
            }
        }
        .padding(9)
        .frame(width: cardWidth, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.cardBorder))
        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
        .offset(x: x, y: y)
        .allowsHitTesting(false)
    }

    private func tooltipRow(_ name: String, color: Color, value: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(name).font(.caption2).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).font(.caption2.monospacedDigit())
        }
    }
}
