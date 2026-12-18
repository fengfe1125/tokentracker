import SwiftUI
import TokenTrackerCore

/// 订阅账号的共用小组件：状态徽标、余额、文案。账号页（AccountsView）和概览共用。
struct StatusBadge: View {
    let status: SubscriptionStatus

    var body: some View {
        HStack(spacing: 4) {
            if status == .loading { ProgressView().controlSize(.mini) }
            Text(SubscriptionText.status(status))
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
        .fixedSize()
    }

    private var color: Color {
        switch status {
        case .current: return .green
        case .stale: return .orange
        case .expired, .forbidden, .failed: return .red
        case .loading, .signedOut, .unsupported: return .secondary
        }
    }
}

struct BalanceView: View {
    let balance: SubscriptionBalance

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("总余额 · \(L10n.Template(verbatim: balance.currency))"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(SubscriptionText.money(balance.total, currency: balance.currency))
                .font(.title2.monospacedDigit().weight(.semibold))
            Text(L10n.text("赠送 \(L10n.Template(verbatim: SubscriptionText.money(balance.granted, currency: balance.currency))) · 充值 \(L10n.Template(verbatim: SubscriptionText.money(balance.toppedUp, currency: balance.currency)))"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 订阅卡片文案（本地化 + 数值格式）。缺失值一律 “—”，真实零值才显示 0。
enum SubscriptionText {
    static func status(_ status: SubscriptionStatus) -> String {
        switch status {
        case .loading: return L10n.text("加载中")
        case .current: return L10n.text("官方最新")
        case .stale: return L10n.text("未能刷新")
        case .signedOut: return L10n.text("未登录")
        case .expired: return L10n.text("凭据失效")
        case .forbidden: return L10n.text("权限不足")
        case .failed: return L10n.text("请求失败")
        case .unsupported: return L10n.text("暂不支持")
        }
    }

    static func problem(_ snapshot: SubscriptionSnapshot, autoDiscovered: Bool = false) -> String? {
        guard let problem = snapshot.problem else {
            return snapshot.status == .signedOut
                ? L10n.text(autoDiscovered ? "未找到可用登录态，请在来源工具中登录" : "未找到可用凭据，请重新登录")
                : nil
        }
        let text: String
        switch problem {
        case .noCredential:
            text = L10n.text(autoDiscovered ? "未找到可用登录态，请在来源工具中登录" : "未找到可用凭据，请重新登录")
        case .credentialExpired:
            text = L10n.text(autoDiscovered ? "登录态已过期，打开来源工具后会自动续期" : "登录已过期且无法自动续期，请重新登录")
        case .unauthorized:
            text = L10n.text(autoDiscovered ? "凭据失效，请在来源工具中重新登录" : "凭据失效，请重新登录")
        case .forbidden: text = L10n.text("账号没有读取额度的权限")
        case .rateLimited: text = L10n.text("接口限流，稍后自动重试")
        case .timeout: text = L10n.text("请求超时，稍后自动重试")
        case .network: text = L10n.text("网络连接失败，稍后自动重试")
        case .httpStatus: text = L10n.text("额度接口返回 HTTP \(snapshot.httpStatus ?? 0)")
        case .malformed: text = L10n.text("接口返回格式无法识别")
        case .noWindows: text = L10n.text("接口没有返回额度窗口")
        case .untrustedEndpoint: text = L10n.text("接口域名未获信任，已拦截")
        case .apiKeyOnly: text = L10n.text("只发现 API Key，无法读取订阅额度")
        case .freeModel: text = L10n.text("免费模型，没有账号额度")
        case .relayEndpoint: text = L10n.text("Key 配置给第三方中转，不发往官方接口")
        case .enterpriseUnsupported: text = L10n.text("团队账号额度暂不支持")
        case .noSubscription: text = L10n.text("官方返回：该账号没有有效订阅")
        case .balanceUnavailable: text = L10n.text("余额不足以调用 API")
        }
        return snapshot.status == .stale ? L10n.text("显示上次官方结果：\(L10n.Template(verbatim: text))") : text
    }

    static func account(_ account: SubscriptionAccount) -> String {
        if !account.shortLabel.isEmpty { return account.shortLabel }
        if !account.keyHint.isEmpty { return "API Key " + account.keyHint }
        return L10n.text("账号 \(L10n.Template(verbatim: String(account.id.suffix(6))))")
    }

    /// 账号详情「登录凭证」：已保存在本机，何时到期、能否自动续期。
    static func savedLogin(_ login: SubscriptionSavedLogin) -> String {
        let renew = login.autoRenews ? L10n.text("到期前自动续期，无需重新登录") : L10n.text("到期后需重新登录")
        guard let expiry = login.expiresAt else {
            return L10n.text("已保存在本机 · \(L10n.Template(verbatim: renew))")
        }
        return L10n.text("已保存在本机 · 有效至 \(L10n.Template(verbatim: time(expiry))) · \(L10n.Template(verbatim: renew))")
    }

    /// 合并展示的账号组：「API Key ····d0ea 等 3 把」。
    static func account(_ group: SubscriptionCardGroup) -> String {
        let first = account(group.primary.account)
        guard group.isMerged else { return first }
        return L10n.text("\(L10n.Template(verbatim: first)) 等 \(group.cards.count) 把")
    }

    static func sources(_ sources: [SubscriptionSource]) -> String {
        guard let first = sources.first else { return "" }
        let builtins: Set<String> = ["自有登录", "手动添加", "钥匙串"]
        func text(_ value: String) -> String {
            if builtins.contains(value) { return L10n.label(value) }
            if value.hasPrefix("导入自 ") {
                let from = String(value.dropFirst(4))
                return L10n.text("导入自 \(from == "本机配置" ? L10n.label(from) : from)")
            }
            return value
        }
        let main = text(first.tool) + " · " + text(first.location)
        return sources.count > 1 ? L10n.text("来源：\(L10n.Template(verbatim: main)) 等 \(sources.count) 处")
            : L10n.text("来源：\(L10n.Template(verbatim: main))")
    }

    static func windowDuration(_ seconds: Int) -> String {
        switch seconds {
        case 18_000: return L10n.text("5 小时")
        case 86_400: return L10n.text("每日")
        case 604_800: return L10n.text("周 (7天)")
        case 2_592_000, 2_678_400: return L10n.text("月度")
        default:
            return seconds % 86_400 == 0 ? L10n.text("\(seconds / 86_400) 天")
                : L10n.text("\(max(1, seconds / 3600)) 小时")
        }
    }

    static func window(_ window: SubscriptionWindow) -> String {
        let span = window.duration.map(windowDuration)
        if let name = window.name {
            let label = localizedWindowName(name)
            return span.map { label + " · " + $0 } ?? label
        }
        return span ?? L10n.text("额度")
    }

    static func localizedWindowName(_ name: String) -> String {
        let names = ["premium_interactions": "高级请求", "chat": "对话", "completions": "代码补全",
                     "credits": "积分", "on-demand": "按需额度"]
        return names[name].map(L10n.label) ?? name
    }

    /// 分组展示时（组标题已显示模型/池名）仅展示时间窗口名。
    static func windowInGroup(_ window: SubscriptionWindow) -> String {
        if let duration = window.duration { return windowDuration(duration) }
        return Self.window(window)
    }

    static func reset(_ date: Date, now: Date) -> String {
        L10n.text("\(L10n.Template(verbatim: time(date, relative: true, now: now))) 重置")
    }

    static func windowDetail(_ window: SubscriptionWindow, now: Date = Date()) -> String {
        var parts: [String] = []
        if let limit = window.limit {
            let unit = window.unit.map { ["requests": "次", "credits": "积分"][$0].map(L10n.label) ?? $0 } ?? ""
            let used = window.used.map(decimal) ?? "—"
            parts.append("\(used) / \(decimal(limit)) \(unit)".trimmingCharacters(in: .whitespaces))
        }
        if let date = window.resetsAt { parts.append(reset(date, now: now)) }
        return parts.joined(separator: " · ")
    }

    static func percent(_ value: Double) -> String {
        value > 0 && value < 1 ? "<1%" : String(format: "%.0f%%", value.rounded())
    }

    static func decimal(_ value: Decimal) -> String {
        UIFormat.decimal(value, locale: L10n.locale)
    }

    /// 金额保留两位小数，不经过 Double。
    static func money(_ value: Decimal?, currency: String) -> String {
        guard let value else { return "—" }
        return UIFormat.currency(value, code: currency, locale: L10n.locale)
    }

    static func time(_ date: Date, relative: Bool = false, now: Date = Date()) -> String {
        if relative && date > now && date.timeIntervalSince(now) < 36 * 3600 {
            return UIFormat.relativeShort(date, relativeTo: now, locale: L10n.locale)
        }
        let template = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "MMMdHH:mm"
        return UIFormat.localizedDate(date, template: template, locale: L10n.locale)
    }
}

/// 用局部时钟更新重置倒计时。余额、无重置时间的周期和整张账号卡不需要定时刷新。
struct QuotaTimeLabel: View {
    let updates: Bool
    let text: (Date) -> String?

    var body: some View {
        if updates {
            TimelineView(.everyMinute) { context in label(at: context.date) }
        } else {
            label(at: Date())
        }
    }

    @ViewBuilder private func label(at date: Date) -> some View {
        if let value = text(date), !value.isEmpty { Text(value) }
    }
}

/// 同名多周期窗口的分组（例如 Antigravity 的 Gemini 与 Claude / GPT 各含 5 小时和周额度）。
struct SubscriptionWindowGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let windows: [SubscriptionWindow]

    /// 当至少有一个名称对应多个窗口时返回按组聚合的结果；否则返回 nil（保持平铺展示）。
    static func groups(from windows: [SubscriptionWindow]) -> [Self]? {
        var counts: [String: Int] = [:]
        for window in windows {
            if let name = window.name, !name.isEmpty {
                counts[name, default: 0] += 1
            }
        }
        guard counts.values.contains(where: { $0 >= 2 }) else { return nil }

        var order: [String] = []
        var grouped: [String: [SubscriptionWindow]] = [:]
        for window in windows {
            let key = (window.name?.isEmpty == false) ? window.name! : ""
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(window)
        }
        return order.enumerated().map { index, key in
            let title = key.isEmpty ? L10n.text("额度") : SubscriptionText.localizedWindowName(key)
            let sorted = (grouped[key] ?? []).enumerated().sorted { a, b in
                QuotaPresentation.durationComesBefore(a.element.duration, b.element.duration,
                                                      indexA: a.offset, indexB: b.offset)
            }.map(\.element)
            return SubscriptionWindowGroup(
                id: key.isEmpty ? "other-\(index)" : key,
                title: title,
                windows: sorted)
        }
    }
}

/// 概览页单账号下要展示的独立额度池（例如 Antigravity 的 Gemini 与 Claude / GPT）。
/// 每个池仅保留该池最紧的窗口，避免单账号把 4 条进度条全部铺开占满侧栏。
struct OverviewQuotaPool: Identifiable, Equatable {
    let id: String
    let title: String
    let window: SubscriptionWindow
}

/// 速览面板、概览页与账号列表共用的配额排序、最紧窗口选取、重置说明与多账号区分逻辑。
struct QuotaPresentation {
    let cards: [SubscriptionCard]
    let groups: [SubscriptionCardGroup]
    let readable: [SubscriptionCardGroup]
    let disambiguated: Set<SubscriptionProvider>
    let unreadableCount: Int

    /// 分组与可读性只随账号快照变化。保留原始卡片计数，余额相同的多把 Key 仍只展示一组。
    init(cards: [SubscriptionCard]) {
        self.cards = cards
        groups = SubscriptionCardGroup.group(cards)
        readable = groups.filter {
            let snapshot = $0.primary.snapshot
            return (snapshot.status == .current || snapshot.status == .stale)
                && !(snapshot.windows.isEmpty && snapshot.balances.isEmpty)
        }
        disambiguated = Self.disambiguatedProviders(in: readable)
        unreadableCount = cards.count {
            switch $0.snapshot.status {
            case .signedOut, .expired, .forbidden, .failed: true
            case .loading, .current, .stale, .unsupported: false
            }
        }
    }

    /// 周期从短到长稳定排序（5 小时 → 每日 → 周 → 月度；无周期置后，同周期保留输入顺序）。
    static func durationComesBefore(_ lhs: Int?, _ rhs: Int?, indexA: Int, indexB: Int) -> Bool {
        switch (lhs, rhs) {
        case let (a?, b?) where a != b: return a < b
        case (.some, .none): return true
        case (.none, .some): return false
        default: return indexA < indexB
        }
    }

    /// 判断左侧窗口是否比右侧更紧迫：已用百分比高优先，平局依次看有重置时间、短周期、早重置、输入顺序。
    static func isTighter(_ lhs: SubscriptionWindow, indexA: Int,
                          than rhs: SubscriptionWindow, indexB: Int) -> Bool {
        let lp = lhs.usedPercent ?? -1
        let rp = rhs.usedPercent ?? -1
        if lp != rp { return lp > rp }
        let lHasReset = lhs.resetsAt != nil
        let rHasReset = rhs.resetsAt != nil
        if lHasReset != rHasReset { return lHasReset }
        switch (lhs.duration, rhs.duration) {
        case let (a?, b?) where a != b: return a < b
        case (.some, .none): return true
        case (.none, .some): return false
        default: break
        }
        if let lr = lhs.resetsAt, let rr = rhs.resetsAt, lr != rr { return lr < rr }
        return indexA < indexB
    }

    /// 速览面板非分组账号展示的窗口：超出上限时先按紧迫度筛出最关键窗口，最终统一按周期从短到长排列。
    static func panelWindows(from windows: [SubscriptionWindow], limit: Int = 2) -> [SubscriptionWindow] {
        let valid = windows.enumerated().filter { $0.element.usedPercent != nil }
        let picked: [(offset: Int, element: SubscriptionWindow)]
        if valid.count <= limit {
            picked = valid
        } else {
            picked = Array(valid.sorted {
                isTighter($0.element, indexA: $0.offset, than: $1.element, indexB: $1.offset)
            }.prefix(limit))
        }
        return picked.sorted {
            durationComesBefore($0.element.duration, $1.element.duration,
                                indexA: $0.offset, indexB: $1.offset)
        }.map(\.element)
    }

    /// 确定性选出单个账号或区块里最紧的窗口。
    static func tightestWindow(in windows: [SubscriptionWindow]) -> SubscriptionWindow? {
        windows.enumerated()
            .filter { $0.element.usedPercent != nil }
            .min { isTighter($0.element, indexA: $0.offset, than: $1.element, indexB: $1.offset) }?
            .element
    }

    /// 概览页多模型池账号的逐池代表窗口（如 Antigravity 的 Gemini 与 Claude / GPT 各取最紧窗口）。
    /// 非多池账号（如 Codex / Claude / Kimi / 单窗口账号）返回空数组，沿用单条最紧窗口展示。
    static func overviewPools(from windows: [SubscriptionWindow],
                              provider: SubscriptionProvider? = nil) -> [OverviewQuotaPool] {
        let valid = windows.filter { $0.usedPercent != nil }
        if let groups = SubscriptionWindowGroup.groups(from: valid), groups.count >= 2 {
            return groups.compactMap { group in
                guard let chosen = tightestWindow(in: group.windows) else { return nil }
                return OverviewQuotaPool(id: group.id, title: group.title, window: chosen)
            }
        }
        // 兼容无多周期分组的独立池快照（例如 Antigravity 回退接口返回的 Gemini + Claude / GPT 两项池，
        // 或每个池仅返回一个周期桶的双池快照）。
        let named = valid.filter { $0.name?.isEmpty == false }
        if named.count == valid.count, (2...3).contains(valid.count) {
            let distinctNames = Set(named.compactMap(\.name))
            let isAntigravity = provider == .antigravity
            let allUndatedPools = valid.allSatisfy { $0.duration == nil }
            if distinctNames.count >= 2 && (isAntigravity || allUndatedPools) {
                return valid.map { window in
                    OverviewQuotaPool(
                        id: window.id,
                        title: SubscriptionText.localizedWindowName(window.name ?? ""),
                        window: window
                    )
                }
            }
        }
        return []
    }

    /// 概览页多池子行底部说明：展示该池最紧窗口的周期与重置时间，省略与池标题重复的名称。
    static func overviewPoolSubtitle(for window: SubscriptionWindow, now: Date = Date()) -> String? {
        var parts: [String] = []
        if let duration = window.duration {
            parts.append(SubscriptionText.windowDuration(duration))
        }
        if let reset = window.resetsAt {
            parts.append(SubscriptionText.reset(reset, now: now))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 单个区块（单个模型池或非分组账号）底部的重置说明：取本区块有重置时间的最紧窗口，多窗口时标明周期。
    static func resetSummary(for windows: [SubscriptionWindow], grouped: Bool, now: Date = Date()) -> String? {
        let resettable = windows.enumerated().filter { $0.element.resetsAt != nil }
        guard let chosen = resettable.min(by: {
            isTighter($0.element, indexA: $0.offset, than: $1.element, indexB: $1.offset)
        })?.element, let reset = chosen.resetsAt else {
            return nil
        }
        let timeText = SubscriptionText.reset(reset, now: now)
        guard windows.count > 1 else { return timeText }
        let label = grouped ? SubscriptionText.windowInGroup(chosen) : SubscriptionText.window(chosen)
        return label + " · " + timeText
    }

    /// 统计同一供应商下存在多个可读账号的集合；单账号隐藏邮箱/Key，仅多账号时内联区分。
    static func disambiguatedProviders(in groups: [SubscriptionCardGroup]) -> Set<SubscriptionProvider> {
        var counts: [SubscriptionProvider: Int] = [:]
        for group in groups {
            counts[group.primary.account.provider, default: 0] += 1
        }
        return Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
    }

    /// 账号微卡片 / 概览行的统一悬停说明：包含账号标识，异常时补充刷新失败原因，纯余额账号附带币种与明细。
    static func accountTooltip(for group: SubscriptionCardGroup) -> String {
        let card = group.primary
        var parts = [SubscriptionText.account(group)]
        if card.snapshot.status == .stale,
           let problem = SubscriptionText.problem(card.snapshot, autoDiscovered: card.account.isAutoDiscovered) {
            parts.append(problem)
        } else if card.snapshot.windows.isEmpty, let balance = card.snapshot.balances.first {
            let total = L10n.text("总余额 · \(L10n.Template(verbatim: balance.currency))")
                + " " + SubscriptionText.money(balance.total, currency: balance.currency)
            parts.append(total)
            if balance.granted != nil || balance.toppedUp != nil {
                parts.append(L10n.text("赠送 \(L10n.Template(verbatim: SubscriptionText.money(balance.granted, currency: balance.currency))) · 充值 \(L10n.Template(verbatim: SubscriptionText.money(balance.toppedUp, currency: balance.currency)))"))
            }
        }
        return parts.joined(separator: " · ")
    }
}
