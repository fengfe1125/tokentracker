// node --test tests/test_cloud_worker.mjs (Node 22.13+). Only synthetic data, no external calls.
// The Worker, crypto, SQL and Request/Response objects are real. Adapt the small D1 surface
// to an isolated in-memory SQLite database, and collect outbound mail in memory.
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import worker from '../web/worker/src/cloud.js';
import { validSnapshot } from '../web/worker/src/cloud-validate.js';

const schema = readFileSync(new URL('../web/worker/cloud-schema.sql', import.meta.url), 'utf8');
const ORIGIN = 'https://cloud.example.test';
const issue = '/v1/auth/code', verify = '/v1/auth/verify';
const refresh = '/v1/auth/refresh', logout = '/v1/auth/logout', sync = '/v1/sync';

function fixture(t) {
    const db = new DatabaseSync(':memory:');
    db.exec(schema);
    t.after(() => db.close());
    const d1 = {
        prepare(sql) {
            const stmt = db.prepare(sql);
            let args = [];
            return {
                bind(...params) {
                    args = sql.includes('?1')
                        ? [Object.fromEntries(params.map((x, i) => ['?' + (i + 1), x]))]
                        : params;
                    return this;
                },
                run() { return /^\s*SELECT/i.test(sql) ? this.all() : { meta: stmt.run(...args) }; },
                first() { return stmt.get(...args); },
                all() { return { results: stmt.all(...args) }; },
            };
        },
        batch(queries) {
            db.exec('BEGIN');
            try {
                const changes = queries.map(q => q.run());
                db.exec('COMMIT');
                return changes;
            } catch (err) {
                db.exec('ROLLBACK');
                throw err;
            }
        },
    };
    const mail = [];
    const env = {
        CLOUD_ORIGIN: ORIGIN, CLOUD_DB: d1, CLOUD_AUTH_SECRET: randomBytes(48).toString('hex'),
        CLOUD_ALLOWED_EMAILS: 'Alpha@example.test,beta@example.test,unknown@example.test',
        EMAIL_FROM: 'auth@example.test', EMAIL: { send: async message => { mail.push(message); } },
    };
    function send(path, { method = 'POST', body, access, headers = {}, origin = ORIGIN } = {}) {
        if (access) headers.authorization = 'Bearer ' + access;
        if (body !== undefined) headers['content-type'] ??= 'application/json';
        const request = new Request(origin + path, {
            method, headers, body: body === undefined ? undefined : JSON.stringify(body),
        });
        return worker.fetch(request, env);
    }
    async function call(path, opts, status = 200) {
        const res = await send(path, opts);
        assert.equal(res.status, status, path);
        assert.match(res.headers.get('cache-control'), /no-store/);
        assert.equal(res.headers.get('access-control-allow-origin'), null);
        return res.json();
    }
    function deliver(email, challenge_id) {
        const message = mail.at(-1);
        assert.ok(message.to === email.toLowerCase());
        const code = message.text.split('\n')[1];
        assert.ok(/^[0-9]{4}$/.test(code));
        assert.ok(!message.text.includes(challenge_id), 'Production email includes only the code');
        assert.match(message.html, /TokenTracker/);
        assert.match(message.html, /@keyframes pulse/);
        assert.match(message.html, new RegExp('>' + code + '<'));
        return { email, challenge_id, code };
    }
    async function requestCode(email) {
        const result = await call(issue, { body: { email } }, 202);
        assert.deepEqual(Object.keys(result), ['challenge_id']);
        assert.ok(/^[a-zA-Z0-9_-]{43}$/.test(result.challenge_id));
        return deliver(email, result.challenge_id);
    }
    async function login(email) {
        const body = await requestCode(email);
        return call(verify, {body});
    }
    // Simulate a later request without changing production limits or waiting for wall time.
    function endCooldown() {
        db.prepare('UPDATE cloud_rate_limits SET expires_at=1 WHERE expires_at<=?').run(Date.now() + 60_000);
    }
    return { db, env, mail, send, call, requestCode, login, endCooldown };
}

const alpha = 'alpha@example.test', beta = 'beta@example.test';

function packet(deviceID = 'device-01', tokens = 40, updatedAtMs = Date.now()) {
    const settings = {
        unitYi: false, menubarProvider: 'codex', menubarCompact: false, menubarStyle: 'native',
        terminalApp: 'auto', scanInterval: 60, priceSyncEnabled: true, updateBeta: false,
        overviewQuotaPosition: 'right', language: 'system',
    };
    const day = new Date(updatedAtMs).toISOString().slice(0, 10);
    const usage = [{ day, tool: 'codex', tokens }, { day, tool: 'kimi', tokens: 3, cost: 0 }];
    return {
        device_id: deviceID, updated_at: new Date(updatedAtMs).toISOString(),
        snapshot: { schemaVersion: 1, deviceID, updatedAtMs, settings, usage },
    };
}

