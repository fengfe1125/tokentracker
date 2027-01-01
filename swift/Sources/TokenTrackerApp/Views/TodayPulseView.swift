//
//  TodayPulseView.swift
//  TokenTrackerApp
//
//  概览「今天」常驻实时脉冲面板：
//  在「今天」默认常驻展示（不随活跃小时增加切走），在原 220pt 槽位内展示：
//  左侧：今日活跃时段 + 较昨日同刻对比 + 24 小时迷你节奏条（悬停看明细）+ 四类 Token 横向构成；
//  右侧：今日主要会话排行（点击直达会话详情）+ 一键「切到柱图」入口。
//

import SwiftUI
import TokenTrackerCore

/// 只格式化最终展示的三个会话。分数相同按最近时间排列，完全相同则保留查询顺序。
struct TodaySessionHighlights {
    let top: [SessionRowModel]
    let count: Int

    init(rows: [UsageStore.SessionRow]) {
        var best: [UsageStore.SessionRow] = []
        var active = 0
        for row in rows where row.stats.tokens > 0 {
            active += 1
            let index = best.firstIndex {
                (row.stats.tokens, row.ts ?? 0) > ($0.stats.tokens, $0.ts ?? 0)
            } ?? best.endIndex
            if index < 3 {
                best.insert(row, at: index)
                if best.count > 3 { best.removeLast() }
            }
        }
        let today = UIFormat.todayString
        top = best.map { SessionRowModel(row: $0, today: today) }
        count = active
    }
}

struct TodayPulseView: View {
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let daySlots: [TrendPoint]
    let activePoints: [TrendPoint]
    let total: UsageStore.ToolStats
    let yesterdaySameTimeTokens: Int64?
    let sessions: TodaySessionHighlights
    let yi: Bool
    let onSwitchToBarChart: () -> Void
    let onSelectSession: (String) -> Void

    @State private var hoveredHourID: String?
    @State private var hoverToken = HoverTokenBox()
    @State private var pulsing = false

    private var activeSummaryText: String {
        let active = activePoints.filter { $0.tokens > 0 }.sorted { $0.id < $1.id }
        if active.count == 1, let only = active.first {
            let range = TodayTrendBuilder.hourRangeLabel(only.id)
            return L10n.text("\(range) · 活跃 1 小时")
        }
        if active.count == 2 {
            let separator = L10n.isEnglish ? ", " : "、"
            let joined = active.map(\.id).joined(separator: separator)
            return L10n.text("活跃 \(active.count) 小时（\(joined)）")
        }
        if let first = active.first, let last = active.last {
            let span = TodayTrendBuilder.hourSpanLabel(firstBucket: first.id, lastBucket: last.id)
            return L10n.text("活跃 \(active.count) 小时（\(span)）")
        }
        return L10n.text("活跃 \(active.count) 小时")
    }

    private var yesterdayBadgeText: String? {
        guard let delta = TodayTrendBuilder.yesterdayDeltaPercent(
            todayTokens: total.tokens,
            yesterdaySameTimeTokens: yesterdaySameTimeTokens
        ) else { return nil }
        return L10n.text("较昨日同刻 \(TodayTrendBuilder.signedPercentText(delta))")
    }

    private var hoveredPoint: TrendPoint? {
        guard let hoveredHourID else { return nil }
        return daySlots.first { $0.id == hoveredHourID && !$0.isFuture }
    }

