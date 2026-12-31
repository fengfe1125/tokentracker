//
//  UsageChartsView.swift
//  TokenTrackerApp
//
//  用量页可视化：
//  - UsageDonutCard：项目 / 模型占比环形图（Tokens / 费用切换，悬停高亮 + 点击下钻）
//  - TokenMixBarCard：Top 项目 / 模型四类 Token 堆叠横条图（悬停明细 + 点击下钻）
//  - CacheHitComparisonCard：模型输入侧缓存命中率对比图
//  - SessionSummaryDock：会话页底部可收起的分布可视化（Agent 构成 + 高消耗会话对比）
//

import Charts
import SwiftUI
import TokenTrackerCore

// ------------------------------------------------------------------ 通用配色与切换 ----

private enum DonutPalette {
    static let colors: [Color] = [.brand, .blue, .teal, .orange, .pink, .mint]

    static func color(for slice: UsageDonutSlice) -> Color {
        guard slice.colorIndex >= 0 else { return Color.secondary.opacity(0.45) }
        return colors[slice.colorIndex % colors.count]
    }
}

/// 卡片标题栏用的紧凑双项切换（Tokens / 费用），沿用 PageControl 质感但高度更轻巧。
struct CompactMetricToggle: View {
    @Binding var metric: UsageChartMetric

