/* eslint-disable no-console */
/**
 * LifeOS v1.8.1 — 管理员 RBAC 治理离线验收脚本（临时 SQLite + temp 备份目录，不读写真实库、不访问外网）
 *
 * 覆盖：
 *  1. 非管理员调用全部 /api/admin/* 端点（llm overview/probe/routes/gray/runtime/gray/promote/rollback/audit、
 *     family-transactions、family-transactions/preview、overview、members/:id/quota|toggle|rotate-key、
 *     backup/trigger、backups、legacy backup）以及 /api/members 写接口/rotate-key → 一律 403 forbidden；
 *  2. 管理员：overview 形状正确；配额设置生效（getQuotaSummary window_limit / withQuota 429 / 清空回退全局）；
 *     toggle 停用/恢复（停用后旧 Key 401）；不能停用自己（400）；rotate-key（旧 Key 立即失效，旧路径仍可用）；
 *     backup/trigger + backups 列表 + overview.last_backup；未知成员 404；
 *  3. 隐私底线：管理员 family-transactions / preview / overview / backups 看不到成员私有交易（is_shared=0）；
 *  4. 配额治理：allow_byok=false → 成员 PUT /api/ai/settings 返回 403 中文提示，且 models.member_byok=false。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

type Json = Record<string, any>;

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-admin-rbac-'));
const dataDir = join(tmpDir, 'data');
process.env['DB_PATH'] = join(dataDir, 'rbac.db');
delete process.env['LIFEOS_DB_PATH'];
delete process.env['LIFEOS_UPLOADS_DIR'];
process.env['LIFEOS_BACKUP_DIR'] = join(tmpDir, 'backups');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'check-admin-rbac-admin-key-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
process.env['AI_WINDOW_TOKEN_LIMIT'] = '5000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  // 置空串覆盖 server/.env 兜底（dotenv 不覆盖已有变量），确保本脚本环境无任何 LLM 配置
  process.env[k] = '';
}
globalThis.fetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb, getDb } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');

bootstrapAdmin();
const app = await buildApp();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const auth = (key: string) => ({ 'x-api-key': key, 'content-type': 'application/json' });
const ADMIN_HEADERS = auth(ADMIN_KEY);

let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
async function inject(method: string, url: string, headers: Record<string, string>, payload?: unknown) {
  const h: Record<string, string> = { ...headers };
  if (payload === undefined) delete h['content-type'];
  const res = await app.inject({
    method: method as 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE',
    url,
    headers: h,
    ...(payload !== undefined ? { payload } : {}),
  });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body, raw: res.body };
}

// 准备成员：管理员 + 普通成员 B
const adminMe = await inject('GET', '/api/me', ADMIN_HEADERS);
const adminId = String(adminMe.body.member?.id ?? '');
const addB = await inject('POST', '/api/members', ADMIN_HEADERS, { name: '成员B', role: 'member' });
let bId = String(addB.body.id ?? '');
let bKey = String(addB.body.api_key ?? '');
const B_HEADERS = () => auth(bKey);

// ===========================================================================
section('1. 非管理员访问全部 /api/admin/* 与成员写接口 → 403 forbidden');
const nonAdminCases: Array<{ method: string; url: string; payload?: unknown }> = [
  { method: 'GET', url: '/api/admin/llm/overview' },
  { method: 'POST', url: '/api/admin/llm/probe', payload: {} },
  { method: 'PUT', url: '/api/admin/llm/routes', payload: { routes: {} } },
  { method: 'PUT', url: '/api/admin/llm/gray', payload: {} },
  { method: 'PUT', url: '/api/admin/llm/runtime', payload: {} },
  { method: 'POST', url: '/api/admin/llm/gray/promote', payload: { feature: 'chat', percent: null } },
  { method: 'POST', url: '/api/admin/llm/rollback', payload: {} },
  { method: 'GET', url: '/api/admin/llm/audit' },
  { method: 'GET', url: '/api/admin/family-transactions' },
  { method: 'GET', url: '/api/admin/family-transactions/preview' },
  { method: 'GET', url: '/api/admin/overview' },
  { method: 'PUT', url: `/api/admin/members/${bId}/quota`, payload: { allow_byok: true } },
  { method: 'POST', url: `/api/admin/members/${bId}/toggle`, payload: {} },
  { method: 'POST', url: `/api/admin/members/${bId}/rotate-key` },
  { method: 'POST', url: '/api/admin/backup/trigger' },
  { method: 'GET', url: '/api/admin/backups' },
  { method: 'POST', url: '/api/admin/backup' },
  { method: 'GET', url: '/api/members' },
  { method: 'POST', url: '/api/members', payload: { name: '越权新增' } },
  { method: 'PATCH', url: `/api/members/${bId}`, payload: { name: '越权改名' } },
  { method: 'DELETE', url: `/api/members/${bId}` },
  { method: 'POST', url: `/api/members/${bId}/rotate-key` },
];
await check('已创建 admin 与普通成员 B', () => {
  assert.ok(adminId.length > 0, 'admin 应存在');
  assert.equal(addB.status, 201, JSON.stringify(addB.body));
  assert.ok(bId.length > 0 && bKey.length > 10);
});
for (const c of nonAdminCases) {
  await check(`非管理员 ${c.method} ${c.url} → 403 forbidden`, async () => {
    const r = await inject(c.method, c.url, B_HEADERS(), c.payload);
    assert.equal(r.status, 403, `${c.method} ${c.url} 应 403，实际 ${r.status} ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'forbidden');
  });
}

// ===========================================================================
section('2. 管理员能力：overview / 配额 / 启停 / 轮换 Key / 备份');
let overviewBefore: Json = {};
await check('GET /api/admin/overview 形状正确（成员/DB/附件/AI Token/最近备份/版本）', async () => {
  const r = await inject('GET', '/api/admin/overview', ADMIN_HEADERS);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const b = r.body;
  overviewBefore = b;
  assert.ok(b.members.total >= 2, '成员总数应 >= 2');
  assert.ok(b.members.active >= 2, '启用成员数应 >= 2');
  assert.equal(typeof b.members.online, 'number');
  assert.ok(b.db_size_bytes > 0, 'db_size_bytes 应 > 0');
  assert.equal(typeof b.uploads_size_bytes, 'number');
  assert.equal(typeof b.ai_tokens_7d, 'number');
  assert.equal(b.last_backup, null, '尚未触发备份时应为 null');
  const pubspec = readFileSync(fileURLToPath(new URL('../../app/pubspec.yaml', import.meta.url)), 'utf8');
  const expectedVersion = /^version:\s*([0-9]+\.[0-9]+\.[0-9]+)/m.exec(pubspec)?.[1] ?? '';
  assert.ok(expectedVersion, '无法从 app/pubspec.yaml 解析当前版本号');
  assert.equal(b.version, expectedVersion);
});
await check('配额：未知成员 404；非法限额/空 body 400；设置限额后 getQuotaSummary 生效；清空回退全局', async () => {
  const notFound = await inject('PUT', '/api/admin/members/no-such-member/quota', ADMIN_HEADERS, { window_token_limit: 5000 });
  assert.equal(notFound.status, 404);
  const tooSmall = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, { window_token_limit: 500 });
  assert.equal(tooSmall.status, 400);
  assert.equal(tooSmall.body.error, 'invalid_body');
  const empty = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, {});
  assert.equal(empty.status, 400);

  const set = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, { window_token_limit: 50000 });
  assert.equal(set.status, 200, JSON.stringify(set.body));
  assert.deepEqual(set.body, { ok: true, member_id: bId, window_token_limit: 50000, allow_byok: true });

  const conv = await inject('GET', '/api/ai/conversations', B_HEADERS());
  assert.equal(conv.status, 200, JSON.stringify(conv.body));
  assert.equal(conv.body.quota.window_limit, 50000, 'getQuotaSummary 应报告成员独立限额');
});
await check('withQuota 强制生效：成员限额 1000 + 已用 1000 → /api/ai/chat 429 quota_exceeded；清空限额回退全局', async () => {
  assert.equal(env.DB_PATH.includes('lifeos-check-admin-rbac-'), true, '必须使用临时 DB');
  const set = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, { window_token_limit: 1000 });
  assert.equal(set.status, 200, JSON.stringify(set.body));
  const db = getDb();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, tokens_used, feature, created_at, updated_at)
     VALUES ('quota-probe-msg', ?, 'conv-quota', 'user', 'x', 1000, 'chat', ?, ?)`,
  ).run(bId, ts, ts);
  const chat = await inject('POST', '/api/ai/chat', B_HEADERS(), { message: 'hi' });
  assert.equal(chat.status, 429, `应 429 quota_exceeded，实际 ${chat.status} ${JSON.stringify(chat.body)}`);
  assert.equal(chat.body.error, 'quota_exceeded');

  const clear = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, { window_token_limit: null });
  assert.equal(clear.status, 200);
  assert.equal(clear.body.window_token_limit, null);
  const conv = await inject('GET', '/api/ai/conversations', B_HEADERS());
  assert.equal(conv.body.quota.window_limit, env.AI_WINDOW_TOKEN_LIMIT, '清空后应回退全局 AI_WINDOW_TOKEN_LIMIT');
  const chatAfter = await inject('POST', '/api/ai/chat', B_HEADERS(), { message: 'hi' });
  assert.equal(chatAfter.status, 503, '限额清空后应进入 handler（未配置 LLM → 503），不再是 429');
  assert.equal(chatAfter.body.error, 'llm_not_configured');
  db.prepare(`DELETE FROM ai_messages WHERE id = 'quota-probe-msg'`).run();
});
await check('toggle：停用 B → 旧 Key 立即 401；恢复 → Key 恢复可用；不能停用自己（400）；未知成员 404', async () => {
  const off = await inject('POST', `/api/admin/members/${bId}/toggle`, ADMIN_HEADERS, { active: false });
  assert.equal(off.status, 200, JSON.stringify(off.body));
  assert.equal(off.body.is_active, false);
  assert.equal(off.body.active, false);
  const meOff = await inject('GET', '/api/me', B_HEADERS());
  assert.equal(meOff.status, 401, '停用成员 Key 应立即失效');

  const on = await inject('POST', `/api/admin/members/${bId}/toggle`, ADMIN_HEADERS, {});
  assert.equal(on.status, 200, JSON.stringify(on.body));
  assert.equal(on.body.is_active, true);
  assert.equal(on.body.active, true);
  const meOn = await inject('GET', '/api/me', B_HEADERS());
  assert.equal(meOn.status, 200, '恢复后 Key 应可用');

  const selfOff = await inject('POST', `/api/admin/members/${adminId}/toggle`, ADMIN_HEADERS, { active: false });
  assert.equal(selfOff.status, 400);
  assert.match(String(selfOff.body.message), /不能停用当前管理员账号/);
  const selfToggle = await inject('POST', `/api/admin/members/${adminId}/toggle`, ADMIN_HEADERS, {});
  assert.equal(selfToggle.status, 400);
  const notFound = await inject('POST', '/api/admin/members/no-such-member/toggle', ADMIN_HEADERS, { active: true });
  assert.equal(notFound.status, 404);
});
await check('rotate-key：新 Key 返回且旧 Key 立即失效；旧路径 /api/members/:id/rotate-key 仍可用', async () => {
  const oldKey = bKey;
  const rot = await inject('POST', `/api/admin/members/${bId}/rotate-key`, ADMIN_HEADERS);
  assert.equal(rot.status, 200, JSON.stringify(rot.body));
  assert.ok(String(rot.body.api_key).length > 10);
  assert.ok(rot.body.rotated_at);
  assert.equal((await inject('GET', '/api/me', auth(oldKey))).status, 401, '旧 Key 应立即失效');
  bKey = String(rot.body.api_key);
  assert.equal((await inject('GET', '/api/me', B_HEADERS())).status, 200);

  const oldPathRot = await inject('POST', `/api/members/${bId}/rotate-key`, ADMIN_HEADERS);
  assert.equal(oldPathRot.status, 200, JSON.stringify(oldPathRot.body));
  assert.ok(String(oldPathRot.body.api_key).length > 10);
  assert.equal((await inject('GET', '/api/me', auth(bKey))).status, 401);
  bKey = String(oldPathRot.body.api_key);
  assert.equal((await inject('GET', '/api/me', B_HEADERS())).status, 200);
});
await check('backup/trigger → 返回 backup 元数据且 verified；backups 列表最新在前；overview.last_backup 更新', async () => {
  const first = await inject('POST', '/api/admin/backup/trigger', ADMIN_HEADERS);
  assert.equal(first.status, 200, JSON.stringify(first.body));
  assert.equal(first.body.ok, true);
  const bk = first.body.backup as Json;
  assert.ok(String(bk.name).length > 0 && bk.name === bk.file);
  assert.ok(String(bk.path).length > 0 && String(bk.path).startsWith(tmpDir), '备份应写入临时 LIFEOS_BACKUP_DIR');
  assert.ok(bk.size_bytes > 0);
  assert.equal(bk.verified, true);
  assert.ok(!Number.isNaN(Date.parse(String(bk.at))), 'at 应为 ISO 时间');

  const second = await inject('POST', '/api/admin/backup/trigger', ADMIN_HEADERS);
  assert.equal(second.status, 200, JSON.stringify(second.body));

  const list = await inject('GET', '/api/admin/backups', ADMIN_HEADERS);
  assert.equal(list.status, 200, JSON.stringify(list.body));
  const backups = list.body.backups as Json[];
  assert.ok(backups.length >= 2, '应至少列出 2 份备份');
  assert.ok(backups.length <= 20);
  assert.ok(String(backups[0]!.name) >= String(backups[1]!.name), '备份应最新在前');
  for (const item of backups) {
    assert.ok(typeof item.name === 'string' && item.name.length > 0);
    assert.ok('created_at' in item && 'size_bytes' in item && 'verified' in item);
  }
  const overview = await inject('GET', '/api/admin/overview', ADMIN_HEADERS);
  assert.equal(overview.status, 200);
  assert.ok(overview.body.last_backup, '触发备份后 last_backup 不应为 null');
  assert.equal(typeof overview.body.last_backup.at, 'string');
  assert.equal(overview.body.last_backup.verified, true);
  assert.equal(overview.body.last_backup.ok, true);
});

// ===========================================================================
section('3. 隐私底线：管理员不能通过 family-transactions / preview / overview / backups 看到私有交易');
let privateTxnId = 'txn-b-private-88';
let sharedTxnId = 'txn-b-shared-50';
await check('成员 B 创建私有交易（is_shared=0）与共享交易（is_shared=1）', async () => {
  const p = await inject('PUT', '/api/transactions', B_HEADERS(), {
    id: privateTxnId,
    amount: 88.5,
    type: 'expense',
    category: '医疗',
    occurred_at: '2026-12-20T04:00:00.000Z',
    note: 'B私密备注-不可泄露',
    confirm_status: 'confirmed',
    is_shared: 0,
  });
  assert.ok(p.status === 200 || p.status === 201, JSON.stringify(p.body));
  const s = await inject('PUT', '/api/transactions', B_HEADERS(), {
    id: sharedTxnId,
    amount: 50,
    type: 'expense',
    category: '交通',
    occurred_at: '2026-12-20T05:00:00.000Z',
    note: 'B主动共享备注',
    confirm_status: 'confirmed',
    is_shared: true,
  });
  assert.ok(s.status === 200 || s.status === 201, JSON.stringify(s.body));
});
await check('GET /api/admin/family-transactions 仅含共享交易，不含私有交易 id/金额/备注', async () => {
  const r = await inject('GET', '/api/admin/family-transactions', ADMIN_HEADERS);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const b = r.body;
  assert.equal(b.shared_only, true);
  const rows = b.rows as Json[];
  assert.ok(rows.some((row) => row.id === sharedTxnId), '主动共享交易应可见');
  assert.ok(!rows.some((row) => row.id === privateTxnId), '私有交易绝不能出现');
  assert.ok(!r.raw.includes('B私密备注'), '私有备注不得泄露');
  assert.ok(!r.raw.includes('88.5'), '私有金额不得进入统计');
  assert.ok(Number(b.excluded_private_count) >= 1, '私有交易只计入 excluded_private_count');
});
await check('preview 仅汇总数字不含明细；overview / backups 不含任何交易明细或备注', async () => {
  const prev = await inject('GET', '/api/admin/family-transactions/preview', ADMIN_HEADERS);
  assert.equal(prev.status, 200, JSON.stringify(prev.body));
  assert.ok(!prev.raw.includes('B私密备注') && !prev.raw.includes(privateTxnId));
  const overview = await inject('GET', '/api/admin/overview', ADMIN_HEADERS);
  assert.ok(!overview.raw.includes('B私密备注') && !overview.raw.includes(privateTxnId));
  const backups = await inject('GET', '/api/admin/backups', ADMIN_HEADERS);
  assert.ok(!backups.raw.includes('B私密备注') && !backups.raw.includes(privateTxnId));
});

// ===========================================================================
section('4. allow_byok=false：禁止成员保存个人 API Key，并忽略其 BYOK');
await check('allow_byok=false → PUT /api/ai/settings 403 中文提示；models.member_byok=false；恢复后可用', async () => {
  // 先允许并保存 B 的个人 Key
  const allow = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, { allow_byok: true });
  assert.equal(allow.status, 200, JSON.stringify(allow.body));
  assert.equal(allow.body.allow_byok, true);
  const saved = await inject('PUT', '/api/ai/settings', B_HEADERS(), {
    api_key: 'sk-member-b-byok-key-1234567890abcdef',
    model: 'member-model',
  });
  assert.equal(saved.status, 200, JSON.stringify(saved.body));
  assert.equal(saved.body.has_own_key, true);
  const modelsBefore = await inject('GET', '/api/ai/models', B_HEADERS());
  assert.equal(modelsBefore.body.member_byok, true, '允许 BYOK 时 models.member_byok 应为 true');

  // 管理员关闭 BYOK
  const deny = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, { allow_byok: false });
  assert.equal(deny.status, 200, JSON.stringify(deny.body));
  assert.equal(deny.body.allow_byok, false);

  const blocked = await inject('PUT', '/api/ai/settings', B_HEADERS(), {
    api_key: 'sk-should-be-blocked-1234567890',
  });
  assert.equal(blocked.status, 403, JSON.stringify(blocked.body));
  assert.equal(blocked.body.error, 'forbidden');
  assert.equal(blocked.body.message, '管理员已关闭你的个人 API Key 使用权限');

  const modelsAfter = await inject('GET', '/api/ai/models', B_HEADERS());
  assert.equal(modelsAfter.body.member_byok, false, '关闭 BYOK 后 models.member_byok 应为 false');

  // 恢复允许：不再 403
  const allowAgain = await inject('PUT', `/api/admin/members/${bId}/quota`, ADMIN_HEADERS, { allow_byok: true });
  assert.equal(allowAgain.body.allow_byok, true);
  const settingsAfter = await inject('PUT', '/api/ai/settings', B_HEADERS(), { model: 'member-model-2' });
  assert.equal(settingsAfter.status, 200, JSON.stringify(settingsAfter.body));
  const modelsFinal = await inject('GET', '/api/ai/models', B_HEADERS());
  assert.equal(modelsFinal.body.member_byok, true);
});

// ---- 收尾 ----
await app.close();
closeDb();
rmSync(tmpDir, { recursive: true, force: true });

console.log(`\nRESULT: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f}`);
  process.exit(1);
}
process.exit(0);
