/**
 * LifeOS v1.8.1 管理员 RBAC 与隐私底线回归测试（自包含，使用临时 SQLite / 备份目录，不触碰真实 data/lifeos.db）
 *
 * 覆盖：
 *  - 非管理员访问 /api/admin/* 与成员写接口一律 403 forbidden；
 *  - 管理员 family-transactions 仅返回主动共享（is_shared=1）交易，绝不暴露成员私有交易明细/备注/金额；
 *  - 管理员 overview / backups 元数据同样不包含任何私有交易明细；
 *  - 管理员 overview / 配额 / 启停 / 轮换 Key / 备份 接口可用；不能停用自己；
 *  - allow_byok=false 时成员 PUT /api/ai/settings 返回 403 中文提示；按成员窗口限额生效。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// 版本号从 app/pubspec.yaml 动态读取，避免每次发版改测试常量
const EXPECTED_APP_VERSION = (readFileSync(new URL('../../app/pubspec.yaml', import.meta.url), 'utf8').match(/^version:\s*([^+\s]+)/m)?.[1] ?? '');

// ---------------------------------------------------------------------------
// 1) 环境隔离：必须在任何服务端模块被 import 之前设置
// ---------------------------------------------------------------------------
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-admin-rbac-test-'));
const ADMIN_KEY = 'lof_rbac_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = 'RBAC管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
process.env.LIFEOS_SECRET_KEY = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');

type Json = Record<string, any>;

async function call(
  app: any,
  method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE',
  url: string,
  key: string,
  payload?: unknown,
): Promise<{ status: number; body: Json; raw: string }> {
  const headers: Record<string, string> = { 'x-api-key': key };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method,
    url,
    headers,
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

test('管理员 RBAC：非管理员 403；家庭账单/overview/backups 不泄露私有交易；配额/启停/轮换/备份可用', async () => {
  const dir = mkdtempSync(join(TEST_ROOT, 'case-'));
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'lifeos.db');
  process.env.LIFEOS_BACKUP_DIR = join(dir, 'backups');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  try {
    const adminRow = findMemberByKey(ADMIN_KEY);
    assert.ok(adminRow, 'bootstrapAdmin 应创建 admin');

    const addB = await call(app, 'POST', '/api/members', ADMIN_KEY, { name: '乙', role: 'member' });
    assert.equal(addB.status, 201, addB.raw);
    const bId = String(addB.body.id);
    let bKey = String(addB.body.api_key);

    // 1) 非管理员 403
    for (const [method, url, payload] of [
      ['GET', '/api/admin/overview', undefined],
      ['GET', '/api/admin/family-transactions', undefined],
      ['GET', '/api/admin/family-transactions/preview', undefined],
      ['GET', '/api/admin/backups', undefined],
      ['POST', '/api/admin/backup/trigger', undefined],
      ['POST', '/api/admin/backup/trigger', undefined],
      ['PUT', `/api/admin/members/${bId}/quota`, { allow_byok: false }],
      ['POST', `/api/admin/members/${bId}/toggle`, { active: false }],
      ['POST', `/api/admin/members/${bId}/rotate-key`, undefined],
      ['GET', '/api/admin/llm/overview', undefined],
      ['POST', '/api/members', { name: '越权' }],
      ['PATCH', `/api/members/${bId}`, { name: '越权改名' }],
      ['DELETE', `/api/members/${bId}`, undefined],
      ['POST', `/api/members/${bId}/rotate-key`, undefined],
    ] as Array<[('GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE'), string, unknown]>) {
      const r = await call(app, method, url, bKey, payload);
      assert.equal(r.status, 403, `${method} ${url} 应 403: ${r.status} ${r.raw}`);
      assert.equal(r.body.error, 'forbidden');
    }

    // 2) 乙创建私有交易与主动共享交易
    const priv = await call(app, 'PUT', '/api/transactions', bKey, {
      id: 'txn-b-priv-1',
      amount: 88.5,
      type: 'expense',
      category: '医疗',
      occurred_at: '2026-12-20T04:00:00.000Z',
      note: '乙的私密备注XYZ',
      confirm_status: 'confirmed',
      is_shared: 0,
    });
    assert.ok(priv.status === 200 || priv.status === 201, priv.raw);
    const shared = await call(app, 'PUT', '/api/transactions', bKey, {
      id: 'txn-b-shared-1',
      amount: 50,
      type: 'expense',
      category: '交通',
      occurred_at: '2026-12-20T05:00:00.000Z',
      note: '乙主动共享备注',
      confirm_status: 'confirmed',
      is_shared: true,
    });
    assert.ok(shared.status === 200 || shared.status === 201, shared.raw);

    // 3) 管理员 family-transactions：仅共享交易，无私有明细/备注/金额
    const fam = await call(app, 'GET', '/api/admin/family-transactions', ADMIN_KEY);
    assert.equal(fam.status, 200, fam.raw);
    assert.equal(fam.body.shared_only, true);
    const rows = fam.body.rows as Json[];
    assert.ok(rows.some((r) => r.id === 'txn-b-shared-1'), '共享交易应可见');
    assert.ok(!rows.some((r) => r.id === 'txn-b-priv-1'), '私有交易绝不能出现在 rows');
    assert.ok(!fam.raw.includes('乙的私密备注XYZ'), '私有备注不得泄露');
    assert.ok(!fam.raw.includes('88.5'), '私有金额不得进入聚合');
    assert.ok(Number(fam.body.excluded_private_count) >= 1);

    const preview = await call(app, 'GET', '/api/admin/family-transactions/preview', ADMIN_KEY);
    assert.equal(preview.status, 200, preview.raw);
    assert.ok(!preview.raw.includes('乙的私密备注XYZ') && !preview.raw.includes('txn-b-priv-1'));

    // 4) 管理员 overview 形状 + 不泄露私有交易；备份触发/列表同样不含私有明细
    const ov = await call(app, 'GET', '/api/admin/overview', ADMIN_KEY);
    assert.equal(ov.status, 200, ov.raw);
    assert.ok(ov.body.members.total >= 2);
    assert.ok(ov.body.db_size_bytes > 0);
    assert.equal(typeof ov.body.uploads_size_bytes, 'number');
    assert.equal(typeof ov.body.ai_tokens_7d, 'number');
    assert.equal(ov.body.version, EXPECTED_APP_VERSION);
    assert.equal(ov.body.last_backup, null);
    assert.ok(!ov.raw.includes('乙的私密备注XYZ') && !ov.raw.includes('txn-b-priv-1'));

    const trig = await call(app, 'POST', '/api/admin/backup/trigger', ADMIN_KEY);
    assert.equal(trig.status, 200, trig.raw);
    assert.equal(trig.body.ok, true);
    assert.equal(trig.body.backup.verified, true);
    assert.ok(trig.body.backup.size_bytes > 0);
    const list = await call(app, 'GET', '/api/admin/backups', ADMIN_KEY);
    assert.equal(list.status, 200, list.raw);
    assert.ok(list.body.backups.length >= 1);
    assert.ok(!list.raw.includes('乙的私密备注XYZ') && !list.raw.includes('txn-b-priv-1'));
    const ov2 = await call(app, 'GET', '/api/admin/overview', ADMIN_KEY);
    assert.ok(ov2.body.last_backup && typeof ov2.body.last_backup.at === 'string');
    assert.equal(ov2.body.last_backup.verified, true);
    assert.ok(!ov2.raw.includes('乙的私密备注XYZ'));

    // 5) 按成员配额：设置后 getQuotaSummary 报告生效限额；allow_byok=false 禁止保存 BYOK
    const quota = await call(app, 'PUT', `/api/admin/members/${bId}/quota`, ADMIN_KEY, {
      window_token_limit: 43210,
      allow_byok: false,
    });
    assert.equal(quota.status, 200, quota.raw);
    assert.deepEqual(quota.body, { ok: true, member_id: bId, window_token_limit: 43210, allow_byok: false });
    const conv = await call(app, 'GET', '/api/ai/conversations', bKey);
    assert.equal(conv.status, 200, conv.raw);
    assert.equal(conv.body.quota.window_limit, 43210);
    const byokBlocked = await call(app, 'PUT', '/api/ai/settings', bKey, { api_key: 'sk-test-1234567890abcdef' });
    assert.equal(byokBlocked.status, 403, byokBlocked.raw);
    assert.equal(byokBlocked.body.error, 'forbidden');
    assert.equal(byokBlocked.body.message, '管理员已关闭你的个人 API Key 使用权限');
    const clearQuota = await call(app, 'PUT', `/api/admin/members/${bId}/quota`, ADMIN_KEY, {
      window_token_limit: null,
      allow_byok: true,
    });
    assert.equal(clearQuota.status, 200, clearQuota.raw);
    assert.equal(clearQuota.body.window_token_limit, null);
    assert.equal(clearQuota.body.allow_byok, true);

    // 6) 启停 / 不能停用自己 / 轮换 Key
    const adminSelf = await call(app, 'POST', `/api/admin/members/${adminRow!.id}/toggle`, ADMIN_KEY, { active: false });
    assert.equal(adminSelf.status, 400, adminSelf.raw);
    assert.equal(adminSelf.body.message, '不能停用当前管理员账号');
    const off = await call(app, 'POST', `/api/admin/members/${bId}/toggle`, ADMIN_KEY, { active: false });
    assert.equal(off.status, 200, off.raw);
    assert.equal(off.body.is_active, false);
    assert.equal((await call(app, 'GET', '/api/me', bKey)).status, 401);
    const on = await call(app, 'POST', `/api/admin/members/${bId}/toggle`, ADMIN_KEY, {});
    assert.equal(on.status, 200, on.raw);
    assert.equal(on.body.is_active, true);
    assert.equal((await call(app, 'GET', '/api/me', bKey)).status, 200);
    const rotated = await call(app, 'POST', `/api/admin/members/${bId}/rotate-key`, ADMIN_KEY);
    assert.equal(rotated.status, 200, rotated.raw);
    assert.equal((await call(app, 'GET', '/api/me', bKey)).status, 401, '旧 Key 应立即失效');
    bKey = String(rotated.body.api_key);
    assert.equal((await call(app, 'GET', '/api/me', bKey)).status, 200);

    // 临时 DB 断言（防止误写真实库）
    const dbPath = String(getDb().name ?? '');
    assert.ok(dbPath.includes('lifeos-admin-rbac-test-'), `必须使用临时 DB：${dbPath}`);
  } finally {
    await app.close();
    closeDb();
  }
});

test.after(() => {
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});
