//
//  main.swift
//  tt-swift — TokenTracker 原生 CLI（替代 Python tt 的 scan/stats/detect/quotas）
//
//  复用 TokenTrackerCore；与 App/浏览器模式共用 ~/.tokentracker/usage.db。
//

import Foundation
import TokenTrackerCore

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "help"

let env = ProcessInfo.processInfo.environment
let dbPath = env["TOKENTRACKER_DB"] ?? NSHomeDirectory() + "/.tokentracker/usage.db"

func openStore() throws -> UsageStore {
    let store = try UsageStore(path: dbPath)
    if let pricesPath = env["TOKENTRACKER_PRICES"] {
        store.priceTableForMigration = PriceTable.load(from: pricesPath)
    }
    return store
}

func prices() -> PriceTable {
    env["TOKENTRACKER_PRICES"].map { PriceTable.load(from: $0) } ?? .default
}

func fmt(_ n: Int64) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f.string(from: NSNumber(value: n)) ?? "\(n)"
}

func fmtCost(_ v: Double) -> String { String(format: "$%.2f", v) }

func UIDate(_ epoch: Double) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.string(from: Date(timeIntervalSince1970: epoch))
}

switch command {
case "detect":
    let store = try openStore()
    let runner = ScanRunner(store: store, prices: prices(), roots: ScanRoots())
    for (name, info) in runner.detectAll().sorted(by: { $0.key < $1.key }) {
        print("\(info.installed ? "✅" : "—") \(name.padding(toLength: 12, withPad: " ", startingAt: 0)) \(info.detail)")
    }

case "scan":
    let store = try openStore()
    let full = args.contains("--full")
    let runner = ScanRunner(store: store, prices: prices(), roots: ScanRoots())
    let results = runner.runAll(full: full)
    let repriced = try store.reprice(prices())
    for tool in ScannerRegistry.all {
        guard let r = results[tool] else { continue }
        if let error = r.error {
            print("✗ \(tool.padding(toLength: 12, withPad: " ", startingAt: 0)) 出错: \(error)")
        } else if let skipped = r.skipped {
            print("— \(tool.padding(toLength: 12, withPad: " ", startingAt: 0)) \(skipped)")
        } else {
            print("✓ \(tool.padding(toLength: 12, withPad: " ", startingAt: 0)) 新增 \(r.added) 条 / 更新 \(r.updated) 条 / 文件 \(r.files) 个")
            if r.activityAdded > 0 || r.activityUpdated > 0 {
                print("  活动: 新增 \(r.activityAdded) 条 / 补全 \(r.activityUpdated) 条")
            }
        }
        if r.counterResets > 0 {
            print("⚠ \(tool): \(r.counterResets) 个累计计数器重置，已更新基线并保留历史")
        }
        if let warning = r.warning {
            print("⚠ \(tool): \(warning)")
        }
    }
    if repriced > 0 { print("✓ reprice 按价格表回填 \(repriced) 条成本") }

case "stats":
    let store = try openStore()
    let range: String = args.dropFirst().first == "--range"
        ? args.dropFirst(2).first ?? "all" : "all"
    let (rows, total, summary) = try store.stats(rangeKey: range)
    print("范围: \(range)")
    print("工具          会话    tokens          成本")
    for row in rows {
        let costText = row.events > 0 && row.unpriced == row.events ? "未计价" : fmtCost(row.cost)
        print("\(row.tool.padding(toLength: 12, withPad: " ", startingAt: 0))  "
              + "\(row.sessions)\t\(fmt(row.tokens))\t\(costText)")
    }
    let totalCostText = total.events > 0 && total.unpriced == total.events ? "未计价" : fmtCost(total.cost)
    print("合计          \(total.sessions)\t\(fmt(total.tokens))\t\(totalCostText)")
    if summary.unallocatedTokens > 0 {
        print("（另有未分配时间的历史: \(fmt(summary.unallocatedTokens)) tokens，"
              + "估算: \(fmt(summary.estimatedTokens))）")
    }

case "sessions":
    let store = try openStore()
    func option(_ name: String) -> String? {
        guard let index = args.firstIndex(of: name), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }
    let range = option("--range") ?? "all"
    let tool = option("--tool")
    let limit = option("--limit").flatMap(Int.init) ?? 30
    let query = option("--query")
    let rows = try store.sessions(rangeKey: range, tool: tool, limit: max(1, min(limit, 300)), query: query)
    print("范围: \(range)" + (tool.map { "  工具: \($0)" } ?? "") + "  共 \(rows.count) 个会话")
    for row in rows {
        let when = row.lastSeen ?? "—"
        let title = (row.title?.isEmpty == false ? row.title! : (row.project.isEmpty ? row.sessionID : row.project))
        let cost = row.stats.events > 0 && row.stats.unpriced == row.stats.events ? "未计价" : fmtCost(row.stats.cost)
        let proj = row.project.isEmpty ? "—" : (row.project.hasPrefix("/") ? (row.project as NSString).lastPathComponent : row.project)
        print("\(when)  \(row.tool.padding(toLength: 12, withPad: " ", startingAt: 0)) \(fmt(row.stats.tokens))\t\(cost)\t[\(proj)]  \(title)")
    }

case "transcript":
    // 读取单个会话的本地原始记录，输出 Markdown（只读；不写入用量库）
    let store = try openStore()
    func option(_ name: String) -> String? {
        guard let index = args.firstIndex(of: name), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }
    guard let tool = option("--tool"), let sid = option("--session") else {
        print("用法: tt-swift transcript --tool NAME --session ID [--thinking] [--system] [--no-tools] [--lang zh|en] [--out FILE]")
        exit(2)
    }
    let detail = try store.sessionDetail(tool: tool, sessionID: sid, roots: ScanRoots())
    let transcript = SessionTranscriptReader.load(tool: tool, sessionID: sid, filePath: detail.filePath)
    guard transcript.status == .ok else {
        FileHandle.standardError.write(Data("无法读取对话（\(transcript.status.rawValue)）：\(detail.filePath)\n".utf8))
        exit(1)
    }
    let title = (try? store.conn.queryOne("SELECT title FROM session_meta WHERE tool=? AND session_id=?",
                                          [tool, sid]))??.string("title")
    let metadata = TranscriptMarkdown.Metadata(
        title: title ?? transcript.firstUserText ?? sid, agentName: tool, sessionID: sid,
        workspace: detail.workspacePath, models: detail.models.map(\.model).filter { !$0.isEmpty },
        sourcePath: detail.filePath)
    let filter = TranscriptFilter(includeTools: !args.contains("--no-tools"),
                                  includeThinking: args.contains("--thinking"),
                                  includeSystem: args.contains("--system"))
    let labels = option("--lang") == "en" ? TranscriptMarkdown.Labels.english : TranscriptMarkdown.Labels()
    let markdown = TranscriptMarkdown.render(transcript, metadata: metadata, filter: filter, labels: labels)
    if let out = option("--out") {
        try markdown.write(toFile: out, atomically: true, encoding: .utf8)
        FileHandle.standardError.write(Data("✓ 已导出 \(transcript.entries.count) 条记录到 \(out)\n".utf8))
    } else {
        print(markdown, terminator: "")
    }

case "antigravity-hook":
    func option(_ name: String) -> String? {
        guard let index = args.firstIndex(of: name), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }
    let hookPath = option("--path") ?? AntigravityHookConfiguration.defaultPath
    let channel = option("--channel") ?? "production"
    let defaultHelper = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(channel == "development" ? "TokenTracker Dev" : "TokenTracker")
        .appendingPathComponent("Hooks/TokenTrackerHook").path
    let helper = option("--helper") ?? defaultHelper
    let mapPath = env["TOKENTRACKER_ANTIGRAVITY_WORKSPACES"] ?? AntigravityWorkspaceMap.defaultPath
    if args.contains("--install") {
        let preview = try AntigravityHookConfiguration.preview(path: hookPath, helper: helper, channel: channel, installing: true)
        if args.contains("--dry-run") {
            print(preview.text)
        } else {
            try preview.apply()
            print("✓ 已写入 Antigravity 工作区映射 Hook：\(preview.path)")
        }
    } else if args.contains("--remove") {
        let preview = try AntigravityHookConfiguration.preview(path: hookPath, helper: helper, channel: channel, installing: false)
        if args.contains("--dry-run") {
            print(preview.text)
        } else {
            try preview.apply()
            print("✓ 已移除 Antigravity 工作区映射 Hook：\(preview.path)")
        }
    } else {
        let installed = AntigravityHookConfiguration.isInstalled(path: hookPath, channel: channel)
        let mapped = AntigravityWorkspaceMap.load(path: mapPath).count
        print("配置文件  \(hookPath)")
        print("状态      \(installed ? "已配置" : "未配置")（channel=\(channel)）")
        print("工作区映射 \(mapped) 个会话（\(mapPath)）")
    }

case "activity":
    let store = try openStore()
    func option(_ name: String, default fallback: String) -> String {
        guard let index = args.firstIndex(of: name), args.indices.contains(index + 1) else {
            return fallback
        }
        return args[index + 1]
    }
    let range = option("--range", default: "all")
    let group = option("--group", default: "tool")
    let confidence = option("--confidence", default: "all")
    let agent: String? = {
        guard let index = args.firstIndex(of: "--agent"), args.indices.contains(index + 1) else {
            return nil
        }
        return args[index + 1]
    }()
    let rows = try store.activitySummary(
        rangeKey: range, agent: agent, group: group, confidence: confidence)
    if args.contains("--json") {
        let encodedRows: [[String: Any]] = rows.map {
            ["name": $0.name, "calls": $0.calls, "sessions": $0.sessions,
             "agents": $0.agents,
             "success": $0.success, "error": $0.errors, "denied": $0.denied,
             "unknown": $0.unknown, "exact": $0.exact, "derived": $0.derived,
             "last_used": $0.lastUsed]
        }
        let payload: [String: Any] = [
            "range": range, "group": group, "confidence": confidence,
            "rows": encodedRows, "capabilities": activityCapabilities,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        print(String(data: data, encoding: .utf8) ?? "{}")
    } else {
        print("范围: \(range)  分组: \(group)  证据: \(confidence)")
        print("名称\t调用\t会话\tAgent\t成功\t失败\t拒绝\t未知\t推断")
        for row in rows {
            print("\(row.name)\t\(row.calls)\t\(row.sessions)\t\(row.agents)\t"
                  + "\(row.success)\t\(row.errors)\t\(row.denied)\t\(row.unknown)\t\(row.derived)")
        }
    }
case "export-public":
    // 只写 stdout，全程不联网 —— 先亲眼读完自己的载荷，再谈发布。
    let store = try openStore()
    var days = 365
    if let index = args.firstIndex(of: "--days"), index + 1 < args.count,
       let value = Int(args[index + 1]) { days = value }
    let payload = try PublicStatsBuilder.build(store: store, days: days)
    let data = try payload.encoded(pretty: args.contains("--pretty"))
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))