    var body: some View {
        AdaptiveLayout(.row(
            minColumnWidth: 235,
            spacing: 10,
            equalHeight: true,
            horizontalHeight: 220,
            minHorizontalWidthOverride: 475
        )) {
            leftPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            rightPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
        .onDisappear { hoverToken.unregister() }
    }

    // ------------------------------------------------------ 左侧：节奏 + 构成 ----

    private var leftPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let hovered = hoveredPoint {
                    HStack(spacing: 6) {
                        Text(TodayTrendBuilder.hourRangeLabel(hovered.id))
                            .font(.caption.monospacedDigit().weight(.semibold))
                        if hovered.tokens > 0 {
                            Text(TrendScale.compactTokens(hovered.tokens, yi: yi))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.brand)
                            if hovered.cost != nil || hovered.costIncomplete {
                                Text(hovered.costDescription)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text(L10n.text("无已记录用量"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                } else {
                    Text(activeSummaryText)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if hoveredPoint == nil, let badge = yesterdayBadgeText {
                    Pill(text: badge, tint: .brand)
                }
            }
            .frame(height: 18)

            paceRail

            Spacer(minLength: 4)

            Divider()

            horizontalComposition
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sunkPanel(padding: 12, radius: 12)
    }

    private var paceRail: some View {
        let maxTokens = max(daySlots.map(\.tokens).max() ?? 0, 1)
        return VStack(spacing: 4) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(daySlots) { slot in
                    let isHovered = hoveredHourID == slot.id
                    let barHeight: CGFloat = {
                        if slot.isFuture { return 6 }
                        if slot.tokens <= 0 { return 4 }
                        return max(10, CGFloat(slot.tokens / maxTokens) * 34)
                    }()
                    let barColor: Color = {
                        if slot.isFuture { return Color.primary.opacity(0.04) }
                        if slot.tokens <= 0 { return Color.primary.opacity(0.11) }
                        if slot.isCurrent { return Color.brand }
                        return TokenKind.cacheRead.color.opacity(0.78)
                    }()
                    VStack(spacing: 3) {
                        if slot.isCurrent {
                            Circle()
                                .fill(Color.brand)
                                .frame(width: 5, height: 5)
                                .scaleEffect(pulsing ? 1.25 : 0.92)
                                .opacity(pulsing ? 0.65 : 1.0)
                        }
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(barColor)
                            .frame(height: barHeight)
                            .overlay {
                                if isHovered && !slot.isFuture {
                                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.6), lineWidth: 1)
                                }
                            }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering && !slot.isFuture {
                            guard !ScrollActivity.shared.isScrolling else { return }
                            if hoveredHourID != slot.id { hoveredHourID = slot.id }
                            hoverToken.setActive(true) {
                                if hoveredHourID != nil { hoveredHourID = nil }
                            }
                        } else if hoveredHourID == slot.id {
                            hoverToken.unregister()
                            hoveredHourID = nil
                        }
                    }
                }
            }
            .frame(height: 44)

            HStack {
                Text("00:00")
                Spacer()
                Text("06:00")
                Spacer()
                Text("12:00")
                Spacer()
                Text("18:00")
                Spacer()
                Text("23:00")
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
    }

    private var horizontalComposition: some View {
        let sum = TokenKind.allCases.reduce(Int64(0)) { $0 + $1.tokens(in: total) }
        return VStack(alignment: .leading, spacing: 8) {
            SegmentedBar(
                segments: TokenKind.allCases.map { kind in
                    SegmentedBarSegment(value: Double(kind.tokens(in: total)), color: kind.color, minWidth: 3)
                },
                height: 9
            )

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                      alignment: .leading, spacing: 6) {
                ForEach(TokenKind.allCases) { kind in
                    let value = kind.tokens(in: total)
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(kind.color)
                            .frame(width: 7, height: 7)
                        Text(kind.title)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(UIFormat.compact(value, yi: yi))
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .lineLimit(1)
                        Text(UIFormat.share(value, of: sum))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    // ------------------------------------------------------ 右侧：今日主要会话 ----

    private var rightPanel: some View {
        let rows = sessions.top
        let totalActiveSessions = sessions.count
        let maxTok = max(rows.first?.tokens ?? 0, 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L10n.text("今日主要会话"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                TodayChartModePill(title: L10n.text("切到柱图"), active: false, action: onSwitchToBarChart)
            }

            if rows.isEmpty {
                Spacer(minLength: 0)
                Text(L10n.text("暂无会话"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 2) {
                    ForEach(rows) { row in
                        sessionItem(row, maxTokens: maxTok)
                    }
                }
                Spacer(minLength: 0)
            }

            Divider()

            HStack(spacing: 6) {
                Text(totalActiveSessions > rows.count
                     ? L10n.text("前 \(rows.count) / 共 \(totalActiveSessions) 个会话")
                     : L10n.text("悬停左图看单小时明细"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if !rows.isEmpty {
                    Text(L10n.text("点击可看详情") + " ›")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sunkPanel(padding: 12, radius: 12)
    }

    private func sessionItem(_ row: SessionRowModel, maxTokens: Int64) -> some View {
        Button {
            onSelectSession(row.id)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(toolColor(row.tool))
                        .frame(width: 7, height: 7)
                    Text(row.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text(UIFormat.compact(row.tokens, yi: yi))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(Self.sessionMetaLine(row))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text(row.costLabel)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                MeterBar(fraction: Double(row.tokens) / Double(maxTokens),
                         tint: toolColor(row.tool), height: 2.5)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .hoverHighlight()
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .help(row.sessionTooltip)
    }

    // ------------------------------------------------------ 辅助格式化 ----

    static func sessionMetaLine(_ row: SessionRowModel, todayPrefix: String = UIFormat.todayString) -> String {
        var parts = [row.toolName]
        if row.folderShort != "—" { parts.append(row.folderShort) }
        let time = compactTodayTimeRange(row.fullTimeText, todayPrefix: todayPrefix)
        if time != "—" { parts.append(time) }
        if let speed = row.stats.outputTokensPerSecond {
            parts.append(UIFormat.tokenSpeed(speed))
        }
        return parts.joined(separator: " · ")
    }

    /// 去掉当天的 "yyyy-MM-dd " 日期前缀，只保留 "HH:mm → HH:mm" 或 "HH:mm"。
    nonisolated static func compactTodayTimeRange(_ fullRange: String, todayPrefix: String = UIFormat.todayString) -> String {
        let prefix = todayPrefix + " "
        return fullRange.replacingOccurrences(of: prefix, with: "")
    }
}

/// 概览「今天」脉冲 / 柱图模式切换胶囊按钮。
struct TodayChartModePill: View {
    let title: String
    let active: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(active ? Color.brand : (hovering ? Color.primary : Color.secondary))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(active ? Color.brand.opacity(0.14)
                                   : Color.primary.opacity(hovering ? 0.08 : 0.05))
                )
                .overlay(
                    Capsule().strokeBorder(active ? Color.clear : Color.primary.opacity(hovering ? 0.16 : 0.08),
                                           lineWidth: 0.5)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
