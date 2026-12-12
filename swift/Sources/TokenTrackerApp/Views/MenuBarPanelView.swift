//
//  MenuBarPanelView.swift
//  TokenTrackerApp
//
//  菜单栏速览面板：左键点状态栏图标弹出，不开主窗口就能看完
//  今日用量、风险、各账号配额、选定的运行中端口和最近会话。
//  需要细看时从这里进主面板；状态栏显示方式在设置里改，刘海圆环等低频项在「⋯」里。
//

import SwiftUI
import TokenTrackerCore

/// 面板发出的动作，由 StatusItemController 接到 AppDelegate。
struct MenuBarPanelActions {
    var openMain: () -> Void = {}
    var openSession: (_ tool: String, _ sessionID: String) -> Void = { _, _ in }
    var openLiveSession: (_ live: LiveSessionSnapshot) -> Void = { _ in }
    var openAccounts: () -> Void = {}
    var openAccount: (_ groupID: String) -> Void = { _ in }
    var openSettings: () -> Void = {}
    var openPorts: () -> Void = {}
    var openPort: (_ port: Int) -> Void = { _ in }
    var openTasks: () -> Void = {}
    var quit: () -> Void = {}
}

struct MenuBarPanelView: View {
    static let width: CGFloat = 340

    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject private var notch = NotchHUDPreferences.shared
    @ObservedObject var state: AppState
    let actions: MenuBarPanelActions

    private var yi: Bool { state.prefs.unitYi }

    /// 有官方数据（新鲜或过期）的账号组；读不到额度的只计数。同一账号的多把 API Key 合并为一张卡。
    private var quotaGroups: [SubscriptionCardGroup] {
        state.subscriptionGroups.filter {
            let snapshot = $0.primary.snapshot
            return (snapshot.status == .current || snapshot.status == .stale)
                && !(snapshot.windows.isEmpty && snapshot.balances.isEmpty)
        }
    }

    private var unreadableCount: Int {
        state.subscriptionCards.filter {
            switch $0.snapshot.status {
            case .signedOut, .expired, .forbidden, .failed: return true
            case .loading, .current, .stale, .unsupported: return false
            }
        }.count
    }

    /// 官方配额风险已由下方「配额」进度条直接呈现，面板里只保留预算类提醒，避免重复。
    private var risks: [RiskNotice] {
        state.insights.risks.filter { $0.level > 0 && !$0.id.hasPrefix("quota:") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            today
            if !state.liveSessions.isEmpty {
                section(L10n.text("实时读取")) { liveList }
            }
            if !risks.isEmpty {
                section { riskList }
            }
            if !quotaGroups.isEmpty || unreadableCount > 0 {
                section(L10n.text("配额")) { quotas }
            }
            if !state.prefs.menubarPorts.isEmpty {
                section(L10n.text("运行中的端口")) {
                    PanelPorts(model: state.ports, pinned: state.prefs.menubarPorts, actions: actions)
                }
            }
            if !state.recentSessions.isEmpty {
                section(L10n.text("最近会话")) { sessions }
            }
            Divider()
            footer
        }
        .frame(width: Self.width)
        .tint(.brand)
        .onAppear { state.ports.beginWatching() }
        .onDisappear { state.ports.endWatching() }
    }

