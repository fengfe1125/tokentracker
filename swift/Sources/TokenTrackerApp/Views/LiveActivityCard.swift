//
//  LiveActivityCard.swift
//  TokenTrackerApp
//
//  首页全宽「实时读取」卡片：展示正在进行或刚刚活跃的会话进度、实时耗时、Token、
//  滚动输出速度（tok/s）与首帧延迟（TTFT）。
//  - 0 个会话：由 OverviewView 隐藏（0pt）；
//  - 1 个会话：左侧指标与右侧详细速度曲线；
//  - 2+ 个会话：单遍自适应多列网格（AdaptiveAutoGridLayout，2–4 列等高），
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

    private var hasInProgress: Bool {
        sessions.contains(where: \.isInProgress)
    }

    private var runningCount: Int {
        sessions.filter(\.isInProgress).count
    }

    private var canExpand: Bool {
        sessions.count > 1 && sessions.count > collapsedColumns
    }

    private var effectiveExpanded: Bool {
        isExpanded && canExpand
    }

    private var visibleSessions: [LiveSessionSnapshot] {
        guard sessions.count > 1 else { return sessions }
        let limit = effectiveExpanded ? Self.expandedLimit : collapsedColumns
        return Array(sessions.prefix(limit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(title: L10n.text("实时读取")) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        LivePulseDot(active: hasInProgress, reduceMotion: reduceMotion)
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

            if hasInProgress {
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
            AdaptiveAutoGridLayout.maxColumnsFitting(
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
            AdaptiveAutoGridLayout(
                minColumnWidth: Self.minTileWidth,
                maxColumns: Self.maxColumns,
                spacing: Self.gridSpacing
            ) {
                ForEach(visibleSessions) { session in
                    tileSessionButton(session, now: now)
                }
            }
        }
    }

    private func singleSessionButton(_ session: LiveSessionSnapshot, now: Date) -> some View {
        Button {
            onSelect(session)
        } label: {
            HStack(spacing: 18) {
                LiveSessionTileView(session: session, now: now, yi: yi)
                Divider()
                LiveSpeedDetail(session: session, now: now, yi: yi)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 9)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .liveTileChrome(session: session)
        }
        .buttonStyle(.plain)
        .help(LiveSessionPresentation.tooltip(for: session, yi: yi, now: now))
    }

    private func tileSessionButton(_ session: LiveSessionSnapshot, now: Date) -> some View {
        Button {
            onSelect(session)
        } label: {
            VStack(spacing: 6) {
                LiveSessionTileView(session: session, now: now, yi: yi)
                LiveSpeedTrace(samples: LiveSessionPresentation.trace(for: session, now: now))
                    .frame(height: 24)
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

    static func trace(for session: LiveSessionSnapshot, now: Date) -> [Double?] {
        session.isInProgress ? session.rollingTrace(atMs: Int64(now.timeIntervalSince1970 * 1000))
            : session.speedHistory.map(Optional.some)
    }

    static func speedLabel(for session: LiveSessionSnapshot) -> String {
        session.isInProgress ? L10n.text("实时速度") : L10n.text("最近速度")
    }

    static func displayedSpeed(for session: LiveSessionSnapshot, now: Date) -> Double? {
        session.isInProgress ? session.rollingSpeed(atMs: Int64(now.timeIntervalSince1970 * 1000))
            : session.lastSpeedTokPerSec
    }

    static func displayedTtft(for session: LiveSessionSnapshot) -> Double? {
        if session.tool == "claude", session.phase == .waitingFirstToken { return nil }
        return session.lastTtftMs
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
        var statParts = [
            "Tokens \(tokensText(for: session, yi: yi))",
            "\(speedLabel(for: session)) \(UIFormat.tokenSpeed(displayedSpeed(for: session, now: now)))",
            "\(L10n.text("首帧")) \(ttftText(for: session))",
        ]
        if let elapsed = elapsedText(for: session, now: now) {
            statParts.append("\(L10n.text("耗时")) \(elapsed)")
        }
        return [
            session.title,
            metaParts.joined(separator: " · "),
            statParts.joined(separator: " · "),
            session.isInProgress ? L10n.text("实时速度按最近 10 秒已记录的输出估算，每秒刷新。曲线显示最近 60 秒，空白表示暂无样本。")
                : L10n.text("曲线按有效输出步骤绘制，≈ 表示估算首帧"),
            L10n.text("点击可看详情"),
        ].joined(separator: "\n")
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
            .fixedSize(horizontal: true, vertical: false)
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

private struct LiveSpeedTrace: View {
    let samples: [Double?]

    var body: some View {
        ZStack {
            if let peak = samples.compactMap({ $0 }).max(), peak > 0 {
                Canvas { context, size in
                    var path = Path()
                    var previous: CGPoint?
                    for (index, sample) in samples.enumerated() {
                        guard let sample else {
                            previous = nil
                            continue
                        }
                        let x = Double(index) / Double(max(1, samples.count - 1))
                        let point = CGPoint(x: 3 + (size.width - 6) * x,
                                            y: 3 + (size.height - 6) * (1 - sample / peak))
                        if previous == nil {
                            path.move(to: point)
                            context.fill(Path(ellipseIn: CGRect(x: point.x - 1, y: point.y - 1,
                                                                width: 2, height: 2)), with: .color(.brand))
                        } else {
                            path.addLine(to: point)
                        }
                        previous = point
                    }
                    context.stroke(path, with: .color(.brand),
                                   style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    if let end = previous {
                        context.fill(Path(ellipseIn: CGRect(x: end.x - 2.5, y: end.y - 2.5,
                                                            width: 5, height: 5)), with: .color(.brand))
                    }
                }
                .background(alignment: .bottom) { Divider().opacity(0.45) }
            } else {
                Text(L10n.text("暂无速度样本"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct LiveSpeedDetail: View {
    let session: LiveSessionSnapshot
    let now: Date
    let yi: Bool

    var body: some View {
        let samples = LiveSessionPresentation.trace(for: session, now: now)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.text("输出速度")).font(.caption.weight(.medium))
                Spacer()
                if session.isInProgress {
                    Text(L10n.text("最近 60 秒")).font(.caption2).foregroundStyle(.secondary)
                } else if !session.speedHistory.isEmpty {
                    Text(L10n.text("最近 \(session.speedHistory.count) 步"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            LiveSpeedTrace(samples: samples).frame(height: 42)
            HStack(spacing: 8) {
                LiveMetricCell(label: L10n.text("最近输出"),
                               value: session.recentOutputTokens > 0
                                   ? UIFormat.compact(session.recentOutputTokens, yi: yi) : "—",
                               emphasize: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LiveMetricCell(label: L10n.text("加权均速"),
                               value: UIFormat.tokenSpeed(session.avgSpeedTokPerSec), emphasize: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LiveMetricCell(label: L10n.text("曲线峰值"),
                               value: UIFormat.tokenSpeed(samples.compactMap { $0 }.max()), emphasize: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct LiveSessionTileView: View {
    let session: LiveSessionSnapshot
    let now: Date
    let yi: Bool

    var body: some View {
        let elapsedText = LiveSessionPresentation.elapsedText(for: session, now: now)
        let speed = LiveSessionPresentation.displayedSpeed(for: session, now: now)
        let ttft = LiveSessionPresentation.displayedTtft(for: session)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(toolColor(session.tool))
                    .frame(width: 7, height: 7)
                Text(session.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Spacer(minLength: 6)
                if let elapsedText {
                    Text(elapsedText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            HStack(spacing: 6) {
                LivePhasePill(phase: session.phase)
                Text(LiveSessionPresentation.metaLine(for: session))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Divider().opacity(0.45)

            HStack(spacing: 8) {
                LiveMetricCell(
                    label: "Tokens",
                    value: LiveSessionPresentation.tokensText(for: session, yi: yi),
                    emphasize: false
                )
                .frame(maxWidth: .infinity, alignment: .leading)

                LiveMetricCell(
                    label: LiveSessionPresentation.speedLabel(for: session),
                    value: UIFormat.tokenSpeed(speed),
                    emphasize: speed != nil
                )
                .frame(maxWidth: .infinity, alignment: .leading)

                LiveMetricCell(
                    label: L10n.text("首帧"),
                    value: LiveSessionPresentation.ttftText(for: session),
                    emphasize: ttft != nil
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct LiveMetricCell: View {
    let label: String
    let value: String
    let emphasize: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.caption.monospacedDigit().weight(emphasize ? .semibold : .medium))
                .foregroundStyle(value == "—" ? .tertiary : .primary)
                .minimumScaleFactor(0.82)
                .contentTransition(.numericText())
                .lineLimit(1)
        }
    }
}