    var body: some View {
        HStack(spacing: 2) {
            ForEach(UsageChartMetric.allCases) { item in
                let selected = metric == item
                Button {
                    guard metric != item else { return }
                    metric = item
                } label: {
                    Text(item.title)
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 8)
                        .frame(height: 20)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(PageControl.pillSurface)
                                    .overlay(Capsule().strokeBorder(PageControl.pillBorder, lineWidth: 0.5))
                                    .shadow(color: PageControl.pillShadow, radius: 1, y: 0.5)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(PageControl.trackFill, in: Capsule())
        .overlay(Capsule().strokeBorder(PageControl.trackBorder, lineWidth: 0.5))
        .fixedSize()
    }
}

// ------------------------------------------------------------------ 1. 环形占比卡 ----

struct UsageDonutCard: View {
    @ObservedObject private var language = LanguageManager.shared
    let title: String
    let centerSubtitle: String
    let data: UsageDonutData
    @Binding var metric: UsageChartMetric
    let yi: Bool
    var onSelect: ((String) -> Void)? = nil

    @State private var hoveredID: String?
    @State private var hoverToken = HoverTokenBox()

    private var hoveredSlice: UsageDonutSlice? {
        guard let hoveredID else { return nil }
        return data.slices.first { $0.id == hoveredID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            CardHeader(title: title) {
                CompactMetricToggle(metric: $metric)
            }

            if data.slices.isEmpty {
                emptyMetricState
            } else {
                AdaptiveLayout(.fixedLeading(
                    leadingWidth: 162,
                    minTrailingWidth: 180,
                    spacing: 18,
                    verticalSpacing: 14,
                    horizontalAlignment: .center,
                    stackCenterLeading: true
                )) {
                    donutCanvas
                    legendList.frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if metric == .cost, data.unpricedItemCount > 0, !data.slices.isEmpty {
                Text(L10n.text("已排除 \(data.unpricedItemCount) 项未计价数据"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
        .onChange(of: data) { _, _ in
            hoverToken.unregister()
            if hoveredID != nil { hoveredID = nil }
        }
        .onDisappear { hoverToken.unregister() }
    }

    private var emptyMetricState: some View {
        VStack(spacing: 6) {
            Image(systemName: metric == .cost ? "dollarsign.circle" : "chart.pie")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(metric == .cost ? L10n.text("当前范围暂无已计价数据") : L10n.text("暂无数据"))
                .font(.callout)
                .foregroundStyle(.secondary)
            if metric == .cost, data.unpricedItemCount > 0 {
                Text(L10n.text("共 \(data.unpricedItemCount) 项未计价"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 162)
    }

    private var donutCanvas: some View {
        Chart(data.slices) { slice in
            SectorMark(
                angle: .value("value", slice.value),
                innerRadius: .ratio(0.62),
                outerRadius: hoveredID == slice.id ? .ratio(1.0) : .ratio(0.93),
                angularInset: data.slices.count > 1 ? 1.8 : 0
            )
            .cornerRadius(4)
            .foregroundStyle(DonutPalette.color(for: slice).opacity(
                hoveredID == nil || hoveredID == slice.id ? 0.92 : 0.36
            ))
        }
        .chartLegend(.hidden)
        .frame(width: 162, height: 162)
        .overlay { centerReadout.allowsHitTesting(false) }
        .overlay {
            GeometryReader { geo in
                Color.clear
                    .contentShape(Circle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard !ScrollActivity.shared.isScrolling else { return }
                            let next = UsageChartBuilder.sliceID(
                                at: location, in: geo.size, slices: data.slices)
                            if hoveredID != next { hoveredID = next }
                            hoverToken.setActive(next != nil) {
                                if hoveredID != nil { hoveredID = nil }
                            }
                        case .ended:
                            hoverToken.unregister()
                            if hoveredID != nil { hoveredID = nil }
                        }
                    }
                    .onTapGesture {
                        if let target = hoveredSlice?.targetID {
                            onSelect?(target)
                        }
                    }
            }
        }
        .transaction { $0.animation = nil }
    }

    private var centerReadout: some View {
        VStack(spacing: 2) {
            if let slice = hoveredSlice {
                Text(slice.label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 86)
                Text(formatShare(slice.share))
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(metric == .tokens ? UIFormat.compact(slice.tokens, yi: yi) : slice.costText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(L10n.text("合计"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(metric == .tokens
                     ? UIFormat.compact(data.totalTokens, yi: yi)
                     : UIFormat.cost(data.totalCost))
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .frame(maxWidth: 90)
                Text(centerSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private var legendList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(data.slices) { slice in
                let isHovered = hoveredID == slice.id
                let clickable = slice.targetID != nil && onSelect != nil
                Button {
                    if let target = slice.targetID { onSelect?(target) }
                } label: {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(DonutPalette.color(for: slice))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(slice.label)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let subtitle = slice.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        Text(formatShare(slice.share))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(metric == .tokens ? UIFormat.compact(slice.tokens, yi: yi) : slice.costText)
                            .font(.callout.monospacedDigit().weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(minWidth: 52, alignment: .trailing)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isHovered ? Color.primary.opacity(0.06) : .clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!clickable)
                .onHover { active in
                    if active {
                        guard !ScrollActivity.shared.isScrolling else { return }
                        if hoveredID != slice.id { hoveredID = slice.id }
                        hoverToken.setActive(true) {
                            if hoveredID != nil { hoveredID = nil }
                        }
                    } else if hoveredID == slice.id {
                        hoverToken.unregister()
                        hoveredID = nil
                    }
                }
                .help("\(slice.label) · \(UIFormat.compact(slice.tokens, yi: yi)) · \(slice.costText)")
            }
        }
    }

    private func formatShare(_ share: Double) -> String {
        let pct = share * 100
        if pct > 0 && pct < 0.1 { return "<0.1%" }
        return String(format: "%.1f%%", pct)
    }
}

// ------------------------------------------------------------------ 2. Token 四类堆叠横条 ----

struct TokenMixBarCard: View {
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let items: [TokenMixItem]
    let totalCount: Int
    let yi: Bool
    var onSelect: ((String) -> Void)? = nil

    @State private var hoveredID: String?

    private struct BarSegment: Identifiable {
        let id: String
        let itemID: String
        let kind: TokenKind
        let value: Double
    }

    private var segments: [BarSegment] {
        items.flatMap { item in
            TokenKind.allCases.map { kind in
                BarSegment(id: "\(item.id)|\(kind.rawValue)",
                           itemID: item.id,
                           kind: kind,
                           value: Double(item.value(for: kind)))
            }
        }
    }

    private var xTop: Double {
        TrendScale.niceCeiling(Double(items.map(\.tokens).max() ?? 0))
    }

    private var chartHeight: CGFloat {
        max(150, CGFloat(items.count) * 30 + 28)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(title: title) {
                if totalCount > items.count {
                    Text(L10n.text("前 \(items.count) / 共 \(totalCount)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 12) {
                ForEach(TokenKind.allCases) { kind in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(kind.color)
                            .frame(width: 8, height: 8)
                        Text(kind.title)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            if items.isEmpty {
                Text(L10n.text("暂无数据"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 150)
            } else {
                let top = xTop
                let domain = items.map(\.id)
                let itemMap = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
                Chart(segments) { seg in
                    BarMark(
                        x: .value("tokens", seg.value),
                        y: .value("item", seg.itemID),
                        height: .fixed(15)
                    )
                    .foregroundStyle(seg.kind.color.opacity(
                        hoveredID == nil || hoveredID == seg.itemID ? 0.90 : 0.36
                    ))
                }
                .chartXScale(domain: 0...top)
                .chartYScale(domain: domain)
                .chartLegend(.hidden)
                .chartXAxis {
                    AxisMarks(values: TrendScale.ticks(top: top)) { value in
                        AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                        AxisValueLabel {
                            if let v = value.as(Double.self) {
                                Text(TrendScale.tokenLabel(v, yi: yi))
                                    .font(.caption2.monospacedDigit())
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(preset: .aligned, position: .leading, values: domain) { value in
                        AxisValueLabel {
                            if let id = value.as(String.self), let item = itemMap[id] {
                                Text(item.label)
                                    .font(.caption)
                                    .foregroundStyle(hoveredID == id ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(width: 100, alignment: .trailing)
                            }
                        }
                    }
                }
                .chartOverlay { proxy in
                    BarChartOverlay(proxy: proxy, selection: $hoveredID,
                                    cardSize: CGSize(width: 196, height: 152), select: { id in
                                        if let target = itemMap[id]?.targetID { onSelect?(target) }
                                    }) { id in
                        if let item = itemMap[id] { TokenMixTooltip(item: item, yi: yi, locale: language.locale).equatable() }
                    }
                }
                .frame(height: chartHeight)
                .id(colorScheme)
                .transaction { $0.animation = nil }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
        .onChange(of: items) { _, _ in
            if hoveredID != nil { hoveredID = nil }
        }
    }
}

/// 横条图统一拾取 Y 轴上的行。只有换行才更新图表，光标位置只影响浮层。
private struct BarChartOverlay<Tooltip: View>: View {
    let proxy: ChartProxy
    @Binding var selection: String?
    var cardSize: CGSize? = nil
    let select: (String) -> Void
    @ViewBuilder let tooltip: (String) -> Tooltip

    @State private var location = CGPoint.zero
    @State private var token = HoverTokenBox()

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            guard !ScrollActivity.shared.isScrolling,
                                  let frame = proxy.plotFrame.map({ geo[$0] }) else { return }
                            let next = proxy.value(atY: point.y - frame.minY, as: String.self)
                            if next != selection { selection = next }
                            if cardSize != nil, next != nil,
                               abs(point.x - location.x) >= 1 || abs(point.y - location.y) >= 1 {
                                location = point
                            }
                            token.setActive(next != nil) { selection = nil }
                        case .ended:
                            token.unregister()
                            if selection != nil { selection = nil }
                        }
                    }
                    .onTapGesture { if let selection { select(selection) } }
                    .onDisappear { token.unregister() }
                if let id = selection, let cardSize {
                    let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                    tooltip(id)
                        .padding(9)
                        .frame(width: cardSize.width, alignment: .leading)
                        .background(.regularMaterial, in: shape)
                        .overlay(shape.strokeBorder(Color.cardBorder))
                        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                        .offset(x: min(max(location.x + 14, 4), max(geo.size.width - cardSize.width - 4, 4)),
                                y: min(max(location.y - cardSize.height / 2, 4), max(geo.size.height - cardSize.height - 4, 4)))
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

private struct TokenMixTooltip: View, Equatable {
    let item: TokenMixItem
    let yi: Bool
    let locale: Locale

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(UIFormat.compact(item.tokens, yi: yi))
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Divider()
            ForEach(TokenKind.allCases) { kind in
                HStack(spacing: 5) {
                    Circle().fill(kind.color).frame(width: 6, height: 6)
                    Text(kind.title).font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Text(UIFormat.compact(item.value(for: kind), yi: yi))
                        .font(.caption2.monospacedDigit())
                }
            }
            Divider()
            HStack {
                Text(L10n.text("缓存命中率") + " " + UIFormat.percent(item.cacheHitRate))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(item.costText)
                    .font(.caption2.monospacedDigit().weight(.medium))
            }
        }
    }
}

// ------------------------------------------------------------------ 3. 缓存命中率对比 ----

struct CacheHitComparisonCard: View {
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme
    let items: [CacheHitItem]
    let yi: Bool
    var onSelect: ((String) -> Void)? = nil

    @State private var hoveredID: String?

    private var chartHeight: CGFloat {
        max(120, CGFloat(items.count) * 28 + 24)
    }

    var body: some View {
        let domain = items.map(\.id)
        let itemMap = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(title: L10n.text("缓存命中率对比")) {
                Text(L10n.text("输入侧缓存读取占比"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Chart(items) { item in
                BarMark(
                    x: .value("rate", item.hitRate),
                    y: .value("model", item.id),
                    height: .fixed(13)
                )
                .cornerRadius(4)
                .foregroundStyle(toolColor(item.tool).opacity(
                    hoveredID == nil || hoveredID == item.id ? 0.88 : 0.36
                ))
                .annotation(position: .trailing, alignment: .leading, spacing: 6) {
                    Text(String(format: "%.1f%%", item.hitRate))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .chartXScale(domain: 0...114)
            .chartYScale(domain: domain)
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: [0, 25, 50, 75, 100]) { value in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                    AxisValueLabel {
                        if let pct = value.as(Int.self) {
                            Text("\(pct)%").font(.caption2.monospacedDigit())
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(preset: .aligned, position: .leading, values: domain) { value in
                    AxisValueLabel {
                        if let id = value.as(String.self), let item = itemMap[id] {
                            HStack(spacing: 5) {
                                Spacer(minLength: 0)
                                Circle().fill(toolColor(item.tool)).frame(width: 6, height: 6)
                                Text(item.label)
                                    .font(.caption)
                                    .foregroundStyle(hoveredID == id ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(width: 148, alignment: .trailing)
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                BarChartOverlay(proxy: proxy, selection: $hoveredID,
                                cardSize: CGSize(width: 200, height: 86), select: { id in
                                    if let target = itemMap[id]?.targetID { onSelect?(target) }
                                }) { id in
                    if let item = itemMap[id] { CacheHitTooltip(item: item, yi: yi, locale: language.locale).equatable() }
                }
            }
            .frame(height: chartHeight)
            .id(colorScheme)
            .transaction { $0.animation = nil }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .onChange(of: items) { _, _ in
            if hoveredID != nil { hoveredID = nil }
        }
    }
}

private struct CacheHitTooltip: View, Equatable {
    let item: CacheHitItem
    let yi: Bool
    let locale: Locale

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(toolColor(item.tool)).frame(width: 6, height: 6)
                Text(item.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(String(format: "%.1f%%", item.hitRate))
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            Divider()
            HStack {
                Text(L10n.text("缓存命中"))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text(UIFormat.compact(item.cacheRead, yi: yi))
                    .font(.caption2.monospacedDigit())
            }
            HStack {
                Text(L10n.text("输入侧总计"))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text(UIFormat.compact(item.inputSideTokens, yi: yi))
                    .font(.caption2.monospacedDigit())
            }
        }
    }
}

// ------------------------------------------------------------------ 4. 会话底部分布面板 ----

struct SessionSummaryDock: View {
    @ObservedObject private var language = LanguageManager.shared
    let rows: [SessionRowModel]
    let yi: Bool
    let includesCloudSummaries: Bool
    let onSelectSession: (String) -> Void

    @AppStorage("tt.sessions.summaryCollapsed") private var collapsed = true

    var body: some View {
        let totals = UsageChartBuilder.sessionTotals(rows: rows)

        VStack(alignment: .leading, spacing: collapsed ? 0 : 12) {
            HStack(spacing: 8) {
                Text(includesCloudSummaries ? L10n.text("本机会话分布") : L10n.text("会话分布"))
                    .font(.subheadline.weight(.semibold))
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(L10n.text("共 \(rows.count) 个会话"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("\(UIFormat.compact(totals.tokens, yi: yi)) Tokens")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(totals.costText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    collapsed.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text(collapsed ? L10n.text("展开图表") : L10n.text("收起"))
                        Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if !collapsed {
                let agents = UsageChartBuilder.sessionAgentSummary(rows: rows)
                let topSessions = Array(rows.filter { $0.tokens > 0 }
                    .sorted { $0.tokens > $1.tokens }
                    .prefix(4))
                AdaptiveLayout(.divided(
                    minFirstWidth: 260,
                    minSecondWidth: 320,
                    horizontalSpacing: 20,
                    verticalSpacing: 14
                )) {
                    agentShareColumn(agents: agents)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Divider().frame(height: 112)
                    TopSessionsChart(topSessions: topSessions, yi: yi, onSelectSession: onSelectSession)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: collapsed ? 10 : 14)
    }

    private func agentShareColumn(agents: [SessionAgentSlice]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("Agent 分布"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            SegmentedBar(
                segments: agents.map {
                    SegmentedBarSegment(value: $0.share, color: toolColor($0.tool), minWidth: 4)
                },
                height: 8
            )

            VStack(alignment: .leading, spacing: 5) {
                ForEach(agents.prefix(4)) { item in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(toolColor(item.tool))
                            .frame(width: 7, height: 7)
                        Text(toolDisplayName(item.tool))
                            .font(.caption)
                            .lineLimit(1)
                        Text(L10n.text("\(item.sessions) 个会话"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(String(format: "%.1f%%", item.share * 100))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(UIFormat.compact(item.tokens, yi: yi))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .frame(minWidth: 48, alignment: .trailing)
                    }
                }
            }
        }
    }
}

private struct TopSessionsChart: View {
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme
    let topSessions: [SessionRowModel]
    let yi: Bool
    let onSelectSession: (String) -> Void
    @State private var hoveredSessionID: String?

    var body: some View {
        let topVal = TrendScale.niceCeiling(Double(topSessions.map(\.tokens).max() ?? 0))
        let domain = topSessions.map(\.id)
        let rowMap = Dictionary(uniqueKeysWithValues: topSessions.map { ($0.id, $0) })
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.text("高消耗会话"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.text("点击柱条选中会话"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if topSessions.isEmpty {
                Text(L10n.text("暂无数据"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 84)
            } else {
                Chart(topSessions) { row in
                    BarMark(
                        x: .value("tokens", Double(row.tokens)),
                        y: .value("session", row.id),
                        height: .fixed(12)
                    )
                    .cornerRadius(3)
                    .foregroundStyle(toolColor(row.tool).opacity(
                        hoveredSessionID == nil || hoveredSessionID == row.id ? 0.88 : 0.36
                    ))
                    .annotation(position: .trailing, alignment: .leading, spacing: 5) {
                        Text(UIFormat.compact(row.tokens, yi: yi))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .chartXScale(domain: 0...(topVal * 1.18))
                .chartYScale(domain: domain)
                .chartLegend(.hidden)
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(preset: .aligned, position: .leading, values: domain) { value in
                        AxisValueLabel {
                            if let id = value.as(String.self), let row = rowMap[id] {
                                Text(row.title)
                                    .font(.caption2)
                                    .foregroundStyle(hoveredSessionID == id ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(width: 110, alignment: .trailing)
                            }
                        }
                    }
                }
                .chartOverlay { proxy in
                    BarChartOverlay(proxy: proxy, selection: $hoveredSessionID, select: onSelectSession) { _ in
                        EmptyView()
                    }
                }
                .frame(height: max(84, CGFloat(topSessions.count) * 23 + 4))
                .id(colorScheme)
                .transaction { $0.animation = nil }
            }
        }
    }
}
