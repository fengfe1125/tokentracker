//
//  LiveActivityCard.swift
//  TokenTrackerApp
//
//  首页全宽「实时读取」卡片：展示正在进行或刚刚活跃的会话进度、实时耗时、Token、
//  滚动输出速度（tok/s）与首帧延迟（TTFT）。
//  - 0 个会话：由 OverviewView 隐藏（0pt）；
//  - 1 个会话：一行会话信息和已有的速度、首帧、用量指标；
//  - 2+ 个会话：单遍自适应多列网格（AdaptiveLayout.grid，2–4 列等高），
//    默认折叠为 1 整行并支持一键「展开全部 / 收起列表」。
//

import SwiftUI
import TokenTrackerCore

struct LiveActivityCard: View {
    nonisolated static let minTileWidth: CGFloat = 260
    nonisolated static let maxColumns = 4
    nonisolated static let gridSpacing: CGFloat = 10
    nonisolated static let expandedLimit = 12

    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let sessions: [LiveSessionSnapshot]
    let yi: Bool
    let onSelect: (LiveSessionSnapshot) -> Void

    @State private var collapsedColumns = 3
    @State private var isExpanded = false

    private var canExpand: Bool {
        sessions.count > 1 && sessions.count > collapsedColumns
    }

    private var effectiveExpanded: Bool {
        isExpanded && canExpand
    }