test('configured origin, allowed recipients, body size, non-echoed errors and disabled mail delivery', async t => {
    const { env, call, db, mail } = fixture(t);
    const body = { email:alpha };
    await call(issue, {body, origin:'https://other.example.test'}, 403);
    await call(issue, {body:{email:'bad\nname@example.test'}}, 400);
    await call(issue, {body:{...body, password:'unexpected'}}, 400);
    await call(issue, {body, headers:{'content-type':'text/plain'}}, 415);
    await call(issue, {body:'x'.repeat(5000)}, 413);
    await call(sync, {method:'GET'}, 401);
    await call(sync, {method:'OPTIONS'}, 405);
    await call('/v1/stats/private', {method:'GET'}, 404);
    await call('/v1/auth/login', {body}, 404);
    const ignored = await call(issue, {body:{email:'unapproved@example.test'}}, 202);
    assert.deepEqual(Object.keys(ignored), ['challenge_id']);
    assert.ok(/^[a-zA-Z0-9_-]{43}$/.test(ignored.challenge_id));
    assert.equal(mail.length, 0);
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM cloud_login_codes').get().n, 0);
    env.EMAIL.send = async () => { throw new Error('never expose internal data'); };
    const failed = await call(issue, {body}, 503);
    assert.equal(failed.error, 'mail_failed');
    assert.equal(JSON.stringify(failed).includes('internal'), false);
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM cloud_login_codes').get().n, 0);
    env.CLOUD_ALLOWED_EMAILS = '@example.test';
    assert.equal((await call(issue, {body:{email:beta}}, 503)).error, 'not_configured');
    delete env.EMAIL;
    assert.equal((await call(issue, {body}, 503)).error, 'mail_not_configured');
    delete env.CLOUD_AUTH_SECRET;
    await call(issue, {body}, 503);
});

test('a production origin cannot enable local mail, impersonate a host or bypass recipient restrictions', async t => {
    const { env, call, mail } = fixture(t);
    const body = { email: alpha };
    const origin = 'http://127.0.0.1:8799';
    env.CLOUD_ALLOWED_EMAILS = '@example.test';
    await call(issue, { body, origin }, 403);
    await call(issue, { body, headers: { host: '127.0.0.1:8799' } }, 503);
    assert.equal(mail.length, 0);
    env.CLOUD_ORIGIN = origin;
    await call(issue, { body: { email: 'not-allowed@sub.example.test' }, origin }, 202);
    assert.equal(mail.length, 0);
    const result = await call(issue, { body: { email: beta }, origin }, 202);
    assert.equal(mail.length, 1);
    assert.equal(mail[0].from, env.EMAIL_FROM);
    assert.equal(mail[0].to, beta);
    assert.ok(mail[0].text.split('\n').includes('Request: ' + result.challenge_id));
});

test('removal from the recipient list blocks active sessions and pending challenges, while logout remains possible', async t => {
    const { env, call, login, requestCode } = fixture(t);
    const session = await login(alpha);
    const body = await requestCode(beta);
    env.CLOUD_ALLOWED_EMAILS = 'unknown@example.test';
    const access = session.access_token;
    await call(verify, { body }, 400);
    await call(sync, { method: 'GET', access }, 401);
    await call(sync, { method: 'PUT', access, body: packet() }, 401);
    await call(refresh, { body: { refresh_token: session.refresh_token } }, 401);
    await call(logout, { access });
});

test('a challenge is email-bound, never saved in plaintext and consumed exactly once under contention', async t => {
    const { db, requestCode, call, send } = fixture(t);
    const body = await requestCode('Alpha@example.test');
    const stored = db.prepare('SELECT * FROM cloud_login_codes').get();
    for (const key of ['email_hash', 'challenge_hash', 'code_hash']) assert.match(stored[key], /^[0-9a-f]{64}$/);
    assert.ok(!JSON.stringify(stored).includes(body.challenge_id));
    assert.ok(!JSON.stringify(stored).includes('@example.test'));
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM cloud_users').get().n, 0);
    assert.equal((await call(verify, {body:{...body,email:beta}}, 400)).error, 'invalid_code');
    const results = await Promise.all([1,2,3].map(() => send(verify, {body})));
    assert.deepEqual(results.map(r => r.status).sort(), [200,400,400]);
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM cloud_sessions').get().n, 1);
    const session = await results.find(r=>r.status===200).json();
    assert.equal(session.user.email, alpha);
    assert.equal((await call(verify, {body}, 400)).error, 'invalid_code');
});

