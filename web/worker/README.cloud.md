# TokenTracker 私有账号服务

私有同步使用 `src/cloud.js`、`wrangler.cloud.jsonc`、`cloud-schema.sql` 和独立的 D1 绑定 `CLOUD_DB`。
`setup.sh`、`npm run deploy`、`npm run schema` 和默认的 `wrangler.jsonc` 仍指向公开统计，切勿用它们安装账号服务。

## 本地验证

从仓库根目录运行以下测试。Node.js 22.13 或更高版本自带 `node:sqlite`，测试使用内存数据库和模拟邮件。

```sh
node --test tests/test_cloud_worker.mjs
node tests/test_web.js
```

需要与 Swift 客户端联调时，在独立的终端执行以下命令。它们生成临时密钥并让本地 Wrangler 使用隔离的 D1。保留 `--local` 和回环地址，不启用远程绑定。

```sh
cd web/worker
umask 077
state_dir="$(mktemp -d)"
printf 'CLOUD_AUTH_SECRET=%s\nCLOUD_ALLOWED_EMAILS=@example.test\n' \
  "$(openssl rand -hex 32)" > "$state_dir/.env"
npx wrangler@4.177.0 d1 execute CLOUD_DB --local --config wrangler.cloud.jsonc \
  --persist-to "$state_dir/d1" --file cloud-schema.sql
npx wrangler@4.177.0 dev --config wrangler.cloud.jsonc \
  --ip 127.0.0.1 --port 8799 --persist-to "$state_dir/d1" \
  --env-file "$state_dir/.env" --var CLOUD_ORIGIN:http://127.0.0.1:8799 \
  --var EMAIL_FROM:auth@example.test --log-level warn
```

在另一个终端从仓库根目录检查服务并运行联调。测试会等待同一邮箱的 60 秒冷却期。

```sh
curl --fail http://127.0.0.1:8799/healthz
TT_LIVE_CLOUD_WORKER=1 swift test --package-path swift --filter LiveCloudWorkerTests
```

调试版 App 可将 `TOKENTRACKER_CLOUDFLARE_URL` 设为 `http://127.0.0.1:8799`。仅使用虚构的 `@example.test` 地址。
本地邮件保存在 `web/worker/.wrangler/tmp/email/miniflare-*/email-text/*.txt`。第二行是四位数字，第三行的 `Request` 对应本次 `challenge_id`，供测试区分并发请求。生产邮件省略该行。
停止 Wrangler 后清理本次生成的临时目录和本地模拟邮件，保留其他 Worker 的数据。

## 接口与数据

| 请求 | 行为 |
| --- | --- |
| `GET /healthz` | 返回服务名和快照版本。仅表明入口可达，无法证明 D1、密钥或投递可用。 |
| `POST /v1/auth/code` | 接收 `email`，返回 HTTP 202 和随机的 `challenge_id`。名单外地址也收到相同格式的响应，但不会发信。 |
| `POST /v1/auth/verify` | 接收 `email`、`challenge_id` 和字符串 `code`。验证成功后创建或恢复账号，返回 `access_token`、`refresh_token`、`expires_in` 和 `user`。 |
| `POST /v1/auth/refresh` | 接收 `refresh_token`。成功后轮换两个令牌，旧令牌同时失效。 |
| `POST /v1/auth/logout` | 使用 Bearer 令牌撤销当前会话，保留其他设备和已有快照。 |
| `PUT /v1/sync` | 只接受当前用户的 `device_id`、`updated_at` 与 `snapshot`。每个账号最多 16 台设备，每次上传最多 768 KiB。 |
| `GET /v1/sync` | 返回当前账号的设备快照和 `ETag`，按服务端写入时间降序排列。 |

请求体采用 JSON。同步请求和登出使用 `Authorization: Bearer <access_token>`。用户身份只从服务端会话取得。
快照仅包含白名单设置和按自然日、工具汇总的 Token 与可选成本。未计价时省略成本。详见 [同步说明](../../docs/cloud-account-sync.md) 和 [服务端校验器](src/cloud-validate.js)。

### 跨设备写入

