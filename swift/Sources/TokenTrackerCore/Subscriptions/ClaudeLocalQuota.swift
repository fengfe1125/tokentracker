import Foundation

/// Claude Code 已写入的额度快照。独立于 OAuth、HTTP 查询和凭据存储。
public enum ClaudeLocalQuota {
    private struct Config: Decodable {
        struct Profile: Decodable {
            let accountUuid: String
            let emailAddress: String?
            let organizationType: String?
        }
        struct Cache: Decodable {
            struct Window: Decodable {
                let utilization: Double?
                let resets_at: String?
            }
            let accountUuid: String
            let fetchedAtMs: Double
            struct Usage: Decodable {
                let five_hour: Window?
                let seven_day: Window?
                let seven_day_sonnet: Window?
                let seven_day_opus: Window?
                let seven_day_oauth_apps: Window?
            }
            let utilization: Usage
        }
        let oauthAccount: Profile
        let cachedUsageUtilization: Cache
    }

    public static func read(home: String = NSHomeDirectory(),
                            env: [String: String] = ProcessInfo.processInfo.environment,
                            now: Date = Date()) -> SubscriptionCard? {
        let root = env["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let path = (root ?? home) + "/.claude.json"
        guard let data = FileManager.default.contents(atPath: path),
              let config = try? JSONDecoder().decode(Config.self, from: data) else { return nil }
        let profile = config.oauthAccount
        let cache = config.cachedUsageUtilization
        guard !profile.accountUuid.isEmpty, profile.accountUuid == cache.accountUuid else { return nil }
        let sampled = Date(timeIntervalSince1970: cache.fetchedAtMs / 1000)
        let age = now.timeIntervalSince(sampled)
        guard age >= -60, age < 86400 else { return nil }

        let usage = cache.utilization
        let fields: [(String, String?, Config.Cache.Window?)] = [
            ("five_hour", nil, usage.five_hour), ("seven_day", nil, usage.seven_day),
            ("seven_day_opus", "Opus", usage.seven_day_opus),
            ("seven_day_sonnet", "Sonnet", usage.seven_day_sonnet),
            ("seven_day_oauth_apps", "OAuth Apps", usage.seven_day_oauth_apps)
        ]
        let windows = fields.compactMap { key, name, window -> SubscriptionWindow? in
            guard let value = window, let pct = value.utilization,
                  (0...100).contains(pct), let reset = subscriptionDate(value.resets_at), reset > now else { return nil }
            return SubscriptionWindow(id: key, name: name, duration: key == "five_hour" ? 18000 : 604800,
                                      usedPercent: pct, resetsAt: reset)
        }
        guard !windows.isEmpty else { return nil }
        let plan = ClaudeBilling.planNames[(profile.organizationType ?? "").replacingOccurrences(of: "claude_", with: "")] ?? ""
        let account = SubscriptionAccount(provider: .claude, label: profile.emailAddress ?? "",
                                          planHint: plan, source: .init(tool: "Claude Code", location: ".claude.json"),
                                          isActive: true, isAutoDiscovered: true, credential: nil,
                                          providerAccountID: profile.accountUuid)
        let snapshot = SubscriptionSnapshot(status: age > 900 ? .stale : .current, windows: windows,
                                            plan: plan, sampledAt: sampled, accountKey: account.accountKey)
        return SubscriptionCard(account: account, snapshot: snapshot)
    }

    /// 仅在展示层组合。保留已保存账号的管理入口和菜单栏选择，不把本机账号送进续期队列。
    public static func adding(_ local: SubscriptionCard?, to cards: [SubscriptionCard]) -> [SubscriptionCard] {
        guard var local, let key = local.account.accountKey else { return cards }
        var result = cards
        if let index = result.firstIndex(where: {
            $0.account.provider == .claude && ($0.snapshot.accountKey ?? $0.account.accountKey) == key
        }) {
            let prior = result[index].snapshot
            let hasQuota = (prior.status == .current || prior.status == .stale) && !prior.windows.isEmpty
            if !hasQuota || (prior.sampledAt ?? .distantPast) < (local.snapshot.sampledAt ?? .distantPast) {
                result[index].snapshot = local.snapshot
                result[index].account.sources += local.account.sources
            }
        } else {
            local.account.isActive = !cards.contains { $0.account.provider == .claude && $0.account.isActive }
            result.append(local)
        }
        return result.sorted(by: SubscriptionCard.ordered)
    }
}

public extension SubscriptionCard {
    var usesClaudeLocalQuota: Bool {
        account.provider == .claude && account.sources.contains { $0.tool == "Claude Code" && $0.location == ".claude.json" }
    }
}
