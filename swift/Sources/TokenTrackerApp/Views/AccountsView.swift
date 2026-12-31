//
//  AccountsView.swift
//  TokenTrackerApp
//
//  账号卡片墙与单账号详情。只读展示 Claude Code 登录账号的本机额度快照。
//  凭据快照仅存本机 ~/.tokentracker（0600）。
//

import SwiftUI
import TokenTrackerCore

struct AccountsView: View {
    @ObservedObject private var language = LanguageManager.shared
    @Bindable var state: AppState
    @State private var showPrivacy = false
    @State private var addingKey = false
    @State private var removing: SubscriptionCard?

    private var cards: [SubscriptionCard] { state.subscriptionCards }
    /// 同一账号的多把 API Key（余额完全相同）合并为一行。
    private var groups: [SubscriptionCardGroup] { state.quotas.groups }
    @State private var filter = WallFilter.all

    private var selected: SubscriptionCardGroup? {
        state.accountFocus.flatMap { focus in groups.first { $0.contains(focus) } }
    }

    private var showsCodex: Bool { state.detectInfo["codex"]?.installed == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let notice = state.subscriptionNotice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            if let group = selected {
                ScrollView {
                    VStack(spacing: 16) {
                        AccountDetail(state: state, group: group) { removing = $0 }
                            .id(group.id).card(padding: 22)
                        if showsCodex && group.primary.account.provider == .codex {
                            CodexAccountsCard(model: state.codex).card()
                        }
                    }
                    .frame(maxWidth: 800)
                    .frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    VStack(spacing: 14) {
                        CloudAccountCard(model: state.cloud)
                        let visible = groups.filter(filter.includes)
                        if visible.isEmpty {
                            ContentUnavailableView {
                                Label(L10n.text(cards.isEmpty ? "未发现本机订阅账号" : "没有匹配的账号"), systemImage: "creditcard")
                            } description: {
                                if cards.isEmpty { Text(L10n.text("登录或添加 API Key 后，这里会显示官方配额与余额。")) }
                            }
                            .frame(minHeight: 160)
                        } else {
                            AdaptiveLayout(.tiles(maxColumns: 3, fallbackColumns: 2,
                                                   minColumnWidth: 278, spacing: 14)) {
                                ForEach(visible) { group in
                                    AccountTile(group: group) { state.accountFocus = group.id }
                                }
                            }
                        }
                        if filter == .all {
                            if showsCodex && !groups.contains(where: { $0.primary.account.provider == .codex }) {
                                CodexAccountsCard(model: state.codex).card()
                            }
                        }
                    }.padding(.vertical, 4)
                }
            }
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.top, 6)
        .padding(.bottom, Metrics.pagePadding)
        .pageChrome(title: L10n.text("账号"), leading: { accountFilter }) { accountActions }
        .sheet(isPresented: $addingKey) { AddAPIKeySheet(state: state) }
        .sheet(item: Binding(get: { state.subscriptionLogin },
                             set: { if $0 == nil { state.cancelSubscriptionLogin() } })) { login in
            SubscriptionLoginSheet(state: state, login: login)
        }
        .confirmationDialog(L10n.text("移除这个订阅账号？"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(L10n.text("移除"), role: .destructive) {
                if let card = removing { state.removeSubscriptionAccount(card.id) }
                removing = nil
            }
            Button(L10n.text("取消"), role: .cancel) { removing = nil }
        } message: {
            Text(L10n.text("只删除 TokenTracker 保存的凭据，不影响其他软件或官方账号。"))
        }
    }

