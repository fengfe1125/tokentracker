//
//  AccountsView.swift
//  TokenTrackerApp
//
//  账号：左栏选账号，右栏看这个账号的官方配额或余额并管理它（用于菜单栏、重新登录、
//  移除）；顶部是登录、添加 / 导入 API Key、刷新。Codex 多账号切换在 Codex 账号下方。
//  凭据快照仅存本机 ~/.tokentracker（0600）。
//

import SwiftUI
import TokenTrackerCore

struct AccountsView: View {
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject var state: AppState
    @State private var addingKey = false
    @State private var removing: SubscriptionCard?

    private var cards: [SubscriptionCard] { state.subscriptionCards }
    /// 同一账号的多把 API Key（余额完全相同）合并为一行。
    private var groups: [SubscriptionCardGroup] { state.subscriptionGroups }
    private var selected: SubscriptionCardGroup? {
        let groups = groups
        return state.accountFocus.flatMap { focus in groups.first { $0.contains(focus) } } ?? groups.first
    }
    private var needAttention: Int {
        groups.filter { AccountStatus.needsAttention($0.primary.snapshot.status) }.count
    }
    private var showsCodex: Bool { state.detectInfo["codex"]?.installed == true }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.gridSpacing) {
                actionBar
                if cards.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.text("未发现本机订阅账号"), systemImage: "creditcard")
                    } description: {
                        Text(L10n.text("登录或添加 API Key 后，这里会显示官方配额与余额。"))
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                    .card()
                } else {
                    AdaptiveLeadingFixedLayout(
                        leadingWidth: 280,
                        minTrailingWidth: 420,
                        spacing: Metrics.gridSpacing
                    ) {
                        accountList
                        detailColumn
                    }
                }
                if cards.isEmpty && showsCodex { CodexAccountsCard(model: state.codex) }
                Text(L10n.text("账号由 TokenTracker 自己登录并续期，与其他软件的登录互不影响；凭据保存在 ~/.tokentracker/subscription_accounts.json（仅本人可读）。导入只复制一次 API Key；Antigravity 以只读方式自动读取本机登录态，不修改原工具凭据。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Metrics.pagePadding)
        }
        .pageChrome(title: L10n.text("账号"))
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

    private var actionBar: some View {
        HStack(spacing: 8) {
            Text(needAttention > 0
                 ? L10n.text("\(groups.count) 个账号 · \(needAttention) 个需要留意")
                 : L10n.text("\(groups.count) 个账号"))
                .font(.callout).foregroundStyle(.secondary)
            if let notice = state.subscriptionNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if state.subscriptionRefreshing { ProgressView().controlSize(.small) }
            Button {
                state.refreshQuotas(force: true)
            } label: {
                Label(L10n.text("刷新"), systemImage: "arrow.clockwise")
            }
            .disabled(state.subscriptionRefreshing)
            Button(L10n.text("从本机导入 API Key")) { state.importSubscriptionKeys() }
            Button(L10n.text("添加 API Key…")) { addingKey = true }
            SubscriptionLoginMenu(state: state)
        }
    }

    // ------------------------------------------------------------ 左栏 ----

    private var accountList: some View {
        VStack(spacing: 2) {
            ForEach(groups) { group in
                Button {
                    state.accountFocus = group.id
                } label: {
                    AccountListRow(group: group, selected: group.id == selected?.id)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .card(padding: 8)
    }

    // ------------------------------------------------------------ 右栏 ----

    @ViewBuilder
    private var detailColumn: some View {
        VStack(spacing: Metrics.gridSpacing) {
            if let group = selected {
                AccountDetail(state: state, group: group) { removing = $0 }
                    .id(group.id)
            }
            if showsCodex && (selected?.primary.account.provider == .codex || selected == nil) {
                CodexAccountsCard(model: state.codex)
            }
        }
        .frame(maxWidth: .infinity)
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

/// 账号的 Agent / 供应商图标标。
private struct ProviderMark: View {
    let provider: SubscriptionProvider
    var size: CGFloat = 30

    var body: some View {
        ProviderIcon(provider: provider)
            .foregroundStyle(providerColor(provider))
            .frame(width: size * 0.56, height: size * 0.56)
            .frame(width: size, height: size)
            .background(providerColor(provider).opacity(0.16),
                        in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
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

/// Claude：8 向星芒。
private struct ClaudeGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r = min(size.width, size.height) * 0.46
            let stroke = StrokeStyle(lineWidth: max(1.6, size.width * 0.13), lineCap: .round)
            for i in 0..<4 {
                let angle = Double(i) * .pi / 4
                let dx = CGFloat(cos(angle)) * r
                let dy = CGFloat(sin(angle)) * r
                var p = Path()
                p.move(to: CGPoint(x: c.x - dx, y: c.y - dy))
                p.addLine(to: CGPoint(x: c.x + dx, y: c.y + dy))
                ctx.stroke(p, with: .foreground, style: stroke)
            }
        }
    }
}

/// Codex (OpenAI)：六瓣交织花结。
private struct CodexGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r = min(size.width, size.height) * 0.25
            let offset = min(size.width, size.height) * 0.20
            let stroke = StrokeStyle(lineWidth: max(1.3, size.width * 0.105), lineCap: .round, lineJoin: .round)
            for i in 0..<6 {
                let angle = Double(i) * .pi / 3 - .pi / 2
                let center = CGPoint(
                    x: c.x + CGFloat(cos(angle)) * offset,
                    y: c.y + CGFloat(sin(angle)) * offset
                )
                let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                ctx.stroke(Path(ellipseIn: rect), with: .foreground, style: stroke)
            }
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

/// Grok：斜穿圆环。
private struct GrokGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let stroke = StrokeStyle(lineWidth: max(1.6, w * 0.13), lineCap: .round)
            let inset = w * 0.18
            ctx.stroke(Path(ellipseIn: CGRect(x: inset, y: inset, width: w - inset * 2, height: h - inset * 2)),
                       with: .foreground, style: stroke)
            var slash = Path()
            slash.move(to: CGPoint(x: w * 0.14, y: h * 0.86))
            slash.addLine(to: CGPoint(x: w * 0.86, y: h * 0.14))
            ctx.stroke(slash, with: .foreground, style: stroke)
        }
    }
}

/// GitHub Copilot：护目镜双瞳。
private struct CopilotGlyph: View {
    var body: some View {
        Image(systemName: "eyeglasses")
            .resizable()
            .scaledToFit()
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

private struct AccountListRow: View {
    let group: SubscriptionCardGroup
    let selected: Bool
    private var card: SubscriptionCard { group.primary }

    var body: some View {
        HStack(spacing: 10) {
            ProviderMark(provider: card.account.provider)
            VStack(alignment: .leading, spacing: 1) {
                Text(card.account.provider.displayName).fontWeight(.semibold).lineLimit(1)
                Text(SubscriptionText.account(group))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            trailing
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(selected ? Color.brand.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var trailing: some View {
        if AccountStatus.hasData(card), let window = AccountStatus.tightest(card) {
            Text(SubscriptionText.percent(window.usedPercent ?? 0))
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(quotaColor(window.usedPercent))
        } else if AccountStatus.hasData(card), let balance = card.snapshot.balances.first {
            Text(SubscriptionText.money(balance.total, currency: balance.currency))
                .font(.callout.monospacedDigit())
        } else {
            StatusBadge(status: card.snapshot.status)
        }
    }
}

/// 右栏：选中账号的额度、信息与操作。
private struct AccountDetail: View {
    @ObservedObject var state: AppState
    let group: SubscriptionCardGroup
    let remove: (SubscriptionCard) -> Void

    private var card: SubscriptionCard { group.primary }

    private var supportsMenuBar: Bool { card.account.provider.menuBarID != nil }
    private var snapshot: SubscriptionSnapshot { card.snapshot }
    private var hasData: Bool { AccountStatus.hasData(card) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let message = SubscriptionText.problem(snapshot, autoDiscovered: card.account.isAutoDiscovered) {
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .sunkPanel(padding: 10, radius: 10)
            }
            AccountQuotaView(card: card)
            if group.isMerged { keyList }
            info
            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var header: some View {
        let plan = snapshot.plan.isEmpty ? card.account.planHint : snapshot.plan
        return HStack(spacing: 12) {
            ProviderMark(provider: card.account.provider, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(card.account.provider.displayName).font(.title3.weight(.semibold))
                    if !plan.isEmpty { Text(plan).font(.callout).foregroundStyle(.secondary) }
                }
                Text(SubscriptionText.account(group))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            StatusBadge(status: snapshot.status)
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
            if let sampled = snapshot.sampledAt, hasData {
                GridRow {
                    Text(L10n.text("上次刷新")).foregroundStyle(.secondary)
                    Text(SubscriptionText.time(sampled) + (snapshot.privateAPI ? " · " + L10n.text("非公开接口") : ""))
                }
            }
            if let login = card.account.savedLogin {
                GridRow {
                    Text(L10n.text("登录凭证")).foregroundStyle(.secondary)
                    Text(SubscriptionText.savedLogin(login))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if supportsMenuBar {
                GridRow {
                    Text(L10n.text("菜单栏")).foregroundStyle(.secondary)
                    Text(card.account.isActive ? L10n.text("显示中") : L10n.text("未显示"))
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sunkPanel()
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if snapshot.status == .expired || snapshot.status == .signedOut,
               SubscriptionAuth.loginProviders.contains(card.account.provider),
               SubscriptionAuth.regions(for: card.account.provider).isEmpty {
                Button(L10n.text("重新登录")) { state.startSubscriptionLogin(card.account.provider) }
                    .buttonStyle(.borderedProminent)
            }
            if supportsMenuBar {
                if card.account.isActive {
                    Pill(text: L10n.text("显示在菜单栏"), tint: .brand)
                } else {
                    Button(L10n.text("用于菜单栏")) { state.setSubscriptionMenuBarAccount(card.id) }
                }
            }
            Spacer(minLength: 8)
            if card.account.isAutoDiscovered {
                Pill(text: L10n.text("自动读取本机登录"), tint: .secondary)
            } else if !group.isMerged {
                Button(L10n.text("移除"), role: .destructive) { remove(card) }
            }
        }
    }
}

/// 一个账号的额度区：每个窗口一个圆环块（同名多周期按组归类），余额账号显示金额。
struct AccountQuotaView: View {
    let card: SubscriptionCard
    private var snapshot: SubscriptionSnapshot { card.snapshot }
    private var hasData: Bool { AccountStatus.hasData(card) }

    /// 读不到额度时显示「—」，不显示为 0。
    var body: some View {
        if hasData && !snapshot.balances.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
                ForEach(snapshot.balances) { balance in
                    BalanceView(balance: balance)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .sunkPanel(padding: 14)
                }
            }
        } else if hasData && !snapshot.windows.isEmpty {
            if let groups = SubscriptionWindowGroup.groups(from: snapshot.windows) {
                AdaptiveTileGridLayout(maxColumns: 2, fallbackColumns: 1, minColumnWidth: 270, spacing: 10) {
                    ForEach(groups) { group in
                        QuotaGroupBlock(group: group, dimmed: snapshot.status == .stale)
                    }
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                    ForEach(snapshot.windows) { window in
                        QuotaRingBlock(percent: window.usedPercent,
                                       title: SubscriptionText.window(window),
                                       detail: SubscriptionText.windowDetail(window),
                                       dimmed: snapshot.status == .stale)
                    }
                }
            }
        } else {
            QuotaRingBlock(percent: nil, title: L10n.text("额度不可读"),
                           detail: L10n.text("缺失的额度不显示为 0"), dimmed: false)
                .frame(maxWidth: 220)
        }
    }

}

/// 同组多周期额度块：组名标题 + 并排圆环（如 Gemini / Claude 的 5 小时与周额度）。
private struct QuotaGroupBlock: View {
    let group: SubscriptionWindowGroup
    let dimmed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(group.title)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            AdaptiveTileGridLayout(maxColumns: 2, fallbackColumns: 1, minColumnWidth: 112, spacing: 10) {
                ForEach(group.windows) { window in
                    QuotaRingContent(percent: window.usedPercent,
                                     title: SubscriptionText.windowInGroup(window),
                                     detail: SubscriptionText.windowDetail(window),
                                     dimmed: dimmed,
                                     ringSize: 72,
                                     titleFont: .subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sunkPanel(padding: 14)
    }
}

/// 一个额度窗口：大圆环 + 名称 + 重置时间。
private struct QuotaRingBlock: View {
    let percent: Double?
    let title: String
    let detail: String
    let dimmed: Bool

    var body: some View {
        QuotaRingContent(percent: percent, title: title, detail: detail, dimmed: dimmed)
            .frame(maxWidth: .infinity)
            .sunkPanel(padding: 14)
    }
}

private struct QuotaRingContent: View {
    let percent: Double?
    let title: String
    let detail: String
    let dimmed: Bool
    var ringSize: CGFloat = 76
    var titleFont: Font = .callout.weight(.semibold)
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color = quotaColor(percent)
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(color.opacity(0.18), lineWidth: 7)
                if let percent {
                    Circle()
                        .trim(from: 0, to: shown ? max(0, min(1, percent / 100)) : 0)
                        .stroke(color.opacity(dimmed ? 0.5 : 1), style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text(percent.map(SubscriptionText.percent) ?? "—")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(percent == nil ? .secondary : .primary)
            }
            .frame(width: ringSize, height: ringSize)
            .padding(.bottom, 4)
            Text(title).font(titleFont).lineLimit(1).minimumScaleFactor(0.8)
            Text(detail.isEmpty ? " " : detail)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .onAppear {
            if reduceMotion { shown = true } else { withAnimation(.easeOut(duration: 0.7)) { shown = true } }
        }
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
        .card()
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
        if let email = account.email, !email.isEmpty { parts.append(email) }
        if let plan = account.plan, !plan.isEmpty { parts.append(plan) }
        parts.append("id …\(account.id.suffix(6))")
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
    }
}
