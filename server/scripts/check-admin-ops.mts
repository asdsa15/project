/* eslint-disable no-console */
/**
 * §13.3 / §13.5 / §10.6 运维治理离线验收脚本（临时 SQLite，不访问外网）
 *
 * 用法：npx tsx scripts/check-admin-ops.mts
 * 覆盖：
 *  1. 管理员提权：二次确认（API Key 哈希）、用途/范围校验、过期拒绝、续期、撤销/结束生成脱敏 Markdown 摘要；
 *  2. 审计：敏感信息脱敏、按模块查询、Markdown/JSON 导出需要提权 purpose=audit；
 *  3. AI 只读诊断问答：需要提权 purpose=diagnostics，证据不足明确回答未知/证据不足，逐次写审计；
 *  4. 家庭意见箱：成员隔离、管理员 all=1 汇总、状态变更与删除留痕；
 *  5. 每周维护报告：确定性统计、样本不足标记、useAi 提权/LLM 未配置回退、人工审阅、导出；
 *  6. 功能实验范围：off/self/selected/family 语义，停用 sources.fetch 后试抓 skipped 且保留配置，重开恢复。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type Json = Record<string, any>;

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-admin-ops-'));
process.env['DB_PATH'] = join(tmpDir, 'ops.db');
delete process.env['LIFEOS_DB_PATH'];
delete process.env['LIFEOS_UPLOADS_DIR'];
process.env['LIFEOS_BACKUP_DIR'] = join(tmpDir, 'backups');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'check-admin-ops-admin-key-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}
globalThis.fetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb } = await import('../src/db/index.js');

const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
let passed = 0;
const failures: string[] = [];
function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  return Promise.resolve()
    .then(fn)
    .then(() => {
      passed++;
      console.log(`  PASS  ${name}`);
    })
    .catch((err) => {
      const msg = err instanceof Error ? err.message : String(err);
      failures.push(`${name}: ${msg}`);
      console.error(`  FAIL  ${name}\n        ${msg}`);
    });
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}

let app: any;
async function inject(
  method: string,
  url: string,
  key: string,
  payload?: unknown,
  extra: Record<string, string> = {},
): Promise<{ status: number; body: Json; raw: string; contentType: string }> {
  const headers: Record<string, string> = { 'x-api-key': key, ...extra };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method: method as 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE',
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
  return { status: res.statusCode, body, raw: res.body, contentType: String(res.headers['content-type'] ?? '') };
}

try {
  bootstrapAdmin();
  app = await buildApp();
  const me = await inject('GET', '/api/me', ADMIN_KEY);
  const adminId = String(me.body.member?.id ?? '');
  const addB = await inject('POST', '/api/members', ADMIN_KEY, { name: '成员乙', role: 'member' });
  assert.equal(addB.status, 201);
  const bId = String(addB.body.id);
  const bKey = String(addB.body.api_key);

  section('1. 管理员提权与审计');
  await check('非管理员不能申请/查看提权与审计（403）', async () => {
    for (const [m, u, p] of [
      ['POST', '/api/admin/elevation', { reason: 'x', purpose: 'audit', confirm_api_key: bKey }],
      ['GET', '/api/admin/elevation', undefined],
      ['GET', '/api/admin/audit', undefined],
      ['GET', '/api/admin/audit/export', undefined],
      ['POST', '/api/admin/diagnostics/ask', { question: '最慢接口' }],
    ] as Array<[string, string, unknown]>) {
      const r = await inject(m, u, bKey, p);
      assert.equal(r.status, 403, `${m} ${u}: ${r.status}`);
      assert.equal(r.body.error, 'forbidden');
    }
  });
  await check('二次确认失败 403 confirm_failed；参数校验 400', async () => {
    const badConfirm = await inject('POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '排查',
      purpose: 'audit',
      confirm_api_key: bKey,
    });
    assert.equal(badConfirm.status, 403);
    assert.equal(badConfirm.body.error, 'confirm_failed');
    assert.equal((await inject('POST', '/api/admin/elevation', ADMIN_KEY, { reason: '', purpose: 'audit', confirm_api_key: ADMIN_KEY })).status, 400);
    assert.equal(
      (await inject('POST', '/api/admin/elevation', ADMIN_KEY, { reason: 'x', purpose: 'audit', ttl_minutes: 31, confirm_api_key: ADMIN_KEY })).status,
      400,
    );
  });
  let auditElevId = '';
  let diagElevId = '';
  await check('申请提权（默认 30 分钟）；响应不回显 API Key；未携带会话头 403 elevation_required', async () => {
    const res = await inject('POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '导出审计核对',
      purpose: 'audit',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(res.status, 201, res.raw);
    assert.equal(res.body.ttl_minutes, 30);
    assert.equal(res.body.status, 'active');
    assert.ok(!res.raw.includes(ADMIN_KEY));
    auditElevId = String(res.body.id);
    const res2 = await inject('POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '只读诊断',
      purpose: 'diagnostics',
      target_scope: 'diagnostics',
      ttl_minutes: 10,
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(res2.status, 201);
    diagElevId = String(res2.body.id);
    const missing = await inject('GET', '/api/admin/audit/export', ADMIN_KEY);
    assert.equal(missing.status, 403);
    assert.equal(missing.body.error, 'elevation_required');
    const wrongPurpose = await inject('GET', '/api/admin/audit/export', ADMIN_KEY, undefined, { 'x-elevation-id': diagElevId });
    assert.equal(wrongPurpose.status, 403);
    assert.equal(wrongPurpose.body.error, 'elevation_scope_mismatch');
  });
  await check('审计导出（JSON/Markdown）需要提权且脱敏；导出动作本身留痕', async () => {
    const jsonRes = await inject('GET', '/api/admin/audit/export?format=json', ADMIN_KEY, undefined, { 'x-elevation-id': auditElevId });
    assert.equal(jsonRes.status, 200, jsonRes.raw);
    assert.equal(jsonRes.body.redacted, true);
    assert.ok(jsonRes.body.entries.some((e: Json) => e.action === 'audit.export'));
    assert.ok(!jsonRes.raw.includes(ADMIN_KEY));
    const mdRes = await inject('GET', '/api/admin/audit/export?format=md', ADMIN_KEY, undefined, { 'x-elevation-id': auditElevId });
    assert.equal(mdRes.status, 200, mdRes.raw);
    assert.ok(mdRes.contentType.includes('text/markdown'));
    assert.ok(mdRes.raw.includes('# 管理员审计导出（脱敏）'));
    assert.ok(mdRes.raw.includes('提权原因：导出审计核对'));
    assert.ok(!mdRes.raw.includes(ADMIN_KEY));
  });
  await check('过期拒绝、续期恢复、撤销后立即失效并返回脱敏摘要；结束会话存储摘要', async () => {
    const db = (await import('../src/db/index.js')).getDb();
    db.prepare(`UPDATE admin_elevations SET expires_at = ? WHERE id = ?`).run(new Date(Date.now() - 1000).toISOString(), auditElevId);
    const expired = await inject('GET', '/api/admin/audit/export', ADMIN_KEY, undefined, { 'x-elevation-id': auditElevId });
    assert.equal(expired.status, 403);
    assert.equal(expired.body.error, 'elevation_expired');
    const renew = await inject('POST', `/api/admin/elevation/${auditElevId}/renew`, ADMIN_KEY, {
      confirm_api_key: ADMIN_KEY,
      ttl_minutes: 5,
    });
    assert.equal(renew.status, 200, renew.raw);
    assert.equal(renew.body.elevation.remaining_minutes, 5);
    const revoke = await inject('DELETE', `/api/admin/elevation/${auditElevId}`, ADMIN_KEY);
    assert.equal(revoke.status, 200, revoke.raw);
    assert.ok(String(revoke.body.summary_md).includes('管理员提权会话摘要（脱敏）'));
    assert.ok(String(revoke.body.summary_md).includes('elevation.revoke'));
    const after = await inject('GET', '/api/admin/audit/export', ADMIN_KEY, undefined, { 'x-elevation-id': auditElevId });
    assert.equal(after.status, 403);
    assert.equal(after.body.error, 'elevation_revoked');
    const endRes = await inject('POST', `/api/admin/elevation/${diagElevId}/end`, ADMIN_KEY);
    assert.equal(endRes.status, 200, endRes.raw);
    assert.ok(String(endRes.body.summary_md).includes('当前状态：ended'));
    const stored = db
      .prepare(`SELECT summary FROM admin_audit_log WHERE elevation_id = ? AND action = 'elevation.summary' ORDER BY id DESC LIMIT 1`)
      .get(diagElevId) as { summary?: string } | undefined;
    assert.ok(stored?.summary?.includes('管理员提权会话摘要（脱敏）'));
  });

  section('2. AI 只读诊断问答（需提权 purpose=diagnostics）');
  await check('新会话：证据不足回答未知/证据不足；逐次写审计；不支持的问题不猜测', async () => {
    const elev = await inject('POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '只读诊断复测',
      purpose: 'diagnostics',
      target_scope: 'diagnostics',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elev.status, 201, elev.raw);
    const headers = { 'x-elevation-id': String(elev.body.id) };
    const noElev = await inject('POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '最慢接口' });
    assert.equal(noElev.status, 403);
    assert.equal(noElev.body.error, 'elevation_required');

    const sync = await inject('POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '哪项同步失败' }, headers);
    assert.equal(sync.status, 200, sync.raw);
    assert.equal(sync.body.evidence_status, 'insufficient');
    assert.ok(String(sync.body.answer).includes('证据不足'));

    const unsupported = await inject('POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '帮我预测下周股价' }, headers);
    assert.equal(unsupported.status, 200, unsupported.raw);
    assert.equal(unsupported.body.supported, false);
    assert.ok(String(unsupported.body.answer).includes('未知'));

    const backup = await inject('POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '备份状态' }, headers);
    assert.equal(backup.status, 200, backup.raw);
    assert.equal(backup.body.topic, 'backup');

    const audit = await inject('GET', '/api/admin/audit?module=diagnostics', ADMIN_KEY);
    assert.equal(audit.status, 200);
    assert.equal((audit.body.entries as Json[]).filter((e) => e.action === 'diagnostics.ask').length, 3);
    assert.ok(!audit.raw.includes(ADMIN_KEY));
    // 结束后拒绝继续读取
    const end = await inject('POST', `/api/admin/elevation/${elev.body.id}/end`, ADMIN_KEY);
    assert.equal(end.status, 200);
    const afterEnd = await inject('POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '备份状态' }, headers);
    assert.equal(afterEnd.status, 403);
    assert.equal(afterEnd.body.error, 'elevation_revoked');
  });

  section('3. 家庭意见箱');
  let fbId = '';
  await check('校验/脱敏/成员隔离/管理员汇总与状态变更/软删审计', async () => {
    assert.equal((await inject('POST', '/api/feedback', bKey, { category: 'fault' })).status, 400);
    assert.equal((await inject('POST', '/api/feedback', bKey, { category: 'bad', text: 'x' })).status, 400);
    assert.equal((await inject('POST', '/api/feedback', bKey, { category: 'fault', text: 'x', api_key: 'lof_nope_1234567890' })).status, 400);
    const created = await inject('POST', '/api/feedback', bKey, {
      category: 'fault',
      text: '同步失败 token=lof_secret_0123456789abcdef',
      page: 'sync',
      app_version: '2.2.0',
    });
    assert.equal(created.status, 201, created.raw);
    assert.ok(!created.raw.includes('lof_secret_0123456789abcdef'));
    assert.ok(String(created.body.feedback.text).includes('[REDACTED]'));
    fbId = String(created.body.feedback.id);
    const own = await inject('GET', '/api/feedback?all=1', bKey);
    assert.equal(own.body.scope, 'own');
    assert.equal((own.body.feedback as Json[]).length, 1);
    const all = await inject('GET', '/api/feedback?all=1', ADMIN_KEY);
    assert.equal(all.body.scope, 'all');
    assert.equal((all.body.feedback as Json[])[0].owner_name, '成员乙');
    assert.equal((await inject('PATCH', `/api/feedback/${fbId}`, bKey, { status: 'triaged' })).status, 403);
    const patched = await inject('PATCH', `/api/feedback/${fbId}`, ADMIN_KEY, { status: 'triaged' });
    assert.equal(patched.status, 200, patched.raw);
    assert.equal(patched.body.feedback.status, 'triaged');
    const audit = await inject('GET', '/api/admin/audit?module=feedback', ADMIN_KEY);
    assert.ok((audit.body.entries as Json[]).some((e) => e.action === 'feedback.status'));
    const del = await inject('DELETE', `/api/feedback/${fbId}`, ADMIN_KEY);
    assert.equal(del.status, 200, del.raw);
    const auditDel = await inject('GET', '/api/admin/audit?module=feedback&action=feedback.delete', ADMIN_KEY);
    assert.ok((auditDel.body.entries as Json[]).some((e) => String(e.target_scope).includes(fbId)));
  });

  section('4. 每周维护报告');
  let reportId = '';
  await check('确定性运行、提权/LLM 回退、暂停/审阅/导出与审计', async () => {
    const det = await inject('POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, { week_start: '2026-01-05' });
    assert.equal(det.status, 200, det.raw);
    assert.equal(det.body.report.ai_used, false);
    assert.equal(det.body.report.stats.sample.sufficient, false);
    reportId = String(det.body.report.id);
    const noElev = await inject('POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, { week_start: '2026-01-05', useAi: true });
    assert.equal(noElev.status, 403);
    assert.equal(noElev.body.error, 'elevation_required');
    const elev = await inject('POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '周报 AI 流程验收',
      purpose: 'weekly',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elev.status, 201, elev.raw);
    const headers = { 'x-elevation-id': String(elev.body.id) };
    const noLlm = await inject('POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, { week_start: '2026-01-05', useAi: true }, headers);
    assert.equal(noLlm.status, 200, noLlm.raw);
    assert.equal(noLlm.body.ai_skipped_reason, 'insufficient_sample');
    const pause = await inject('PATCH', '/api/admin/maintenance/weekly/settings', ADMIN_KEY, { paused: true });
    assert.equal(pause.body.settings.paused, true);
    const paused = await inject('POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, { week_start: '2026-01-05', useAi: true }, headers);
    assert.equal(paused.body.ai_skipped_reason, 'paused');
    await inject('PATCH', '/api/admin/maintenance/weekly/settings', ADMIN_KEY, { paused: false });
    const review = await inject('POST', `/api/admin/maintenance/weekly/${reportId}/review`, ADMIN_KEY, {
      status: 'reviewed',
      notes: '验收审阅',
    });
    assert.equal(review.status, 200, review.raw);
    assert.equal(review.body.report.status, 'reviewed');
    const md = await inject('GET', `/api/admin/maintenance/weekly/${reportId}/export?format=md`, ADMIN_KEY);
    assert.equal(md.status, 200, md.raw);
    assert.ok(md.raw.includes('# LifeOS 每周维护报告'));
    assert.ok(md.contentType.includes('text/markdown'));
    const audit = await inject('GET', '/api/admin/audit?module=weekly', ADMIN_KEY);
    const actions = new Set((audit.body.entries as Json[]).map((e) => e.action));
    for (const a of ['weekly.run', 'weekly.settings', 'weekly.review', 'weekly.export']) {
      assert.ok(actions.has(a), `缺少 ${a}`);
    }
    assert.ok(!audit.raw.includes(ADMIN_KEY));
  });

  section('5. 功能实验范围');
  await check('默认开启；off 暂停 sources.fetch 且保留来源配置；family 重开恢复；审计留痕', async () => {
    const exp0 = await inject('GET', '/api/features/experiments', bKey);
    assert.equal(exp0.body.effective['sources.fetch'], true);
    assert.equal('config' in exp0.body, false);
    const src = await inject('POST', '/api/admin/sources', ADMIN_KEY, { kind: 'rss', name: '来源A', url: 'https://example.invalid/a.xml' });
    assert.equal(src.status, 201, src.raw);
    const sid = String(src.body.source.id);
    assert.equal((await inject('PUT', '/api/admin/features/unknown/experiment', ADMIN_KEY, { scope: 'off' })).status, 400);
    assert.equal((await inject('PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, { scope: 'selected', member_ids: [] })).status, 400);
    assert.equal((await inject('PUT', '/api/admin/features/sources.fetch/experiment', bKey, { scope: 'off' })).status, 403);
    const off = await inject('PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, { scope: 'off' });
    assert.equal(off.status, 200, off.raw);
    const testOff = await inject('POST', `/api/admin/sources/${sid}/test`, ADMIN_KEY, { timeout_ms: 500 });
    assert.equal(testOff.status, 200, testOff.raw);
    assert.equal(testOff.body.skipped, true);
    assert.equal(testOff.body.reason, 'feature_disabled');
    const refreshOff = await inject('POST', `/api/admin/sources/${sid}/refresh`, ADMIN_KEY);
    assert.equal(refreshOff.body.skipped, true);
    const list = await inject('GET', '/api/admin/sources', ADMIN_KEY);
    assert.ok((list.body.sources as Json[]).some((s) => s.id === sid && s.url === 'https://example.invalid/a.xml'));
    const self = await inject('PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, { scope: 'self' });
    assert.equal(self.status, 200, self.raw);
    assert.equal((await inject('GET', '/api/features/experiments', bKey)).body.effective['sources.fetch'], false);
    assert.equal((await inject('GET', '/api/features/experiments', ADMIN_KEY)).body.effective['sources.fetch'], true);
    const selected = await inject('PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, {
      scope: 'selected',
      member_ids: [bId],
    });
    assert.equal(selected.status, 200, selected.raw);
    assert.equal((await inject('GET', '/api/features/experiments', bKey)).body.effective['sources.fetch'], true);
    const family = await inject('PUT', '/api/admin/features/sources.fetch/experiment', ADMIN_KEY, { scope: 'family' });
    assert.equal(family.status, 200, family.raw);
    const testBack = await inject('POST', `/api/admin/sources/${sid}/test`, ADMIN_KEY, { timeout_ms: 500 });
    assert.notEqual(testBack.body.skipped, true, '重开后应恢复抓取流程');
    const expAdmin = await inject('GET', '/api/features/experiments', ADMIN_KEY);
    assert.ok((expAdmin.body.config as Json[]).some((c) => c.feature_id === 'sources.fetch' && c.scope === 'family'));
    const audit = await inject('GET', '/api/admin/audit?module=features', ADMIN_KEY);
    assert.ok((audit.body.entries as Json[]).filter((e) => e.action === 'feature.experiment').length >= 4);
    assert.ok(audit.raw.includes('feature.experiment'));
  });
} catch (err) {
  failures.push(`脚本异常：${err instanceof Error ? err.message : String(err)}`);
  console.error(err);
} finally {
  if (app) await app.close();
  closeDb();
  try {
    rmSync(tmpDir, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}

console.log(`\n结果：${passed} 通过，${failures.length} 失败`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f}`);
  process.exit(1);
}
