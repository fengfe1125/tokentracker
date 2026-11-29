//
//  SingleBucketTrendView.swift
//  TokenTrackerApp
//
//  单日 / 单活跃桶趋势面板与空趋势面板：
//  当周期（近 7 天 / 本月 / 全部 / 项目趋势）只有 1 个活跃日时，替代铺满画布的巨型单柱，
//  与 TodayPulseView 保持一致的双列沉底卡片质感（220pt 等高，单遍自适应布局，无 GeometryReader）。
//  没有任何数据时，EmptyTrendPanel 呈现结构化的静默占位与周期底轨刻度。
//

import SwiftUI
import TokenTrackerCore

struct SingleBucketTrendView: View {
    @ObservedObject private var language = LanguageManager.shared

    let point: TrendPoint
    let periodSlots: [TrendPoint]
    var unpriced: Bool = false
    let yi: Bool

    @State private var hoveredSlotID: String?
    @State private var hoverToken = HoverTokenBox()

    private var hoveredSlot: TrendPoint? {
        guard let hoveredSlotID else { return nil }
        return periodSlots.first { $0.id == hoveredSlotID }
    }

    private var totalTokens: Int64 {
        Int64(point.tokens)
    }

    private var inputSideTokens: Int64 {
        Int64(point.input + point.cacheRead + point.cacheWrite)
    }

    private var cacheHitRate: Double? {
        guard inputSideTokens > 0 else { return nil }
        return point.cacheRead / Double(inputSideTokens) * 100
    }

