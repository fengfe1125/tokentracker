// TokenTracker 私有账号服务。独立 Worker、独立 D1，不读取公开统计的 DB、ADMIN_TOKEN 或缓存。
import { createHmac, randomBytes, randomInt, randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { hasKeys, validSnapshot } from './cloud-validate.js';

const MINUTE = 60_000, HOUR = 60 * MINUTE, DAY = 24 * HOUR;
const AUTH_BYTES = 4096, SYNC_BYTES = 768 * 1024, AUTH_CODE_LENGTH = 4;
const TOKEN = /^[A-Za-z0-9_-]{43}$/;
const token = () => randomBytes(32).toString('base64url');
const NO_STORE = { 'cache-control': 'private, no-store', 'x-content-type-options': 'nosniff' };

function json(body, status = 200, headers = {}) {
    return Response.json(body, { status, headers: { ...NO_STORE, ...headers } });
}

function fail(status, error, message, headers) {
    throw json({ error, message }, status, headers);
}

function invalid() { fail(400, 'invalid_request', '请求格式无效'); }
function unauthorized() { fail(401, 'unauthorized', '登录状态已失效，请重新登录'); }

// 即使请求使用 chunked 传输，也在解析 JSON 之前限制实际读取的字节数。
async function readBody(request, maxBytes = AUTH_BYTES) {
    if (request.headers.get('content-type')?.split(';')[0].trim().toLowerCase() !== 'application/json') {
        fail(415, 'expected_json', '请发送 JSON 请求');
    }
    const tooLarge = () => fail(413, 'payload_too_large', '上传内容过大');
    if (Number(request.headers.get('content-length')) > maxBytes) tooLarge();
    if (!request.body) invalid();
    const reader = request.body.getReader();
    const decoder = new TextDecoder('utf-8', { fatal: true });
    let bytes = 0, raw = '';
    try {
        for (;;) {
            const { value, done } = await reader.read();
            if (done) break;
            bytes += value.byteLength;
            if (bytes > maxBytes) { await reader.cancel(); tooLarge(); }
            raw += decoder.decode(value, { stream: true });
        }
        return JSON.parse(raw + decoder.decode());
    } catch (error) {
        if (error instanceof Response) throw error;
        invalid();
    }
}

function digest(env, purpose, text) {
    return createHmac('sha256', env.CLOUD_AUTH_SECRET).update(purpose + '\0' + text).digest('hex');
}

// 原子计数，桶名不含原始邮箱或 IP。固定窗口从该桶第一次请求开始。
async function rate(env, scope, key, limit, windowMs) {
    const now = Date.now();
    const bucket = digest(env, 'rate:' + scope, key);
    const gate = await env.CLOUD_DB.prepare(
        'INSERT INTO cloud_rate_limits (bucket, expires_at, attempts) VALUES (?1, ?2, 1) ' +
        'ON CONFLICT(bucket) DO UPDATE SET ' +
        'attempts = CASE WHEN expires_at <= ?3 THEN 1 ELSE attempts + 1 END, ' +
        'expires_at = CASE WHEN expires_at <= ?3 THEN ?2 ELSE expires_at END ' +
        'WHERE expires_at <= ?3 OR attempts < ?4'
    ).bind(bucket, now + windowMs, now, limit).run();
    if (gate.meta.changes !== 1) {
        const row = await env.CLOUD_DB.prepare('SELECT expires_at FROM cloud_rate_limits WHERE bucket=?').bind(bucket).first();
        const wait = Math.max(1, Math.ceil(((row?.expires_at ?? now + windowMs) - now) / 1000));
        fail(429, 'rate_limited', '请求过于频繁，请稍后重试', { 'retry-after': String(wait) });
    }
}

function validEmail(email) {
    if (typeof email !== 'string' || email.length > 254) return false;
    const [local, domain, ...extra] = email.split('@');
    return !extra.length && Boolean(domain) && local.length <= 64
        && /^[a-z0-9!#$%&'*+/=?^_{|}~.-]+$/i.test(local)
        && !local.startsWith('.') && !local.endsWith('.') && !local.includes('..')
        && domain.includes('.') && domain.split('.').every(s => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(s));
}

// 生产必须逐项列出已验证的收件人。仅本机代理可以指定保留测试域。
function allowed(env, email) {
    const entries = typeof env.CLOUD_ALLOWED_EMAILS === 'string'
        ? env.CLOUD_ALLOWED_EMAILS.split(',').map(item => item.trim().toLowerCase()) : [];
    const local = new URL(env.CLOUD_ORIGIN).hostname === '127.0.0.1';
    if (local && entries.length === 1 && entries[0] === '@example.test') return email.endsWith('@example.test');
    if (!entries.length || !entries.every(validEmail)) fail(503, 'not_configured', '尚未配置验证码收件人');
    return entries.includes(email);
}

async function requestCode(env, email) {
    if (!env.EMAIL?.send || !validEmail(env.EMAIL_FROM)) {
        fail(503, 'mail_not_configured', '尚未配置验证码邮件服务');
    }
    await rate(env, 'cooldown', email, 1, MINUTE);
    await rate(env, 'codes', email, 6, HOUR);
    const challenge = token();
    // 不查询用户表。名单外、已注册和首次登录收到相同形状的响应。
    if (!allowed(env, email)) return json({ challenge_id: challenge }, 202);
    const code = String(randomInt(0, 10 ** AUTH_CODE_LENGTH)).padStart(AUTH_CODE_LENGTH, '0');
    const key = digest(env, 'challenge', challenge);
    const db = env.CLOUD_DB;
    // 仅保留最新挑战，重复发送后旧码不能再换取会话。
    await db.prepare(
        'INSERT INTO cloud_login_codes (email_hash,challenge_hash,code_hash,expires_at) VALUES (?,?,?,?) ' +
        'ON CONFLICT(email_hash) DO UPDATE SET challenge_hash=excluded.challenge_hash,code_hash=excluded.code_hash,' +
        'expires_at=excluded.expires_at,attempts=0,consumed=0'
    ).bind(digest(env, 'email', email), key, digest(env, 'code', challenge + ':' + code), Date.now() + 10 * MINUTE).run();
    const localReference = new URL(env.CLOUD_ORIGIN).hostname === '127.0.0.1' ? 'Request: ' + challenge + '\n' : '';
    const html = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>TokenTracker 登录验证码</title><style>
      body{margin:0;background:#f4f2ff;color:#202124;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
      .shell{max-width:560px;margin:0 auto;padding:28px 16px}.card{background:#fff;border:1px solid #e7e2ff;border-radius:24px;overflow:hidden;box-shadow:0 12px 36px rgba(73,57,160,.12)}
      .hero{padding:28px 28px 24px;background:linear-gradient(135deg,#6d4aff,#a98cff);color:#fff}.brand{font-size:18px;font-weight:700;letter-spacing:.2px}.mark{display:inline-block;vertical-align:middle;margin-right:8px;width:28px;height:28px}
      .pulse{animation:pulse 1.8s ease-in-out infinite;transform-origin:center}@keyframes pulse{0%,100%{opacity:.55;transform:scale(.94)}50%{opacity:1;transform:scale(1)}}
      .body{padding:28px}.eyebrow{margin:0 0 8px;color:#6d4aff;font-size:12px;font-weight:700;letter-spacing:1.3px;text-transform:uppercase}.title{margin:0 0 10px;font-size:25px;line-height:1.25}.copy{margin:0;color:#61646f;font-size:15px;line-height:1.65}.code{margin:24px 0;padding:18px 12px;border-radius:16px;background:#f4f2ff;color:#4d35c8;text-align:center;font-size:34px;font-weight:750;letter-spacing:9px;font-variant-numeric:tabular-nums}.notice{margin:0;color:#777b87;font-size:13px;line-height:1.6}.footer{padding:0 28px 26px;color:#9a9ca6;font-size:12px;line-height:1.6}
      @media (prefers-reduced-motion:reduce){.pulse{animation:none}}
    </style></head><body><div class="shell"><div class="card"><div class="hero"><div class="brand"><svg class="mark pulse" viewBox="0 0 32 32" role="img" aria-label="TokenTracker"><rect x="1" y="1" width="30" height="30" rx="9" fill="rgba(255,255,255,.18)"/><path d="M9 21V13m7 8V9m7 12v-5" stroke="#fff" stroke-width="3.2" stroke-linecap="round"/></svg>TokenTracker</div><div style="margin-top:18px;font-size:14px;opacity:.88">安全登录 · 跨设备同步</div></div><div class="body"><p class="eyebrow">Sign in securely</p><h1 class="title">你的登录验证码</h1><p class="copy">把下面的验证码填回 TokenTracker，即可继续登录并同步你的用量摘要。</p><div class="code">${code}</div><p class="notice">验证码 10 分钟内有效，只能使用一次。请勿将验证码转发给任何人。<br>如果这不是你的操作，可以直接忽略本邮件。</p></div><div class="footer">TokenTracker 只同步按天汇总的用量和你选择的偏好，不会上传对话内容或密钥。</div></div></div></body></html>`;
    try {
        await env.EMAIL.send({
            from: env.EMAIL_FROM, to: email, subject: 'TokenTracker 登录验证码',
            text: 'TokenTracker 验证码\n' + code + '\n' + localReference +
                '\n请在 10 分钟内回到 TokenTracker 输入验证码。请勿向任何人透露验证码。\n' +
                '如果你没有发起登录，请忽略此邮件。',
            html,
        });
    } catch {
        await db.prepare('DELETE FROM cloud_login_codes WHERE challenge_hash=?').bind(key).run();
        fail(503, 'mail_failed', '验证码发送失败，请稍后重试');
    }
    return json({ challenge_id: challenge }, 202);
}

async function verify(env, email, body) {
    const reject = () => fail(400, 'invalid_code', '验证码无效或已过期，请检查或重新获取');
    const { challenge_id: challenge, code } = body;
    if (typeof challenge !== 'string' || !TOKEN.test(challenge) ||
        typeof code !== 'string' || !new RegExp('^[0-9]{' + AUTH_CODE_LENGTH + '}$').test(code) || !allowed(env, email)) reject();
    const db = env.CLOUD_DB;
    // 在单条原子更新内检查有效期、计次并消费。并发提交同一验证码时只有一个请求获准。
    const now = Date.now();
    const claim = await db.prepare(
        'UPDATE cloud_login_codes SET attempts=attempts+1, consumed=(code_hash=?) ' +
        'WHERE email_hash=? AND challenge_hash=? AND expires_at>? AND attempts<5 AND consumed=0 RETURNING consumed'
    ).bind(digest(env, 'code', challenge + ':' + code), digest(env, 'email', email),
           digest(env, 'challenge', challenge), now).first();
    if (claim?.consumed !== 1) reject();
    // 首次登录创建账号，已注册账号沿用原 ID，不改变其他设备上的会话。
    const user = await db.prepare(
        'INSERT INTO cloud_users(id,email,verified_at) VALUES (?,?,?) ' +
        'ON CONFLICT(email) DO UPDATE SET verified_at=excluded.verified_at RETURNING id,email'
    ).bind(randomUUID(), email, now).first();
    return issueSession(env, user);
}

async function refresh(env, body) {
    if (!hasKeys(body, ['refresh_token']) || typeof body.refresh_token !== 'string' || !TOKEN.test(body.refresh_token)) unauthorized();
    const old = digest(env, 'refresh', body.refresh_token);
    const user = await env.CLOUD_DB.prepare(
        'SELECT u.id,u.email,s.refresh_expires_at FROM cloud_sessions s JOIN cloud_users u ON u.id=s.user_id ' +
        'WHERE s.refresh_hash=? AND s.refresh_expires_at>?'
    ).bind(old, Date.now()).first();
    if (!user || !allowed(env, user.email)) unauthorized();
    return issueSession(env, user, old);
}

async function issueSession(env, user, oldRefreshHash = null) {
    const now = Date.now(), access = token(), refresh = token();
    const accessHash = digest(env, 'access', access), refreshHash = digest(env, 'refresh', refresh);
    const expires = Math.min(now + HOUR, user.refresh_expires_at ?? Infinity);
    if (oldRefreshHash) {
        // 同一旧令牌的并发刷新只能有一次成功。轮换不延长 30 天的绝对有效期。
        const changed = await env.CLOUD_DB.prepare(
            'UPDATE cloud_sessions SET access_hash=?, refresh_hash=?, access_expires_at=? ' +
            'WHERE refresh_hash=? AND user_id=? AND refresh_expires_at>?'
        ).bind(accessHash, refreshHash, expires, oldRefreshHash, user.id, now).run();
        if (changed.meta.changes !== 1) unauthorized();
    } else {
        await env.CLOUD_DB.prepare(
            'INSERT INTO cloud_sessions(access_hash,refresh_hash,user_id,access_expires_at,refresh_expires_at) VALUES (?,?,?,?,?)'
        ).bind(accessHash, refreshHash, user.id, expires, now + 30 * DAY).run();
    }
    return json({ access_token: access, refresh_token: refresh, expires_in: Math.ceil((expires - now) / 1000),
                  user: { id: user.id, email: user.email } });
}

function bearerHash(env, request) {
    const token = /^Bearer ([A-Za-z0-9_-]{43})$/i.exec(request.headers.get('authorization') || '')?.[1];
    if (!token) unauthorized();
    return digest(env, 'access', token);
}

// 缺少 If-Match 时兼容旧客户端。0 仅表示此账号尚无快照。
function expectedVersion(request) {
    const tag = request.headers.get('if-match');
    if (tag === null) return null;
    if (tag === '"empty"') return 0;
    if (!/^"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z"$/.test(tag)) invalid();
    const value = tag.slice(1, -1);
    const ms = Date.parse(value);
    if (!Number.isFinite(ms) || ms <= 0 || new Date(ms).toISOString() !== value) invalid();
    return ms;
}

async function readSnapshots(db, user, hash) {
    // 利用左连接区分首次同步和已失效会话。限流期间若有登出或刷新，旧会话也无法读取。
    // 每条记录由 D1 转成 JSON，避免在 Worker 内二次解析、序列化整份多设备历史。
    const { results } = await db.prepare(
        `SELECT d.updated_at, CASE WHEN d.device_id IS NOT NULL THEN
                json_object('device_id',d.device_id,
                    'updated_at',strftime('%Y-%m-%dT%H:%M:%fZ',d.updated_at/1000.0,'unixepoch'),
                    'snapshot',json(d.snapshot)) END AS record
         FROM cloud_sessions s LEFT JOIN cloud_sync_snapshots d ON d.user_id=s.user_id
         WHERE s.user_id=? AND s.access_hash=? AND s.access_expires_at>?
         ORDER BY d.updated_at DESC,d.device_id`
    ).bind(user, hash, Date.now()).all();
    if (!results.length) unauthorized();
    const latest = results[0].updated_at;
    const etag = latest === null ? '"empty"' : '"' + new Date(latest).toISOString() + '"';
    const records = latest === null ? '' : results.map(row => row.record).join(',');
    return new Response('[' + records + ']', { headers: { ...NO_STORE, 'content-type': 'application/json', etag } });
}

async function writeSnapshot(request, db, user, hash) {
    const expected = expectedVersion(request);
    const body = await readBody(request, SYNC_BYTES);
    const now = Date.now();
    if (!validSnapshot(body, now)) fail(400, 'invalid_snapshot', '同步摘要无效，请检查版本、系统时间与字段');
    const { device_id: device, snapshot } = body;
    const payload = JSON.stringify(snapshot);
    // D1 batch 在同一事务内读取冲突判定所需的状态并写入。仅时间戳相同时才取回旧 JSON。
    const before = db.prepare(
        `SELECT EXISTS(SELECT 1 FROM cloud_sessions
                       WHERE user_id=?1 AND access_hash=?2 AND access_expires_at>?3) AS active,
                COALESCE(MAX(updated_at),0) AS latest,
                MAX(CASE WHEN device_id=?4 AND client_at=?5 THEN snapshot END) AS previous
         FROM cloud_sync_snapshots WHERE user_id=?1`
    ).bind(user, hash, now, device, snapshot.updatedAtMs);
    // 版本比较、会话检查、设备上限、同设备单调写入和全账号授时全部由一条 SQL 保证。
    const write = db.prepare(
        `INSERT INTO cloud_sync_snapshots(user_id,device_id,client_at,updated_at,snapshot)
         SELECT ?1,?2,?3,MAX(?4,COALESCE(MAX(updated_at),0)+1),?5
         FROM cloud_sync_snapshots WHERE user_id=?1
         HAVING (?7 IS NULL OR COALESCE(MAX(updated_at),0)=?7)
            AND EXISTS(SELECT 1 FROM cloud_sessions
                       WHERE user_id=?1 AND access_hash=?6 AND access_expires_at>?4)
            AND (COUNT(*)<16 OR MAX(device_id=?2))
         ON CONFLICT(user_id,device_id) DO UPDATE SET client_at=excluded.client_at,
            updated_at=excluded.updated_at,snapshot=excluded.snapshot
         WHERE excluded.client_at > cloud_sync_snapshots.client_at`
    ).bind(user, device, snapshot.updatedAtMs, now, payload, hash, expected);
    const [state, result] = await db.batch([before, write]);
    if (result.meta.changes !== 1) {
        const { active, latest, previous } = state.results[0];
        if (!active) unauthorized();
        if (expected !== null && expected !== latest) fail(412, 'version_changed', '云端数据已更新，请重新读取后再同步');
        if (!previous || (previous !== payload && !isDeepStrictEqual(JSON.parse(previous), JSON.parse(payload)))) {
            fail(409, 'sync_conflict', '快照时间或内容冲突，或已达到 16 台设备上限');
        }
    }
    return json({ ok: true });
}

async function sync(request, env) {
    const db = env.CLOUD_DB;
    const hash = bearerHash(env, request);
    const session = await db.prepare(
        'SELECT s.user_id,u.email FROM cloud_sessions s JOIN cloud_users u ON u.id=s.user_id ' +
        'WHERE s.access_hash=? AND s.access_expires_at>?'
    ).bind(hash, Date.now()).first();
    if (!session || !allowed(env, session.email)) unauthorized();
    const user = session.user_id;
    if (request.method === 'GET') {
        await rate(env, 'read', user, 120, MINUTE);
        return readSnapshots(db, user, hash);
    }
    await rate(env, 'write', user, 60, MINUTE);
    return writeSnapshot(request, db, user, hash);
}

async function route(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/healthz' && request.method === 'GET') {
        return json({ ok: true, service: 'tokentracker-cloud', snapshot_version: 1 });
    }
    if (!env.CLOUD_DB || !env.CLOUD_ORIGIN || typeof env.CLOUD_AUTH_SECRET !== 'string'
        || env.CLOUD_AUTH_SECRET.length < 32) fail(503, 'not_configured', '尚未配置私有同步服务');
    if (url.origin !== env.CLOUD_ORIGIN || (url.protocol !== 'https:' && url.hostname !== '127.0.0.1')) {
        fail(403, 'invalid_origin', '请使用配置的安全服务地址');
    }
    const path = url.pathname;
    if (path === '/v1/sync') {
        if (!['PUT', 'GET'].includes(request.method)) fail(405, 'method_not_allowed', '请求方式错误');
        return sync(request, env);
    }
    if (!['/v1/auth/code', '/v1/auth/verify', '/v1/auth/refresh', '/v1/auth/logout'].includes(path)) {
        fail(404, 'not_found', '接口不存在');
    }
    if (request.method !== 'POST') fail(405, 'method_not_allowed', '请求方式错误');
    if (path === '/v1/auth/logout') {
        await env.CLOUD_DB.prepare('DELETE FROM cloud_sessions WHERE access_hash=?')
            .bind(bearerHash(env, request)).run();
        return json({ ok: true });
    }
    const ip = request.headers.get('cf-connecting-ip') || 'unknown';
    const send = path === '/v1/auth/code';
    await rate(env, 'ip:' + path, ip, send ? 10 : 40, 10 * MINUTE);
    const body = await readBody(request);
    if (path === '/v1/auth/refresh') return refresh(env, body);
    if (!hasKeys(body, send ? ['email'] : ['email', 'challenge_id', 'code']) || typeof body.email !== 'string') invalid();
    const email = body.email.trim().toLowerCase();
    if (!validEmail(email)) fail(400, 'invalid_email', '请输入有效的邮箱地址');
    return send ? requestCode(env, email) : verify(env, email, body);
}

export default {
    async fetch(request, env) {
        try {
            return await route(request, env);
        } catch (error) {
            // 不回显或记录外部错误，尤其是 D1 与邮件服务返回的绑定参数、令牌和邮箱。
            if (error instanceof Response) return error;
            return json({ error: 'service_unavailable', message: '账号服务暂不可用，请稍后重试' }, 503);
        }
    },
    async scheduled(_event, env) {
        const db = env.CLOUD_DB;
        const now = Date.now();
        await db.batch([
            db.prepare('DELETE FROM cloud_login_codes WHERE expires_at<=? OR consumed=1 OR attempts>=5').bind(now),
            db.prepare('DELETE FROM cloud_sessions WHERE refresh_expires_at<=?').bind(now),
            db.prepare('DELETE FROM cloud_rate_limits WHERE expires_at<=?').bind(now),
        ]);
    },
};