test('atomic five-attempt budget and expired codes never yield a session', async t => {
    const { db, requestCode, call, send } = fixture(t);
    const body = await requestCode(alpha);
    const wrong = {...body, code:body.code === '0000' ? '1234' : '0000'};
    const denied = await Promise.all(Array.from({length:8}, () => send(verify, {body:wrong})));
    assert.ok(denied.every(r=>r.status===400));
    assert.equal(db.prepare('SELECT attempts FROM cloud_login_codes').get().attempts, 5);
    await call(verify, {body}, 400);
    const expired = await requestCode(beta);
    db.exec('UPDATE cloud_login_codes SET expires_at=1');
    assert.equal((await call(verify, {body:expired}, 400)).error, 'invalid_code');
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM cloud_users').get().n, 0);
});

test('request and resend limits are atomic, and delivery of a new code invalidates the previous one', async t => {
    const { env, mail, db, send, call, requestCode, endCooldown } = fixture(t);
    const requests = await Promise.all([1,2,3].map(() => send(issue,{body:{email:alpha}})));
    assert.deepEqual(requests.map(r=>r.status).sort(), [202,429,429]);
    assert.equal(mail.length, 1);
    const retry = Number(requests.find(r=>r.status===429).headers.get('retry-after'));
    assert.ok(retry > 0 && retry <= 60);
    const previous = await requests.find(r=>r.status===202).json();
    const old = {email:alpha, ...previous, code:mail[0].text.split('\n')[1]};
    endCooldown();
    const fresh = await requestCode(alpha);
    await call(verify, {body:old}, 400);
    assert.equal(db.prepare('SELECT attempts FROM cloud_login_codes').get().attempts, 0);
    await call(verify, {body:fresh});
    for (let i=0; i<4; ++i) { endCooldown(); await requestCode(alpha); }
    endCooldown();
    await call(issue, {body:{email:alpha}}, 429);
    assert.equal(mail.length, 6);
    delete env.CLOUD_ALLOWED_EMAILS;
    await call(issue, {body:{email:beta}}, 503);
});

test('per-IP limits block concurrent bursts across unknown emails, without exposing recipients or raw IPs', async t => {
    const { send, db, mail } = fixture(t);
    const ip = '192.0.2.9';
    const results = await Promise.all(Array.from({length:13}, (_,i) =>
        send(issue, {body:{email:'other'+i+'@example.test'}, headers:{'CF-Connecting-IP':ip}})));
    assert.equal(results.filter(r=>r.status===429).length, 3);
    assert.equal(results.filter(r=>r.status===202).length, 10);
    assert.equal(mail.length, 0);
    const rates = JSON.stringify(db.prepare('SELECT * FROM cloud_rate_limits').all());
    assert.ok(!rates.includes(ip) && !rates.includes('@example.test'));
});

test('account scoping, two-device upsert, stale writes, refresh races and per-session sign-out', async t => {
    const { login, call, send, db, endCooldown } = fixture(t);
    const a = await login(alpha);
    endCooldown();
    const b = await login(alpha), c = await login(beta);
    assert.equal(a.user.id, b.user.id);
    assert.notEqual(a.user.id, c.user.id);
    const stored = JSON.stringify(db.prepare('SELECT * FROM cloud_sessions').all());
    assert.ok(!stored.includes(a.access_token) && !stored.includes(a.refresh_token));
    const read = (sess, status) => call(sync, {method:'GET', access:sess.access_token}, status);
    const write = (sess, body, status) => call(sync, {method:'PUT', access:sess.access_token, body}, status);
    const now = Date.now();
    await write(a, packet('device-01', 10, now-10));
    await write(a, packet('device-01', 20, now));
    await write(a, packet('device-01', 5, now-20), 409);
    await write(b, packet('device-02', 30, now));
    const records = await read(a);
    assert.deepEqual(records.map(r=>r.snapshot.usage[0].tokens).sort(), [20,30]);
    for (const record of records) {
        assert.equal(new Date(record.updated_at).toISOString(), record.updated_at);
        assert.equal(record.device_id, record.snapshot.deviceID);
    }
    assert.deepEqual(await read(c), []);
    await write(c, packet('device-01', 90));
    assert.equal((await read(c))[0].snapshot.usage[0].tokens, 90);
    await write(c, { ...packet(), user_id: a.user.id }, 400);
    assert.deepEqual((await read(b)).map(r=>r.snapshot.usage[0].tokens).sort(), [20,30]);
    const refreshBody = { refresh_token: a.refresh_token };
    const responses = await Promise.all([1,2].map(() => send(refresh,{body:refreshBody})));
    assert.deepEqual(responses.map(r=>r.status).sort(), [200,401]);
    const rotated = await responses.find(r=>r.status === 200).json();
    assert.ok(rotated.access_token !== a.access_token && rotated.refresh_token !== a.refresh_token);
    await read(a, 401);
    await read(rotated);
    await call(logout, {access:rotated.access_token});
    await read(rotated, 401);
    await call(refresh, {body:{refresh_token:rotated.refresh_token}}, 401);
    assert.equal((await read(b)).length, 2);
    for (let i=3; i<=16; ++i) await write(b, packet('device-' + i));
    await write(b, packet('device-17'), 409);
    await write(b, packet('device-01', 42, now+1));
    assert.equal((await read(b)).length, 16);
});

