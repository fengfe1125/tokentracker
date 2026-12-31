// 私有同步和公开统计是两个协议。字段必须与 Swift 的 CloudSyncSnapshot 白名单一致。
import { AGENT_IDS } from './validate.js';

const HISTORY_DAYS = 730;
const DAY_MS = 86_400_000;

export function hasKeys(object, expected) {
    return object !== null && typeof object === 'object' && !Array.isArray(object)
        && Object.keys(object).length === expected.length
        && expected.every(key => Object.hasOwn(object, key));
}

function validSettings(s) {
    return hasKeys(s, ['unitYi', 'menubarProvider', 'menubarCompact', 'menubarStyle',
        'terminalApp', 'scanInterval', 'priceSyncEnabled', 'updateBeta', 'overviewQuotaPosition', 'language'])
        && [s.unitYi, s.menubarCompact, s.priceSyncEnabled, s.updateBeta].every(v => typeof v === 'boolean')
        && typeof s.menubarProvider === 'string' && /^[a-z0-9][a-z0-9_-]{0,23}$/.test(s.menubarProvider)
        && ['native', 'stacked', 'capsule'].includes(s.menubarStyle)
        && ['auto', 'terminal', 'iterm', 'wezterm', 'ghostty'].includes(s.terminalApp)
        && [30, 60, 300, 600].includes(s.scanInterval)
        && ['right', 'left', 'top', 'bottom', 'hidden'].includes(s.overviewQuotaPosition)
        && ['system', 'zh-Hans', 'en'].includes(s.language);
}

function validDay(day) {
    if (typeof day !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return false;
    const date = new Date(day);
    return Number.isFinite(date.valueOf()) && date.toISOString().slice(0, 10) === day;
}

export function validSnapshot(body, now) {
    if (!hasKeys(body, ['device_id', 'updated_at', 'snapshot'])) return false;
    const s = body.snapshot;
    if (!hasKeys(s, ['schemaVersion', 'deviceID', 'updatedAtMs', 'settings', 'usage'])
        || s.schemaVersion !== 1 || s.deviceID !== body.device_id
        || typeof s.deviceID !== 'string' || !/^[A-Za-z0-9_-]{8,128}$/.test(s.deviceID)
        || !Number.isSafeInteger(s.updatedAtMs) || s.updatedAtMs <= 0 || s.updatedAtMs > now + 300_000
        || !validSettings(s.settings) || !Array.isArray(s.usage)
        || s.usage.length > HISTORY_DAYS * AGENT_IDS.length) return false;
    // Swift 默认只编码到秒。直接比较规范的 UTC 表示，避免 Date.parse 将不存在的日期滚到下个月。
    const timestamp = new Date(s.updatedAtMs).toISOString();
    if (body.updated_at !== timestamp && body.updated_at !== timestamp.slice(0, 19) + 'Z') return false;

    // 日界线按源设备的本地时区计算。UTC 窗口两端各放宽一天，仍只允许 730 个不同日期。
    const earliest = new Date(s.updatedAtMs - HISTORY_DAYS * DAY_MS).toISOString().slice(0, 10);
    const latest = new Date(s.updatedAtMs + DAY_MS).toISOString().slice(0, 10);
    const seen = new Set(), days = new Set();
    let total = 0;
    for (const row of s.usage) {
        if (!hasKeys(row, row?.cost === undefined ? ['day', 'tool', 'tokens'] : ['day', 'tool', 'tokens', 'cost'])) return false;
        if (!AGENT_IDS.includes(row.tool)
            || !Number.isSafeInteger(row.tokens) || row.tokens < 0
            || (row.cost !== undefined && (!Number.isFinite(row.cost) || row.cost < 0 || row.cost > 1e9))) return false;
        if (!days.has(row.day)) {
            if (days.size >= HISTORY_DAYS || !validDay(row.day) || row.day < earliest || row.day > latest) return false;
            days.add(row.day);
        }
        const key = row.day + '|' + row.tool;
        total += row.tokens;
        if (seen.has(key) || !Number.isSafeInteger(total)) return false;
        seen.add(key);
    }
    return true;
}
