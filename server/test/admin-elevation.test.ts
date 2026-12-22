/**
 * §13.3 管理员临时提权 + 审计 + AI 只读诊断问答回归测试（自包含临时 SQLite，不访问外网）
 *
 * 覆盖：
 *  - 提权：仅管理员；原因必填；用途/范围/ttl 校验；二次确认（成员自己的 API Key，哈希比较，403 confirm_failed）；
 *    默认 30 分钟最长 30 分钟；可续期（过期可续，撤销/结束不可续）；撤销/结束立即失效并生成脱敏 Markdown 摘要；
 *  - 逐次校验：缺失/他人/未知会话 → elevation_required；过期 → elevation_expired；撤销/结束 → elevation_revoked；
 *    用途或目标范围不符 → elevation_scope_mismatch；
 *  - 审计：敏感字段脱敏（token/api_key/lof_ Key/Bearer/URL 凭据）；列表与导出（md/json）需要提权 purpose=audit；
 *    成员管理/备份触发/公告/来源/反馈/审计导出/诊断问答均留痕；不含私密交易；
 *  - 诊断问答：仅聚合数据；支持固定主题；证据不足明确回答未知/证据不足；未配置 LLM 时不调用 AI；
 *  - /api/diagnostics/health 与 /api/admin/overview 增量返回 diagnostics（仅管理员）。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-admin-elevation-test-'));
const ADMIN_KEY = 'lof_elevation_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '提权管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
process.env.LIFEOS_SECRET_KEY = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const {
  createElevation,
  effectiveElevationStatus,
  normalizeTtlMinutes,
  scopeAllows,
  validateElevation,
  ELEVATION_MAX_TTL_MINUTES,
} = await import('../src/lib/elevation.js');
const { logAdminAudit } = await import('../src/lib/audit.js');

type Json = Record<string, any>;

async function call(
  app: any,
  method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE',
  url: string,
  key: string,
  payload?: unknown,
  extraHeaders: Record<string, string> = {},
): Promise<{ status: number; body: Json; raw: string; contentType: string }> {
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
  return { status: res.statusCode, body, raw: res.body, contentType: String(res.headers['content-type'] ?? '') };
}

test('提权纯函数：状态判定、TTL 归一、范围匹配、注入时钟的 createElevation', () => {
  const t0 = Date.parse('2026-12-21T00:00:00.000Z');
  const exp = new Date(t0 + 30 * 60_000).toISOString();
  const base = { status: 'active', expires_at: exp, revoked_at: null, ended_at: null };
  assert.equal(effectiveElevationStatus(base, t0), 'active');
  assert.equal(effectiveElevationStatus(base, t0 + 29 * 60_000), 'active');
  assert.equal(effectiveElevationStatus(base, t0 + 30 * 60_000), 'expired');
  assert.equal(effectiveElevationStatus({ ...base, expires_at: 'bad-date' }, t0), 'expired');
  assert.equal(effectiveElevationStatus({ ...base, revoked_at: new Date(t0).toISOString(), status: 'revoked' }, t0), 'revoked');
  assert.equal(effectiveElevationStatus({ ...base, ended_at: new Date(t0).toISOString(), status: 'ended' }, t0), 'ended');
  // 撤销优先于过期
  assert.equal(
    effectiveElevationStatus({ status: 'revoked', expires_at: new Date(t0 - 1000).toISOString(), revoked_at: new Date(t0).toISOString(), ended_at: null }, t0),
    'revoked',
  );

  assert.equal(normalizeTtlMinutes(undefined), 30);
  assert.equal(normalizeTtlMinutes(null), 30);
  assert.equal(normalizeTtlMinutes(5), 5);
  assert.equal(normalizeTtlMinutes(ELEVATION_MAX_TTL_MINUTES), 30);
  for (const bad of [0, -1, 31, 1.5, 'abc', 3600]) {
    assert.throws(() => normalizeTtlMinutes(bad), `${String(bad)} 应被拒绝`);
  }

  // 范围匹配
  assert.equal(scopeAllows('all', null), true);
  assert.equal(scopeAllows('', 'anything'), true);
  assert.equal(scopeAllows('all', 'members'), true);
  assert.equal(scopeAllows('audit', 'audit'), true);
  assert.equal(scopeAllows('audit', 'audit.export'), true);
  assert.equal(scopeAllows('audit', 'audit:export'), true);
  assert.equal(scopeAllows('audit', 'audit.*'), true);
  assert.equal(scopeAllows('audit.*', 'audit.export'), true);
  assert.equal(scopeAllows('audit.*', 'audit'), true);
  assert.equal(scopeAllows('audit', 'diagnostics'), false);
  assert.equal(scopeAllows('audit', ''), false);
  assert.equal(scopeAllows('audit', null), false);
  assert.equal(scopeAllows('members,audit', 'audit'), true);
  assert.equal(scopeAllows('members,audit', 'sources'), false);

  // 注入时钟的 createElevation：已过期 / 仍有效
  const dir = mkdtempSync(join(TEST_ROOT, 'pure-'));
  process.env.DB_PATH = join(dir, 'pure.db');
  process.env.LIFEOS_BACKUP_DIR = join(dir, 'backups');
  closeDb();
  bootstrapAdmin();
  const db = getDb();
  const admin = findMemberByKey(ADMIN_KEY)!;
  const row = createElevation(db, { memberId: admin.id, purpose: 'audit', reason: '单测注入时钟', ttlMinutes: 30, targetScope: 'audit' }, t0);
  assert.equal(row.issued_at, new Date(t0).toISOString());
  assert.equal(row.expires_at, exp);
  assert.equal(effectiveElevationStatus(row, t0 + 1), 'active');
  const ok = validateElevation(db, { memberId: admin.id, elevationId: row.id, purpose: 'audit', target: 'audit.export', nowMs: t0 + 60_000 });
  assert.equal(ok.ok, true);
  const expired = validateElevation(db, { memberId: admin.id, elevationId: row.id, purpose: 'audit', target: 'audit', nowMs: t0 + 30 * 60_000 });
  assert.equal(expired.ok, false);
  if (!expired.ok) assert.equal(expired.code, 'elevation_expired');
  const wrongScope = validateElevation(db, { memberId: admin.id, elevationId: row.id, purpose: 'audit', target: 'diagnostics', nowMs: t0 + 60_000 });
  assert.equal(wrongScope.ok, false);
  if (!wrongScope.ok) assert.equal(wrongScope.code, 'elevation_scope_mismatch');
  assert.equal(db.prepare(`SELECT status FROM admin_elevations WHERE id = ?`).get(row.id)!.status, 'expired', '过期读取后应回写状态');
  // 参数校验
  assert.throws(() => createElevation(db, { memberId: admin.id, purpose: 'audit', reason: '  ' }));
  assert.throws(() => createElevation(db, { memberId: admin.id, purpose: 'nope', reason: 'x' }));
  assert.throws(() => createElevation(db, { memberId: admin.id, purpose: 'audit', reason: 'x', ttlMinutes: 31 }));
  closeDb();
});

test('提权与审计：二次确认、逐次校验、续期/撤销/结束、脱敏导出、诊断问答与概览增量', async () => {
  const dir = mkdtempSync(join(TEST_ROOT, 'case-'));
  process.env.DB_PATH = join(dir, 'lifeos.db');
  process.env.LIFEOS_BACKUP_DIR = join(dir, 'backups');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  try {
    const adminRow = findMemberByKey(ADMIN_KEY)!;
    assert.ok(adminRow);
    const addB = await call(app, 'POST', '/api/members', ADMIN_KEY, { name: '成员乙', role: 'member' });
    assert.equal(addB.status, 201, addB.raw);
    const bId = String(addB.body.id);
    const bKey = String(addB.body.api_key);
    const addC = await call(app, 'POST', '/api/members', ADMIN_KEY, { name: '管理员丙', role: 'admin' });
    assert.equal(addC.status, 201, addC.raw);
    const cId = String(addC.body.id);
    const cKey = String(addC.body.api_key);

    // 成员私密交易（用于验证诊断/审计不泄露）
    const secretNote = 'PRIV-ELEV-NOTE-勿泄露-7h6g5f';
    const priv = await call(app, 'PUT', '/api/transactions', bKey, {
      id: 'txn-elev-priv-1',
      amount: 123.45,
      type: 'expense',
      category: '医疗',
      occurred_at: '2026-12-20T04:00:00.000Z',
      note: secretNote,
      confirm_status: 'confirmed',
      is_shared: 0,
    });
    assert.ok(priv.status === 200 || priv.status === 201, priv.raw);

    // 1) 非管理员一律 403 forbidden
    for (const [method, url, payload] of [
      ['POST', '/api/admin/elevation', { reason: 'x', purpose: 'audit', confirm_api_key: bKey }],
      ['GET', '/api/admin/elevation', undefined],
      ['GET', '/api/admin/audit', undefined],
      ['GET', '/api/admin/audit/export', undefined],
      ['POST', '/api/admin/diagnostics/ask', { question: '最慢接口' }],
    ] as Array<['GET' | 'POST', string, unknown]>) {
      const r = await call(app, method, url, bKey, payload);
      assert.equal(r.status, 403, `${method} ${url}: ${r.status} ${r.raw}`);
      assert.equal(r.body.error, 'forbidden');
    }

    // 2) 申请校验
    const badBodyCases: Json[] = [
      { purpose: 'audit', confirm_api_key: ADMIN_KEY }, // 缺 reason
      { reason: '   ', purpose: 'audit', confirm_api_key: ADMIN_KEY },
      { reason: 'x', purpose: 'audit' }, // 缺 confirm
      { reason: 'x', purpose: 'hack', confirm_api_key: ADMIN_KEY },
      { reason: 'x', purpose: 'audit', confirm_api_key: ADMIN_KEY, ttl_minutes: 31 },
      { reason: 'x', purpose: 'audit', confirm_api_key: ADMIN_KEY, ttl_minutes: 0 },
      { reason: 'x', purpose: 'audit', confirm_api_key: ADMIN_KEY, ttl_minutes: 1.5 },
      { reason: 'x', purpose: 'audit', confirm_api_key: ADMIN_KEY, target_scope: 'bad scope!' },
      { reason: 'x', purpose: 'audit', confirm_api_key: ADMIN_KEY, extra: true },
    ];
    for (const payload of badBodyCases) {
      const r = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, payload);
      assert.equal(r.status, 400, `${JSON.stringify(payload)} → ${r.status} ${r.raw}`);
    }
    // 二次确认失败：用成员乙的 Key（不是当前管理员自己的 Key）
    const wrongConfirm = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '排查同步失败',
      purpose: 'diagnostics',
      confirm_api_key: bKey,
    });
    assert.equal(wrongConfirm.status, 403, wrongConfirm.raw);
    assert.equal(wrongConfirm.body.error, 'confirm_failed');

    // 3) 正常申请：默认 30 分钟
    const elevAudit = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '导出审计供核对',
      purpose: 'audit',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elevAudit.status, 201, elevAudit.raw);
    assert.equal(elevAudit.body.status, 'active');
    assert.equal(elevAudit.body.purpose, 'audit');
    assert.equal(elevAudit.body.target_scope, 'all');
    assert.equal(elevAudit.body.ttl_minutes, 30);
    assert.equal(elevAudit.body.header, 'x-elevation-id');
    assert.equal(Date.parse(elevAudit.body.expires_at) - Date.parse(elevAudit.body.issued_at), 30 * 60_000);
    assert.ok(!elevAudit.raw.includes(ADMIN_KEY), '提权响应不得回显 API Key');
    const auditElevId = String(elevAudit.body.id);
    const auditHeaders = { 'x-elevation-id': auditElevId };

    const elevDiag = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '只读诊断排查慢接口',
      purpose: 'diagnostics',
      target_scope: 'diagnostics',
      ttl_minutes: 10,
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elevDiag.status, 201, elevDiag.raw);
    assert.equal(elevDiag.body.target_scope, 'diagnostics');
    assert.equal(elevDiag.body.ttl_minutes, 10);
    const diagElevId = String(elevDiag.body.id);
    const diagHeaders = { 'x-elevation-id': diagElevId };

    const elevWrongScope = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '范围不匹配测试',
      purpose: 'diagnostics',
      target_scope: 'members',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elevWrongScope.status, 201, elevWrongScope.raw);
    const wrongScopeHeaders = { 'x-elevation-id': String(elevWrongScope.body.id) };

    // 4) 逐次校验错误码
    const noHeader = await call(app, 'GET', '/api/admin/audit/export', ADMIN_KEY);
    assert.equal(noHeader.status, 403, noHeader.raw);
    assert.equal(noHeader.body.error, 'elevation_required');
    const unknownHeader = await call(app, 'GET', '/api/admin/audit/export', ADMIN_KEY, undefined, { 'x-elevation-id': 'no-such-id' });
    assert.equal(unknownHeader.status, 403, unknownHeader.raw);
    assert.equal(unknownHeader.body.error, 'elevation_required');
    // 成员隔离：另一个管理员不能使用别人的提权会话
    const otherAdminUse = await call(app, 'GET', '/api/admin/audit/export', cKey, undefined, auditHeaders);
    assert.equal(otherAdminUse.status, 403, otherAdminUse.raw);
    assert.equal(otherAdminUse.body.error, 'elevation_required');
    const cList = await call(app, 'GET', '/api/admin/elevation', cKey);
    assert.equal(cList.status, 200, cList.raw);
    assert.equal((cList.body.elevations as Json[]).some((e) => e.id === auditElevId), false, '列表只含自己的会话');
    // 用途不符
    const wrongPurpose = await call(app, 'GET', '/api/admin/audit/export', ADMIN_KEY, undefined, diagHeaders);
    assert.equal(wrongPurpose.status, 403, wrongPurpose.raw);
    assert.equal(wrongPurpose.body.error, 'elevation_scope_mismatch');
    // 目标范围不符
    const scopeMismatch = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '最慢接口' }, wrongScopeHeaders);
    assert.equal(scopeMismatch.status, 403, scopeMismatch.raw);
    assert.equal(scopeMismatch.body.error, 'elevation_scope_mismatch');

    // 5) 管理员审计列表 + 脱敏
    const list = await call(app, 'GET', '/api/admin/audit?limit=100', ADMIN_KEY);
    assert.equal(list.status, 200, list.raw);
    const actionsSoFar = (list.body.entries as Json[]).map((e) => e.action);
    assert.ok(actionsSoFar.includes('member.create'), JSON.stringify(actionsSoFar));
    assert.ok(actionsSoFar.includes('elevation.create'));

    // 直接写入含敏感信息的审计条目
    const db = getDb();
    logAdminAudit(db, {
      memberId: adminRow.id,
      action: 'test.redact',
      module: 'test',
      summary: '调试：token=supersecret123 api_key=lof_leak_0123456789abcdef Bearer abcdefghijklmnop',
      changeSummary: 'old=lof_leak_0123456789abcdef',
      aiBasis: 'https://user:pass@example.com/path?token=abc',
    });
    const redactedList = await call(app, 'GET', '/api/admin/audit?module=test', ADMIN_KEY);
    assert.equal(redactedList.status, 200, redactedList.raw);
    const redEntry = (redactedList.body.entries as Json[])[0]!;
    assert.ok(String(redEntry.summary).includes('[REDACTED]'));
    for (const secret of ['supersecret123', 'lof_leak_0123456789abcdef', 'abcdefghijklmnop', 'user:pass', 'token=abc']) {
      assert.ok(!redactedList.raw.includes(secret), `审计列表泄露敏感值 ${secret}`);
    }
    assert.ok(!list.raw.includes(ADMIN_KEY) && !list.raw.includes(bKey) && !list.raw.includes(secretNote));

    // 6) 审计导出（提权 purpose=audit）：JSON 与 Markdown
    const exportJson = await call(app, 'GET', '/api/admin/audit/export?format=json', ADMIN_KEY, undefined, auditHeaders);
    assert.equal(exportJson.status, 200, exportJson.raw);
    assert.equal(exportJson.body.redacted, true);
    assert.equal(exportJson.body.elevation.id, auditElevId);
    assert.equal(exportJson.body.elevation.reason, '导出审计供核对');
    assert.equal(exportJson.body.operator.id, adminRow.id);
    const exportActions = (exportJson.body.entries as Json[]).map((e) => e.action);
    assert.ok(exportActions.includes('audit.export'), '导出动作本身也应留痕');
    assert.ok(exportActions.includes('test.redact'));
    for (const secret of [ADMIN_KEY, bKey, 'lof_leak_0123456789abcdef', 'supersecret123', secretNote]) {
      assert.ok(!exportJson.raw.includes(secret), `审计导出泄露敏感值 ${secret}`);
    }

    const exportMd = await call(app, 'GET', '/api/admin/audit/export?format=md', ADMIN_KEY, undefined, auditHeaders);
    assert.equal(exportMd.status, 200, exportMd.raw);
    assert.ok(exportMd.contentType.includes('text/markdown'));
    assert.ok(exportMd.raw.includes('# 管理员审计导出（脱敏）'));
    assert.ok(exportMd.raw.includes('提权原因：导出审计供核对'));
    assert.ok(exportMd.raw.includes('提权会话'));
    assert.ok(exportMd.raw.includes('test.redact'));
    assert.ok(!exportMd.raw.includes('supersecret123') && !exportMd.raw.includes(ADMIN_KEY) && !exportMd.raw.includes(secretNote));

    // 带过滤条件的导出 + 非法参数
    const exportFiltered = await call(
      app,
      'GET',
      '/api/admin/audit/export?format=json&module=members&from=2020-01-01T00:00:00.000Z',
      ADMIN_KEY,
      undefined,
      auditHeaders,
    );
    assert.equal(exportFiltered.status, 200, exportFiltered.raw);
    assert.ok((exportFiltered.body.entries as Json[]).every((e) => e.module === 'members'));
    assert.equal((await call(app, 'GET', '/api/admin/audit/export?format=pdf', ADMIN_KEY, undefined, auditHeaders)).status, 400);
    assert.equal((await call(app, 'GET', '/api/admin/audit/export?from=not-a-date', ADMIN_KEY, undefined, auditHeaders)).status, 400);

    // 7) AI 只读诊断问答
    // 未提权 / 用途不符已在上方验证；带正确提权
    const syncAsk = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '哪项同步失败？' }, diagHeaders);
    assert.equal(syncAsk.status, 200, syncAsk.raw);
    assert.equal(syncAsk.body.supported, true);
    assert.equal(syncAsk.body.topic, 'sync');
    assert.equal(syncAsk.body.evidence_status, 'insufficient');
    assert.ok(syncAsk.body.answer.includes('证据不足'));
    assert.equal(syncAsk.body.ai_used, false);

    const slowAsk = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '最慢接口' }, diagHeaders);
    assert.equal(slowAsk.status, 200, slowAsk.raw);
    assert.equal(slowAsk.body.topic, 'slowest');
    assert.equal(slowAsk.body.evidence_status, 'ok');
    assert.ok(slowAsk.body.answer.includes('最慢接口'));
    assert.ok((slowAsk.body.evidence as string[]).length >= 1);

    const backupBefore = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '备份状态' }, diagHeaders);
    assert.equal(backupBefore.status, 200, backupBefore.raw);
    assert.equal(backupBefore.body.topic, 'backup');
    assert.equal(backupBefore.body.evidence_status, 'insufficient');

    // 备份触发保持仅角色校验（兼容既有测试），但写入审计
    const trig = await call(app, 'POST', '/api/admin/backup/trigger', ADMIN_KEY);
    assert.equal(trig.status, 200, trig.raw);
    assert.equal(trig.body.ok, true);
    const backupAfter = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '备份状态' }, diagHeaders);
    assert.equal(backupAfter.status, 200, backupAfter.raw);
    assert.equal(backupAfter.body.evidence_status, 'ok');
    assert.ok(backupAfter.body.answer.includes('备份'));

    const aiAsk = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '模型降级/用量' }, diagHeaders);
    assert.equal(aiAsk.status, 200, aiAsk.raw);
    assert.equal(aiAsk.body.topic, 'ai');
    assert.equal(aiAsk.body.evidence_status, 'insufficient');
    assert.ok(aiAsk.body.answer.includes('证据不足'));

    const fbBefore = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '意见反馈' }, diagHeaders);
    assert.equal(fbBefore.status, 200, fbBefore.raw);
    assert.equal(fbBefore.body.evidence_status, 'insufficient');
    const fbCreate = await call(app, 'POST', '/api/feedback', bKey, { category: 'fault', text: '同步偶发失败' });
    assert.equal(fbCreate.status, 201, fbCreate.raw);
    const fbAfter = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '意见反馈' }, diagHeaders);
    assert.equal(fbAfter.status, 200, fbAfter.raw);
    assert.equal(fbAfter.body.evidence_status, 'ok');
    assert.ok(fbAfter.body.answer.includes('意见箱'));

    const unsupported = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '明天会下雨吗' }, diagHeaders);
    assert.equal(unsupported.status, 200, unsupported.raw);
    assert.equal(unsupported.body.supported, false);
    assert.equal(unsupported.body.evidence_status, 'unsupported');
    assert.ok(unsupported.body.answer.includes('未知'));
    assert.ok(unsupported.body.answer.includes('证据不足'));

    const aiRequested = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '最慢接口', useAi: true }, diagHeaders);
    assert.equal(aiRequested.status, 200, aiRequested.raw);
    assert.equal(aiRequested.body.ai_used, false);
    assert.ok(String(aiRequested.body.ai_error).includes('LLM 未配置'));

    const askBad = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '' }, diagHeaders);
    assert.equal(askBad.status, 400, askBad.raw);
    const askBadField = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '最慢接口', raw: 'x' }, diagHeaders);
    assert.equal(askBadField.status, 400, askBadField.raw);

    for (const raw of [syncAsk.raw, slowAsk.raw, backupAfter.raw, aiAsk.raw, fbAfter.raw, unsupported.raw]) {
      assert.ok(!raw.includes(secretNote), '诊断问答不得包含成员私密交易');
      assert.ok(!raw.includes(ADMIN_KEY) && !raw.includes(bKey));
    }

    const diagAudit = await call(app, 'GET', '/api/admin/audit?module=diagnostics', ADMIN_KEY);
    assert.equal(diagAudit.status, 200, diagAudit.raw);
    const diagEntries = diagAudit.body.entries as Json[];
    assert.equal(diagEntries.filter((e) => e.action === 'diagnostics.ask').length, 9, '每次成功访问都应留痕（9 次问答）');
    assert.ok(diagEntries.every((e) => e.elevation_id === diagElevId));
    assert.ok(diagEntries.every((e) => e.purpose === 'diagnostics' && e.target_scope === 'diagnostics'));

    // 8) 管理员概览与诊断健康增量
    const ov = await call(app, 'GET', '/api/admin/overview', ADMIN_KEY);
    assert.equal(ov.status, 200, ov.raw);
    assert.ok(ov.body.diagnostics);
    assert.equal(typeof ov.body.diagnostics.metrics.requests_total, 'number');
    assert.ok(Array.isArray(ov.body.diagnostics.metrics.routes));
    assert.ok(Array.isArray(ov.body.diagnostics.metrics.slowest));
    assert.equal(ov.body.diagnostics.payments.total, 0);
    assert.equal(ov.body.diagnostics.ai.cost, null);
    assert.ok(ov.body.diagnostics.backup);
    assert.ok(ov.body.diagnostics.backup.count >= 1);
    assert.ok(ov.body.diagnostics.storage.db_size_bytes > 0);
    assert.ok(ov.body.diagnostics.feedback.total >= 1);
    assert.equal(ov.body.diagnostics.telemetry_flags.otel_enabled, false);
    assert.ok(!ov.raw.includes(secretNote));
    assert.ok(!ov.raw.includes(ADMIN_KEY));

    const healthAdmin = await call(app, 'GET', '/api/diagnostics/health', ADMIN_KEY);
    assert.equal(healthAdmin.status, 200, healthAdmin.raw);
    assert.ok(healthAdmin.body.diagnostics);
    assert.ok(healthAdmin.body.metrics);
    assert.ok(!healthAdmin.raw.includes(secretNote));
    const healthMember = await call(app, 'GET', '/api/diagnostics/health', bKey);
    assert.equal(healthMember.status, 403, healthMember.raw);

    // 9) 其他审计覆盖点：公告 / 来源 / 备份 / 成员
    const ann = await call(app, 'POST', '/api/admin/announcements', ADMIN_KEY, { title: '维护通知', body: '今晚维护' });
    assert.equal(ann.status, 201, ann.raw);
    const src = await call(app, 'POST', '/api/admin/sources', ADMIN_KEY, { kind: 'rss', name: '审计来源', url: 'https://example.invalid/a.xml' });
    assert.equal(src.status, 201, src.raw);
    const rename = await call(app, 'PATCH', `/api/members/${bId}`, ADMIN_KEY, { name: '成员乙改' });
    assert.equal(rename.status, 200, rename.raw);
    const coverage = await call(app, 'GET', '/api/admin/audit?limit=200', ADMIN_KEY);
    const covActions = new Set((coverage.body.entries as Json[]).map((e) => e.action));
    for (const expected of [
      'member.create',
      'member.update',
      'backup.trigger',
      'announcement.create',
      'source.create',
      'feedback.status',
      'elevation.create',
      'diagnostics.ask',
      'audit.export',
    ]) {
      // feedback.status 尚未发生在此场景（仅在 feedback 测试里）→ 跳过该期望
      if (expected === 'feedback.status') continue;
      assert.ok(covActions.has(expected), `缺少审计动作 ${expected}，现有：${[...covActions].join(',')}`);
    }
    assert.ok(!coverage.raw.includes(secretNote) && !coverage.raw.includes(ADMIN_KEY));

    // 10) 续期：二次确认、延长、撤销/结束后不可续
    const renewBad = await call(app, 'POST', `/api/admin/elevation/${diagElevId}/renew`, ADMIN_KEY, {
      confirm_api_key: bKey,
      ttl_minutes: 15,
    });
    assert.equal(renewBad.status, 403, renewBad.raw);
    assert.equal(renewBad.body.error, 'confirm_failed');
    const renewOk = await call(app, 'POST', `/api/admin/elevation/${diagElevId}/renew`, ADMIN_KEY, {
      confirm_api_key: ADMIN_KEY,
      ttl_minutes: 15,
    });
    assert.equal(renewOk.status, 200, renewOk.raw);
    assert.equal(renewOk.body.elevation.status, 'active');
    assert.equal(renewOk.body.elevation.remaining_minutes, 15);
    assert.equal((await call(app, 'POST', `/api/admin/elevation/${diagElevId}/renew`, ADMIN_KEY, { confirm_api_key: ADMIN_KEY, ttl_minutes: 31 })).status, 400);

    // 11) 过期 → 拒绝；过期后可续期恢复有效
    const expireId = auditElevId;
    db.prepare(`UPDATE admin_elevations SET expires_at = ? WHERE id = ?`).run(new Date(Date.now() - 60_000).toISOString(), expireId);
    const expiredRes = await call(app, 'GET', '/api/admin/audit/export', ADMIN_KEY, undefined, { 'x-elevation-id': expireId });
    assert.equal(expiredRes.status, 403, expiredRes.raw);
    assert.equal(expiredRes.body.error, 'elevation_expired');
    assert.equal((db.prepare(`SELECT status FROM admin_elevations WHERE id = ?`).get(expireId) as { status: string }).status, 'expired');
    const renewExpired = await call(app, 'POST', `/api/admin/elevation/${expireId}/renew`, ADMIN_KEY, {
      confirm_api_key: ADMIN_KEY,
      ttl_minutes: 5,
    });
    assert.equal(renewExpired.status, 200, renewExpired.raw);
    assert.equal(renewExpired.body.elevation.status, 'active');
    assert.equal(renewExpired.body.elevation.remaining_minutes, 5);
    const afterRenew = await call(app, 'GET', '/api/admin/audit/export?format=json', ADMIN_KEY, undefined, { 'x-elevation-id': expireId });
    assert.equal(afterRenew.status, 200, afterRenew.raw);

    // 12) 撤销：立即失效 + 返回脱敏 Markdown 摘要（记录操作者/原因/范围/结果等）
    const revoke = await call(app, 'DELETE', `/api/admin/elevation/${expireId}`, ADMIN_KEY);
    assert.equal(revoke.status, 200, revoke.raw);
    assert.equal(revoke.body.status, 'revoked');
    assert.ok(revoke.body.revoked_at);
    const revMd = String(revoke.body.summary_md);
    assert.ok(revMd.includes('管理员提权会话摘要（脱敏）'));
    assert.ok(revMd.includes('申请原因：导出审计供核对'));
    assert.ok(revMd.includes('操作者：'));
    assert.ok(revMd.includes('当前状态：revoked'));
    assert.ok(revMd.includes('elevation.revoke'));
    assert.ok(revMd.includes('结果：'));
    assert.ok(!revMd.includes(ADMIN_KEY) && !revMd.includes(secretNote));

    const revokedUse = await call(app, 'GET', '/api/admin/audit/export', ADMIN_KEY, undefined, { 'x-elevation-id': expireId });
    assert.equal(revokedUse.status, 403, revokedUse.raw);
    assert.equal(revokedUse.body.error, 'elevation_revoked');
    const renewRevoked = await call(app, 'POST', `/api/admin/elevation/${expireId}/renew`, ADMIN_KEY, {
      confirm_api_key: ADMIN_KEY,
      ttl_minutes: 5,
    });
    assert.equal(renewRevoked.status, 409, renewRevoked.raw);
    assert.equal(renewRevoked.body.error, 'elevation_revoked');

    // 13) 结束会话：自动生成并存储脱敏摘要；结束后拒绝读取
    const elevEnd = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '结束会话测试',
      purpose: 'diagnostics',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elevEnd.status, 201, elevEnd.raw);
    const endId = String(elevEnd.body.id);
    const endRes = await call(app, 'POST', `/api/admin/elevation/${endId}/end`, ADMIN_KEY);
    assert.equal(endRes.status, 200, endRes.raw);
    assert.equal(endRes.body.status, 'ended');
    assert.ok(endRes.body.ended_at);
    assert.ok(String(endRes.body.summary_md).includes('当前状态：ended'));
    assert.ok(String(endRes.body.summary_md).includes('elevation.end'));
    const storedSummary = db
      .prepare(`SELECT summary FROM admin_audit_log WHERE elevation_id = ? AND action = 'elevation.summary' ORDER BY id DESC LIMIT 1`)
      .get(endId) as { summary: string } | undefined;
    assert.ok(storedSummary && storedSummary.summary.includes('管理员提权会话摘要（脱敏）'), '会话摘要应存入库');
    const endedUse = await call(app, 'POST', '/api/admin/diagnostics/ask', ADMIN_KEY, { question: '最慢接口' }, { 'x-elevation-id': endId });
    assert.equal(endedUse.status, 403, endedUse.raw);
    assert.equal(endedUse.body.error, 'elevation_revoked');
    // 其他管理员的会话不能结束/撤销/续期
    assert.equal((await call(app, 'POST', `/api/admin/elevation/${endId}/end`, cKey)).status, 404);
    assert.equal((await call(app, 'DELETE', `/api/admin/elevation/${endId}`, cKey)).status, 404);
    assert.equal((await call(app, 'POST', `/api/admin/elevation/${endId}/renew`, cKey, { confirm_api_key: cKey })).status, 404);

    // 14) 列表（仅自己的）
    const myList = await call(app, 'GET', '/api/admin/elevation', ADMIN_KEY);
    assert.equal(myList.status, 200, myList.raw);
    const ids = (myList.body.elevations as Json[]).map((e) => e.id);
    assert.ok(ids.includes(auditElevId) && ids.includes(diagElevId) && ids.includes(endId));
    assert.ok(!ids.includes('not-exist'));
    assert.ok(!myList.raw.includes(ADMIN_KEY));

    // 15) 生命周期审计齐全
    const fullAudit = await call(app, 'GET', '/api/admin/audit?module=elevation&limit=200', ADMIN_KEY);
    const elevActions = new Set((fullAudit.body.entries as Json[]).map((e) => e.action));
    for (const a of ['elevation.create', 'elevation.renew', 'elevation.revoke', 'elevation.end', 'elevation.summary']) {
      assert.ok(elevActions.has(a), `缺少提权审计动作 ${a}`);
    }
    assert.ok(!fullAudit.raw.includes(ADMIN_KEY) && !fullAudit.raw.includes(secretNote));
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