    var body: some View {
        AdaptiveEqualColumnsLayout(
            minColumnWidth: 235,
            spacing: 10,
            equalHeight: true,
            horizontalHeight: 220,
            minHorizontalWidthOverride: 475
        ) {
            leftPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            rightPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onDisappear { hoverToken.unregister() }
        .onChange(of: periodSlots) { _, _ in
            if hoveredSlotID != nil { hoveredSlotID = nil }
        }
    }

    // ------------------------------------------------------ 左侧：单日摘要 + 活动轨 / 效率条 ----

    private var leftPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            leftHeader
                .frame(height: 18)

            heroMetric

            Spacer(minLength: 4)

            Divider()

            if periodSlots.count > 1 {
                periodActivityRail
            } else {
                efficiencyStrip
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sunkPanel(padding: 12, radius: 12)
    }

    @ViewBuilder
    private var leftHeader: some View {
        if let hovered = hoveredSlot {
            HStack(spacing: 6) {
                Text(PeriodTrendBuilder.shortDateLabel(hovered.id))
                    .font(.caption.monospacedDigit().weight(.semibold))
                if hovered.tokens > 0 {
                    Text(UIFormat.compact(Int64(hovered.tokens), yi: yi))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.brand)
                    if hovered.cost > 0 {
                        Text(UIFormat.costPrecise(hovered.cost))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(L10n.text("无已记录用量"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            .lineLimit(1)
        } else {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.brand)
                    .frame(width: 7, height: 7)
                Text(point.day)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Pill(
                    text: periodSlots.count > 1
                        ? L10n.text("1 / \(periodSlots.count) 天活跃")
                        : L10n.text("单日记录"),
                    tint: .brand
                )
            }
        }
    }

    private var heroMetric: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(UIFormat.compact(totalTokens, yi: yi))
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text("Tokens")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .help(totalTokens.formatted(.number))

            HStack(spacing: 10) {
                if unpriced {
                    Text(L10n.text("未计价"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if point.cost > 0 {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.costSeries)
                            .frame(width: 6, height: 6)
                        Text(UIFormat.costPrecise(point.cost))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                }
                if inputSideTokens > 0 {
                    Text(L10n.text("缓存命中 \(UIFormat.percent(cacheHitRate))"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var periodActivityRail: some View {
        let axis = PeriodTrendBuilder.railAxisLabels(for: periodSlots)
        let spacing: CGFloat = periodSlots.count > 14 ? 3 : 6
        return VStack(spacing: 4) {
            HStack(alignment: .bottom, spacing: spacing) {
                ForEach(periodSlots) { slot in
                    let isActive = slot.tokens > 0
                    let isHovered = hoveredSlotID == slot.id
                    VStack(spacing: 3) {
                        if isActive {
                            Circle()
                                .fill(Color.brand)
                                .frame(width: 5, height: 5)
                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                .fill(Color.brand.opacity(isHovered ? 1.0 : 0.88))
                                .frame(maxWidth: 26)
                                .frame(height: 32)
                                .overlay {
                                    if isHovered {
                                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.6), lineWidth: 1)
                                    }
                                }
                        } else {
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(Color.primary.opacity(isHovered ? 0.22 : 0.09))
                                .frame(maxWidth: 26)
                                .frame(height: 5)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            guard !ScrollActivity.shared.isScrolling else { return }
                            if hoveredSlotID != slot.id { hoveredSlotID = slot.id }
                            hoverToken.setActive(true) {
                                if hoveredSlotID != nil { hoveredSlotID = nil }
                            }
                        } else if hoveredSlotID == slot.id {
                            hoverToken.unregister()
                            hoveredSlotID = nil
                        }
                    }
                }
            }
            .frame(height: 44)

            if let axis {
                HStack {
                    Text(axis.start)
                    Spacer()
                    if let mid = axis.mid {
                        Text(mid)
                        Spacer()
                    }
                    Text(axis.end)
                }
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
            }
        }
    }

    private var efficiencyStrip: some View {
        let hitFraction = (cacheHitRate ?? 0) / 100
        let outputTokens = Int64(point.output)
        let outputFraction = point.tokens > 0 ? point.output / point.tokens : 0
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(L10n.text("输入侧"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(UIFormat.compact(inputSideTokens, yi: yi))
                        .font(.caption2.monospacedDigit().weight(.medium))
                }
                .lineLimit(1)
                MeterBar(fraction: hitFraction, tint: TokenKind.cacheRead.color, height: 4)
                Text(L10n.text("缓存命中 \(UIFormat.percent(cacheHitRate))"))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(L10n.text("输出"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(UIFormat.compact(outputTokens, yi: yi))
                        .font(.caption2.monospacedDigit().weight(.medium))
                }
                .lineLimit(1)
                MeterBar(fraction: outputFraction, tint: TokenKind.output.color, height: 4)
                Text(UIFormat.share(outputTokens, of: totalTokens))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // ------------------------------------------------------ 右侧：四类 Token 构成 ----

    private var rightPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L10n.text("Token 构成"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(L10n.text("占比分布"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            SegmentedBar(
                segments: TokenKind.allCases.map { kind in
                    SegmentedBarSegment(value: point.value(kind), color: kind.color, minWidth: 3)
                },
                height: 9
            )

            VStack(spacing: 7) {
                ForEach(TokenKind.allCases) { kind in
                    let val = Int64(point.value(kind))
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(kind.color)
                            .frame(width: 7, height: 7)
                        Text(kind.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(UIFormat.compact(val, yi: yi))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .lineLimit(1)
                        Text(UIFormat.share(val, of: totalTokens))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(minWidth: 38, alignment: .trailing)
                            .lineLimit(1)
                    }
                    .help(val.formatted(.number))
                }
            }

            Spacer(minLength: 0)

            Divider()

            Text(L10n.text("出现 ≥ 2 个活跃日后自动切回趋势柱图"))
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sunkPanel(padding: 12, radius: 12)
    }
}

struct EmptyTrendPanel: View {
    let title: String
    var description: String? = nil
    var slots: [TrendPoint] = []
    var height: CGFloat = 220

    var body: some View {
        let axis = PeriodTrendBuilder.railAxisLabels(for: slots)
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            VStack(spacing: 6) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                if let description, !description.isEmpty {
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)

            if slots.count >= 2 {
                VStack(spacing: 4) {
                    HStack(spacing: slots.count > 14 ? 3 : 6) {
                        ForEach(slots) { _ in
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                                .frame(maxWidth: .infinity)
                                .frame(height: 3)
                        }
                    }
                    if let axis {
                        HStack {
                            Text(axis.start)
                            Spacer()
                            if let mid = axis.mid {
                                Text(mid)
                                Spacer()
                            }
                            Text(axis.end)
                        }
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sunkPanel(padding: 14, radius: 12)
        .frame(height: height)
    }
}