    @ViewBuilder private var accountFilter: some View {
        if selected != nil {
            Button { state.accountFocus = nil } label: {
                Label(L10n.text("我的账号"), systemImage: "chevron.left")
                    .font(.system(size: PageControl.fontSize, weight: .medium))
                    .padding(.horizontal, 11)
                    .frame(height: PageControl.height)
                    .contentShape(Capsule())
            }
            .buttonStyle(PagePillButtonStyle(activeTint: nil))
        } else {
            SegmentedPillPicker(
                accessibilityTitle: L10n.text("账号"),
                selection: $filter,
                options: WallFilter.allCases.map { tab in
                    SegmentedOption(value: tab, title: tab.title + "  " + String(groups.filter(tab.includes).count))
                }
            )
            Button { showPrivacy.toggle() } label: {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L10n.text("凭据与隐私"))
            .popover(isPresented: $showPrivacy) {
                Text(L10n.text("可在「添加账号」或「设置 → 提醒与集成」开启 Claude Code 本机额度。开启后只读 .claude.json 中的账号信息和额度快照，不使用登录令牌。Antigravity 只读识别本机登录。其他账号由 TokenTracker 独立管理。"))
                    .font(.callout).lineSpacing(4).frame(width: 320).padding()
            }
        }
    }

    private var accountActions: some View {
        HStack(spacing: 8) {
            if state.subscriptionRefreshing { ProgressView().controlSize(.small) }
            Button { state.refreshQuotas(force: true) } label: {
                Label(L10n.text("刷新"), systemImage: "arrow.clockwise")
                    .font(.system(size: PageControl.fontSize, weight: .medium))
                    .padding(.horizontal, 11)
                    .frame(height: PageControl.height)
                    .contentShape(Capsule())
            }
            .buttonStyle(PagePillButtonStyle(activeTint: nil))
            .disabled(state.subscriptionRefreshing)
            if selected == nil {
                PageMenuPill {
                    Image(systemName: "plus")
                    Text(L10n.text("添加账号"))
                } content: {
                    Toggle(L10n.text("显示 Claude Code 本机额度"), isOn: $state.claudeLocalQuotaEnabled)
                    Divider()
                    SubscriptionLoginMenu(state: state)
                    Divider()
                    Button(L10n.text("添加 API Key…")) { addingKey = true }
                    Button(L10n.text("从本机导入 API Key")) { state.importSubscriptionKeys() }
                }
            }
        }
    }

}

enum WallFilter: CaseIterable {
    case all, connected, attention
    var title: String {
        switch self {
        case .all: L10n.text("全部")
        case .connected: L10n.text("已连接")
        case .attention: L10n.text("需留意")
        }
    }

    func includes(_ group: SubscriptionCardGroup) -> Bool {
        let status = group.primary.snapshot.status
        switch self {
        case .all: return true
        case .connected: return status == .current
        case .attention: return AccountStatus.needsAttention(status) || status == .stale
        }
    }
}

private extension SubscriptionProvider {
    var tileColor: Color {
        switch self {
        case .claude: Color(red: 0.83, green: 0.38, blue: 0.23)
        case .deepseek, .codex: .blue
        case .antigravity: .teal
        case .copilot: Color(red: 0.36, green: 0.39, blue: 0.94)
        case .grok: Color(red: 0.93, green: 0.29, blue: 0.46)
        case .zenFree, .go: .secondary
        case .gemini, .kimi: .purple
        default: providerColor(self)
        }
    }
}

