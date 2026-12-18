# 订阅配额与余额

实现位于 `swift/Sources/TokenTrackerCore/Subscriptions/`；概览卡片在
`swift/Sources/TokenTrackerApp/Views/SubscriptionCardsView.swift`，账号管理在
`AccountsView.swift`。

## 账号来源

Claude Code 本机额度默认关闭。用户在「账号 → 添加账号」或「设置 → 提醒与集成」开启后，桌面端立即读取，并在每分钟及手动刷新时，只读 Claude Code 的 `~/.claude.json`（自定义目录为 `$CLAUDE_CONFIG_DIR/.claude.json`）。
仅当 `oauthAccount.accountUuid` 与 `cachedUsageUtilization.accountUuid` 一致时显示订阅快照。
超过 15 分钟标记为较早快照，已过重置时间的窗口和超过 24 小时的快照不显示。
不读取 Claude Code 钥匙串或凭据文件，不执行 Claude 命令，不发起登录或续期。
同账号有两份可用额度时优先显示采样时间较新的一份，时间相同保留自有账号快照。本机快照仅在展示时合并，不加入账号库或额度历史。关闭后立即清除本机展示并停止后续读取。TokenTracker 自己登录的账号仍独立查询。

自有账号查询优先使用 `~/.tokentracker/subscription_accounts.json`（0600，原子替换）中的账号，
不复用 Claude Code 的凭据。ad-hoc 签名每次更新都会让钥匙串重新弹窗授权，
因此与发布 Token 一样使用仅本人可读的文件。

| 方式 | 供应商 |
| --- | --- |
| 粘贴授权码（PKCE） | Claude、Gemini |
| 设备码 | Codex、Kimi（中国区/国际区）、GitHub Copilot、Grok |
| 浏览器登录后自动轮询 | WorkBuddy、WorkBuddy AI、ZCode（Z.ai/BigModel） |
| API Key（手动添加或一键导入） | DeepSeek、OpenCode Go、MiniMax（中国区/国际区）、Kimi |

- 自己登录得到的是 TokenTracker 独立的会话，由 TokenTracker 在过期前 5 分钟或收到 401 时
  用自己的刷新令牌续期，与 Claude Code、Codex、Magpie 等互不影响。刷新被拒且无可用回退时卡片显示
  “凭据失效”，需在设置中重新登录。ZCode 会话没有刷新令牌，到期后需重新登录。
- **Codex 查询回退**：已添加的 Codex 账号续期被拒、凭据失效或查不到配额时，只读
  `$CODEX_HOME/auth.json`（默认 `~/.codex/auth.json`）。仅当本机访问令牌自身的工作区和成员 ID 均匹配时，
  用不同的本机访问令牌向原配额接口重试一次。不会自动添加账号、续期本机令牌或保存本机凭据。
  成功时按常规缓存配额，失败时保留原错误和可用的历史快照。限流或服务端指定等待时间时遵守等待要求。
- **Antigravity 例外（只读自动读取本机登录态）**：自动以只读方式读取 macOS 钥匙串（`service=gemini`、
  `account=antigravity`，Antigravity 2.0 桌面 App / CLI）及 Antigravity IDE 的只读 SQLite 状态库
  （`~/Library/Application Support/Antigravity*/User/globalStorage/state.vscdb`）。凭据只留在内存，
  不写入账号库，也不修改或回写原工具的钥匙串与文件；当本机短期 `access_token` 过期且存在 Google
  非轮换 `refresh_token` 时，TokenTracker 仅在内存中向 `oauth2.googleapis.com` 换取短期访问令牌
  并复用至临近过期，不影响 Antigravity 自身会话。
- 一键导入只复制一次本机配置中可直接查询的 API Key（OpenCode、Pi、Magpie、DSH、Hermes、
  Gemini CLI、环境变量），不导入 OAuth 登录态，不导入配给第三方中转的 Key；之后不再读取原文件。
- 同一账号（账号 ID 相同或凭据相同）重复登录/添加时只保留一条记录。多把 Key 分别展示，不叠加。
- 菜单栏圆环（Claude/Codex/Antigravity/Kimi/OpenCode Go）使用设置页指定的账号；未指定且该供应商只有一个
  账号时使用它；无法确定时不显示数据，不使用本地 Token 估算。

## 查询

- CLI `tt quotas` 与 App 状态栏同源：官方窗口来自 TokenTracker 账号库的订阅快照（`SubscriptionQuotaBridge`，按窗口时长对应 5 小时 / 7 天 / 月度），共用 `subscription_cache.json` 的缓存与退避；某供应商没有唯一的当前账号时降级为本地估算。旧版直接读取、刷新并回写 Claude Code 钥匙串、`~/.claude/.credentials.json`、`~/.codex/auth.json`、`~/.kimi-code` 凭据的抓取链已移除；旧版留下的 `~/.tokentracker/claude_cred_backup.json` 不再读写，可自行删除。
- 每家只把凭据发往登记的 https 域名（登录与查询分别登记），不跟随重定向，无 Cookie 与 URL 缓存。
- 成功缓存 5 分钟；网络错误 1 分钟后重试；遵守 Retry-After（含强制刷新）；单请求 15 秒；
  最多 4 个并发。
- 失败时展示 24 小时内的上一份官方结果并标注过期（`~/.tokentracker/subscription_cache.json`
  只存快照，不含凭据、邮箱、原始账号 ID 或路径）。
- Antigravity、Copilot、Gemini、MiniMax、Grok、WorkBuddy、ZCode 依赖非公开接口，卡片标注“非公开接口”。

## 诊断

```bash
swift run --package-path swift tt-swift subscriptions [--import-keys] [--list-only] [--debug]
```

输出供应商、状态、错误类别和来源；`--debug` 额外打印主机、状态码和响应顶层键名，
不打印凭据或数据值。会访问官方接口，只读取额度与余额。
