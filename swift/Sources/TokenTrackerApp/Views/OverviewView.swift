//
//  OverviewView.swift
//  TokenTrackerApp
//
//  概览：配额条（各账号最紧的窗口）→ 指标行（Tokens / 费用 / 记录数 / 缓存命中率）→ Token 构成条 →
//  使用趋势 → 用量热力图 → Token 构成 / Agent / 模型分布。数据健康入口在顶栏扫描状态。
//  时间范围与扫描在窗口工具栏。数据对齐 UsageStore.stats/daily。
//

import SwiftUI
import TokenTrackerCore

struct OverviewView: View {
    @ObservedObject private var language = LanguageManager.shared
    let state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slowLoading = false
    /// 「今天」默认常驻展示脉冲面板；用户可临时切到 24 小时柱图查看。
    @State private var forceTodayBarChart = false

    private var yi: Bool { state.prefs.unitYi }

    var body: some View {
        let live = filteredLiveSessions
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.gridSpacing) {
                if let error = state.dataError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !live.isEmpty {
                    LiveActivityCard(
                        sessions: live,
                        yi: yi,
                        onSelect: { state.openLiveSession($0) }
                    )
                    .transition(.opacity)
                }
                OverviewContent(state: state, forceTodayBarChart: $forceTodayBarChart)
            }
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.bottom, Metrics.pagePadding)
            .padding(.top, 10)
            // 热力图从「今天（1 行）」切到「近 7 天（7 行）」时带动下方卡片一起平滑滑动，
            // 避免子视图单独动画造成卡片间距撕裂或短暂重叠；TrendChart 与 HeatmapCanvas 已各自禁帧内插值。
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: state.heatmap.chart?.id)
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: live.isEmpty)
        }
        // 切换范围时旧数据留在原处，不再整页盖遮罩（那会让窗口闪一下）；
        // 读得慢（超过 0.4 秒）才在顶部浮一个小提示，读失败才盖住内容
        .overlay(alignment: .top) {
            if slowLoading && scopeChanged {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("正在读取用量…")).font(.callout)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 10)
                .transition(.opacity)
            }
        }
        .overlay {
            if scopeChanged && !state.dataLoading && state.dataError != nil {
                ZStack {
                    Rectangle().fill(.regularMaterial)
                    ContentUnavailableView(L10n.text("用量读取失败，请重新扫描后重试"),
                                           systemImage: "exclamationmark.triangle")
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: slowLoading)
        .task(id: state.dataLoading) {
            guard state.dataLoading else { slowLoading = false; return }
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { slowLoading = true }
        }
        .pageChrome(title: L10n.text("用量概览"))
    }

    private var scopeChanged: Bool {
        state.loadedRange != state.range || state.loadedAgentFilter != state.agentFilter
    }

    private var filteredLiveSessions: [LiveSessionSnapshot] {
        guard let agent = state.agentFilter else { return state.liveSessions }
        return state.liveSessions.filter { $0.tool == agent }
    }
}

/// 只在区间或云端数据变化时筛选摘要，实时会话每秒刷新时无需重算。
private struct OverviewContent: View {
    @ObservedObject private var language = LanguageManager.shared
    let state: AppState
    @Binding var forceTodayBarChart: Bool

    private var quotaPosition: OverviewQuotaPosition {
        OverviewQuotaPosition(rawValue: state.prefs.overviewQuotaPosition) ?? .right
    }