private struct AccountTile: View {
    let group: SubscriptionCardGroup
    let open: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var card: SubscriptionCard { group.primary }
    private var provider: SubscriptionProvider { card.account.provider }
    private var tint: Color { provider.tileColor }
    private var snapshot: SubscriptionSnapshot { card.snapshot }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 11) {
                    ProviderMark(provider: provider, size: 40)
                        .rotationEffect(.degrees(hovered && !reduceMotion ? -6 : 0))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(provider.displayName).font(.system(size: 15, weight: .semibold))
                        Text(SubscriptionText.account(group)).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 12)
                summary
            }
            .padding(18)
            .frame(maxWidth: .infinity, minHeight: 153, maxHeight: .infinity, alignment: .leading)
            .background(alignment: .topTrailing) {
                WaveMark(tint: tint, seed: provider.rawValue.utf8.reduce(0) { $0 + Int($1) })
                    .frame(width: 150, height: 84)
                    .offset(x: hovered ? 4 : 14, y: -8)
            }
            .background(LinearGradient(colors: [tint.opacity(0.10), .clear], startPoint: .topLeading, endPoint: .bottom))
            .background(Color.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous)
                .strokeBorder(tint.opacity(hovered ? 0.38 : 0.07)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(y: hovered && !reduceMotion ? -2 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: hovered)
        .onHover { hovered = $0 }
        .help(QuotaPresentation.accountTooltip(for: group))
    }

    @ViewBuilder private var summary: some View {
        let pools = QuotaPresentation.overviewPools(from: snapshot.windows, provider: provider)
        if card.usesClaudeLocalQuota, let sampled = snapshot.sampledAt {
            Label(L10n.text(snapshot.status == .stale ? "较早的本机快照" : "本机快照") + " · " + SubscriptionText.time(sampled),
                  systemImage: "desktopcomputer")
                .font(.caption).foregroundStyle(snapshot.status == .stale ? Color.orange : .secondary)
                .padding(.bottom, 6)
        } else if snapshot.status == .stale {
            StatusBadge(status: .stale).padding(.bottom, 5)
        }
        if AccountStatus.hasData(card), let balance = snapshot.balances.first {
            BalanceView(balance: balance)
        } else if AccountStatus.hasData(card), !pools.isEmpty {
            VStack(spacing: 7) {
                ForEach(pools) { pool in meter(pool.title, pool.window) }
            }
        } else if AccountStatus.hasData(card), !snapshot.windows.isEmpty {
            let shown = QuotaPresentation.panelWindows(from: snapshot.windows)
            VStack(spacing: 7) {
                if shown.isEmpty { Text(L10n.text("额度不可读") + "  —").foregroundStyle(.secondary) }
                ForEach(shown) { window in meter(SubscriptionText.window(window), window) }
            }
        } else {
            HStack {
                StatusBadge(status: snapshot.status)
                Spacer()
                Label(L10n.text("账号详情"), systemImage: "chevron.right")
                    .labelStyle(.titleAndIcon).font(.callout).foregroundStyle(Color.brand)
            }
        }
    }

    private func meter(_ label: String, _ window: SubscriptionWindow) -> some View {
        TimelineView(.everyMinute) { context in
            meter(label, window, elapsed: window.elapsedFraction(at: context.date))
        }
    }

    private func meter(_ label: String, _ window: SubscriptionWindow, elapsed: Double?) -> some View {
        let percent = window.usedPercent
        let progress = percent == nil ? nil : elapsed
        let hint = progress.map {
            L10n.text("竖线表示当前周期已过去 \(L10n.Template(verbatim: SubscriptionText.percent($0 * 100)))")
        }
        return HStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .minimumScaleFactor(0.8).frame(width: 78, alignment: .leading)
            GeometryReader { g in
                Capsule().fill(Color.secondary.opacity(0.12))
                    .overlay(alignment: .leading) {
                        if let percent {
                            Capsule().fill(percent >= 90 ? Color.red : tint)
                                .frame(width: g.size.width * min(1, max(0, percent / 100)))
                        }
                    }
                    .overlay(alignment: .leading) {
                        if let progress {
                            Capsule().fill(Color.primary)
                                .frame(width: 2, height: 14)
                                .background(Capsule().fill(Color.cardSurface).padding(-1))
                                .offset(x: max(0, g.size.width - 2) * progress)
                                .accessibilityHidden(true)
                        }
                    }
            }.frame(height: 6)
            Text(percent.map(SubscriptionText.percent) ?? "—")
                .font(.body.monospacedDigit().weight(.semibold)).frame(width: 44, alignment: .trailing)
        }
        .help([SubscriptionText.windowDetail(window), hint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

private struct WaveMark: View {
    let tint: Color
    let seed: Int

    var body: some View {
        Canvas { context, size in
            let phase = Double(seed % 9) / 9
            for i in 0..<18 {
                let t = Double(i) / 17
                var path = Path()
                path.move(to: CGPoint(x: 0, y: 12 + t * 64))
                path.addCurve(to: CGPoint(x: size.width, y: 19 + t * 52),
                              control1: CGPoint(x: 63, y: 139 - t * 106 - phase * 52),
                              control2: CGPoint(x: 98 + phase * 20, y: -32 + t * 45 + phase * 34))
                context.stroke(path, with: .color(tint.opacity(0.25 + t * 0.34)), lineWidth: 0.8)
            }
        }
        .mask(LinearGradient(colors: [.clear, .white.opacity(0.78), .white], startPoint: .leading, endPoint: .trailing))
        .accessibilityHidden(true)
    }
}

enum AccountStatus {
    /// 读不到额度的状态（未登录 / 凭据失效 / 无权限 / 失败 / 不支持）
    static func needsAttention(_ status: SubscriptionStatus) -> Bool {
        switch status {
        case .signedOut, .expired, .forbidden, .failed, .unsupported: return true
        case .loading, .current, .stale: return false
        }
    }

    static func tightest(_ card: SubscriptionCard) -> SubscriptionWindow? {
        QuotaPresentation.tightestWindow(in: card.snapshot.windows)
    }

    static func hasData(_ card: SubscriptionCard) -> Bool {
        card.snapshot.status == .current || card.snapshot.status == .stale
    }
}

/// 账号的 Agent / 供应商图标。
private struct ProviderMark: View {
    let provider: SubscriptionProvider
    var size: CGFloat = 30

    var body: some View {
        ProviderIcon(provider: provider)
            .foregroundStyle(provider.tileColor)
            .frame(width: size * 0.70, height: size * 0.70)
            .frame(width: size, height: size)
            .background(Color.cardSurface,
                        in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .shadow(color: .black.opacity(0.07), radius: 3, y: 2)
            .accessibilityHidden(true)
    }
}

/// 各订阅供应商 / Agent 的矢量图标。
private struct ProviderIcon: View {
    let provider: SubscriptionProvider

    var body: some View {
        switch provider {
        case .claude:
            ClaudeGlyph()
        case .codex:
            CodexGlyph()
        case .antigravity:
            AntigravityGlyph()
        case .deepseek:
            DeepSeekGlyph()
        case .gemini:
            GeminiGlyph()
        case .kimi:
            KimiGlyph()
        case .grok:
            GrokGlyph()
        case .copilot:
            CopilotGlyph()
        case .minimax:
            MiniMaxGlyph()
        case .go, .zenFree:
            OpenCodeGlyph()
        case .workbuddy, .workbuddyAI:
            WorkBuddyGlyph()
        case .zcode:
            ZCodeGlyph()
        }
    }
}

/// Claude 的不等长手绘光芒。
private struct ClaudeGlyph: View {
    var body: some View {
        Canvas { context, size in
            let radius = min(size.width, size.height) * 0.49
            context.translateBy(x: size.width / 2, y: size.height / 2)
            let lengths: [Double] = [0.97, 0.74, 1, 0.88, 0.98, 0.81, 0.94, 0.89, 1, 0.76, 0.96, 0.86]
            var rays = Path()
            for (i, length) in lengths.enumerated() {
                let a = Double(i) * .pi / 6 - 0.17
                func point(_ distance: Double, _ offset: Double) -> CGPoint {
                    CGPoint(x: cos(a + offset) * radius * distance, y: sin(a + offset) * radius * distance)
                }
                rays.move(to: .zero)
                rays.addLine(to: point(0.3, -0.32))
                rays.addLine(to: point(length, -0.11))
                rays.addQuadCurve(to: point(length - 0.02, 0.08), control: point(length + 0.06, 0))
                rays.addLine(to: point(0.30, 0.29))
                rays.closeSubpath()
            }
            context.fill(rays, with: .foreground)
        }
    }
}

private struct CodexGlyph: View {
    var body: some View {
        ZStack {
            Circle()
            Text(">_")
                .font(.system(size: 14, weight: .heavy, design: .monospaced))
                .foregroundStyle(.white)
        }
    }
}

/// Antigravity：向上悬浮拱门 / 尖顶 A 轨。
private struct AntigravityGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let stroke = StrokeStyle(lineWidth: max(1.8, w * 0.145), lineCap: .round, lineJoin: .round)
            var arch = Path()
            arch.move(to: CGPoint(x: w * 0.16, y: h * 0.84))
            arch.addQuadCurve(
                to: CGPoint(x: w * 0.50, y: h * 0.14),
                control: CGPoint(x: w * 0.34, y: h * 0.30)
            )
            arch.addQuadCurve(
                to: CGPoint(x: w * 0.84, y: h * 0.84),
                control: CGPoint(x: w * 0.66, y: h * 0.30)
            )
            ctx.stroke(arch, with: .foreground, style: stroke)

            var bar = Path()
            bar.move(to: CGPoint(x: w * 0.31, y: h * 0.60))
            bar.addQuadCurve(
                to: CGPoint(x: w * 0.69, y: h * 0.60),
                control: CGPoint(x: w * 0.50, y: h * 0.46)
            )
            ctx.stroke(bar, with: .foreground, style: stroke)
        }
    }
}

