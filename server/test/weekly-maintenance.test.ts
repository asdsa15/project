/**
 * §13.5 每周维护报告回归测试（自包含临时 SQLite；AI 调用使用本地假 fetch，不访问外网）
 *
 * 覆盖：
 *  - buildWeeklyStats 确定性（同一 nowMs 两次结果一致）、样本不足标记、充足样本判定、重复反馈识别；
 *  - 隐私：报告（JSON/Markdown）不含成员交易备注、聊天正文、位置或密钥；
 *  - 权限：非管理员 403；useAi=true 未提权 → 403 elevation_required；
 *  - 未配置 LLM → 回退确定性统计并写明 ai_error；样本不足跳过 AI；
 *  - 模拟已配置 LLM：AI 成功生成假设（脱敏）；AI 返回非法 JSON → 回退确定性；
 *  - 暂停设置：paused 时 useAi 跳过 AI 并写明原因；
 *  - 人工审阅（draft/reviewed + notes）、导出 md/json、审计留痕；
 *  - CLI：scripts/weekly-report.mts --run/--export（独立临时 DB）。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { execFileSync } from 'node:child_process';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-weekly-maint-test-'));
const ADMIN_KEY = 'lof_weekly_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '周报管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
process.env.LIFEOS_SECRET_KEY = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY', 'FEATURE_MODEL_MAP']) {
  process.env[k] = '';
}

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { metrics } = await import('../src/lib/metrics.js');
const { reloadLlmLayer, isLlmConfigured } = await import('../src/lib/llm.js');
const {
  buildWeeklyStats,
  normalizeWeekStart,
  renderWeeklyReportMarkdown,
  sanitizeWeeklyAiSummary,
  sanitizeFeedbackSample,
} = await import('../src/lib/weekly-maintenance.js');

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

test('weekly 纯函数：week 归一、脱敏、AI 输出清洗', () => {
  assert.equal(normalizeWeekStart('2026-01-05'), '2026-01-05');
  assert.throws(() => normalizeWeekStart('2026-13-01'));
  assert.throws(() => normalizeWeekStart('2026/01/05'));
  // 2026-01-07 是周三（北京时间）→ 本周一 2026-01-05
  const wed = Date.parse('2026-01-07T04:00:00+08:00');
  assert.equal(normalizeWeekStart(null, wed), '2026-01-05');
  // 周日 2026-01-11 → 仍归 2026-01-05 周
  assert.equal(normalizeWeekStart(null, Date.parse('2026-01-11T23:00:00+08:00')), '2026-01-05');
  // 周一 2026-01-12 00:30 → 2026-01-12
  assert.equal(normalizeWeekStart(null, Date.parse('2026-01-12T00:30:00+08:00')), '2026-01-12');

  assert.ok(!sanitizeFeedbackSample('api_key=lof_abcdefghijk123456').includes('lof_abcdefghijk123456'));
  const ok = sanitizeWeeklyAiSummary(
    {
      causes: ['可能原因：同步失败'],
      evidence: ['5xx=1'],
      minimal_validation: ['重试同步'],
      existing_features: ['诊断页'],
      next_week_suggestions: ['观察一周'],
      confidence: 'HIGH',
      sample_note: '样本充足',
    },
    'fake',
  );
  assert.ok(ok);
  assert.equal(ok!.confidence, 'high');
  assert.equal(sanitizeWeeklyAiSummary({ foo: 1 }, null), null);
  const onlyNoise = sanitizeWeeklyAiSummary({ causes: 'not-array', confidence: 'weird' }, null);
  assert.equal(onlyNoise, null);
});

test('每周维护报告：确定性统计、隐私、提权/AI 回退、暂停、审阅、导出、审计', async () => {
  const dir = mkdtempSync(join(TEST_ROOT, 'case-'));
  process.env.DB_PATH = join(dir, 'lifeos.db');
  process.env.LIFEOS_BACKUP_DIR = join(dir, 'backups');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  const restoreFetch = globalThis.fetch;
  try {
    const adminRow = findMemberByKey(ADMIN_KEY);
    assert.ok(adminRow);
    const addB = await call(app, 'POST', '/api/members', ADMIN_KEY, { name: '成员乙', role: 'member' });
    assert.equal(addB.status, 201, addB.raw);
    const bKey = String(addB.body.api_key);
    const db = getDb();

    const nowMs = Date.now();
    const currentWeek = normalizeWeekStart(null, nowMs);
    const emptyWeek = '2026-01-05';

    // ---- 1) 确定性统计 + 样本不足 ----
    metrics.reset();
    const emptyStatsA = buildWeeklyStats(db, { weekStart: emptyWeek, nowMs });
    const emptyStatsB = buildWeeklyStats(db, { weekStart: emptyWeek, nowMs });
    // 磁盘剩余空间随系统并发读写变化，确定性对比时忽略这两个实时字段
    const stripVolatileDisk = (s: any) => ({
      ...s,
      capacity: { ...s.capacity, disk_free_bytes: null, disk_used_pct: null },
    });
    assert.deepEqual(stripVolatileDisk(emptyStatsA), stripVolatileDisk(emptyStatsB), '同一 nowMs 下确定性统计应完全一致');
    assert.equal(emptyStatsA.sample.sufficient, false);
    assert.ok(emptyStatsA.sample.sample_note.includes('样本不足'));
    assert.equal(emptyStatsA.week_start, emptyWeek);
    assert.equal(emptyStatsA.week_end, '2026-01-11');
    assert.equal(emptyStatsA.feedback.total_week, 0);
    assert.equal(emptyStatsA.privacy.includes('不含交易'), true);

    // ---- 2) 隐私边界：成员私密交易/聊天不得进入周报 ----
    const secretTxnNote = 'SECRET-TXN-NOTE-勿入周报-9f8e7d';
    const secretChat = 'SECRET-CHAT-CONTENT-勿入周报-1a2b3c';
    const txn = await call(app, 'PUT', '/api/transactions', bKey, {
      id: 'txn-secret-weekly-1',
      amount: 66.6,
      type: 'expense',
      category: '医疗',
      occurred_at: nowIso(),
      note: secretTxnNote,
      confirm_status: 'confirmed',
      is_shared: 0,
    });
    assert.ok(txn.status === 200 || txn.status === 201, txn.raw);
    const ts = nowIso();
    db.prepare(
      `INSERT INTO family_messages (id, owner_id, author_name, content, created_at, updated_at, change_seq)
       VALUES (?, ?, ?, ?, ?, ?, 0)`,
    ).run('msg-secret-weekly-1', adminRow!.id, '成员乙', secretChat, ts, ts);

    // ---- 3) 反馈与重复反馈（本周） ----
    const fbIds: string[] = [];
    for (const [category, text] of [
      ['fault', '同步偶尔失败'],
      ['fault', '同步偶尔失败'],
      ['idea', '希望首页更简洁'],
    ] as Array<[string, string]>) {
      const r = await call(app, 'POST', '/api/feedback', bKey, { category, text });
      assert.equal(r.status, 201, r.raw);
      fbIds.push(String(r.body.feedback.id));
    }
    // 管理员发一条 idea + 1 条 good（共 5 条本周反馈）
    await call(app, 'POST', '/api/feedback', ADMIN_KEY, { category: 'idea', text: '希望首页更简洁' });
    await call(app, 'POST', '/api/feedback', ADMIN_KEY, { category: 'good', text: '记账挺好用' });

    const stats = buildWeeklyStats(db, { weekStart: currentWeek, nowMs: Date.now() });
    assert.equal(stats.sample.sufficient, true, stats.sample.sample_note);
    assert.equal(stats.sample.feedback_week_count, 5);
    assert.ok(stats.sample.request_samples >= 1);
    assert.equal(stats.feedback.total_week, 5);
    assert.equal(stats.feedback.by_category_week['fault'], 2);
    assert.equal(stats.feedback.by_category_week['idea'], 2);
    assert.equal(stats.feedback.by_category_week['good'], 1);
    assert.ok(stats.feedback.repeated.some((r) => r.category === 'fault' && r.count === 2), JSON.stringify(stats.feedback.repeated));
    assert.ok(stats.feedback.repeated.some((r) => r.category === 'idea' && r.count === 2));
    assert.ok(stats.slowest.length >= 1, '应有进程内慢接口样本');
    assert.ok(stats.capacity.db_size_bytes > 0);
    assert.equal(stats.costs?.cost, null);
    const statsJson = JSON.stringify(stats);
    assert.ok(!statsJson.includes(secretTxnNote), '交易备注不得进入统计');
    assert.ok(!statsJson.includes(secretChat), '聊天正文不得进入统计');
    assert.ok(!statsJson.includes('txn-secret-weekly-1'));
    assert.ok(!statsJson.includes('msg-secret-weekly-1'));
    assert.ok(!statsJson.includes(ADMIN_KEY) && !statsJson.includes(bKey));

    // ---- 4) 权限：非管理员 403；useAi 需提权 ----
    for (const [method, url, payload] of [
      ['POST', '/api/admin/maintenance/weekly/run', { week_start: emptyWeek }],
      ['GET', '/api/admin/maintenance/weekly', undefined],
      ['PATCH', '/api/admin/maintenance/weekly/settings', { paused: true }],
      ['GET', '/api/admin/audit', undefined],
      ['GET', '/api/admin/audit/export', undefined],
      ['POST', '/api/admin/diagnostics/ask', { question: '最慢接口' }],
    ] as Array<['GET' | 'POST' | 'PATCH', string, unknown]>) {
      const r = await call(app, method, url, bKey, payload);
      assert.equal(r.status, 403, `${method} ${url} 应 403: ${r.status} ${r.raw}`);
      assert.equal(r.body.error, 'forbidden');
    }

    // 确定性运行（不带 AI）不需要提权
    const runDet = await call(app, 'POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, { week_start: currentWeek });
    assert.equal(runDet.status, 200, runDet.raw);
    assert.equal(runDet.body.ok, true);
    assert.equal(runDet.body.report.status, 'draft');
    assert.equal(runDet.body.report.ai_used, false);
    assert.equal(runDet.body.report.ai_error, null);
    assert.equal(runDet.body.report.stats.sample.sufficient, true);
    const detReportId = String(runDet.body.report.id);
    const runRaw = JSON.stringify(runDet.body);
    assert.ok(!runRaw.includes(secretTxnNote) && !runRaw.includes(secretChat));
    assert.ok(!runRaw.includes(ADMIN_KEY));

    // 非法 week_start
    const badWeek = await call(app, 'POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, { week_start: '2026-99-99' });
    assert.equal(badWeek.status, 400, badWeek.raw);
    const badBody = await call(app, 'POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, { week_start: currentWeek, useAi: true, extra: 1 });
    assert.equal(badBody.status, 400, badBody.raw);

    // useAi 未提权 → elevation_required
    const runAiNoElev = await call(app, 'POST', '/api/admin/maintenance/weekly/run', ADMIN_KEY, {
      week_start: currentWeek,
      useAi: true,
    });
    assert.equal(runAiNoElev.status, 403, runAiNoElev.raw);
    assert.equal(runAiNoElev.body.error, 'elevation_required');

    // 申请 weekly 提权
    const elevRes = await call(app, 'POST', '/api/admin/elevation', ADMIN_KEY, {
      reason: '生成每周维护报告（AI 假设）',
      purpose: 'weekly',
      confirm_api_key: ADMIN_KEY,
    });
    assert.equal(elevRes.status, 201, elevRes.raw);
    const elevHeaders = { 'x-elevation-id': String(elevRes.body.id) };

    // 样本不足 → 跳过 AI
    const runInsufficient = await call(
      app,
      'POST',
      '/api/admin/maintenance/weekly/run',
      ADMIN_KEY,
      { week_start: emptyWeek, useAi: true },
      elevHeaders,
    );
    assert.equal(runInsufficient.status, 200, runInsufficient.raw);
    assert.equal(runInsufficient.body.report.ai_used, false);
    assert.equal(runInsufficient.body.ai_skipped_reason, 'insufficient_sample');
    assert.ok(String(runInsufficient.body.report.ai_error).includes('样本不足'));

    // 样本充足但未配置 LLM → 回退确定性
    const runNoLlm = await call(
      app,
      'POST',
      '/api/admin/maintenance/weekly/run',
      ADMIN_KEY,
      { week_start: currentWeek, useAi: true },
      elevHeaders,
    );
    assert.equal(runNoLlm.status, 200, runNoLlm.raw);
    assert.equal(runNoLlm.body.report.ai_used, false);
    assert.equal(runNoLlm.body.ai_skipped_reason, 'llm_not_configured');
    assert.ok(String(runNoLlm.body.report.ai_error).includes('LLM 未配置'));

    // ---- 5) 暂停设置 ----
    const pause = await call(app, 'PATCH', '/api/admin/maintenance/weekly/settings', ADMIN_KEY, { paused: true });
    assert.equal(pause.status, 200, pause.raw);
    assert.equal(pause.body.settings.paused, true);
    const runPaused = await call(
      app,
      'POST',
      '/api/admin/maintenance/weekly/run',
      ADMIN_KEY,
      { week_start: currentWeek, useAi: true },
      elevHeaders,
    );
    assert.equal(runPaused.status, 200, runPaused.raw);
    assert.equal(runPaused.body.paused, true);
    assert.equal(runPaused.body.ai_skipped_reason, 'paused');
    assert.ok(String(runPaused.body.report.ai_error).includes('暂停'));
    const resume = await call(app, 'PATCH', '/api/admin/maintenance/weekly/settings', ADMIN_KEY, { paused: false });
    assert.equal(resume.status, 200, resume.raw);
    assert.equal(resume.body.settings.paused, false);

    // ---- 6) 模拟已配置 LLM：成功与失败回退 ----
    let llmMode: 'ok' | 'garbage' = 'ok';
    const llmRequests: string[] = [];
    globalThis.fetch = (async (url: string | URL, init?: RequestInit) => {
      llmRequests.push(String(url));
      const content =
        llmMode === 'ok'
          ? JSON.stringify({
              causes: ['同步失败可能与网络抖动有关（依据 5xx 样本）'],
              evidence: ['进程内 5xx 计数见 anomalies'],
              minimal_validation: ['在弱网下重试同步并观察一周'],
              existing_features: ['设置-诊断页'],
              next_week_suggestions: ['跟进重复反馈“同步偶尔失败”'],
              confidence: 'low',
              sample_note: '样本有限，仅作假设',
            })
          : '这不是 JSON 输出';
      const payload = {
        model: 'fake-weekly-model',
        choices: [{ index: 0, message: { role: 'assistant', content } }],
        usage: { prompt_tokens: 100, completion_tokens: 30, total_tokens: 130 },
      };
      return {
        ok: true,
        status: 200,
        text: async () => JSON.stringify(payload),
        json: async () => payload,
      } as unknown as Response;
    }) as unknown as typeof fetch;

    process.env.LLM_API_KEY = 'sk-fake-weekly-key-0123456789';
    process.env.LLM_BASE_URL = 'http://127.0.0.1:9/v1';
    process.env.LLM_MODEL = 'fake-weekly-model';
    process.env.LLM_STATE_PERSIST = '0';
    reloadLlmLayer({ ignorePersisted: true });
    assert.equal(isLlmConfigured('weekly'), true, '模拟配置后应识别为已配置 LLM');

    const runAiOk = await call(
      app,
      'POST',
      '/api/admin/maintenance/weekly/run',
      ADMIN_KEY,
      { week_start: currentWeek, useAi: true },
      elevHeaders,
    );
    assert.equal(runAiOk.status, 200, runAiOk.raw);
    assert.equal(runAiOk.body.report.ai_used, true, JSON.stringify(runAiOk.body.report.ai_error));
    assert.equal(runAiOk.body.report.ai_error, null);
    assert.ok(Array.isArray(runAiOk.body.report.ai.causes));
    assert.ok(runAiOk.body.report.ai.causes[0].includes('同步失败'));
    assert.equal(runAiOk.body.report.ai.source, 'llm');
    assert.ok(llmRequests.length >= 1 && llmRequests[0]!.includes('/chat/completions'));
    // 发送给 LLM 的请求体不得包含私密交易/聊天
    assert.ok(!llmRequests.join('\n').includes(secretTxnNote));
    const aiReportId = String(runAiOk.body.report.id);

    llmMode = 'garbage';
    const runAiBad = await call(
      app,
      'POST',
      '/api/admin/maintenance/weekly/run',
      ADMIN_KEY,
      { week_start: currentWeek, useAi: true },
      elevHeaders,
    );
    assert.equal(runAiBad.status, 200, runAiBad.raw);
    assert.equal(runAiBad.body.report.ai_used, false);
    assert.equal(runAiBad.body.ai_skipped_reason, 'ai_failed');
    assert.ok(String(runAiBad.body.report.ai_error).includes('AI 分析失败'));

    // 还原 fetch / LLM 环境
    globalThis.fetch = restoreFetch;
    for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL']) process.env[k] = '';
    reloadLlmLayer({ ignorePersisted: true });

    // ---- 7) 列表 / 审阅 / 导出 ----
    const list = await call(app, 'GET', '/api/admin/maintenance/weekly?limit=5', ADMIN_KEY);
    assert.equal(list.status, 200, list.raw);
    assert.equal(list.body.settings.paused, false);
    assert.ok((list.body.reports as Json[]).length >= 1);
    assert.ok((list.body.reports as Json[]).some((r) => r.id === aiReportId));

    const review = await call(app, 'POST', `/api/admin/maintenance/weekly/${detReportId}/review`, ADMIN_KEY, {
      status: 'reviewed',
      notes: '已人工审阅：下周跟进同步失败反馈',
    });
    assert.equal(review.status, 200, review.raw);
    assert.equal(review.body.report.status, 'reviewed');
    assert.ok(review.body.report.notes.includes('已人工审阅'));
    const reviewBad = await call(app, 'POST', `/api/admin/maintenance/weekly/${detReportId}/review`, ADMIN_KEY, { status: 'paused' });
    assert.equal(reviewBad.status, 400, reviewBad.raw);
    const reviewMissing = await call(app, 'POST', '/api/admin/maintenance/weekly/no-such-report/review', ADMIN_KEY, { status: 'reviewed' });
    assert.equal(reviewMissing.status, 404, reviewMissing.raw);

    const exportMd = await call(app, 'GET', `/api/admin/maintenance/weekly/${aiReportId}/export?format=md`, ADMIN_KEY);
    assert.equal(exportMd.status, 200, exportMd.raw);
    assert.ok(exportMd.contentType.includes('text/markdown'));
    assert.ok(exportMd.raw.includes('# LifeOS 每周维护报告'));
    assert.ok(exportMd.raw.includes(currentWeek));
    assert.ok(exportMd.raw.includes('同步失败可能与网络抖动有关'));
    assert.ok(exportMd.raw.includes('由') || exportMd.raw.includes('私有边界'));
    assert.ok(!exportMd.raw.includes(secretTxnNote) && !exportMd.raw.includes(secretChat));
    assert.ok(!exportMd.raw.includes(ADMIN_KEY) && !exportMd.raw.includes(bKey));

    const exportJson = await call(app, 'GET', `/api/admin/maintenance/weekly/${aiReportId}/export?format=json`, ADMIN_KEY);
    assert.equal(exportJson.status, 200, exportJson.raw);
    assert.equal(exportJson.body.report.id, aiReportId);
    assert.ok(!exportJson.raw.includes(secretTxnNote));

    const exportInsufficient = await call(
      app,
      'GET',
      `/api/admin/maintenance/weekly/${String(runInsufficient.body.report.id)}/export?format=md`,
      ADMIN_KEY,
    );
    assert.equal(exportInsufficient.status, 200, exportInsufficient.raw);
    assert.ok(exportInsufficient.raw.includes('样本不足提示'));

    const exportBadFmt = await call(app, 'GET', `/api/admin/maintenance/weekly/${aiReportId}/export?format=pdf`, ADMIN_KEY);
    assert.equal(exportBadFmt.status, 400, exportBadFmt.raw);

    // 直接渲染：包含状态与备注
    const reviewedRow = db.prepare(`SELECT * FROM maintenance_reports WHERE id = ?`).get(detReportId) as any;
    const md = renderWeeklyReportMarkdown({
      id: reviewedRow.id,
      week_start: reviewedRow.week_start,
      week_end: currentWeek,
      generated_at: reviewedRow.generated_at,
      generated_by: reviewedRow.generated_by,
      status: 'reviewed',
      ai_used: false,
      ai_error: reviewedRow.ai_error,
      notes: reviewedRow.notes,
      stats: JSON.parse(reviewedRow.stats_json),
      ai: null,
    });
    assert.ok(md.includes('已人工审阅'));
    assert.ok(!md.includes(secretTxnNote) && !md.includes(secretChat));

    // ---- 8) 审计留痕 ----
    const auditWeekly = await call(app, 'GET', '/api/admin/audit?module=weekly', ADMIN_KEY);
    assert.equal(auditWeekly.status, 200, auditWeekly.raw);
    const actions = (auditWeekly.body.entries as Json[]).map((e) => e.action);
    assert.ok(actions.includes('weekly.run'), JSON.stringify(actions));
    assert.ok(actions.includes('weekly.settings'));
    assert.ok(actions.includes('weekly.review'));
    assert.ok(actions.includes('weekly.export'));
    const aiRunAudit = (auditWeekly.body.entries as Json[]).find(
      (e) => e.action === 'weekly.run' && String(e.summary).includes(aiReportId),
    );
    assert.ok(aiRunAudit, 'AI 周报运行必须留痕');
    assert.equal(aiRunAudit!.elevation_id, elevRes.body.id);
    assert.ok(!auditWeekly.raw.includes(ADMIN_KEY) && !auditWeekly.raw.includes(bKey));

    // 提权被撤销后不能继续运行 AI 周报
    const revoke = await call(app, 'DELETE', `/api/admin/elevation/${elevRes.body.id}`, ADMIN_KEY);
    assert.equal(revoke.status, 200, revoke.raw);
    const runAfterRevoke = await call(
      app,
      'POST',
      '/api/admin/maintenance/weekly/run',
      ADMIN_KEY,
      { week_start: currentWeek, useAi: true },
      elevHeaders,
    );
    assert.equal(runAfterRevoke.status, 403, runAfterRevoke.raw);
    assert.equal(runAfterRevoke.body.error, 'elevation_revoked');
  } finally {
    globalThis.fetch = restoreFetch;
    await app.close();
    closeDb();
  }
});

test('CLI scripts/weekly-report.mts：--run / --export 使用独立临时 DB', () => {
  const cliDir = mkdtempSync(join(TEST_ROOT, 'cli-'));
  const cliDb = join(cliDir, 'cli.db');
  const env: NodeJS.ProcessEnv = { ...process.env };
  env['DB_PATH'] = cliDb;
  delete env['LIFEOS_DB_PATH'];
  delete env['LIFEOS_UPLOADS_DIR'];
  env['LIFEOS_BACKUP_DIR'] = join(cliDir, 'backups');
  env['LOG_LEVEL'] = 'error';
  env['LIFEOS_ADMIN_KEY'] = 'cli-weekly-unused-admin-key-0123456789';
  for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) env[k] = '';
  const cwd = resolve(process.cwd());
  // 直接以 node --import tsx 运行脚本：避免 Windows 下 .cmd 与含空格路径的 shell 解析问题
  const runCli = (cliArgs: string[]) =>
    execFileSync(process.execPath, ['--import', 'tsx', 'scripts/weekly-report.mts', ...cliArgs], {
      cwd,
      env,
      encoding: 'utf8',
      timeout: 60_000,
    });

  const runOut = runCli(['--run', '--week', '2026-01-05']);
  const parsed = JSON.parse(runOut) as Json;
  assert.equal(parsed.ok, true);
  assert.equal(parsed.week_start, '2026-01-05');
  assert.equal(parsed.ai_used, false);
  assert.equal(parsed.sample_sufficient, false);
  assert.ok(String(parsed.report_id ?? '').length > 0);

  const exportOut = runCli(['--export', '--week', '2026-01-05']);
  assert.ok(exportOut.includes('# LifeOS 每周维护报告 · 2026-01-05'));
  assert.ok(exportOut.includes('样本不足提示'));
  assert.ok(!exportOut.includes('sk-'));

  // 未生成周报的周导出应失败（非 0 退出码）
  let failed = false;
  try {
    runCli(['--export', '--week', '2026-02-02']);
  } catch {
    failed = true;
  }
  assert.equal(failed, true, '不存在周报时 --export 应失败退出');
});

test.after(() => {
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});