case "publish":
    let settings = SettingsStore()
    let statePath = NSHomeDirectory() + "/.tokentracker/publish_state.json"

    if args.contains("--set-token") {
        // token 从 stdin 读，不走命令行参数 —— argv 里的密钥 ps 就能看见。
        let handle = settings.effectiveString("publish_handle") ?? ""
        guard !handle.isEmpty else {
            print("✗ 先设置 publish_handle：tt-swift publish --config handle=<你的用户名>")
            exit(1)
        }
        FileHandle.standardError.write(Data("请粘贴 token 后回车（不回显在日志里）: ".utf8))
        guard let line = readLine(strippingNewline: true), !line.isEmpty else {
            print("✗ 未读到 token"); exit(1)
        }
        let store = KeychainPublishTokenStore()
        // 默认落 0600 文件。钥匙串在 ad-hoc 签名下每次读都弹密码框
        // （ACL 绑创建者的二进制身份，而 tt-swift 的标识含二进制哈希，编译一次变一次）。
        switch store.writeReportingLocation(handle: handle, token: line,
                                            preferKeychain: args.contains("--keychain")) {
        case .keychain:
            print("✓ token 已写入钥匙串（服务 \(KeychainPublishTokenStore.service)，账号 \(handle)）")
        case .file:
            print("✓ 钥匙串不可用，已写入 \(store.fallbackPath)（权限 0600）")
        case nil:
            print("✗ token 写入失败"); exit(1)
        }
        exit(0)
    }

    if args.contains("--config") {
        // 形如 --config handle=sakura endpoint=https://tt.example.com enabled=true
        for pair in args where pair.contains("=") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let (name, raw) = (parts[0], parts[1])
            let key = "publish_" + name
            let ok: Bool
            switch name {
            case "enabled": ok = settings.set(key: key, value: NSNumber(value: raw == "true"))
            case "days":    ok = settings.set(key: key, value: NSNumber(value: Int(raw) ?? 0))
            default:        ok = settings.set(key: key, value: raw)
            }
            print(ok ? "✓ \(key) = \(raw)" : "✗ \(key) 校验未通过：\(raw)")
        }
        exit(0)
    }

    if args.contains("--status") {
        let state = PublishState.load(path: statePath)
        let config = settings.effective()
        print("启用      \((config["publish_enabled"] as? NSNumber)?.boolValue ?? false)")
        print("端点      \(config["publish_endpoint"] as? String ?? "（未设置）")")
        print("用户名    \(config["publish_handle"] as? String ?? "（未设置）")")
        print("窗口      \((config["publish_days"] as? NSNumber)?.intValue ?? 365) 天")
        print("上次成功  \(state.lastSuccessAt > 0 ? UIDate(state.lastSuccessAt) : "从未")")
        print("连续失败  \(state.consecutiveFailures)")
        if !state.lastError.isEmpty { print("上次错误  \(state.lastError)") }
        exit(0)
    }

    let recover = args.contains("--recover")
    if recover {
        let state = PublishState.load(path: statePath)
        guard (settings.effective()["publish_enabled"] as? NSNumber)?.boolValue == true,
              state.recoveryDue(at: Date().timeIntervalSince1970),
              FileManager.default.fileExists(atPath: dbPath) else { exit(0) }
    }
    let store = try openStore()
    if args.contains("--dry-run") {
        let days = settings.effectiveInt("publish_days") ?? 365
        let payload = try PublicStatsBuilder.build(store: store, days: days)
        let body = try payload.encoded()
        let state = PublishState.load(path: statePath)
        let hash = PublicStatsPublisher.contentHash(payload)
        let config = settings.effective()
        let decision = publishDecision(
            enabled: (config["publish_enabled"] as? NSNumber)?.boolValue ?? false,
            configured: !(config["publish_endpoint"] as? String ?? "").isEmpty
                     && !(config["publish_handle"] as? String ?? "").isEmpty,
            lastHash: state.lastHash, newHash: hash,
            lastOkAt: state.lastOkAt, failures: state.consecutiveFailures,
            now: Date().timeIntervalSince1970)
        print("载荷 \(body.count) 字节 / \(payload.range.days) 天 / 内容哈希 \(hash.prefix(16))")
        print("决策 \(decision)")
        exit(0)
    }

    let outcome = PublicStatsPublisher(settings: settings, statePath: statePath)
        .publishIfNeeded(store: store, trigger: recover ? .automatic : (args.contains("--force") ? .forced : .manual))
    switch outcome.decision {
    case .publish:
        if outcome.error.isEmpty {
            print("✓ 已上报 \(outcome.bytes) 字节")
        } else {
            print("✗ 上报失败：\(outcome.error)"); exit(1)
        }
    case .skipDisabled:      print("— 未启用（publish_enabled=false）")
    case .skipUnconfigured:  print("— 未配置 endpoint / handle")
    case .skipUnchanged:     print("— 内容未变化，跳过")
    case .skipThrottled:     print("— 距上次上报不足 \(Int(PublishThrottle.minInterval)) 秒，跳过")
    case .skipBackoff:       print("— 处于失败退避窗口，跳过")
    }

