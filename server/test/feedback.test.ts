/**
 * §13.5 家庭意见箱回归测试（自包含临时 SQLite）
 *
 * 覆盖：
 *  - 分类校验 / 文本长度 1..2000 / 字段白名单（未知字段 400）；
 *  - 敏感信息脱敏：文本里的 token / api_key / lof_ Key 不落库、不回显；
 *  - 隐私隔离：成员只看自己的；非管理员带 all=1 仍只看自己；管理员 all=1 才看全部并附 owner_name；
 *  - 筛选 category/status；非法筛选 400；
 *  - PATCH 状态：仅管理员、审计留痕、非法状态 400、不存在 404；
 *  - DELETE：本人或管理员软删；删除他人 403；管理员删他人写审计；软删后不再列出。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-feedback-test-'));
const ADMIN_KEY = 'lof_feedback_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '意见管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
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

test('家庭意见箱：校验/脱敏/隐私隔离/筛选/状态变更/软删与审计', async () => {
  const dir = mkdtempSync(join(TEST_ROOT, 'case-'));
  process.env.DB_PATH = join(dir, 'lifeos.db');
  process.env.LIFEOS_BACKUP_DIR = join(dir, 'backups');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  try {
    const adminRow = findMemberByKey(ADMIN_KEY);
    assert.ok(adminRow);
    const addB = await call(app, 'POST', '/api/members', ADMIN_KEY, { name: '成员乙', role: 'member' });
    assert.equal(addB.status, 201, addB.raw);
    const bId = String(addB.body.id);
    const bKey = String(addB.body.api_key);

    // 1) 校验
    const badCases: unknown[] = [
      { category: 'fault' }, // 缺 text
      { category: 'fault', text: '   ' },
      { category: 'unknown', text: '内容' },
      { category: 'fault', text: 'x'.repeat(2001) },
      { category: 'fault', text: '内容', api_key: 'lof_should_not_store_1234567890' }, // 非白名单字段
      { category: 'fault', text: '内容', token: 'secret' },
    ];
    for (const payload of badCases) {
      const r = await call(app, 'POST', '/api/feedback', bKey, payload);
      assert.equal(r.status, 400, `${JSON.stringify(payload)} → ${r.status} ${r.raw}`);
    }

    // 2) 敏感文本脱敏：不保存 Key/令牌原文
    const withSecret = await call(app, 'POST', '/api/feedback', bKey, {
      category: 'fault',
      text: '同步失败，日志里 token=lof_secret_token_1234567890 和 api_key=sk-abcdef123456 泄露了',
      page: 'sync',
      action: 'pull',
      app_version: '2.2.0',
    });
    assert.equal(withSecret.status, 201, withSecret.raw);
    assert.equal(withSecret.body.feedback.status, 'open');
    assert.equal(withSecret.body.feedback.category, 'fault');
    const bFeedbackId = String(withSecret.body.feedback.id);
    assert.ok(!withSecret.raw.includes('lof_secret_token_1234567890'), '响应不得回显 API Key');
    assert.ok(!withSecret.raw.includes('sk-abcdef123456'), '响应不得回显敏感值');
    assert.ok(String(withSecret.body.feedback.text).includes('[REDACTED]'));
    const storedRow = getDb().prepare(`SELECT text FROM family_feedback WHERE id = ?`).get(bFeedbackId) as { text: string };
    assert.ok(!storedRow.text.includes('lof_secret_token_1234567890'), '数据库不得保存 API Key 原文');
    assert.ok(!storedRow.text.includes('sk-abcdef123456'), '数据库不得保存令牌原文');

    // 管理员自己也提交一条
    const adminFb = await call(app, 'POST', '/api/feedback', ADMIN_KEY, { category: 'idea', text: '希望首页更简洁' });
    assert.equal(adminFb.status, 201, adminFb.raw);
    const adminFeedbackId = String(adminFb.body.feedback.id);

    // 3) 隐私隔离
    const bOwn = await call(app, 'GET', '/api/feedback', bKey);
    assert.equal(bOwn.status, 200, bOwn.raw);
    assert.equal(bOwn.body.scope, 'own');
    const bList = bOwn.body.feedback as Json[];
    assert.equal(bList.length, 1);
    assert.equal(bList[0]!.id, bFeedbackId);
    assert.ok(!bOwn.raw.includes('希望首页更简洁'), '成员不得看到他人反馈');

    const bAll = await call(app, 'GET', '/api/feedback?all=1', bKey);
    assert.equal(bAll.status, 200, bAll.raw);
    assert.equal(bAll.body.scope, 'own', '非管理员请求 all=1 仍只返回自己的');
    assert.equal((bAll.body.feedback as Json[]).length, 1);

    const adminOwnOnly = await call(app, 'GET', '/api/feedback', ADMIN_KEY);
    assert.equal(adminOwnOnly.status, 200, adminOwnOnly.raw);
    assert.equal(adminOwnOnly.body.scope, 'own');
    assert.equal((adminOwnOnly.body.feedback as Json[]).length, 1);

    const adminAll = await call(app, 'GET', '/api/feedback?all=1', ADMIN_KEY);
    assert.equal(adminAll.status, 200, adminAll.raw);
    assert.equal(adminAll.body.scope, 'all');
    const allList = adminAll.body.feedback as Json[];
    assert.equal(allList.length, 2);
    const bRow = allList.find((f) => f.id === bFeedbackId)!;
    assert.equal(bRow.owner_id, bId);
    assert.equal(bRow.owner_name, '成员乙');
    assert.ok(!adminAll.raw.includes('lof_secret_token_1234567890'));

    // 4) 筛选
    const filterFault = await call(app, 'GET', '/api/feedback?all=1&category=fault', ADMIN_KEY);
    assert.equal(filterFault.status, 200, filterFault.raw);
    assert.deepEqual((filterFault.body.feedback as Json[]).map((f) => f.id), [bFeedbackId]);
    const filterIdea = await call(app, 'GET', '/api/feedback?all=1&category=idea&status=open', ADMIN_KEY);
    assert.equal(filterIdea.status, 200, filterIdea.raw);
    assert.deepEqual((filterIdea.body.feedback as Json[]).map((f) => f.id), [adminFeedbackId]);
    assert.equal((await call(app, 'GET', '/api/feedback?category=bad', bKey)).status, 400);
    assert.equal((await call(app, 'GET', '/api/feedback?status=bad', bKey)).status, 400);

    // 5) PATCH 状态：仅管理员 + 审计
    const patchForbidden = await call(app, 'PATCH', `/api/feedback/${bFeedbackId}`, bKey, { status: 'triaged' });
    assert.equal(patchForbidden.status, 403, patchForbidden.raw);
    assert.equal(patchForbidden.body.error, 'forbidden');

    const patchBad = await call(app, 'PATCH', `/api/feedback/${bFeedbackId}`, ADMIN_KEY, { status: 'closed' });
    assert.equal(patchBad.status, 400, patchBad.raw);
    const patchBadField = await call(app, 'PATCH', `/api/feedback/${bFeedbackId}`, ADMIN_KEY, { status: 'done', text: 'mutate' });
    assert.equal(patchBadField.status, 400, patchBadField.raw);

    const patched = await call(app, 'PATCH', `/api/feedback/${bFeedbackId}`, ADMIN_KEY, { status: 'triaged' });
    assert.equal(patched.status, 200, patched.raw);
    assert.equal(patched.body.feedback.status, 'triaged');
    const patchedMissing = await call(app, 'PATCH', `/api/feedback/no-such-id`, ADMIN_KEY, { status: 'triaged' });
    assert.equal(patchedMissing.status, 404, patchedMissing.raw);

    const audit1 = await call(app, 'GET', '/api/admin/audit?module=feedback', ADMIN_KEY);
    assert.equal(audit1.status, 200, audit1.raw);
    const statusAudit = (audit1.body.entries as Json[]).find((e) => e.action === 'feedback.status');
    assert.ok(statusAudit, '状态变更必须写审计');
    assert.ok(String(statusAudit!.summary).includes('open → triaged'));
    assert.equal(statusAudit!.member_id, adminRow!.id);
    assert.ok(String(statusAudit!.target_scope).includes(bFeedbackId));
    assert.ok(!audit1.raw.includes('lof_secret_token_1234567890'));

    // 6) DELETE：本人或管理员软删
    const delOther = await call(app, 'DELETE', `/api/feedback/${adminFeedbackId}`, bKey);
    assert.equal(delOther.status, 403, delOther.raw);
    assert.equal(delOther.body.error, 'forbidden');

    const delOwn = await call(app, 'DELETE', `/api/feedback/${bFeedbackId}`, bKey);
    assert.equal(delOwn.status, 200, delOwn.raw);
    assert.equal(delOwn.body.deleted, true);
    const dbRow = getDb().prepare(`SELECT deleted_at FROM family_feedback WHERE id = ?`).get(bFeedbackId) as { deleted_at: string | null };
    assert.ok(dbRow.deleted_at, '应为软删除');
    const afterDel = await call(app, 'GET', '/api/feedback', bKey);
    assert.equal((afterDel.body.feedback as Json[]).length, 0);
    assert.equal((await call(app, 'DELETE', `/api/feedback/${bFeedbackId}`, bKey)).status, 404);

    // 管理员删除他人反馈 → 审计 feedback.delete
    const bSecond = await call(app, 'POST', '/api/feedback', bKey, { category: 'need_convenience', text: '想更快记一笔' });
    assert.equal(bSecond.status, 201, bSecond.raw);
    const secondId = String(bSecond.body.feedback.id);
    const delByAdmin = await call(app, 'DELETE', `/api/feedback/${secondId}`, ADMIN_KEY);
    assert.equal(delByAdmin.status, 200, delByAdmin.raw);
    const audit2 = await call(app, 'GET', '/api/admin/audit?module=feedback&action=feedback.delete', ADMIN_KEY);
    assert.equal(audit2.status, 200, audit2.raw);
    const delAudit = (audit2.body.entries as Json[]).find((e) => String(e.target_scope).includes(secondId));
    assert.ok(delAudit, '管理员删除他人反馈必须留痕');
    assert.equal(delAudit!.member_id, adminRow!.id);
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