test('token expiry and scheduled cleanup preserve account, active sessions and snapshots', async t => {
    const { env, db, login, requestCode, call, endCooldown } = fixture(t);
    const session = await login(alpha);
    await call(sync, {method:'PUT', body:packet(), access:session.access_token});
    db.exec('UPDATE cloud_sessions SET access_expires_at=1');
    await call(sync, {method:'GET', access:session.access_token}, 401);
    const rotated = await call(refresh, {body:{refresh_token:session.refresh_token}});
    db.exec('UPDATE cloud_sessions SET refresh_expires_at=1,access_expires_at=1');
    await call(refresh, {body:{refresh_token:rotated.refresh_token}}, 401);
    endCooldown();
    const next = await login(alpha);
    await requestCode(beta);
    db.exec('UPDATE cloud_login_codes SET expires_at=1; UPDATE cloud_rate_limits SET expires_at=1');
    await worker.scheduled({}, env);
    for (const table of ['cloud_login_codes', 'cloud_rate_limits']) {
        assert.equal(db.prepare('SELECT COUNT(*) AS n FROM ' + table).get().n, 0);
    }
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM cloud_sessions').get().n, 1);
    const rows = await call(sync,{method:'GET',access:next.access_token});
    assert.equal(rows.length, 1);
});

test('per-account If-Match serializes competing writes and versions strictly increase at the same millisecond', async t => {
    const { login, send, call } = fixture(t);
    const a = await login(alpha), b = await login(beta);
    const now = Date.now();
    t.mock.method(Date, 'now', () => now);
    const get = access => send(sync, { method: 'GET', access });
    const put = (access, tag, body) => send(sync, { method: 'PUT', access, headers: { 'if-match': tag }, body });
    const empty = await get(a.access_token);
    assert.equal(empty.headers.get('etag'), '"empty"');
    assert.deepEqual(await empty.json(), []);
    const compete = async (tag, id) => {
        const results = await Promise.all([1, 2].map(i => put(a.access_token, tag, packet('device-' + id + i))));
        assert.deepEqual(results.map(r => r.status).sort(), [200, 412]);
        assert.equal((await results.find(r => r.status === 412).json()).error, 'version_changed');
    };
    await compete('"empty"', 1);
    const read = await get(a.access_token);
    const first = await read.json();
    assert.equal(first.length, 1);
    const tag = '"' + first[0].updated_at + '"';
    assert.equal(read.headers.get('etag'), tag);
    assert.equal((await put(b.access_token, '"empty"', packet())).status, 200);
    await compete(tag, 2);
    const next = await get(a.access_token);
    const rows = await next.json();
    assert.equal(rows.length, 2);
    assert.equal(Date.parse(rows[0].updated_at), now + 1);
    assert.equal(next.headers.get('etag'), '"' + rows[0].updated_at + '"');
    assert.equal((await put(a.access_token, tag, packet())).status, 412);
    for (const bad of ['empty', '*', 'W/"empty"', '"2026-02-29T00:00:00.000Z"', '"2026-03-01T00:00:00Z"']) {
        assert.equal((await put(a.access_token, bad, packet())).status, 400, bad);
    }
    await call(sync, { method: 'PUT', access: a.access_token, body: packet('device-04') });
    assert.equal((await (await get(a.access_token)).json()).length, 3);
});