1. 同步前先读取快照。响应头 `ETag` 等于账号最近一次写入的 `updated_at`，保留双引号，格式为 `"2026-12-31T16:45:36.123Z"`。没有快照时为 `"empty"`。
2. 读取响应中第一条记录的 `updated_at`，加上双引号后作为写请求的 `If-Match`。列表为空时使用 `"empty"`。CDN 压缩可能把响应头改成弱 ETag（`W/` 前缀），直接回传这种值会被拒绝。服务端在同一条 SQL 内核对整个账号的版本和当前会话，成功写入后新时间至少比上个版本晚 1 毫秒。若其他设备已更新，返回 HTTP 412 和 `version_changed`，客户端应重新读取、合并并重试。旧客户端省略此头时仍可写入。
3. 上传的 `updated_at` 必须对应 `snapshot.updatedAtMs` 的 UTC 时间，允许省略毫秒。版本条件满足时，同设备同一时间戳重复上传相同内容返回 200，服务端保持原写入时间。JSON 对象字段顺序不影响判断。同时间戳内容冲突、时间倒退或新增设备超限返回 409 和 `sync_conflict`。

每份快照最多包含 730 个不同自然日，每个工具每天只能出现一次。以 `snapshot.updatedAtMs` 对应的 UTC 日期为基准，含当天向前取 730 天，并在首尾各容许一天时区偏差，最早为基准日减 730 天，最晚为基准日加 1 天。日期检查只影响新上传，服务端不会据此清理已有快照。

### 验证码、会话和保留期限

- 验证码为 4 位数字，有效期 10 分钟，限尝试 5 次。成功即消费，重发替换旧挑战。同邮箱每 60 秒最多一次，每小时最多 6 次；每个 IP 每 10 分钟最多发起 10 次，降低短码暴力尝试风险。
- 验证码邮件同时提供内联 HTML 和纯文本回退。HTML 使用内联图标、渐变卡片和可降级的轻量呼吸动效，不加载外部图片或追踪资源；不支持 HTML 的客户端仍显示同一组验证码。
- 每个 IP 每 10 分钟最多请求 10 次发码，验证与刷新各 40 次。每个账号每分钟最多读取 120 次、写入 60 次。限流返回 HTTP 429 和以秒为单位的 `Retry-After`。
- 访问令牌最长 1 小时，整个会话最长 30 天。验证前的邮箱、验证码、挑战标识、令牌及限流键在 D1 中只保留带用途区分的 HMAC。已验证账号保存邮箱以关联各设备。
- 每小时清理过期、已消费或已达尝试上限的挑战、到期会话及限流记录。账号和设备快照持续保存。

## 生产配置

1. 为 `tokentracker-cloud` 新建私有 D1。复制配置到已忽略的 `wrangler.cloud.production.jsonc`，替换全零数据库 ID，确认绑定仍为 `CLOUD_DB`。仅向该数据库应用 `cloud-schema.sql`。
2. 设置 `CLOUD_ORIGIN` 为精确的 HTTPS 服务源地址，不含路径或末尾斜杠。将 `EMAIL_FROM` 设为 Cloudflare 已启用邮件服务的域名下的发件地址，并在 `send_email` 的 `EMAIL` 绑定上用 `allowed_sender_addresses` 限定该地址。
3. 用 Workers Secrets 设置 `CLOUD_AUTH_SECRET` 和 `CLOUD_ALLOWED_EMAILS`。前者使用至少 32 个随机字节生成的密钥，轮换会使旧令牌和验证码失效。后者填入逗号分隔的完整已验证收件地址，禁止通配。只有本地回环配置可使用测试域简写。移出名单后，旧会话不能再刷新或同步。
4. 使用独立配置执行 `npx wrangler@4.177.0 deploy --dry-run --config wrangler.cloud.production.jsonc`，确认入口、绑定、数据库名和发件人。正式部署与数据库操作也必须显式选择该配置。请勿将密钥或收件名单写入 App、仓库、请求 URL 或日志。

Cloudflare 仅配置 Email Routing 的域可向已验证的目的地址发信，仍受平台限流。部署成功不会验证发件域，也无法证明收信成功。可查阅 [投递限制](https://developers.cloudflare.com/email-service/platform/limits/)、[绑定限制](https://developers.cloudflare.com/email-service/configuration/send-bindings/) 与 [结构化邮件接口](https://developers.cloudflare.com/email-service/api/send-emails/workers-api/)。