/// DeepSeek：鲸鱼剪影。
private struct DeepSeekGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            var body = Path()
            body.move(to: CGPoint(x: w * 0.12, y: h * 0.56))
            body.addCurve(
                to: CGPoint(x: w * 0.72, y: h * 0.30),
                control1: CGPoint(x: w * 0.12, y: h * 0.24),
                control2: CGPoint(x: w * 0.48, y: h * 0.18)
            )
            body.addQuadCurve(
                to: CGPoint(x: w * 0.90, y: h * 0.24),
                control: CGPoint(x: w * 0.82, y: h * 0.32)
            )
            body.addQuadCurve(
                to: CGPoint(x: w * 0.80, y: h * 0.52),
                control: CGPoint(x: w * 0.92, y: h * 0.44)
            )
            body.addCurve(
                to: CGPoint(x: w * 0.12, y: h * 0.56),
                control1: CGPoint(x: w * 0.70, y: h * 0.82),
                control2: CGPoint(x: w * 0.14, y: h * 0.84)
            )
            body.closeSubpath()
            ctx.fill(body, with: .foreground)

            let eyeRect = CGRect(x: w * 0.29, y: h * 0.46, width: w * 0.11, height: h * 0.11)
            ctx.blendMode = .destinationOut
            ctx.fill(Path(ellipseIn: eyeRect), with: .color(.black))
        }
        .compositingGroup()
    }
}