    var body: some View {
        let scope = state.overviewScope
        let cloud = scope.summaries(state.cloudSyncRemoteUsage)
        let hero = OverviewHero(state: state, scope: scope, cloud: cloud, forceTodayBarChart: $forceTodayBarChart)
        switch quotaPosition {
        case .left:
            AdaptiveLayout(.fixedLeading(
                leadingWidth: 300,
                minTrailingWidth: 480,
                spacing: Metrics.gridSpacing,
                equalHeight: true
            )) {
                OverviewQuotaCard(state: state, wide: false)
                hero
            }
        case .top:
            OverviewQuotaCard(state: state, wide: true)
            hero
        case .right:
            AdaptiveLayout(.fixedTrailing(
                minLeadingWidth: 480,
                trailingWidth: 300,
                spacing: Metrics.gridSpacing,
                equalHeight: true
            )) {
                hero
                OverviewQuotaCard(state: state, wide: false)
            }
        case .bottom, .hidden:
            hero
        }
        if cloud.rows.isEmpty || state.statTotal.events > 0 {
            if !cloud.rows.isEmpty {
                Label(L10n.text("本机明细"), systemImage: "desktopcomputer")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            UsageHeatmapView(model: state.heatmap, yi: state.prefs.unitYi)
            OverviewDistributions(state: state)
        }
        if quotaPosition == .bottom { OverviewQuotaCard(state: state, wide: true) }
    }
}

/// 与实时会话、用量趋势独立刷新。
private struct OverviewQuotaCard: View {
    @ObservedObject private var language = LanguageManager.shared
    let state: AppState
    let wide: Bool