    private func section<Content: View>(_ title: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().padding(.bottom, 4)
            if let title {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    // ------------------------------------------------------------ 今日 ----

    private var today: some View {
        let shares = TodayHeatStripModel.toolShares(from: state.todayByTool)
        let summary = TodayHeatStripModel.summary(hours: state.todayHours)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("今日 Token"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(state.today.map { UIFormat.compact($0.tokens, yi: yi) } ?? "—")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(costLine)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 5) {
                    todaySummaryPill(summary: summary)
                    if !shares.isEmpty {
                        todayToolBreakdown(shares)
                    }
                }
                .padding(.top, 2)
            }
            TodayHeatStrip(hours: state.todayHours, yi: yi)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private func todaySummaryPill(summary: (maxVal: Double, peakHour: Int?, activeCount: Int)) -> some View {
        Group {
            if let peak = summary.peakHour, summary.activeCount > 0 {
                let peakHourText = String(format: "%02d", peak)
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.brand)
                        .frame(width: 5, height: 5)
                    Text(L10n.text("\(peakHourText)时峰值 · 活跃 \(summary.activeCount)h"))
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .foregroundStyle(Color.brand)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.brand.opacity(0.14), in: Capsule())
            } else {
                Text(L10n.text("今日暂无活跃"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
        }
    }

    private func todayToolBreakdown(_ shares: [TodayHeatStripModel.ToolShare]) -> some View {
        HStack(spacing: 6) {
            if shares.count <= 2 {
                ForEach(shares) { tool in
                    toolShareLabel(tool)
                }
            } else if let top = shares.first {
                toolShareLabel(top)
                HStack(spacing: 2.5) {
                    ForEach(shares.dropFirst().prefix(3)) { tool in
                        Circle()
                            .fill(toolColor(tool.id))
                            .frame(width: 5.5, height: 5.5)
                    }
                    Text(verbatim: "+\(shares.count - 1)")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .lineLimit(1)
    }

    private func toolShareLabel(_ tool: TodayHeatStripModel.ToolShare) -> some View {
        HStack(spacing: 3.5) {
            Circle()
                .fill(toolColor(tool.id))
                .frame(width: 5.5, height: 5.5)
            Text(verbatim: "\(tool.name) \(tool.percent)%")
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private var costLine: String {
        guard let today = state.today else { return L10n.text("今日暂无数据") }
        if today.unpriced { return L10n.text("未计价") }
        return UIFormat.cost(today.cost) + " · " + L10n.text("含估算，非订阅账单")
    }

    // ------------------------------------------------------------ 实时 ----

    private var liveList: some View {
        let shown = Array(state.liveSessions.prefix(2))
        let hasRunning = shown.contains(where: \.isInProgress)
        return VStack(alignment: .leading, spacing: 4) {
            if hasRunning {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    liveRows(shown, now: context.date)
                }
            } else {
                liveRows(shown, now: Date())
            }
            if state.liveSessions.count > shown.count {
                Text(L10n.text("另有 \(state.liveSessions.count - shown.count) 个活跃会话"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 1)
            }
        }
    }

    private func liveRows(_ shown: [LiveSessionSnapshot], now: Date) -> some View {
        VStack(spacing: 4) {
            ForEach(shown) { session in
                Button { actions.openLiveSession(session) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(session.isInProgress ? Color.green : toolColor(session.tool))
                                .frame(width: 6.5, height: 6.5)
                            Text(session.title)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 6)
                            if session.isInProgress, let startMs = session.stepStartedAtMs {
                                let sec = max(0, now.timeIntervalSince1970 - Double(startMs) / 1000.0)
                                Text(UIFormat.elapsedSeconds(sec))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        HStack(spacing: 5) {
                            Text(livePhaseLabel(session.phase))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(livePhaseTint(session.phase))
                                .lineLimit(1)
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Text(toolDisplayName(session.tool))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            if session.recentTokens > 0 {
                                Text(UIFormat.compact(session.recentTokens, yi: yi))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 5)
                    .padding(.horizontal, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(session.isInProgress ? 0.05 : 0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                session.isInProgress
                                    ? toolColor(session.tool).opacity(0.24)
                                    : Color.primary.opacity(0.06),
                                lineWidth: 0.5)
                    )
                    .hoverHighlight()
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func livePhaseLabel(_ phase: LiveSessionPhase) -> String {
        switch phase {
        case .waitingFirstToken: return L10n.text("等待首帧")
        case .generating: return L10n.text("生成中")
        case .runningTool(let name): return L10n.text("执行 \(name)")
        case .recentlyActive: return L10n.text("刚完成")
        }
    }

    private func livePhaseTint(_ phase: LiveSessionPhase) -> Color {
        switch phase {
        case .waitingFirstToken: return .orange
        case .generating: return .green
        case .runningTool: return .accentColor
        case .recentlyActive: return .secondary
        }
    }

    // ------------------------------------------------------------ 风险 ----

    private var riskList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(risks.prefix(3)) { risk in
                Label(L10n.label(risk.title) + " · " + UIFormat.riskDetail(risk),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
    }

    // ------------------------------------------------------------ 配额 ----

    private var quotas: some View {
        let groups = quotaGroups
        let disambiguated = QuotaPresentation.disambiguatedProviders(in: groups)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(groups.prefix(3)) { group in
                QuotaSummaryCard(
                    group: group,
                    showAccountLabel: disambiguated.contains(group.primary.account.provider)
                ) {
                    actions.openAccount(group.id)
                }
            }
            if groups.count > 3 || unreadableCount > 0 {
                Button(action: actions.openAccounts) {
                    HStack(spacing: 4) {
                        if groups.count > 3 {
                            Text(L10n.text("还有 \(groups.count - 3) 个账号"))
                        }
                        if unreadableCount > 0 {
                            Text(L10n.text("\(unreadableCount) 个账号未能读取额度"))
                                .foregroundStyle(.orange)
                        }
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                    .font(.caption)
                    .padding(.top, 2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
    }

    // ------------------------------------------------------------ 会话 ----

    private var sessions: some View {
        VStack(spacing: 0) {
            ForEach(state.recentSessions.prefix(3), id: \.sessionID) { session in
                Button { actions.openSession(session.tool, session.sessionID) } label: {
                    HStack(spacing: 7) {
                        Circle().fill(toolColor(session.tool)).frame(width: 7, height: 7)
                        Text(SessionRowModel(row: session).title)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(UIFormat.compact(session.stats.tokens, yi: yi))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                    .hoverHighlight()
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, -6)
    }

    // ------------------------------------------------------------ 底栏 ----

    private var footer: some View {
        HStack(spacing: 10) {
            Button(action: actions.openMain) {
                Label(L10n.text("打开主面板"), systemImage: "macwindow")
            }
            Spacer(minLength: 4)
            if let updated = state.updatedAt {
                Text(updated.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .help(L10n.text("更新于 ") + UIFormat.dateTime(ms: Int64(updated.timeIntervalSince1970 * 1000)))
            }
            Button { state.requestScan() } label: {
                if state.scanning {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .disabled(state.scanning)
            .help(L10n.text("立即扫描"))
            Button(action: actions.openSettings) { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help(L10n.text("设置"))
            Menu {
                Toggle(L10n.text("显示刘海圆环"), isOn: $notch.enabled)
                Button(L10n.text("任务提醒"), action: actions.openTasks)
                Divider()
                Button(L10n.text("退出 TokenTracker"), action: actions.quit)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n.text("更多"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// 速览面板里的单个账号微卡片：品牌色点 + 平台名 + 周期正序窗口（多模型池纵向分块）或右对齐余额。
private struct QuotaSummaryCard: View {
    let group: SubscriptionCardGroup
    let showAccountLabel: Bool
    let onSelect: () -> Void

    @State private var hovering = false

    private var card: SubscriptionCard { group.primary }
    private var stale: Bool { card.snapshot.status == .stale }
    private var tooltip: String { QuotaPresentation.accountTooltip(for: group) }

    private var groupedWindows: [SubscriptionWindowGroup]? {
        let valid = card.snapshot.windows.filter { $0.usedPercent != nil }
        return SubscriptionWindowGroup.groups(from: valid)
    }

    private var flatWindows: [SubscriptionWindow] {
        QuotaPresentation.panelWindows(from: card.snapshot.windows, limit: 2)
    }

    /// 进度条左侧标签列宽：纯周期名紧凑对齐，消除中文多余空白；含自定义池名或英文时适当加宽。
    private var labelWidth: CGFloat {
        let hasNamedRow = groupedWindows == nil && flatWindows.contains { $0.name?.isEmpty == false }
        if hasNamedRow {
            return L10n.isEnglish ? 96 : 84
        }
        return L10n.isEnglish ? 82 : 52
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                header
                if let groups = groupedWindows {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(groups.enumerated()), id: \.element.id) { index, pool in
                            if index > 0 {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.08))
                                    .frame(height: 0.5)
                                    .padding(.vertical, 6)
                            }
                            poolSection(pool)
                        }
                    }
                } else if !flatWindows.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(flatWindows) { window in
                            barRow(label: SubscriptionText.window(window), window: window)
                        }
                        if let reset = QuotaPresentation.resetSummary(for: flatWindows, grouped: false) {
                            resetLine(reset)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(hovering ? 0.085 : 0.045), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(hovering ? 0.12 : 0.07), lineWidth: 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tooltip)
    }

    private var header: some View {
        let balance = card.snapshot.balances.first
        return HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(providerColor(card.account.provider))
                .frame(width: 7, height: 7)
            Text(card.account.provider.displayName)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .layoutPriority(1)
            if stale {
                Text(SubscriptionText.status(.stale))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
            if showAccountLabel && balance != nil {
                accountBadge
            }
            Spacer(minLength: 6)
            if showAccountLabel && balance == nil {
                accountBadge
            }
            if let balance {
                Text(SubscriptionText.money(balance.total, currency: balance.currency))
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(stale ? .secondary : .primary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
    }

    private var accountBadge: some View {
        Text(SubscriptionText.account(group))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private func poolSection(_ pool: SubscriptionWindowGroup) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(pool.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary.opacity(0.82))
                .lineLimit(1)
            ForEach(pool.windows) { window in
                barRow(label: SubscriptionText.windowInGroup(window), window: window)
            }
            if let reset = QuotaPresentation.resetSummary(for: pool.windows, grouped: true) {
                resetLine(reset)
            }
        }
    }

    private func barRow(label: String, window: SubscriptionWindow) -> some View {
        let tint = quotaColor(window.usedPercent)
        let detail = SubscriptionText.windowDetail(window)
        return HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: labelWidth, alignment: .leading)
            MeterBar(fraction: (window.usedPercent ?? 0) / 100,
                     tint: tint.opacity(stale ? 0.5 : 1), height: 4.5)
            Text(window.usedPercent.map(SubscriptionText.percent) ?? "—")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 34, alignment: .trailing)
        }
        .help(detail.isEmpty ? tooltip : detail)
    }

    private func resetLine(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .padding(.top, 1)
    }
}

/// 24 小时热力胶囊条的数据归约与悬停文案格式化（抽离纯计算以便单测）。
enum TodayHeatStripModel {
    struct ToolShare: Identifiable, Equatable {
        let id: String
        let name: String
        let percent: Int
    }

    struct HoverReadout: Equatable {
        let range: String
        let detail: String
        let isActive: Bool
    }

    static func normalizedHours(_ hours: [Double]) -> [Double] {
        (0..<24).map { idx in
            guard idx < hours.count else { return 0 }
            let val = hours[idx]
            return val.isFinite && val > 0 ? val : 0
        }
    }

    static func summary(hours: [Double]) -> (maxVal: Double, peakHour: Int?, activeCount: Int) {
        let normalized = normalizedHours(hours)
        var maxVal: Double = 0
        var peakHour: Int?
        var activeCount = 0
        for (hour, value) in normalized.enumerated() where value > 0 {
            activeCount += 1
            if value > maxVal {
                maxVal = value
                peakHour = hour
            }
        }
        return (maxVal, peakHour, activeCount)
    }

    static func toolShares(from byTool: [String: Int64]) -> [ToolShare] {
        let positive = byTool.filter { $0.value > 0 }
            .sorted { lhs, rhs in
                lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
            }
        let total = positive.reduce(Int64(0)) { $0 + $1.value }
        guard total > 0 else { return [] }

        let exact = positive.map { Double($0.value) / Double(total) * 100.0 }
        var floors = exact.map { Int(floor($0)) }
        var remainder = 100 - floors.reduce(0, +)
        let ranked = exact.enumerated()
            .sorted { ($0.element - floor($0.element)) > ($1.element - floor($1.element)) }
        for item in ranked where remainder > 0 {
            floors[item.offset] += 1
            remainder -= 1
        }
        return positive.enumerated().map { idx, item in
            ToolShare(id: item.key, name: toolDisplayName(item.key), percent: floors[idx])
        }
    }

    static func intensityLevel(value: Double, maxValue: Double) -> Int {
        guard value > 0, maxValue > 0 else { return 0 }
        let ratio = value / maxValue
        if ratio < 0.18 { return 1 }
        if ratio < 0.42 { return 2 }
        if ratio < 0.72 { return 3 }
        return 4
    }

    static func hoveredHourIndex(x: CGFloat, width: CGFloat) -> Int {
        guard width > 0 else { return 0 }
        let raw = Int(floor((x / width) * 24))
        return min(23, max(0, raw))
    }

    static func hoverReadout(hour: Int, value: Double, currentHour: Int, yi: Bool) -> HoverReadout {
        let clampedHour = min(23, max(0, hour))
        let range = String(format: "%02d:00–%02d:00", clampedHour, clampedHour + 1)
        if clampedHour > currentHour {
            return HoverReadout(range: range, detail: L10n.text("未到"), isActive: false)
        }
        if value > 0 {
            let formatted = UIFormat.compact(Int64(value.rounded()), yi: yi)
            return HoverReadout(range: range, detail: L10n.text("\(formatted) Token"), isActive: true)
        }
        return HoverReadout(range: range, detail: L10n.text("无用量"), isActive: false)
    }
}

/// 今日全宽 24 小时热力胶囊条：单小时活跃也能清晰呈现，鼠标划过即时显示时段与 Token 用量。
private struct TodayHeatStrip: View {
    let hours: [Double]
    let yi: Bool

    @State private var hoveredHour: Int?

    var body: some View {
        let normalized = TodayHeatStripModel.normalizedHours(hours)
        let maxValue = normalized.max() ?? 0
        let currentHour = Calendar.current.component(.hour, from: Date())

        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geo in
                HStack(alignment: .bottom, spacing: 2.5) {
                    ForEach(0..<24, id: \.self) { hour in
                        heatColumn(
                            hour: hour,
                            value: normalized[hour],
                            maxValue: maxValue,
                            isCurrent: hour == currentHour,
                            isFuture: hour > currentHour,
                            isHovered: hoveredHour == hour
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .contentShape(Rectangle())
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let location):
                        let next = TodayHeatStripModel.hoveredHourIndex(x: location.x, width: geo.size.width)
                        if hoveredHour != next {
                            hoveredHour = next
                        }
                    case .ended:
                        hoveredHour = nil
                    }
                }
            }
            .frame(height: 20)
            .animation(.easeOut(duration: 0.1), value: hoveredHour)
            .onDisappear { hoveredHour = nil }

            bottomScaleOrReadout(hours: normalized, currentHour: currentHour)
                .frame(height: 15)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("今日按小时"))
    }

    private func heatColumn(
        hour: Int,
        value: Double,
        maxValue: Double,
        isCurrent: Bool,
        isFuture: Bool,
        isHovered: Bool
    ) -> some View {
        let level = TodayHeatStripModel.intensityLevel(value: value, maxValue: maxValue)
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        let cellColor = cellFillColor(level: level, isFuture: isFuture)
        let hoverBorderColor: Color = (level > 0 || isCurrent)
            ? Color.brand
            : Color.primary.opacity(0.45)

        return VStack(spacing: 2) {
            Circle()
                .fill(isCurrent ? Color.brand : Color.clear)
                .frame(width: 4, height: 4)
            shape
                .fill(cellColor)
                .frame(height: 11)
                .overlay {
                    if isFuture {
                        shape.strokeBorder(
                            Color.primary.opacity(0.18),
                            style: StrokeStyle(lineWidth: 0.75, dash: [2, 1.5])
                        )
                    } else if isHovered {
                        shape.strokeBorder(hoverBorderColor, lineWidth: 1.5)
                    } else if isCurrent {
                        shape.strokeBorder(Color.brand, lineWidth: 1.25)
                    }
                }
                .shadow(color: level == 4 ? Color.brand.opacity(0.28) : .clear, radius: 3, x: 0, y: 0)
                .scaleEffect(y: isHovered ? 1.18 : 1.0, anchor: .bottom)
        }
    }

    private func cellFillColor(level: Int, isFuture: Bool) -> Color {
        if isFuture { return .clear }
        switch level {
        case 1: return Color.brand.opacity(0.22)
        case 2: return Color.brand.opacity(0.38)
        case 3: return Color.brand.opacity(0.62)
        case 4: return Color.brand
        default: return Color.primary.opacity(0.09)
        }
    }

    @ViewBuilder
    private func bottomScaleOrReadout(hours: [Double], currentHour: Int) -> some View {
        if let hour = hoveredHour {
            let readout = TodayHeatStripModel.hoverReadout(
                hour: hour,
                value: hours[hour],
                currentHour: currentHour,
                yi: yi
            )
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                Text(verbatim: readout.range)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(verbatim: "·")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Text(readout.detail)
                    .font(.system(size: 10, weight: readout.isActive ? .semibold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(readout.isActive ? Color.brand : .secondary)
                Spacer(minLength: 0)
            }
            .lineLimit(1)
        } else {
            HStack(spacing: 0) {
                Text(verbatim: "00")
                Spacer(minLength: 0)
                Text(verbatim: "06")
                Spacer(minLength: 0)
                Text(verbatim: "12")
                Spacer(minLength: 0)
                Text(verbatim: "18")
                Spacer(minLength: 0)
                Text(verbatim: "24")
            }
            .font(.system(size: 9.5))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
        }
    }
}

/// 面板里的端口：只显示设置里选中、且此刻正在监听的端口。
private struct PanelPorts: View {
    @ObservedObject var model: PortsModel
    let pinned: [Int]
    let actions: MenuBarPanelActions

    var body: some View {
        let running = model.ports.filter { pinned.contains($0.port) }
        if running.isEmpty {
            Button(action: actions.openPorts) {
                HStack(spacing: 4) {
                    Text(model.loaded ? L10n.text("所选端口现在都没有运行") : L10n.text("正在扫描端口…"))
                    Image(systemName: "chevron.right").font(.caption2)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 0) {
                ForEach(running) { port in
                    HStack(spacing: 4) {
                        Button { actions.openPort(port.port) } label: {
                            HStack(spacing: 8) {
                                Text(verbatim: ":\(port.port)")
                                    .font(.caption.monospaced().weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .foregroundStyle(tint(port))
                                    .background(tint(port).opacity(0.14),
                                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                Text(port.displayName).font(.callout).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 6)
                                Text(port.projectName ?? (model.isSystem(port) ? L10n.text("系统进程")
                                                          : model.isAgent(port) ? L10n.text("Agent 进程")
                                                          : L10n.text("未匹配")))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                            .hoverHighlight()
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        Button { model.openInBrowser(port.port) } label: {
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .hoverHighlight()
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.text("打开") + " localhost:\(port.port)")
                    }
                }
            }
            .padding(.horizontal, -6)
        }
    }

    private func tint(_ port: ListeningPort) -> Color {
        port.projectID == nil ? .secondary : model.color(port.projectID)
    }
}