/// Gemini：四角内凹星芒。
private struct GeminiGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let cx = w / 2
            let cy = h / 2
            var p = Path()
            p.move(to: CGPoint(x: cx, y: h * 0.08))
            p.addQuadCurve(to: CGPoint(x: w * 0.92, y: cy), control: CGPoint(x: cx, y: cy))
            p.addQuadCurve(to: CGPoint(x: cx, y: h * 0.92), control: CGPoint(x: cx, y: cy))
            p.addQuadCurve(to: CGPoint(x: w * 0.08, y: cy), control: CGPoint(x: cx, y: cy))
            p.addQuadCurve(to: CGPoint(x: cx, y: h * 0.08), control: CGPoint(x: cx, y: cy))
            p.closeSubpath()
            ctx.fill(p, with: .foreground)
        }
    }
}

/// Kimi：弯月与星点。
private struct KimiGlyph: View {
    var body: some View {
        Image(systemName: "moon.stars.fill")
            .resizable()
            .scaledToFit()
    }
}

/// Grok：带有彗尾的开口轨道。
private struct GrokGlyph: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            var orbit = Path()
            orbit.addArc(center: CGPoint(x: 15, y: 17), radius: 10.8,
                         startAngle: .degrees(-20), endAngle: .degrees(295), clockwise: false)
            let ink = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [.orange, SubscriptionProvider.grok.tileColor]),
                startPoint: CGPoint(x: 28, y: 2), endPoint: CGPoint(x: 7, y: 29))
            context.stroke(orbit, with: ink, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
            var tail = Path()
            tail.move(to: CGPoint(x: 30, y: 2))
            tail.addLine(to: CGPoint(x: 17, y: 19))
            tail.addLine(to: CGPoint(x: 11, y: 21))
            tail.addLine(to: CGPoint(x: 13, y: 15))
            tail.closeSubpath()
            context.fill(tail, with: ink)
        }
    }
}