    var body: some View {
        let runningCount = sessions.count(where: \.isInProgress)
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(title: L10n.text("实时读取")) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        LivePulseDot(active: runningCount > 0, reduceMotion: reduceMotion)
                        Text(runningCount > 0
                             ? L10n.text("\(runningCount) 个进行中")
                             : L10n.text("刚刚活跃"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(runningCount > 0 ? Color.green : .secondary)
                    }
                    if canExpand {
                        LiveExpandTogglePill(expanded: effectiveExpanded, totalCount: sessions.count) {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                                isExpanded.toggle()
                            }
                        }
                    }
                }
            }

            if runningCount > 0 {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    sessionContent(now: context.date)
                }
            } else {
                sessionContent(now: Date())
            }

            if effectiveExpanded && sessions.count > Self.expandedLimit {
                Text(L10n.text("仅展示最近 \(Self.expandedLimit) 个，共 \(sessions.count) 个活跃会话"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Int.self) { proxy in
            AdaptiveLayout.maxColumnsFitting(
                width: proxy.size.width,
                minColumnWidth: Self.minTileWidth,
                maxColumns: Self.maxColumns,
                spacing: Self.gridSpacing
            )
        } action: { cols in
            if collapsedColumns != cols {
                collapsedColumns = cols
            }
        }
        .onChange(of: canExpand) { _, next in
            if !next && isExpanded {
                isExpanded = false
            }
        }
        .card()
    }

    @ViewBuilder
    private func sessionContent(now: Date) -> some View {
        if sessions.count == 1, let single = sessions.first {
            singleSessionButton(single, now: now)
        } else {
            AdaptiveLayout(.grid(
                minColumnWidth: Self.minTileWidth,
                maxColumns: Self.maxColumns,
                spacing: Self.gridSpacing
            )) {
                ForEach(sessions.prefix(effectiveExpanded ? Self.expandedLimit : collapsedColumns)) { session in
                    tileSessionButton(session, now: now)
                }
            }
        }
    }

    private func singleSessionButton(_ session: LiveSessionSnapshot, now: Date) -> some View {
        Button {
            onSelect(session)
        } label: {
            HStack(spacing: 16) {
                LiveIdentity(session: session, now: now)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LiveMetrics(session: session, now: now, yi: yi, compact: false)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .hoverHighlight()
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding(.horizontal, -6)
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .help(LiveSessionPresentation.tooltip(for: session, yi: yi, now: now))
    }

    private func tileSessionButton(_ session: LiveSessionSnapshot, now: Date) -> some View {
        Button {
            onSelect(session)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                LiveIdentity(session: session, now: now)
                LiveMetrics(session: session, now: now, yi: yi, compact: true)
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .liveTileChrome(session: session)
        }
        .buttonStyle(.plain)
        .help(LiveSessionPresentation.tooltip(for: session, yi: yi, now: now))
    }
}

// ------------------------------------------------------------------ 公共格式化与展示 ----

enum LiveSessionPresentation {
    static func phaseLabel(_ phase: LiveSessionPhase) -> String {
        switch phase {
        case .waitingFirstToken:
            return L10n.text("等待首帧")
        case .generating:
            return L10n.text("生成中")
        case .runningTool(let name):
            return L10n.text("执行 \(name)")
        case .recentlyActive:
            return L10n.text("刚完成")
        }
    }

    static func phaseTint(_ phase: LiveSessionPhase) -> Color {
        switch phase {
        case .waitingFirstToken: return .orange
        case .generating: return .green
        case .runningTool: return .accentColor
        case .recentlyActive: return .secondary
        }
    }

    static func elapsedText(for session: LiveSessionSnapshot, now: Date) -> String? {
        guard session.isInProgress, let startMs = session.stepStartedAtMs else { return nil }
        let sec = now.timeIntervalSince1970 - Double(startMs) / 1000.0
        return UIFormat.elapsedSeconds(max(0, sec))
    }

    /// 工具 · 模型（· 项目，当项目名与会话标题相同时去重，避免重复占宽导致截断）。
    static func metaLine(for session: LiveSessionSnapshot) -> String {
        var parts = [toolDisplayName(session.tool)]
        if !session.model.isEmpty {
            parts.append(UIFormat.modelDisplayName(session.model))
        }
        let project = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.isEmpty && project.caseInsensitiveCompare(title) != .orderedSame {
            parts.append(project)
        }
        return parts.joined(separator: " · ")
    }

    static func displayedSpeed(for session: LiveSessionSnapshot, now: Date) -> Double? {
        session.isInProgress ? session.rollingSpeed(atMs: Int64(now.timeIntervalSince1970 * 1000))
            : session.lastSpeedTokPerSec
    }

    /// 进行中的会话只用本轮的 10 秒滚动速度，窗口为空时仅可另标已有的加权均速。
    static func speedMetric(for session: LiveSessionSnapshot, now: Date) -> (label: String, value: Double)? {
        if let value = displayedSpeed(for: session, now: now), validSpeed(value) {
            return (session.isInProgress ? L10n.text("实时速度") : L10n.text("最近速度"), value)
        }
        if let average = session.avgSpeedTokPerSec, validSpeed(average) {
            return (L10n.text("加权均速"), average)
        }
        return nil
    }

    private static func validSpeed(_ value: Double) -> Bool {
        value > 0 && value < Double(Int.max)
    }

    static func displayedTtft(for session: LiveSessionSnapshot) -> Double? {
        if session.tool == "claude", session.phase == .waitingFirstToken { return nil }
        guard let value = session.lastTtftMs, value.isFinite, value > 0 else { return nil }
        return value
    }

    static func ttftText(for session: LiveSessionSnapshot) -> String {
        guard let ms = displayedTtft(for: session) else { return "—" }
        return (session.isTtftEstimated ? "≈" : "") + UIFormat.ttft(ms)
    }

    static func tokensText(for session: LiveSessionSnapshot, yi: Bool) -> String {
        session.recentTokens > 0 ? UIFormat.compact(session.recentTokens, yi: yi) : "—"
    }

    static func tooltip(for session: LiveSessionSnapshot, yi: Bool, now: Date) -> String {
        var metaParts = [phaseLabel(session.phase), toolDisplayName(session.tool)]
        if !session.model.isEmpty {
            metaParts.append(UIFormat.modelDisplayName(session.model))
        }
        let project = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.isEmpty {
            metaParts.append(project)
        }
        var statParts: [String] = []
        if session.recentTokens > 0 { statParts.append("Tokens \(tokensText(for: session, yi: yi))") }
        if session.recentOutputTokens > 0 {
            statParts.append("\(L10n.text("最近输出")) \(UIFormat.compact(session.recentOutputTokens, yi: yi))")
        }
        if let metric = speedMetric(for: session, now: now) {
            statParts.append("\(metric.label) \(UIFormat.tokenSpeed(metric.value))")
            if let average = session.avgSpeedTokPerSec, validSpeed(average), metric.value != average {
                statParts.append("\(L10n.text("加权均速")) \(UIFormat.tokenSpeed(average))")
            }
        }
        if displayedTtft(for: session) != nil {
            statParts.append("\(L10n.text("首帧")) \(ttftText(for: session))")
        }
        if let elapsed = elapsedText(for: session, now: now) {
            statParts.append("\(L10n.text("耗时")) \(elapsed)")
        }
        return [
            session.title, metaParts.joined(separator: " · "), statParts.joined(separator: " · "),
            session.isInProgress && displayedSpeed(for: session, now: now) != nil
                ? L10n.text("实时速度按最近 10 秒已记录的输出估算，每秒刷新。") : "",
            session.isTtftEstimated && displayedTtft(for: session) != nil ? L10n.text("≈ 表示估算首帧") : "",
            L10n.text("点击可看详情"),
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

private extension View {
    func liveTileChrome(session: LiveSessionSnapshot) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return self
            .background(
                shape.fill(session.isInProgress ? Color.sunkSurface : Color.primary.opacity(0.028))
            )
            .overlay(
                shape.strokeBorder(
                    session.isInProgress
                        ? toolColor(session.tool).opacity(0.24)
                        : Color.cardBorder,
                    lineWidth: 0.75
                )
            )
            .hoverHighlight()
            .clipShape(shape)
    }
}

// ------------------------------------------------------------------ 控件 ----

private struct LivePulseDot: View {
    let active: Bool
    let reduceMotion: Bool
    @State private var pulsing = false

    var body: some View {
        ZStack {
            if active && !reduceMotion {
                Circle()
                    .fill(Color.green.opacity(0.32))
                    .frame(width: 12, height: 12)
                    .scaleEffect(pulsing ? 1.25 : 0.75)
                    .opacity(pulsing ? 0.15 : 0.75)
                    .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: pulsing)
            }
            Circle()
                .fill(active ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 7, height: 7)
        }
        .frame(width: 12, height: 12)
        .onAppear { pulsing = active }
        .onChange(of: active) { _, next in pulsing = next }
    }
}

private struct LivePhasePill: View {
    let phase: LiveSessionPhase

    var body: some View {
        let tint = LiveSessionPresentation.phaseTint(phase)
        Text(LiveSessionPresentation.phaseLabel(phase))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.13), in: Capsule())
            .frame(maxWidth: 108, alignment: .leading)
    }
}

private struct LiveExpandTogglePill: View {
    let expanded: Bool
    let totalCount: Int
    let action: () -> Void
    @State private var hovering = false
    @State private var hoverToken = HoverTokenBox()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(expanded
                     ? L10n.text("收起列表")
                     : L10n.text("展开全部（\(totalCount)）"))
                    .font(.system(size: 10.5, weight: expanded ? .semibold : .medium))
                    .lineLimit(1)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(expanded ? Color.brand : (hovering ? Color.primary : Color.secondary))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(
                    expanded
                        ? Color.brand.opacity(0.14)
                        : Color.primary.opacity(hovering ? 0.08 : 0.05)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    expanded ? Color.clear : Color.primary.opacity(hovering ? 0.16 : 0.08),
                    lineWidth: 0.5
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { active in
            if active {
                guard !ScrollActivity.shared.isScrolling else { return }
                hovering = true
                hoverToken.setActive(true) { hovering = false }
            } else {
                hoverToken.unregister()
                hovering = false
            }
        }
        .onDisappear {
            hoverToken.unregister()
            hovering = false
        }
    }
}

private struct LiveIdentity: View {
    let session: LiveSessionSnapshot
    let now: Date

    var body: some View {
        HStack(spacing: 10) {
            let tint = toolColor(session.tool)
            Image(systemName: "terminal")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(session.title.isEmpty ? toolDisplayName(session.tool) : session.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    LivePhasePill(phase: session.phase)
                        .layoutPriority(1)
                }
                HStack(spacing: 6) {
                    Text(LiveSessionPresentation.metaLine(for: session))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let elapsed = LiveSessionPresentation.elapsedText(for: session, now: now) {
                        Text("· \(elapsed)").monospacedDigit().fixedSize()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

/// A shared, compact set of values for both the single session and the grid.
/// The phase and elapsed time stand on their own while the first sample is pending.
private struct LiveMetrics: View {
    let session: LiveSessionSnapshot
    let now: Date
    let yi: Bool
    let compact: Bool

    var body: some View {
        let speed = LiveSessionPresentation.speedMetric(for: session, now: now)
        let ttft = LiveSessionPresentation.ttftText(for: session)
        HStack(spacing: compact ? 8 : 22) {
            if session.recentTokens > 0 {
                metric("Tokens", LiveSessionPresentation.tokensText(for: session, yi: yi))
            }
            if let speed {
                metric(speed.label, UIFormat.tokenSpeed(speed.value), accent: true)
            }
            if ttft != "—" {
                metric(L10n.text("首帧"), ttft)
            }
        }
    }

    private func metric(_ label: String, _ value: String, accent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font((compact ? Font.caption : .body).monospacedDigit().weight(.semibold))
                .foregroundStyle(accent ? Color.brand : .primary)
                .contentTransition(.numericText())
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(minWidth: compact ? nil : 70, maxWidth: compact ? .infinity : nil, alignment: .leading)
    }
}
