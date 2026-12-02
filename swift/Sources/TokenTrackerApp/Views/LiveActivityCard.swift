//
//  LiveActivityCard.swift
//  TokenTrackerApp
//
//  首页「实时读取」卡片：展示正在进行或刚刚活跃的会话进度、实时耗时、Token、
//  最新一步输出速度（tok/s）与首帧延迟（TTFT）。空闲时在侧栏自动收起为精简一行，
//  让下方「配额」卡片自然顶上。
//

import SwiftUI
import TokenTrackerCore

struct LiveActivityCard: View {
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let sessions: [LiveSessionSnapshot]
    let yi: Bool
    let wide: Bool
    let onSelect: (LiveSessionSnapshot) -> Void

    private var hasInProgress: Bool {
        sessions.contains(where: \.isInProgress)
    }

    var body: some View {
        if sessions.isEmpty {
            if !wide {
                idleCompactBar
            }
        } else {
            activeCard
        }
    }

    /// 空闲态精简一行：不占高度，下方「配额」自然顶上。
    private var idleCompactBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 7, height: 7)
            Text(L10n.text("实时读取"))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(L10n.text("当前空闲"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 10)
        .help(L10n.text("检测到进行中的对话时，这里会实时展开当前 Token、输出速度与首帧延迟"))
    }

    private var activeCard: some View {
        let limit = wide ? 4 : 3
        let shown = Array(sessions.prefix(limit))
        let runningCount = sessions.filter(\.isInProgress).count
        return VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: L10n.text("实时读取")) {
                HStack(spacing: 6) {
                    LivePulseDot(active: hasInProgress, reduceMotion: reduceMotion)
                    Text(runningCount > 0
                         ? L10n.text("\(runningCount) 个进行中")
                         : L10n.text("刚刚活跃"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(runningCount > 0 ? Color.green : .secondary)
                }
            }

            if hasInProgress {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    sessionList(shown, now: context.date)
                }
            } else {
                sessionList(shown, now: Date())
            }

            if sessions.count > shown.count {
                Text(L10n.text("另有 \(sessions.count - shown.count) 个活跃会话"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    @ViewBuilder
    private func sessionList(_ shown: [LiveSessionSnapshot], now: Date) -> some View {
        if wide {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: Metrics.gridSpacing)],
                      alignment: .leading, spacing: 8) {
                ForEach(shown) { session in
                    sessionButton(session, now: now)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(shown) { session in
                    sessionButton(session, now: now)
                }
            }
        }
    }

    private func sessionButton(_ session: LiveSessionSnapshot, now: Date) -> some View {
        Button {
            onSelect(session)
        } label: {
            LiveSessionRowView(session: session, now: now, yi: yi)
                .padding(.vertical, 7)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.primary.opacity(session.isInProgress ? 0.045 : 0.025))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(
                            session.isInProgress
                                ? toolColor(session.tool).opacity(0.28)
                                : Color.primary.opacity(0.06),
                            lineWidth: 0.75)
                )
                .hoverHighlight()
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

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

private struct LiveSessionRowView: View {
    let session: LiveSessionSnapshot
    let now: Date
    let yi: Bool

    private var phaseLabel: String {
        switch session.phase {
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

    private var phaseTint: Color {
        switch session.phase {
        case .waitingFirstToken: return .orange
        case .generating: return .green
        case .runningTool: return .accentColor
        case .recentlyActive: return .secondary
        }
    }

    private var elapsedText: String? {
        guard session.isInProgress, let startMs = session.stepStartedAtMs else { return nil }
        let sec = now.timeIntervalSince1970 - Double(startMs) / 1000.0
        return UIFormat.elapsedSeconds(max(0, sec))
    }

    private var metaLine: String {
        var parts = [toolDisplayName(session.tool)]
        if !session.model.isEmpty { parts.append(UIFormat.modelDisplayName(session.model)) }
        if !session.project.isEmpty { parts.append(session.project) }
        return parts.joined(separator: " · ")
    }

    private var displayedSpeed: Double? {
        session.lastSpeedTokPerSec ?? session.avgSpeedTokPerSec
    }

    private var displayedTtft: Double? {
        session.lastTtftMs ?? session.avgTtftMs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(toolColor(session.tool))
                    .frame(width: 7, height: 7)
                Text(session.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let elapsedText {
                    Text(elapsedText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                Text(phaseLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(phaseTint)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("·")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(metaLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            HStack(spacing: 0) {
                metricCell(label: "Tokens",
                           value: session.recentTokens > 0 ? UIFormat.compact(session.recentTokens, yi: yi) : "—",
                           emphasize: false)
                Spacer(minLength: 6)
                metricCell(label: L10n.text("速度"),
                           value: UIFormat.tokenSpeed(displayedSpeed),
                           emphasize: displayedSpeed != nil)
                Spacer(minLength: 6)
                metricCell(label: L10n.text("首帧"),
                           value: UIFormat.ttft(displayedTtft),
                           emphasize: displayedTtft != nil)
            }
            .padding(.top, 2)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func metricCell(label: String, value: String, emphasize: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Text(value)
                .font(.caption.monospacedDigit().weight(emphasize ? .semibold : .medium))
                .foregroundStyle(value == "—" ? .tertiary : .primary)
                .contentTransition(.numericText())
                .lineLimit(1)
        }
    }
}