/// Copilot：双镜片和耳机。
private struct CopilotGlyph: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            var mask = Path(roundedRect: CGRect(x: 3, y: 4, width: 26, height: 24), cornerRadius: 9)
            for x in [0, 28] {
                mask.addRoundedRect(in: CGRect(x: x, y: 14, width: 4, height: 9),
                                    cornerSize: CGSize(width: 2, height: 2))
            }
            context.fill(mask, with: .linearGradient(Gradient(colors: [.cyan, SubscriptionProvider.copilot.tileColor]),
                                                      startPoint: .zero, endPoint: CGPoint(x: 22, y: 25)))
            for x in [6, 17] {
                context.fill(Path(roundedRect: CGRect(x: x, y: 7, width: 9, height: 7), cornerRadius: 3),
                             with: .color(.white))
                context.fill(Path(roundedRect: CGRect(x: x + 3, y: 17, width: 3, height: 6), cornerRadius: 1.5),
                             with: .color(.white))
            }
        }
    }
}

/// MiniMax：声波律动条。
private struct MiniMaxGlyph: View {
    var body: some View {
        Image(systemName: "waveform")
            .resizable()
            .scaledToFit()
    }
}

/// OpenCode：嵌套终端方框。
private struct OpenCodeGlyph: View {
    var body: some View {
        Image(systemName: "chevron.left.forwardslash.chevron.right")
            .resizable()
            .scaledToFit()
    }
}

/// WorkBuddy：双峰协作波纹 / 机器人伙伴。
private struct WorkBuddyGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let stroke = StrokeStyle(lineWidth: max(1.7, w * 0.14), lineCap: .round, lineJoin: .round)
            var p = Path()
            p.move(to: CGPoint(x: w * 0.12, y: h * 0.24))
            p.addLine(to: CGPoint(x: w * 0.30, y: h * 0.78))
            p.addLine(to: CGPoint(x: w * 0.50, y: h * 0.38))
            p.addLine(to: CGPoint(x: w * 0.70, y: h * 0.78))
            p.addLine(to: CGPoint(x: w * 0.88, y: h * 0.24))
            ctx.stroke(p, with: .foreground, style: stroke)
        }
    }
}

/// ZCode：闪电折线 Z。
private struct ZCodeGlyph: View {
    var body: some View {
        Image(systemName: "bolt.fill")
            .resizable()
            .scaledToFit()
    }
}

private func usageTint(_ used: Double) -> Color {
    switch MenuBarFmt.quotaUrgency(used) {
    case "quota_crit", "quota_warn": return quotaColor(used)
    default: return .brand
    }
}

/// 账号详情：选中账号的额度、信息与操作。
private struct AccountDetail: View {
    let state: AppState
    let group: SubscriptionCardGroup
    let remove: (SubscriptionCard) -> Void

    private var card: SubscriptionCard { group.primary }

