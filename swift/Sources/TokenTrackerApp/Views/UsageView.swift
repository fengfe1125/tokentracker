//
//  UsageView.swift
//  TokenTrackerApp
//
//  用量：同一份范围下按 项目 / 模型 两个角度看，标签在范围栏最前面切换（RootView）。
//

import SwiftUI
import TokenTrackerCore

struct UsageView: View {
    @ObservedObject private var language = LanguageManager.shared
    let state: AppState

    var body: some View {
        Group {
            switch state.usageTab {
            case .projects:
                ProjectsView(model: state.insights, resetRange: { state.refreshVisibleData() })
            case .models:
                ModelsView(state: state)
            }
        }
    }
}

/// 模型标签：汇总指标 + 模型列表 + 占比/Token 构成/缓存命中率可视化，点任一项带着模型筛选去看项目。
struct ModelsView: View {
    @ObservedObject private var language = LanguageManager.shared
    let state: AppState
    @Environment(\.unitYi) private var yi
    @State private var donutMetric: UsageChartMetric = .tokens

    private func openModelProjects(_ model: String) {
        state.insights.query.model = model
        state.usageTab = .projects
    }

    var body: some View {
        let rows = state.modelRows
        let summary = state.modelSummary
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if rows.isEmpty {
                    ContentUnavailableView(L10n.text("暂无数据"), systemImage: "cpu",
                                           description: Text(L10n.text("换个时间范围或 Agent，或等下一次扫描。")))
                        .frame(maxWidth: .infinity, minHeight: 220)
                        .card()
                } else {
                    summaryTiles(summary, count: rows.count)
                    modelList(rows, top: summary.primary?.stats.tokens ?? 0)
                    modelAnalytics(rows, activeCount: summary.activeCount)
                }
            }
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.bottom, Metrics.pagePadding)
            .padding(.top, 10)
        }
        .pageChrome(title: L10n.text("模型"),
                    subtitle: L10n.text("\(rows.count) 个模型"))
    }

    private func summaryTiles(_ summary: ModelSummary, count: Int) -> some View {
        let totals = summary.totals
        let name = summary.primary.map { UIFormat.modelDisplayName($0.model) } ?? "—"
        let share = summary.primary.map { UIFormat.share($0.stats.tokens, of: totals.tokens) } ?? "—"
        let costCaption = totals.unpriced > 0 && totals.unpriced < totals.records
            ? L10n.text("含 \(totals.unpriced) 条未计价") : L10n.text("含估算，非订阅账单")
        return UsageSummaryTiles(totals: totals) {
            StatTile(title: L10n.text("活跃模型"), value: count.formatted(.number),
                     caption: L10n.text("跨 \(summary.agentCount) 个 Agent"))
            StatTile(title: L10n.text("主力模型"), value: name, caption: L10n.text("占比 \(share)"))
            StatTile(title: L10n.text("费用合计"), value: UIFormat.costLabel(totals), caption: costCaption)
        }
    }

    private func modelList(_ rows: [UsageStore.ModelRow], top: Int64) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                let isFirst = index == 0
                let isLast = index == rows.count - 1
                VStack(spacing: 0) {
                    if index > 0 { Divider().padding(.leading, Metrics.cardPadding) }
                    Button {
                        openModelProjects(row.model)
                    } label: {
                        ModelListRow(row: row, top: top, yi: yi)
                    }
                    .buttonStyle(.plain)
                    .help(row.model.isEmpty
                          ? L10n.text("查看用到这个模型的项目")
                          : "\(row.model)\n" + L10n.text("查看用到这个模型的项目"))
                }
                .padding(.top, isFirst ? 6 : 0)
                .padding(.bottom, isLast ? 6 : 0)
                .modifier(CardListRow(isFirst: isFirst, isLast: isLast))
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func modelAnalytics(_ rows: [UsageStore.ModelRow], activeCount: Int) -> some View {
        let donutData = UsageChartBuilder.modelDonut(rows: rows, metric: donutMetric)
        let mixItems = UsageChartBuilder.modelMix(rows: rows)
        let cacheItems = UsageChartBuilder.cacheHitItems(rows: rows)

        AdaptiveLayout(.row(minColumnWidth: 420, spacing: Metrics.sectionSpacing, equalHeight: true)) {
            UsageDonutCard(
                title: L10n.text("模型占比"),
                centerSubtitle: L10n.text("\(donutData.itemCount) 个模型"),
                data: donutData,
                metric: $donutMetric,
                yi: yi,
                onSelect: openModelProjects
            )
            TokenMixBarCard(
                title: L10n.text("模型 Token 构成"),
                items: mixItems,
                totalCount: activeCount,
                yi: yi,
                onSelect: openModelProjects
            )
        }

        if !cacheItems.isEmpty {
            CacheHitComparisonCard(items: cacheItems, yi: yi, onSelect: openModelProjects)
        }
    }
}

private struct ModelListRow: View, Equatable {
    let row: UsageStore.ModelRow
    let top: Int64
    let yi: Bool

    var body: some View {
        ShareRow(fraction: top > 0 ? Double(row.stats.tokens) / Double(top) : 0,
                 tint: toolColor(row.tool),
                 primary: UIFormat.compact(row.stats.tokens, yi: yi),
                 secondary: UIFormat.sessionCost(row.stats)) {
            Circle().fill(toolColor(row.tool)).frame(width: 8, height: 8)
            Text(UIFormat.modelDisplayName(row.model))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Text(toolDisplayName(row.tool))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(0.5)
            if let rate = row.stats.cacheHitRate {
                let pct = String(format: "%.0f%%", rate)
                Text(L10n.text("缓存 \(pct)"))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Text(UIFormat.tokenSpeed(row.stats.outputTokensPerSecond))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(row.stats.outputTokensPerSecond != nil ? .secondary : .tertiary)
                .lineLimit(1)
                .help(UIFormat.speedTooltip(timedEvents: row.stats.timedEvents, totalEvents: row.stats.events))
            Text(L10n.text("首帧 \(UIFormat.ttft(row.stats.averageTtftMs))"))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(row.stats.averageTtftMs != nil ? .secondary : .tertiary)
                .lineLimit(1)
                .help(UIFormat.ttftTooltip(ttftEvents: row.stats.ttftEvents, totalEvents: row.stats.events))
        }
        .padding(.horizontal, Metrics.cardPadding)
        .padding(.vertical, 3)
        .hoverHighlight()
    }
}