    var body: some View {
        let groups = state.quotas.readable
        let disambiguated = state.quotas.disambiguated
        let unreadableAccounts = state.quotas.unreadableCount
        // 预算与实际渲染共用同一份窗口选择。隐藏的账号不参与分池和排序。
        let rows = groups.prefix(wide ? OverviewQuotaBudget.wideMaxRows : OverviewQuotaBudget.sidebarMaxRows)
            .map { QuotaRow(group: $0, showAccountLabel: disambiguated.contains($0.primary.account.provider)) }
        let limit = OverviewQuotaBudget.visibleCount(barCounts: rows.map(\.barCount), wide: wide)
        let buttons = ForEach(rows.prefix(limit), id: \.group.id) { quotaButton($0) }
        return VStack(alignment: .leading, spacing: 4) {
            CardHeader(title: L10n.text("配额")) {
                HStack(spacing: 10) {
                    Button { state.selection = .accounts } label: {
                        HStack(spacing: 3) {
                            Text(L10n.text("账号"))
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.link)
                    quotaPositionMenu
                }
            }
            .padding(.bottom, 4)
            if groups.isEmpty && unreadableAccounts == 0 {
                Text(L10n.text("登录或添加 API Key 后，这里会显示官方配额与余额。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if wide {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: Metrics.gridSpacing, alignment: .topLeading)],
                          alignment: .leading, spacing: 4) {
                    buttons
                }
            } else {
                buttons
                Spacer(minLength: 0)
            }
            if groups.count > limit || unreadableAccounts > 0 {
                HStack(spacing: 8) {
                    if groups.count > limit {
                        Button { state.selection = .accounts } label: {
                            Pill(text: L10n.text("还有 \(groups.count - limit) 个账号"), tint: .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    if unreadableAccounts > 0 {
                        Button { state.selection = .accounts } label: {
                            Pill(text: L10n.text("\(unreadableAccounts) 个账号未能读取额度"), tint: .orange)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: wide ? nil : .infinity, alignment: .topLeading)
        .card()
    }

    private func quotaButton(_ row: QuotaRow) -> some View {
        Button {
            state.accountFocus = row.group.id
            state.selection = .accounts
        } label: {
            row
                .padding(.vertical, 5)
                .padding(.horizontal, 6)
                .hoverHighlight()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
    }

    /// 卡片右上角：直接改配额卡片的位置（同一设置也在「设置 › 外观与状态栏」）。
    private var quotaPositionMenu: some View {
        Menu {
            Picker(L10n.text("显示位置"), selection: Binding(
                get: { OverviewQuotaPosition(rawValue: state.prefs.overviewQuotaPosition) ?? .right },
                set: { state.updateSetting(key: "overview_quota_position", value: $0.rawValue) }
            )) {
                ForEach(OverviewQuotaPosition.allCases) { position in
                    Label(position.title, systemImage: position.symbol).tag(position)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "rectangle.3.group")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.text("配额卡片显示位置"))
        .accessibilityLabel(L10n.text("配额卡片显示位置"))
    }
}

/// 让实时探测、配额变化、热力图加载都不必重新构建趋势数据和图表。
private struct OverviewHero: View {
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let state: AppState
    let scope: UsageDisplayScope
    let cloud: RemoteUsagePresentation
    @Binding var forceTodayBarChart: Bool

    private var yi: Bool { state.prefs.unitYi }
    /// 数据加载前保留原区间，避免坐标轴与柱子错位。
    private var displayedRange: String { scope.range }

    private var scopeLabel: String {
        var parts = [L10n.text("真实消耗 Tokens"), ScopeRange.title(for: displayedRange)]
        if let agent = scope.tool { parts.append(toolDisplayName(agent)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let total = state.statTotal
        let hasRemote = !cloud.rows.isEmpty
        let remoteTokens = cloud.tokens
        let allTokens = cloud.combinedTokens(local: total.tokens)
        let cost = cloud.combinedCost(local: total)
        let rawPoints = cloud.trendPoints(local: state.dailyRows)
        let isToday = displayedRange == "day"
        let isHourly = cloud.isHourly
        let hasData = PeriodTrendBuilder.hasActiveData(in: rawPoints)
        let todayPulseEligible = isToday && TodayTrendBuilder.shouldUsePulsePanel(activeHourPoints: rawPoints)
        let showsTodayPulse = todayPulseEligible && !forceTodayBarChart
        let now = state.updatedAt ?? Date()
        let periodSlots = isHourly
            ? TodayTrendBuilder.daySlots(from: rawPoints, now: now, calendar: scope.calendar, completeDay: !isToday)
            : PeriodTrendBuilder.calendarDaySlots(from: rawPoints, rangeKey: displayedRange,
                                                  now: scope.day, calendar: scope.calendar)
        let singleActive = !isHourly && !hasRemote ? PeriodTrendBuilder.singleActivePoint(in: periodSlots) : nil
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(scopeLabel).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Text(TrendScale.compactTokens(Double(allTokens), yi: yi))
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .help(allTokens.formatted(.number))
                }
                Spacer(minLength: 8)
                if hasRemote {
                    HStack(alignment: .bottom, spacing: 18) {
                        kpi(L10n.text("本机"), UIFormat.compact(total.tokens, yi: yi),
                            help: total.tokens.formatted(.number))
                        kpi(displayedRange == "all"
                            ? L10n.text("其他设备 · 近 \(CloudSyncPlan.historyDays) 天")
                            : L10n.text("其他设备"), UIFormat.compact(remoteTokens, yi: yi),
                            help: remoteTokens.formatted(.number))
                        kpi(L10n.text("费用合计"), cost.map(UIFormat.cost) ?? L10n.text("未计价"),
                            help: cost == nil ? L10n.text("部分用量未计价，无法计算完整费用") : L10n.text("含估算，非订阅账单"))
                    }
                    .padding(.bottom, 6)
                } else {
                    trendLegend(includeLocal: true, includeRemote: false, costTitle: TrendCostSeries.legendTitle(for: rawPoints))
                        .opacity(hasData ? 1 : 0.65)
                        .padding(.bottom, 6)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: allTokens)
            if !hasRemote || total.events > 0 {
                localMetrics(total: total, includeCost: !hasRemote)
            }
            if hasRemote && hasData {
                if isHourly {
                    Label(L10n.text("其他设备仅同步日汇总，小时图和会话明细来自本机"), systemImage: "icloud")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !showsTodayPulse {
                    trendLegend(includeLocal: total.events > 0, includeRemote: !isHourly,
                                costTitle: TrendCostSeries.legendTitle(for: rawPoints))
                }
            }
            if !hasData && hasRemote && isHourly {
                RemoteDayBreakdown(rows: cloud.rows, yi: yi)
            } else if !hasData {
                EmptyTrendPanel(
                    title: L10n.text("暂无数据"),
                    description: L10n.text("点右上角「扫描」"),
                    slots: periodSlots
                )
            } else if showsTodayPulse {
                TodayPulseView(
                    daySlots: periodSlots,
                    activePoints: rawPoints,
                    total: total,
                    yesterdaySameTimeTokens: state.yesterdaySameTimeTokens,
                    sessions: TodaySessionHighlights(rows: state.sessionRows),
                    yi: yi,
                    onSwitchToBarChart: { forceTodayBarChart = true },
                    onSelectSession: { id in
                        state.selectedSessionID = id
                        state.showSessionDetail()
                    }
                )
            } else if let only = singleActive {
                SingleBucketTrendView(
                    point: only,
                    periodSlots: periodSlots,
                    yi: yi
                )
            } else {
                let currentHour = scope.calendar.component(.hour, from: now)
                let badgeOnLeading = currentHour >= 17
                ZStack(alignment: badgeOnLeading ? .topLeading : .topTrailing) {
                    TrendChart(points: periodSlots,
                               isHourly: isHourly,
                               yi: yi,
                               currentTimeLabel: isToday ? TodayTrendBuilder.currentTimeLabel(now: now, calendar: scope.calendar) : nil)
                        .equatable()
                    if todayPulseEligible && forceTodayBarChart {
                        TodayChartModePill(title: L10n.text("切回脉冲面板"), active: true) {
                            forceTodayBarChart = false
                        }
                        .padding(badgeOnLeading ? .leading : .trailing, 46)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
        .onChange(of: displayedRange) { _, next in
            if next != "day" { forceTodayBarChart = false }
        }
    }

    private func localMetrics(total: UsageStore.ToolStats, includeCost: Bool) -> some View {
        HStack(alignment: .top, spacing: includeCost ? 22 : 16) {
            if includeCost {
                let partial = total.unpriced > 0 && total.events > total.unpriced
                let unpriced = total.events > 0 && total.unpriced == total.events
                kpi(partial ? L10n.text("已计价小计") : L10n.text("费用合计"),
                    unpriced ? L10n.text("未计价") : UIFormat.cost(total.cost),
                    help: total.unpriced > 0 ? L10n.text("部分用量未计价，无法计算完整费用") : L10n.text("含估算，非订阅账单"))
            } else {
                Pill(text: L10n.text("仅本机"), tint: .secondary)
            }
            kpi(L10n.text("用量记录数"), total.events.formatted(.number))
            kpi(L10n.text("会话"), total.sessions.formatted(.number))
            kpi(L10n.text("缓存命中率"), UIFormat.percent(total.cacheHitRate))
            kpi(L10n.text("输出速度"), UIFormat.tokenSpeed(total.outputTokensPerSecond),
                dimWhenUnavailable: total.outputTokensPerSecond == nil,
                help: UIFormat.speedTooltip(timedEvents: total.timedEvents, totalEvents: total.events))
            kpi(L10n.text("首帧延迟"), UIFormat.ttft(total.averageTtftMs),
                dimWhenUnavailable: total.averageTtftMs == nil,
                help: UIFormat.ttftTooltip(ttftEvents: total.ttftEvents, totalEvents: total.events))
            Spacer(minLength: 0)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: total.tokens)
    }

    private func kpi(_ title: String, _ value: String, dimWhenUnavailable: Bool = false, help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(value)
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .foregroundStyle(dimWhenUnavailable ? .tertiary : .primary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1)
        }
        .help(help ?? "")
        .accessibilityElement(children: .combine)
    }

    // ------------------------------------------------------ 使用趋势 ----

    private func trendLegend(includeLocal: Bool, includeRemote: Bool, costTitle: String?) -> some View {
        HStack(spacing: 12) {
            if includeLocal {
                ForEach(TokenKind.allCases) { kind in
                    legendItem(kind.title, color: kind.color, line: false)
                }
            }
            if includeRemote {
                legendItem(L10n.text("其他设备"), color: .teal, line: false)
            }
            if let costTitle { legendItem(costTitle, color: .costSeries, line: true) }
        }
    }

    private func legendItem(_ name: String, color: Color, line: Bool) -> some View {
        HStack(spacing: 4) {
            if line {
                Capsule().fill(color).frame(width: 10, height: 2)
            } else {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            }
            Text(name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// 仅有跨设备日汇总时，展示可用的工具分布，替代没有本机小时样本的 24 小时图。
struct RemoteDayBreakdown: View {
    let rows: [CloudUsageDay]
    let yi: Bool

    var body: some View {
        let peak = max(1, rows.map(\.tokens).max() ?? 0)
        VStack(alignment: .leading, spacing: 12) {
            Label(L10n.text("其他设备 · 按天汇总"), systemImage: "icloud")
                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
            ForEach(rows.sorted { $0.tokens > $1.tokens }) { row in
                HStack(spacing: 12) {
                    Text(toolDisplayName(row.tool)).frame(width: 95, alignment: .leading)
                    MeterBar(fraction: Double(row.tokens) / Double(peak), tint: toolColor(row.tool), height: 6)
                    Text(UIFormat.compact(row.tokens, yi: yi)).fontWeight(.semibold)
                        .frame(minWidth: 64, alignment: .trailing)
                    Text(row.cost.map(UIFormat.cost) ?? L10n.text("未计价"))
                        .foregroundStyle(.secondary).frame(minWidth: 60, alignment: .trailing)
                }
                .font(.callout.monospacedDigit()).lineLimit(1)
                .help(row.tokens.formatted(.number) + " Tokens")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sunkPanel(padding: 14, radius: 12)
    }
}

private struct OverviewDistributions: View {
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let state: AppState
    private var yi: Bool { state.prefs.unitYi }
    private var rangeLabel: String { ScopeRange.title(for: state.loadedRange ?? state.range) }

    var body: some View {
        AdaptiveLayout(.row(minColumnWidth: 250, spacing: Metrics.gridSpacing)) {
            compositionCard
            agentCard
            modelCard
        }
    }

    private var compositionCard: some View {
        let total = state.statTotal
        let sum = TokenKind.allCases.reduce(Int64(0)) { $0 + $1.tokens(in: total) }
        return VStack(alignment: .leading, spacing: 12) {
            CardHeader(title: L10n.text("Token 构成")) {
                Text(rangeLabel).font(.caption).foregroundStyle(.secondary)
            }
            SegmentedBar(
                segments: TokenKind.allCases.map { kind in
                    SegmentedBarSegment(value: Double(kind.tokens(in: total)), color: kind.color, minWidth: 3)
                },
                height: 10
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: sum)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading,
                      spacing: Metrics.gridSpacing) {
                ForEach(TokenKind.allCases) { kind in
                    let value = kind.tokens(in: total)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Circle().fill(kind.color).frame(width: 7, height: 7)
                            Text(kind.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text(UIFormat.compact(value, yi: yi))
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                        Text(UIFormat.share(value, of: sum))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .contentTransition(.numericText())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(value.formatted(.number))
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: sum)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    // ---------------------------------------------------- Agent / 模型 ----

    private func costText(_ stats: UsageStore.ToolStats) -> String {
        stats.events > 0 && stats.unpriced == stats.events
            ? L10n.text("未计价") : UIFormat.cost(stats.cost)
    }

    private var agentCard: some View {
        let rows = state.statRows
        let top = rows.map(\.tokens).max() ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            CardHeader(title: L10n.text("Agent 分布")) {
                Text(rangeLabel).font(.caption).foregroundStyle(.secondary)
            }
            if rows.isEmpty {
                emptyRows
            } else {
                ForEach(rows, id: \.tool) { row in
                    ShareRow(fraction: top > 0 ? Double(row.tokens) / Double(top) : 0,
                             tint: toolColor(row.tool),
                             primary: UIFormat.compact(row.tokens, yi: yi),
                             secondary: costText(row),
                             subtitle: UIFormat.performanceCompact(speed: row.outputTokensPerSecond,
                                                                   ttftMs: row.averageTtftMs)) {
                        Circle().fill(toolColor(row.tool)).frame(width: 8, height: 8)
                        Text(toolDisplayName(row.tool))
                            .font(.callout)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { state.agentFilter = state.agentFilter == row.tool ? nil : row.tool }
                    .help(agentRowHelp(row))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func agentRowHelp(_ row: UsageStore.ToolStats) -> String {
        let action = state.agentFilter == row.tool
            ? L10n.text("显示全部 Agent")
            : L10n.text("只看 \(toolDisplayName(row.tool))")
        let speedLine = L10n.text("输出速度 \(UIFormat.tokenSpeed(row.outputTokensPerSecond)) · 首帧 \(UIFormat.ttft(row.averageTtftMs))")
        return "\(action)\n\(speedLine)"
    }

    private var modelCard: some View {
        let rows = Array(state.modelRows.prefix(8))
        let top = rows.map(\.stats.tokens).max() ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            CardHeader(title: L10n.text("模型榜")) {
                if state.modelRows.count > rows.count {
                    Text(L10n.text("前 \(rows.count) / 共 \(state.modelRows.count)"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if rows.isEmpty {
                emptyRows
            } else {
                ForEach(rows) { row in
                    ShareRow(fraction: top > 0 ? Double(row.stats.tokens) / Double(top) : 0,
                             tint: toolColor(row.tool),
                             primary: UIFormat.compact(row.stats.tokens, yi: yi),
                             secondary: costText(row.stats),
                             subtitle: UIFormat.performanceCompact(speed: row.stats.outputTokensPerSecond,
                                                                   ttftMs: row.stats.averageTtftMs)) {
                        Circle().fill(toolColor(row.tool)).frame(width: 8, height: 8)
                        Text(UIFormat.modelDisplayName(row.model))
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                    }
                    .help(modelRowHelp(row))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func modelRowHelp(_ row: UsageStore.ModelRow) -> String {
        let display = UIFormat.modelDisplayName(row.model)
        let modelDetail = row.model.isEmpty || row.model == display ? display : "\(display) (\(row.model))"
        let header = "\(toolDisplayName(row.tool)) · \(modelDetail)"
        let speed = UIFormat.speedTooltip(timedEvents: row.stats.timedEvents, totalEvents: row.stats.events)
        let ttft = UIFormat.ttftTooltip(ttftEvents: row.stats.ttftEvents, totalEvents: row.stats.events)
        let summary = L10n.text("输出速度 \(UIFormat.tokenSpeed(row.stats.outputTokensPerSecond)) · 首帧 \(UIFormat.ttft(row.stats.averageTtftMs))")
        return "\(header)\n\(summary)\n\(speed)\n\(ttft)"
    }

    private var emptyRows: some View {
        Text(L10n.text("暂无数据"))
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 60)
    }
}

/// 侧栏配额行数预算：纯余额行记 1 单位（~32pt），单进度条窗口行记 2 单位（~56pt），
/// 多模型池行按池数记 `min(4, 1 + 池数)` 单位（2 池记 3 单位，~98pt），
/// 使侧栏配额卡片自然高度稳定不超过主图卡片（~384pt），避免左右高度失衡。
enum OverviewQuotaBudget {
    static let sidebarMaxUnits = 10
    static let sidebarMaxRows = 8
    static let wideMaxRows = 12

    static func visibleCount(hasWindowFlags: [Bool], wide: Bool) -> Int {
        visibleCount(barCounts: hasWindowFlags.map { $0 ? 1 : 0 }, wide: wide)
    }

    static func visibleCount(barCounts: [Int], wide: Bool) -> Int {
        guard !barCounts.isEmpty else { return 0 }
        if wide { return min(barCounts.count, wideMaxRows) }
        var units = 0
        var count = 0
        for bars in barCounts {
            let cost = bars <= 0 ? 1 : min(4, 1 + bars)
            if count > 0 && (count >= sidebarMaxRows || units + cost > sidebarMaxUnits) {
                break
            }
            units += cost
            count += 1
        }
        return count
    }
}

/// 概览页「配额」卡片的位置（settings.json `overview_quota_position`）。
enum OverviewQuotaPosition: String, CaseIterable, Identifiable {
    case right, left, top, bottom, hidden
    var id: String { rawValue }

    var title: String {
        switch self {
        case .right: L10n.text("主图右侧")
        case .left: L10n.text("主图左侧")
        case .top: L10n.text("页面顶部")
        case .bottom: L10n.text("页面底部")
        case .hidden: L10n.text("不显示")
        }
    }

    var symbol: String {
        switch self {
        case .right: "rectangle.righthalf.filled"
        case .left: "rectangle.lefthalf.filled"
        case .top: "rectangle.tophalf.filled"
        case .bottom: "rectangle.bottomhalf.filled"
        case .hidden: "eye.slash"
        }
    }
}

/// 概览配额列表里的一个账号：单池显示最紧窗口的占用条与重置时间；
/// 多模型池（如 Antigravity 的 Gemini 与 Claude / GPT）逐池显示各自最紧窗口；余额账号同行右对齐。
private struct QuotaRow: View {
    let group: SubscriptionCardGroup
    let showAccountLabel: Bool
    private var card: SubscriptionCard { group.primary }

    private let pools: [OverviewQuotaPool]
    private let tightest: SubscriptionWindow?
    var barCount: Int { tightest == nil ? pools.count : 1 }

    init(group: SubscriptionCardGroup, showAccountLabel: Bool) {
        self.group = group
        self.showAccountLabel = showAccountLabel
        let card = group.primary
        let windows = card.snapshot.windows
        pools = QuotaPresentation.overviewPools(from: windows, provider: card.account.provider)
        tightest = pools.isEmpty ? QuotaPresentation.tightestWindow(in: windows) : nil
    }

    var body: some View {
        let stale = card.snapshot.status == .stale
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(providerColor(card.account.provider)).frame(width: 7, height: 7)
                Text(card.account.provider.displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .layoutPriority(1)
                if stale {
                    Text(SubscriptionText.status(.stale))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                if showAccountLabel {
                    Text(SubscriptionText.account(group))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                if pools.isEmpty {
                    if let tightest {
                        Text(SubscriptionText.percent(tightest.usedPercent ?? 0))
                            .font(.callout.monospacedDigit().weight(.semibold))
                            .foregroundStyle(quotaColor(tightest.usedPercent))
                            .layoutPriority(1)
                    } else if let balance = card.snapshot.balances.first {
                        Text(SubscriptionText.money(balance.total, currency: balance.currency))
                            .font(.callout.monospacedDigit().weight(.semibold))
                            .foregroundStyle(stale ? .secondary : .primary)
                            .layoutPriority(1)
                    }
                }
            }
            if !pools.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(pools) { pool in
                        poolRow(pool, stale: stale)
                    }
                }
                .padding(.leading, 13)
                .padding(.top, 1)
            } else if let tightest {
                MeterBar(fraction: (tightest.usedPercent ?? 0) / 100,
                         tint: quotaColor(tightest.usedPercent).opacity(stale ? 0.5 : 1), height: 4)
                QuotaTimeLabel(updates: tightest.resetsAt != nil) { now in
                    let label = SubscriptionText.window(tightest)
                    guard let reset = tightest.resetsAt else { return label }
                    return label + " · " + SubscriptionText.reset(reset, now: now)
                }
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        // 账号标识、余额明细与刷新失败原因统一收进悬停提示，单账号保持清爽。
        .help(QuotaPresentation.accountTooltip(for: group))
        .accessibilityElement(children: .combine)
    }

    private func poolRow(_ pool: OverviewQuotaPool, stale: Bool) -> some View {
        let pct = pool.window.usedPercent ?? 0
        let tint = quotaColor(pool.window.usedPercent)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(pool.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 6)
                Text(SubscriptionText.percent(pct))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(tint)
                    .layoutPriority(1)
            }
            MeterBar(fraction: pct / 100, tint: tint.opacity(stale ? 0.5 : 1), height: 4)
            if pool.window.duration != nil || pool.window.resetsAt != nil {
                QuotaTimeLabel(updates: pool.window.resetsAt != nil) { now in
                    QuotaPresentation.overviewPoolSubtitle(for: pool.window, now: now)
                }
                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
    }
}