test('same timestamp and payload are idempotent across JSON object key order, conflicting writes fail', async t => {
    const { login, call, db } = fixture(t);
    const { access_token: access } = await login(alpha);
    const write = (body, status) => call(sync, { method: 'PUT', access, body }, status);
    const body = packet();
    await write(body);
    const old = db.prepare('SELECT updated_at FROM cloud_sync_snapshots').get().updated_at;
    t.mock.method(Date, 'now', () => old + 100);
    await write(body);
    const reordered = JSON.parse(JSON.stringify(body, (_, value) =>
        value && typeof value === 'object' && !Array.isArray(value)
            ? Object.fromEntries(Object.entries(value).reverse()) : value));
    await write(reordered);
    reordered.snapshot.usage[0].tokens++;
    assert.equal((await write(reordered, 409)).error, 'sync_conflict');
    await write(packet(body.device_id, 40, body.snapshot.updatedAtMs - 1), 409);
    const rows = await call(sync, { method: 'GET', access });
    assert.equal(Date.parse(rows[0].updated_at), old);
    assert.deepEqual(rows[0].snapshot, body.snapshot);
});

test('revocation between initial authorization and the final query blocks both reads and writes', async t => {
    const { env, login, call, db, endCooldown } = fixture(t);
    const { access_token: access } = await login(alpha);
    await call(sync, { method: 'PUT', access, body: packet() });
    const prepare = env.CLOUD_DB.prepare;
    env.CLOUD_DB.prepare = sql => {
        if (sql.includes('cloud_sync_snapshots')) db.exec('DELETE FROM cloud_sessions');
        return prepare(sql);
    };
    await call(sync, { method: 'GET', access }, 401);
    endCooldown();
    const next = await login(alpha);
    await call(sync, { method: 'PUT', access: next.access_token, body: packet('device-02') }, 401);
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM cloud_sync_snapshots').get().n, 1);
});

test('strict snapshot validation rejects private metadata, invalid prices, invalid dates and duplicate rows', () => {
    const now = Date.now();
    assert.equal(validSnapshot(packet(), now), true);
    for (const mutate of [
        x => { x.device_id = 'another-id'; },
        x => { x.snapshot.settings.apiKey = 'secret'; },
        x => { x.snapshot.settings.scanInterval = 0; },
        x => { x.snapshot.settings.menubarStyle = 'invalid'; },
        x => { x.snapshot.sessionID = 'private'; },
        x => { x.snapshot.usage[0] = null; },
        x => { x.snapshot.usage[0].project = 'private'; },
        x => { x.snapshot.usage[0].tool = 'unknown'; },
        x => { x.snapshot.usage[0].day = '2026-02-29'; },
        x => { x.snapshot.usage[0].cost = -1; },
        x => { x.snapshot.usage[0].cost = null; },
        x => { x.snapshot.usage[0].tokens = Number.MAX_SAFE_INTEGER; },
        x => { x.snapshot.usage.push(x.snapshot.usage[0]); },
        x => { x.snapshot.schemaVersion = 2; },
        x => { x.snapshot.updatedAtMs += 5000; },
    ]) {
        const body = packet();
        mutate(body);
        assert.equal(validSnapshot(body, now), false, mutate.toString());
    }
    assert.equal(validSnapshot(packet('device-01', 1, now + 300001), now), false);
});

test('snapshot timestamp matches the exact UTC second or millisecond encoded by the Swift client', () => {
    const now = Date.parse('2026-03-01T05:06:07.123Z');
    const body = packet('device-01', 1, now);
    assert.ok(validSnapshot(body, now));
    assert.ok(validSnapshot({ ...body, updated_at: '2026-03-01T05:06:07Z' }, now));
    for (const updated_at of [
        '2026-02-29T05:06:07Z', '2026-03-01T05:06:07.321Z', '2026-03-01T05:06:08Z',
        '2026-03-01T05:06:07Z extra', '2026-03-01T05:06:07+00:00',
    ]) {
        assert.equal(validSnapshot({ ...body, updated_at }, now), false, updated_at);
    }
});

test('730 distinct days use the snapshot clock, with a one-day tolerance at either UTC boundary', () => {
    const asOf = Date.parse('2024-03-01T00:30:00.123Z');
    const now = Date.parse('2026-03-01T05:06:07.123Z');
    const body = packet('device-01', 1, asOf);
    const row = (offset, tool = 'codex') => ({
        day: new Date(asOf + offset * 86_400_000).toISOString().slice(0,10), tool, tokens: 1,
    });
    for (const offset of [-731, -730, -729, 0, 1, 2]) {
        body.snapshot.usage = [row(offset)];
        assert.equal(validSnapshot(body, now), offset >= -730 && offset <= 1, 'offset ' + offset);
    }
    body.snapshot.usage = Array.from({ length: 730 }, (_, i) => row(-i));
    body.snapshot.usage.push(row(-1, 'kimi'));
    assert.ok(validSnapshot(body, now));
    body.snapshot.usage.push(row(-730));
    assert.equal(validSnapshot(body, now), false);
});