case "quotas":
    let store = try openStore()
    let config = QuotasConfig.load(from: env["TOKENTRACKER_QUOTAS"] ?? "")
    // 官方窗口只来自 TokenTracker 账号库（与 App 状态栏同源），不读写其他工具的登录态。
    let service = SubscriptionService()
    service.discover()
    service.refresh()
    let cards = service.cards()
    let entries = try QuotaEstimator.compute(store: store, config: config,
                                             nowMs: store.nowMs()) { name in
        SubscriptionQuotaBridge.officialResult(name, cards: cards)
    }
    for entry in entries {
        let official = entry.source == "official" ? "[官方]" : "[本地]"
        print("\(entry.name)  \(official)  \(entry.plan)")
        for w in entry.windows {
            let pct = w.pct.map { String(format: "%.1f%%", $0) } ?? "—"
            let marker = w.source == "official" ? (w.stale ? "~官方(旧)" : "官方") : "≈本地"
            print("  \(w.label.padding(toLength: 10, withPad: " ", startingAt: 0)) \(pct)  \(marker)")
        }
        if !entry.note.isEmpty { print("  ⚠ \(entry.note)") }
    }

case "subscriptions":
    // 只查 TokenTracker 账号库中的账号（自有登录与 API Key）；输出不含令牌、邮箱或原始账号 ID。
    // --debug：只打印主机、路径、状态码、顶层键名与错误码字段，不打印凭据或数据值。
    let debug = args.contains("--debug")
    let service = SubscriptionService(transport: { request in
        let response = SubscriptionHTTP.live(request)
        if debug {
            var codes: [String] = []
            for key in ["code", "msg", "message", "error", "base_resp"] {
                if let value = response.json[key] { codes.append("\(key)=\(value)") }
            }
            let line = "  [debug] \(request.method) \(request.url.host ?? "")\(request.url.path) → \(response.status)"
                + " keys=\(response.json.keys.sorted()) \(codes.joined(separator: " "))\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
        return response
    }, cachePath: nil)
    if args.contains("--import-keys") {
        let count = try service.accountStore.importAPIKeys()
        print("已导入 \(count) 个 API Key")
    }
    service.discover()
    if !args.contains("--list-only") { service.refresh(force: true) }
    for card in service.cards() {
        let account = card.account
        let windows = card.snapshot.windows.map { w in
            let span = w.duration.map { seconds in
                seconds % 86_400 == 0 ? "\(seconds / 86_400)d" : "\(max(1, seconds / 3600))h"
            }
            let label: String
            if let name = w.name, let span { label = "\(name)(\(span))" }
            else { label = w.name ?? span ?? w.id }
            return label + "=" + (w.usedPercent.map { String(format: "%.0f%%", $0) } ?? "—")
        }
        let balances = card.snapshot.balances.map { b in
            b.currency + " " + (b.total.map { "\($0)" } ?? "—")
        }
        let detail = (windows + balances).joined(separator: " ")
        let problem = card.snapshot.problem.map { " [\($0.rawValue)\(card.snapshot.httpStatus.map { " \($0)" } ?? "")]" } ?? ""
        let sources = account.sources.map { $0.tool + ":" + $0.location }.joined(separator: ", ")
        print("\(account.provider.displayName.padding(toLength: 18, withPad: " ", startingAt: 0)) "
              + "\(account.isActive ? "*" : " ") \(card.snapshot.status.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0))"
              + "\(problem) \(detail)  ← \(sources)")
    }

default:
    print("""
    tt-swift — TokenTracker 原生 CLI
      tt-swift detect            查看各工具数据源是否被识别
      tt-swift scan [--full]     扫描日志入库（增量，可重复执行）
      tt-swift stats [--range day|week|prevWeek|month|lastMonth|all]
      tt-swift sessions [--range day|week|prevWeek|month|lastMonth|all] [--tool NAME] [--limit 30] [--query TEXT]
      tt-swift transcript --tool NAME --session ID [--thinking] [--system] [--no-tools]
                          [--lang zh|en] [--out FILE]
                                 把单个会话的本地对话记录导出为 Markdown
      tt-swift antigravity-hook [--status|--install|--remove] [--dry-run] [--path PATH]
      tt-swift activity [--range day|week|prevWeek|month|lastMonth|all] [--group agent|tool|skill]
                        [--agent NAME] [--confidence exact|derived|all] [--json]
      tt-swift quotas            终端查看全部配额窗口
      tt-swift subscriptions [--list-only] [--import-keys] [--debug]
                                 查询 TokenTracker 账号库中的官方配额/余额
      tt-swift export-public [--days 365] [--pretty]
                                 生成公开统计载荷到 stdout（不联网）
      tt-swift publish [--dry-run|--force|--recover|--status]
                                 上报公开统计到配置的服务
      tt-swift publish --config handle=<名> endpoint=<https://…> enabled=true
      tt-swift publish --set-token   从 stdin 读 token 写入 0600 文件
    环境变量: TOKENTRACKER_DB / TOKENTRACKER_PRICES / TOKENTRACKER_QUOTAS 等
    """)
}