    @State private var showDetails = false
    private var supportsMenuBar: Bool { card.account.provider.menuBarID != nil }
    private var snapshot: SubscriptionSnapshot { card.snapshot }
    private var hasData: Bool { AccountStatus.hasData(card) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            Divider()
            if let message = SubscriptionText.problem(snapshot, autoDiscovered: card.account.isAutoDiscovered) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            }
            if card.usesClaudeLocalQuota {
                Text(L10n.text("仅读取 Claude Code 保存的订阅额度。刷新会重读本机快照，快照由 Claude Code 更新。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            AccountQuotaView(card: card)
            if group.isMerged { keyList }
            Divider()
            actions
            if showDetails { info }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        let plan = snapshot.plan.isEmpty ? card.account.planHint : snapshot.plan
        return HStack(spacing: 12) {
            ProviderMark(provider: card.account.provider, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(card.account.provider.displayName).font(.title.weight(.semibold))
                    if !plan.isEmpty { Text(plan).font(.body).foregroundStyle(.secondary) }
                }
                Text(SubscriptionText.account(group))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                if card.usesClaudeLocalQuota {
                    Text(L10n.text(snapshot.status == .stale ? "较早的本机快照" : "本机快照")).font(.callout)
                } else {
                    StatusBadge(status: snapshot.status)
                }
                if let sampled = snapshot.sampledAt, hasData {
                    Text(L10n.text("上次刷新") + " " + SubscriptionText.time(sampled))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 合并展示的多把 Key：逐把显示来源并可单独移除。
    private var keyList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("\(group.cards.count) 把 API Key 查询到的余额完全相同，视为同一账号合并显示"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(group.cards.enumerated()), id: \.element.id) { index, member in
                if index > 0 { Divider() }
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(SubscriptionText.account(member.account))
                            .font(.callout.monospaced()).lineLimit(1)
                        Text(SubscriptionText.sources(member.account.sources))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if member.snapshot.status == .stale {
                        StatusBadge(status: member.snapshot.status)
                    }
                    if !member.account.isAutoDiscovered {
                        Button(L10n.text("移除"), role: .destructive) { remove(member) }
                            .controlSize(.small)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sunkPanel()
    }

    private var info: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
            let sources = group.isMerged ? "" : SubscriptionText.sources(card.account.sources)
            if !sources.isEmpty {
                GridRow {
                    Text(sources).fixedSize(horizontal: false, vertical: true).gridCellColumns(2)
                }
            }
            if snapshot.privateAPI {
                GridRow { Text(L10n.text("非公开接口")).gridCellColumns(2) }
            }
            if let login = card.account.savedLogin {
                GridRow {
                    Text(L10n.text("登录凭证")).foregroundStyle(.secondary)
                    Text(SubscriptionText.savedLogin(login))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.secondary)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if !group.isMerged && !card.account.sources.isEmpty || card.account.savedLogin != nil || snapshot.privateAPI {
                Button { showDetails.toggle() } label: {
                    Label(L10n.text("账号详情"), systemImage: showDetails ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if snapshot.status == .expired || snapshot.status == .signedOut || snapshot.problem == .unauthorized || snapshot.problem == .credentialExpired,
               !card.account.isAutoDiscovered,
               SubscriptionAuth.loginProviders.contains(card.account.provider),
               SubscriptionAuth.regions(for: card.account.provider).isEmpty {
                Button(L10n.text("重新登录")) { state.startSubscriptionLogin(card.account.provider) }
                    .buttonStyle(.borderedProminent)
            }
            if supportsMenuBar {
                if card.account.isActive {
                    Label(L10n.text("显示在菜单栏"), systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
                } else if !card.account.isAutoDiscovered {
                    Button(L10n.text("用于菜单栏")) { state.setSubscriptionMenuBarAccount(card.id) }
                }
            }
            if card.account.isAutoDiscovered {
                Pill(text: L10n.text(card.usesClaudeLocalQuota ? "本机只读" : "自动读取本机登录"), tint: .secondary)
            } else if !group.isMerged {
                Button(role: .destructive) { remove(card) } label: {
                    Label(L10n.text("移除"), systemImage: "trash").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(L10n.text("移除这个订阅账号？"))
            }
        }
    }
}

/// 同一模型池内的额度条共享起点与宽度，便于比较不同周期。
struct AccountQuotaView: View {
    let card: SubscriptionCard
    private var snapshot: SubscriptionSnapshot { card.snapshot }

    var body: some View {
        if AccountStatus.hasData(card), !snapshot.balances.isEmpty {
            AdaptiveLayout(.tiles(maxColumns: 2, fallbackColumns: 1, minColumnWidth: 215, spacing: 12)) {
                ForEach(snapshot.balances) { balance in
                    BalanceView(balance: balance)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if AccountStatus.hasData(card), !snapshot.windows.isEmpty {
            if let groups = SubscriptionWindowGroup.groups(from: snapshot.windows) {
                AdaptiveLayout(.tiles(maxColumns: 2, fallbackColumns: 1, minColumnWidth: 230, spacing: 28)) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 16) {
                            Text(group.title).font(.headline)
                            ForEach(group.windows) { window in
                                quota(window, grouped: true)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            } else {
                VStack(spacing: 23) {
                    ForEach(snapshot.windows) { window in
                        quota(window, grouped: false)
                    }
                }
            }
        } else {
            Label(L10n.text("额度不可读") + "  —", systemImage: "gauge.with.dots.needle.bottom.0percent")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 70)
                .sunkPanel()
        }
    }

    private func quota(_ window: SubscriptionWindow, grouped: Bool) -> some View {
        let used = window.usedPercent
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(grouped ? SubscriptionText.windowInGroup(window) : SubscriptionText.window(window))
                    .font(.body.weight(.medium))
                Spacer()
                Text(L10n.text("已用")).font(.caption).foregroundStyle(.secondary)
                Text(used.map(SubscriptionText.percent) ?? "—")
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
            if let used {
                GeometryReader { proxy in
                    Capsule().fill(.secondary.opacity(0.13))
                        .overlay(alignment: .leading) {
                            Capsule().fill(usageTint(used))
                                .frame(width: proxy.size.width * min(1, max(0, used / 100)))
                                .opacity(snapshot.status == .stale ? 0.55 : 1)
                        }
                }
                .frame(height: 6)
            }
            if window.limit != nil || window.resetsAt != nil {
                QuotaTimeLabel(updates: window.resetsAt != nil) { now in
                    SubscriptionText.windowDetail(window, now: now)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Codex 多账号：保存当前登录、一键切换、重命名 / 删除。
struct CodexAccountsCard: View {
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject var model: CodexAccountsModel
    @State private var showCaptureSheet = false
    @State private var captureName = ""
    @State private var renameTarget: CodexAccount?
    @State private var renameName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(title: L10n.text("Codex 账号")) {
                Button(L10n.text("保存当前登录账号…")) {
                    captureName = ""
                    showCaptureSheet = true
                }
            }
            if model.accounts.isEmpty {
                Text(L10n.text("还没有保存的账号。先在 Codex 登录，再点上面的按钮把当前登录存进来。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.accounts.enumerated()), id: \.element.id) { index, account in
                        if index > 0 { Divider() }
                        codexAccountRow(account).padding(.vertical, 7)
                    }
                }
            }
            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            Text(L10n.text("切换后请重启 Codex 生效；账号之间切换不会丢会话。凭据快照仅存本机，不上传。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    .alert(L10n.text("保存当前登录账号"), isPresented: $showCaptureSheet) {
        TextField(L10n.text("备注名（留空则用邮箱）"), text: $captureName)
        Button(L10n.text("保存")) {
            model.captureCurrent(name: captureName)
            captureName = ""
        }
        Button(L10n.text("取消"), role: .cancel) { captureName = "" }
    } message: {
        Text(L10n.text("把当前 Codex 登录的凭据快照存到本机，之后可一键切回。"))
    }
    .alert(L10n.text("重命名账号"), isPresented: renamePresented, presenting: renameTarget) { account in
        TextField(L10n.text("备注名"), text: $renameName)
        Button(L10n.text("确定")) {
            model.rename(id: account.id, name: renameName)
            renameTarget = nil
        }
        Button(L10n.text("取消"), role: .cancel) { renameTarget = nil }
    }
    }

    @ViewBuilder
    private func codexAccountRow(_ account: CodexAccount) -> some View {
        let isActive = model.activeID == account.id
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(account.name)
                    if isActive {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .help(L10n.text("当前生效"))
                    }
                }
                if let subtitle = codexAccountSubtitle(account) {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !isActive {
                Button(L10n.text("切换")) { model.switchTo(id: account.id) }
            }
            Menu {
                Button(L10n.text("重命名…")) {
                    renameName = account.name
                    renameTarget = account
                }
                Button(L10n.text("删除"), role: .destructive) {
                    model.remove(id: account.id)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private func codexAccountSubtitle(_ account: CodexAccount) -> String? {
        var parts: [String] = []
        if let email = account.email, !email.isEmpty, email != account.name { parts.append(email) }
        if let plan = account.plan, !plan.isEmpty { parts.append(plan) }
        parts.append("id …\(account.id.suffix(6))")
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
    }
}
