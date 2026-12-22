/**
 * §10.6 功能注册表 · 实验范围回归测试（自包含临时 SQLite，不访问外网）
 *
 * 覆盖：
 *  - 默认无配置 = 默认开启（兼容存量能力）；
 *  - GET /api/features/experiments：成员只拿自己的 effective，管理员额外拿到原始 config（非管理员不泄露配置）；
 *  - PUT /api/admin/features/:id/experiment：非管理员 403；未知功能 / 非法 scope / selected 缺成员 / 未知成员 400；
 *  - scope off/self/selected/family 的生效语义与审计留痕；
 *  - 停用 sources.fetch 后试抓/刷新返回 skipped 且不发起外部请求，来源配置保留，重开恢复；
 *  - 停用 search.external 后 /api/search/web 返回 skipped 不发外部请求；
 *  - 停用 weekly_ai 后带 AI 的周报生成跳过 AI 并写明原因（其余仍输出确定性统计）。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-feature-experiments-test-'));
const ADMIN_KEY = 'lof_feature_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '功能管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}

// 离线：任何真实外部抓取都立刻失败（用于确认停用时不会触发抓取）
globalThis.fetch = (async () => {
  throw new Error('offline-test: 不应访问网络');
}) as unknown as typeof fetch;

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
  extraHeaders: Record<string, string> = {},
): Promise<{ status: number; body: Json; raw: string }> {
  const headers: Record<string, string> = { 'x-api-key': key, ...extraHeaders };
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

test('功能实验范围：默认开启、作用域收敛、停用暂停外部调用并保留数据、重开恢复、审计留痕', async () => {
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

    // 1) 默认无配置 = 默认开启；非管理员看不到原始配置
    const bExp = await call(app, 'GET', '/api/features/experiments', bKey);
    assert.equal(bExp.status, 200, bExp.raw);
    assert.equal(bExp.body.member_id, bId);
    assert.equal(bExp.body.effective['sources.fetch'], true);
    assert.equal(bExp.body.effective['ai.web'], true);
    assert.equal(bExp.body.effective['search.external'], true);
    assert.equal(bExp.body.effective['weekly_ai'], true);
    assert.equal('config' in bExp.body, false, '非管理员响应不得包含原始配置');

    const aExp = await call(app, 'GET', '/api/features/experiments', ADMIN_KEY);
    assert.equal(aExp.status, 200, aExp.raw);
    assert.ok(Array.isArray(aExp.body.config));
    assert.ok(aExp.body.config.every((c: Json) => c.configured === false));

    // 2) RBAC 与校验
    const forbidden = await call(app, 'PUT', '/api/admin/features/sources.fetch/experiment', bKey, { scope: 'off' });
    assert.equal(forbidden.status, 403, forbidden.raw);
    assert.equal(forbidden.body.error, 'forbidden');

    for (const [url, payload] of [
      ['/api/admin/features/unknown.feature/experiment', { scope: 'off' }],
      ['/api/admin/features/sources.fetch/experiment', { scope: 'everyone' }],
      ['/api/admin/features/sources.fetch/experiment', { scope: 'selected' }],
      ['/api/admin/features/sources.fetch/experiment', { scope: 'selected', member_ids: [] }],
      ['/api/admin/features/sources.fetch/experiment', { scope: 'selected', member_ids: ['no-such-member'] }],
      ['/api/admin/features/sources.fetch/experiment', { scope: 'off', unexpected: 1 }],
    ] as Array<[string, unknown]>) {
      const r = await call(app, 'PUT', url, ADMIN_KEY, payload);
      assert.equal(r.status, 400, `${url} ${JSON.stringify(payload)} → ${r.status} ${r.raw}`);
    }

    // 3) 准备来源（默认开启：试抓不 skipped；离线 fetch 失败但流程正常）
    const created = await call(app, 'POST', '/api/admin/sources', ADMIN_KEY, {
      kind: 'rss',
      name: '测试订阅源',
      url: 'https://example.invalid/feed.xml',
    });
    assert.equal(created.status, 201, created.raw);
    const sourceId = String(created.body.source.id);
    const sourceUrl = String(created.body.source.url);
    assert.ok(sourceId);

    const testDefault = await call(app, 'POST', `/api/admin/sources/${sourceId}/test`, ADMIN_KEY, { timeout_ms: 800 });
    assert.equal(testDefault.status, 200, testDefault.raw);
    assert.notEqual(testDefault.body.skipped, true, '默认开启时不应跳过试抓');

    // 4) off：所有人停用；试抓/刷新 skipped 且保留来源配置
    const setOff = await call(app, 'PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, { scope: 'off' });
    assert.equal(setOff.status, 200, setOff.raw);
    assert.equal(setOff.body.experiment.scope, 'off');
    assert.deepEqual(setOff.body.experiment.member_ids, []);

    const bAfterOff = await call(app, 'GET', '/api/features/experiments', bKey);
    assert.equal(bAfterOff.body.effective['sources.fetch'], false);
    const aAfterOff = await call(app, 'GET', '/api/features/experiments', ADMIN_KEY);
    assert.equal(aAfterOff.body.effective['sources.fetch'], false);
    assert.ok(aAfterOff.body.config.some((c: Json) => c.feature_id === 'sources.fetch' && c.configured && c.scope === 'off'));

    const testOff = await call(app, 'POST', `/api/admin/sources/${sourceId}/test`, ADMIN_KEY, { timeout_ms: 800 });
    assert.equal(testOff.status, 200, testOff.raw);
    assert.equal(testOff.body.skipped, true);
    assert.equal(testOff.body.reason, 'feature_disabled');
    assert.equal(testOff.body.feature_id, 'sources.fetch');
    const refreshOff = await call(app, 'POST', `/api/admin/sources/${sourceId}/refresh`, ADMIN_KEY);
    assert.equal(refreshOff.status, 200, refreshOff.raw);
    assert.equal(refreshOff.body.skipped, true);
    assert.equal(refreshOff.body.reason, 'feature_disabled');

    // 数据保留：来源配置/URL/启用状态不变，成员仍可列出
    const listed = await call(app, 'GET', '/api/admin/sources', ADMIN_KEY);
    assert.equal(listed.status, 200, listed.raw);
    const stillThere = (listed.body.sources as Json[]).find((s) => s.id === sourceId);
    assert.ok(stillThere, '停用后来源配置必须保留');
    assert.equal(stillThere!.url, sourceUrl);
    assert.equal(Number(stillThere!.enabled), 1);

    // 5) self：仅设置者本人
    const setSelf = await call(app, 'PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, { scope: 'self' });
    assert.equal(setSelf.status, 200, setSelf.raw);
    assert.equal((await call(app, 'GET', '/api/features/experiments', ADMIN_KEY)).body.effective['sources.fetch'], true);
    assert.equal((await call(app, 'GET', '/api/features/experiments', bKey)).body.effective['sources.fetch'], false);
    const testSelfAdmin = await call(app, 'POST', `/api/admin/sources/${sourceId}/test`, ADMIN_KEY, { timeout_ms: 500 });
    assert.notEqual(testSelfAdmin.body.skipped, true);

    // 6) selected：仅指定成员
    const setSelected = await call(app, 'PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, {
      scope: 'selected',
      member_ids: [bId],
    });
    assert.equal(setSelected.status, 200, setSelected.raw);
    assert.deepEqual(setSelected.body.experiment.member_ids, [bId]);
    assert.equal((await call(app, 'GET', '/api/features/experiments', bKey)).body.effective['sources.fetch'], true);
    assert.equal((await call(app, 'GET', '/api/features/experiments', ADMIN_KEY)).body.effective['sources.fetch'], false);

    // 7) family：全家开放（回到原状态）
    const setFamily = await call(app, 'PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, { scope: 'family' });
    assert.equal(setFamily.status, 200, setFamily.raw);
    assert.equal((await call(app, 'GET', '/api/features/experiments', bKey)).body.effective['sources.fetch'], true);
    assert.equal((await call(app, 'GET', '/api/features/experiments', ADMIN_KEY)).body.effective['sources.fetch'], true);
    const refreshFamily = await call(app, 'POST', `/api/admin/sources/${sourceId}/refresh`, ADMIN_KEY);
    assert.equal(refreshFamily.status, 200, refreshFamily.raw);
    assert.notEqual(refreshFamily.body.skipped, true, '重开后应恢复抓取流程');

    // 8) search.external 停用：/api/search/web 返回 skipped，不发起外部请求
    const searchOff = await call(app, 'PUT', '/api/admin/features/search.external/experiment', ADMIN_KEY, { scope: 'off' });
    assert.equal(searchOff.status, 200, searchOff.raw);
    const webDisabled = await call(app, 'GET', '/api/search/web?q=%E6%88%90%E9%83%BD%E5%A4%A9%E6%B0%94', bKey);
    assert.equal(webDisabled.status, 200, webDisabled.raw);
    assert.equal(webDisabled.body.skipped, true);
    assert.equal(webDisabled.body.reason, 'feature_disabled');
    assert.equal(webDisabled.body.feature_id, 'search.external');
    assert.equal(webDisabled.body.total, 0);

    // 9) weekly_ai 停用：带 AI 的周报生成跳过 AI 并写明原因（需先申请 weekly 提权）
    const weeklyOff = await call(app, 'PUT', '/api/admin/features/weekly_ai/experiment', ADMIN_KEY, { scope: 'off' });
    assert.equal(weeklyOff.status, 200, weeklyOff.raw);
    const elev = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '验证 weekly_ai 实验范围',
      purpose: 'weekly',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elev.status, 201, elev.raw);
    const elevHeaders = { 'x-elevation-id': String(elev.body.id) };
    const runDisabled = await call(
      app,
      'POST',
      '/api/admin/maintenance/weekly/run',
      ADMIN_KEY,
      { week_start: '2026-01-05', useAi: true },
      elevHeaders,
    );
    assert.equal(runDisabled.status, 200, runDisabled.raw);
    assert.equal(runDisabled.body.ai_skipped_reason, 'feature_disabled');
    assert.equal(runDisabled.body.report.ai_used, false);
    assert.ok(String(runDisabled.body.report.ai_error ?? '').includes('weekly_ai'));

    // 10) 审计留痕：实验范围变更逐次记录
    const audit = await call(app, 'GET', '/api/admin/audit?module=features', ADMIN_KEY);
    assert.equal(audit.status, 200, audit.raw);
    const actions = (audit.body.entries as Json[]).map((e) => e.action);
    assert.ok(actions.filter((a) => a === 'feature.experiment').length >= 6, `应有多次 feature.experiment 审计：${JSON.stringify(actions)}`);
    const raw = audit.raw;
    assert.ok(!raw.includes(ADMIN_KEY), '审计不得包含 API Key');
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
