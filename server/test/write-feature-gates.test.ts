/**
 * §6.3 写能力统一实验开关回归测试（自包含临时 SQLite，不访问外网，不调用 LLM）
 *
 * 设计边界（v2.5.17 旧客户端兼容，2026-12-27 lead 反馈后修订）：
 *  - 默认关闭只拦“本轮真正新增的写能力”：新增写端点（分享授权 POST .../shares、账单补导预览）、
 *    旧端点上的显式新载荷（associations / association / resolve 关联字段 / AI 收件箱 edits 关联选择）、
 *    以及更新版客户端用 `X-LifeOS-Write-Feature` 头主动声明的旧端点；
 *  - 旧客户端（v2.5.17）原有写端点与旧 payload（无新字段、无能力头）在全部写开关关闭时仍进入业务层，
 *    不得 403 feature_disabled；采购运行创建、小票预览、账单导入、AI 投递、旧 resolve 等应实际成功；
 *  - 撤销/纠错入口（run undo、share revoke、AI batch undo、payment restore/unlink）不受开关控制；
 *  - 开关开启后同一新能力请求通过（或在开启后进入业务校验）；scope=family/self/selected/off 语义正确；
 *  - 未知功能 ID 仍校验 400；非管理员不能改实验配置；只读 GET 始终可用。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-write-gates-test-'));
const ADMIN_KEY = 'lof_write_gate_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'bootstrap.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '写入口管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}
globalThis.fetch = (async () => {
  throw new Error('offline-test: 不应访问网络');
}) as unknown as typeof fetch;

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');

type Json = Record<string, any>;

const WRITE_IDS = ['purchase_flow.write', 'receipt.write', 'import.commit', 'payment_events.write', 'ai.write'];
const LEGACY_IDS = ['sources.fetch', 'ai.web', 'search.external', 'briefing.external', 'offsite', 'weekly_ai'];
const WRITE_HEADER = 'x-lifeos-write-feature';
const RECEIPT = {
  receipt_id: 'rg-write-gate-1',
  merchant: '盒马',
  occurred_at: '2026-12-20T10:00:00+08:00',
  subtotal_cents: 3860,
  discount_cents: 0,
  surcharge_cents: 0,
  paid_cents: 3860,
  items: [{ name: '牛奶', qty: '2盒', unit_price_cents: 1930, line_total_cents: 3860, is_food: true, save_pantry: false }],
};
const IMPORT_CSV = '交易时间,金额,收支,交易对方,交易单号\n2026-12-20 12:00:00,-25.00,支出,便利店,g-1\n';

async function call(
  app: any,
  method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE',
  url: string,
  key: string,
  payload?: unknown,
  extraHeaders?: Record<string, string>,
): Promise<{ status: number; body: Json; raw: string }> {
  const headers: Record<string, string> = { 'x-api-key': key, ...(extraHeaders ?? {}) };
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

function isFeatureDisabled(r: { status: number; body: Json }): boolean {
  return r.status === 403 && (r.body.error === 'feature_disabled' || r.body.code === 'feature_disabled');
}

/** 旧客户端/非门禁请求的断言：不得返回 feature_disabled（允许进入业务校验后返回 2xx/4xx）。 */
function assertNotFeatureDisabled(r: { status: number; body: Json }, label: string): void {
  assert.equal(isFeatureDisabled(r), false, `${label} 不应被写能力开关拦截：${r.status} ${r.raw}`);
}

async function freshApp(prefix: string) {
  const dir = mkdtempSync(join(TEST_ROOT, prefix));
  process.env.DB_PATH = join(dir, 'lifeos.db');
  process.env.LIFEOS_BACKUP_DIR = join(dir, 'backups');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  const admin = findMemberByKey(ADMIN_KEY);
  assert.ok(admin, '管理员成员应已创建');
  const addB = await call(app, 'POST', '/api/members', ADMIN_KEY, { name: '成员乙', role: 'member' });
  assert.equal(addB.status, 201, addB.raw);
  const bId = String(addB.body.id);
  const bKey = String(addB.body.api_key);
  return { app, bId, bKey };
}

async function setFeature(app: any, id: string, payload: unknown, expect = 200) {
  const r = await call(app, 'PUT', `/api/admin/features/${id}/experiment`, ADMIN_KEY, payload);
  assert.equal(r.status, expect, `设置 ${id} ${JSON.stringify(payload)} → ${r.status} ${r.raw}`);
  return r;
}

async function putShopping(app: any, key: string, id: string, title: string) {
  const r = await call(app, 'PUT', '/api/shopping', key, { id, title });
  assert.ok([200, 201].includes(r.status), `创建购物项 ${id} → ${r.status} ${r.raw}`);
}

function countRuns(): number {
  const t = getDb()
    .prepare("SELECT name FROM sqlite_master WHERE type='table' AND name='purchase_runs'")
    .get() as { name?: string } | undefined;
  if (!t) return 0;
  return (getDb().prepare('SELECT COUNT(*) AS c FROM purchase_runs').get() as { c: number }).c;
}

test('写能力开关：默认关闭只拦新能力；旧客户端（v2.5.17 风格）全部旧入口在开关关闭时仍可用', async () => {
  const { app, bKey } = await freshApp('case-legacy-');
  try {
    // 1) 默认策略：写能力全关，存量能力仍开；effective 对管理员同样生效
    const exp = await call(app, 'GET', '/api/features/experiments', ADMIN_KEY);
    assert.equal(exp.status, 200, exp.raw);
    for (const id of WRITE_IDS) {
      assert.equal(exp.body.effective[id], false, `${id} 默认应对管理员也关闭`);
      const cfg = (exp.body.config as Json[]).find((c) => c.feature_id === id);
      assert.ok(cfg, `${id} 应出现在 config`);
      assert.equal(cfg.configured, false);
      assert.equal(cfg.default_enabled, false, `${id} default_enabled 应为 false`);
    }
    for (const id of LEGACY_IDS) {
      assert.equal(exp.body.effective[id], true, `${id} 存量能力应保持默认开启`);
      const cfg = (exp.body.config as Json[]).find((c) => c.feature_id === id);
      assert.equal(cfg.default_enabled, true, `${id} default_enabled 应为 true`);
    }
    const expB = await call(app, 'GET', '/api/features/experiments', bKey);
    assert.equal(expB.status, 200, expB.raw);
    for (const id of WRITE_IDS) assert.equal(expB.body.effective[id], false, `${id} 对普通成员也应关闭`);

    // 2) 未知功能 ID / 非管理员仍校验
    await setFeature(app, 'no_such.write', { scope: 'off' }, 400);
    const forbid = await call(app, 'PUT', '/api/admin/features/purchase_flow.write/experiment', bKey, { scope: 'family' });
    assert.equal(forbid.status, 403, forbid.raw);
    assert.equal(forbid.body.error, 'forbidden');

    // 3) 读接口在开关关闭时仍可用
    const recent = await call(app, 'GET', '/api/purchase-flow/shopping-runs/recent', ADMIN_KEY);
    assert.equal(recent.status, 200, recent.raw);

    // 4) 旧客户端（v2.5.17）旧入口 + 旧 payload：所有写开关关闭时仍应成功 / 进入业务层
    await putShopping(app, ADMIN_KEY, 'shop-old-1', '牛奶');
    const oldRun = await call(app, 'POST', '/api/purchase-flow/shopping-runs', ADMIN_KEY, {
      title: '旧客户端采购计划',
      items: [{ shopping_item_id: 'shop-old-1' }],
    });
    assert.equal(oldRun.status, 201, `旧客户端创建采购计划应成功：${oldRun.status} ${oldRun.raw}`);
    const runId = String(oldRun.body.run_id ?? '');
    assert.ok(runId, '旧客户端创建采购计划应返回 run_id');
    assert.equal(countRuns(), 1);

    // 旧 match payload（v2.5.17 purchase_flow_models 字段）：无新字段，不得 feature_disabled
    const oldMatch = await call(app, 'POST', `/api/purchase-flow/shopping-runs/${runId}/match`, ADMIN_KEY, {
      expected_version: 1,
      lines: [],
      actual_lines: [],
      release_remaining_claims: false,
    });
    assertNotFeatureDisabled(oldMatch, '旧 /shopping-runs/:id/match（旧 payload）');

    // 旧小票预览 payload（v2.5.17 previewReceipt：{...payload, save_draft}）
    const oldPreview = await call(app, 'POST', '/api/purchase-flow/receipts/preview', ADMIN_KEY, {
      ...RECEIPT,
      save_draft: false,
    });
    assert.equal(oldPreview.status, 200, `旧客户端小票预览应成功：${oldPreview.status} ${oldPreview.raw}`);

    // 旧小票提交端点（v2.5.17 已存在；旧 payload 不带 association）
    const oldReceiptCommit = await call(app, 'POST', '/api/purchase-flow/receipts/commit', ADMIN_KEY, RECEIPT);
    assertNotFeatureDisabled(oldReceiptCommit, '旧 /purchase-flow/receipts/commit（旧 payload）');
    const oldV19Commit = await call(app, 'POST', '/api/receipts/commit', ADMIN_KEY, {});
    assertNotFeatureDisabled(oldV19Commit, '旧 /api/receipts/commit（旧 payload）');

    // 旧账单导入（v2.5.17 只发 {csv}）
    const oldImport = await call(app, 'POST', '/api/transactions/import', ADMIN_KEY, { csv: IMPORT_CSV });
    assert.equal(oldImport.status, 200, `旧客户端 CSV 导入应成功：${oldImport.status} ${oldImport.raw}`);
    const oldImportEmpty = await call(app, 'POST', '/api/transactions/import', ADMIN_KEY, { csv: '' });
    assertNotFeatureDisabled(oldImportEmpty, '旧 /api/transactions/import（空 csv）');

    // 旧 AI 收件箱投递 + 提交（v2.5.17 无任何关联字段/能力头）
    const oldIngest = await call(app, 'POST', '/api/ai/inbox/ingest', ADMIN_KEY, { text: '午饭 25 元' });
    assert.ok(oldIngest.status >= 200 && oldIngest.status < 300, `旧客户端 AI 投递应成功：${oldIngest.status} ${oldIngest.raw}`);
    const batchId = String(oldIngest.body.batch_id ?? 'batch-old-x');
    const items = Array.isArray(oldIngest.body.items) ? (oldIngest.body.items as Json[]) : [];
    const firstSub = items.length > 0 && items[0].sub_item_id ? String(items[0].sub_item_id) : 'tx_1';
    const oldAiCommit = await call(app, 'POST', `/api/ai/inbox/${encodeURIComponent(batchId)}/commit`, ADMIN_KEY, {
      sub_item_ids: [firstSub],
    });
    assertNotFeatureDisabled(oldAiCommit, '旧 /api/ai/inbox/:batchId/commit（旧 payload）');

    // 旧支付事件 resolve：先用旧 create 建事件，再发旧 resolve（仅金额，无关联字段）
    const createdEvt = await call(app, 'POST', '/api/payment-events', ADMIN_KEY, {
      // 与上面 CSV 导入的 25.00 错开金额，避免触发 B1 新增的“同日同额候选需确认”业务规则；
      // 这里只验证 v2.5.17 旧 resolve 载荷不被写能力开关拦截，且无候选时仍按旧方式入账。
      amount_cents: 2600,
      direction: 'expense',
      occurred_at: '2026-12-20T12:00:00+08:00',
      merchant: '便利店',
      kind: 'payment',
    });
    assert.ok([200, 201].includes(createdEvt.status), `创建支付事件应成功：${createdEvt.status} ${createdEvt.raw}`);
    const eventId = String(createdEvt.body.event?.id ?? createdEvt.body.id ?? '');
    assert.ok(eventId, '创建支付事件应返回事件 id');
    const oldResolve = await call(app, 'POST', `/api/payment-events/${encodeURIComponent(eventId)}/resolve`, ADMIN_KEY, {});
    assert.equal(oldResolve.status, 200, `旧客户端 resolve（无 association）应成功：${oldResolve.status} ${oldResolve.raw}`);
    const oldBatchResolve = await call(app, 'POST', '/api/payment-events/batch-resolve', ADMIN_KEY, { source: 'csv' });
    assert.equal(oldBatchResolve.status, 200, `旧客户端 batch-resolve 应成功：${oldBatchResolve.status} ${oldBatchResolve.raw}`);

    // 旧入口的撤销/纠错同样不受开关影响
    assertNotFeatureDisabled(
      await call(app, 'POST', `/api/purchase-flow/shopping-runs/${runId}/undo`, ADMIN_KEY, { expected_version: 1 }),
      '旧 run undo',
    );
    assertNotFeatureDisabled(
      await call(app, 'POST', '/api/purchase-flow/shopping-runs/run-not-exist/shares/revoke', ADMIN_KEY, {}),
      'share revoke',
    );
    assertNotFeatureDisabled(
      await call(app, 'POST', '/api/ai/inbox/batch-not-exist/undo', ADMIN_KEY, {}),
      'AI inbox undo',
    );
    assertNotFeatureDisabled(
      await call(app, 'POST', `/api/payment-events/${encodeURIComponent(eventId)}/restore`, ADMIN_KEY, {}),
      'payment restore',
    );

    // 5) 默认关闭时，仅“真正新增的写能力”被拦（402/403 由业务层拒绝前先 403 feature_disabled）
    await putShopping(app, ADMIN_KEY, 'shop-new-1', '面包');
    const sharesOff = await call(app, 'POST', '/api/purchase-flow/shopping-runs/some-run/shares', ADMIN_KEY, { scope: 'family' });
    assert.ok(isFeatureDisabled(sharesOff), `关闭时新增分享授权端点应 403 feature_disabled：${sharesOff.status} ${sharesOff.raw}`);
    assert.equal(sharesOff.body.feature_id, 'purchase_flow.write');

    const previewOff = await call(app, 'POST', '/api/transactions/import/preview', ADMIN_KEY, { csv: IMPORT_CSV });
    assert.ok(isFeatureDisabled(previewOff), `关闭时新增导入预览端点应 403 feature_disabled：${previewOff.status} ${previewOff.raw}`);
    assert.equal(previewOff.body.feature_id, 'import.commit');

    const assocImportOff = await call(app, 'POST', '/api/transactions/import', ADMIN_KEY, { csv: IMPORT_CSV, associations: [] });
    assert.ok(isFeatureDisabled(assocImportOff), `关闭时带 associations 的导入应 403 feature_disabled：${assocImportOff.status} ${assocImportOff.raw}`);
    assert.equal(assocImportOff.body.feature_id, 'import.commit');

    const assocReceiptOff = await call(app, 'POST', '/api/receipts/commit', ADMIN_KEY, { association: { action: 'new' } });
    assert.ok(isFeatureDisabled(assocReceiptOff), `关闭时带 association 的小票提交应 403 feature_disabled：${assocReceiptOff.status} ${assocReceiptOff.raw}`);
    assert.equal(assocReceiptOff.body.feature_id, 'receipt.write');

    const assocResolveOff = await call(app, 'POST', `/api/payment-events/${encodeURIComponent(eventId)}/resolve`, ADMIN_KEY, {
      association: { action: 'new' },
    });
    assert.ok(isFeatureDisabled(assocResolveOff), `关闭时带 association 的 resolve 应 403 feature_disabled：${assocResolveOff.status} ${assocResolveOff.raw}`);
    assert.equal(assocResolveOff.body.feature_id, 'payment_events.write');
    const txResolveOff = await call(app, 'POST', `/api/payment-events/${encodeURIComponent(eventId)}/resolve`, ADMIN_KEY, {
      transaction_id: 'tx-someone',
    });
    assert.ok(isFeatureDisabled(txResolveOff), `关闭时带 transaction_id 的 resolve 应 403 feature_disabled：${txResolveOff.status} ${txResolveOff.raw}`);
    assert.equal(txResolveOff.body.feature_id, 'payment_events.write');

    const assocAiOff = await call(app, 'POST', '/api/ai/inbox/batch-old-x/commit', ADMIN_KEY, {
      sub_item_ids: ['tx_1'],
      edits: { tx_1: { associate_action: 'new' } },
    });
    assert.ok(isFeatureDisabled(assocAiOff), `关闭时 AI 收件箱带关联选择的提交应 403 feature_disabled：${assocAiOff.status} ${assocAiOff.raw}`);
    assert.equal(assocAiOff.body.feature_id, 'ai.write');

    // 6) 显式能力头：更新版客户端在旧端点旧 payload 上 opt-in；关闭时被拦且不落库
    const runsBefore = countRuns();
    const headerRunOff = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      ADMIN_KEY,
      { title: '能力头触发的采购', items: [{ shopping_item_id: 'shop-new-1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.ok(isFeatureDisabled(headerRunOff), `带能力头的旧端点请求在关闭时应 403：${headerRunOff.status} ${headerRunOff.raw}`);
    assert.equal(headerRunOff.body.feature_id, 'purchase_flow.write');
    assert.equal(countRuns(), runsBefore, '被能力头拦截的请求不应新增 purchase_runs 行');

    // 能力头只在该功能管辖的端点生效，不误伤其他路径
    const strayHeader = await call(app, 'POST', '/api/payment-events/batch-resolve', ADMIN_KEY, { source: 'csv' }, {
      [WRITE_HEADER]: 'ai.write',
    });
    assert.equal(strayHeader.status, 200, `无关路径上的能力头不应触发门禁：${strayHeader.status} ${strayHeader.raw}`);

    // 未知能力头值忽略，保持旧行为
    const unknownHeader = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      ADMIN_KEY,
      { title: '未知能力头', items: [{ shopping_item_id: 'shop-new-1' }] },
      { [WRITE_HEADER]: 'no_such.write' },
    );
    assert.equal(unknownHeader.status, 201, `未知能力头值不应拦截：${unknownHeader.status} ${unknownHeader.raw}`);
  } finally {
    await app.close();
  }
});

test('写能力开关：显式开启后新能力通过，scope=family/self/selected/off 语义正确；关闭后再次拦截', async () => {
  const { app, bId, bKey } = await freshApp('case-toggle-');
  try {
    await putShopping(app, ADMIN_KEY, 'shop-gate-1', '牛奶');
    await putShopping(app, bKey, 'shop-gate-b1', '成员乙的购物项');

    // 先按旧客户端方式（无头、旧 payload）建一个采购计划，供后续分享授权测试
    const baseRun = await call(app, 'POST', '/api/purchase-flow/shopping-runs', ADMIN_KEY, {
      title: '基础采购计划',
      items: [{ shopping_item_id: 'shop-gate-1' }],
    });
    assert.equal(baseRun.status, 201, baseRun.raw);
    const baseRunId = String(baseRun.body.run_id);

    // --- purchase_flow.write ---
    const sharesDefaultOff = await call(app, 'POST', `/api/purchase-flow/shopping-runs/${baseRunId}/shares`, ADMIN_KEY, { scope: 'family' });
    assert.ok(isFeatureDisabled(sharesDefaultOff), `默认关闭时新增分享授权应 403：${sharesDefaultOff.status} ${sharesDefaultOff.raw}`);
    const headerRunDefaultOff = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      ADMIN_KEY,
      { title: '默认关闭', items: [{ shopping_item_id: 'shop-gate-1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.ok(isFeatureDisabled(headerRunDefaultOff), `默认关闭时带能力头创建采购计划应 403：${headerRunDefaultOff.status} ${headerRunDefaultOff.raw}`);

    await setFeature(app, 'purchase_flow.write', { scope: 'family' });
    const sharesOn = await call(app, 'POST', `/api/purchase-flow/shopping-runs/${baseRunId}/shares`, ADMIN_KEY, { scope: 'family' });
    assert.equal(sharesOn.status, 201, `开启后分享授权应成功：${sharesOn.status} ${sharesOn.raw}`);
    const runOnByHeader = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      ADMIN_KEY,
      { title: '开启后可创建', items: [{ shopping_item_id: 'shop-gate-1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.equal(runOnByHeader.status, 201, `开启后带能力头创建采购计划应成功：${runOnByHeader.status} ${runOnByHeader.raw}`);

    await setFeature(app, 'purchase_flow.write', { scope: 'off' });
    const sharesOffAgain = await call(app, 'POST', `/api/purchase-flow/shopping-runs/${baseRunId}/shares`, ADMIN_KEY, { scope: 'member', viewer_id: bId });
    assert.ok(isFeatureDisabled(sharesOffAgain), `off 后分享授权应再次 403：${sharesOffAgain.status} ${sharesOffAgain.raw}`);
    const runOffAgain = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      ADMIN_KEY,
      { title: '关闭后拦下', items: [{ shopping_item_id: 'shop-gate-1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.ok(isFeatureDisabled(runOffAgain), `off 后带能力头创建采购计划应 403：${runOffAgain.status} ${runOffAgain.raw}`);
    const runsAfterOff = countRuns();
    assert.equal(runsAfterOff, 2, '关闭期间的请求不应新增 purchase_runs 行（基础计划 + 开启时一条）');

    // self：只有管理员（配置人）能写，普通成员被拦
    await setFeature(app, 'purchase_flow.write', { scope: 'self' });
    const selfAdmin = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      ADMIN_KEY,
      { title: '管理员自己可用', items: [{ shopping_item_id: 'shop-gate-1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.equal(selfAdmin.status, 201, `self 下管理员应可创建：${selfAdmin.status} ${selfAdmin.raw}`);
    const selfB = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      bKey,
      { title: '成员乙被拦', items: [{ shopping_item_id: 'shop-gate-b1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.ok(isFeatureDisabled(selfB), `self 下普通成员应 403 feature_disabled：${selfB.status} ${selfB.raw}`);
    assert.equal(countRuns(), 3, '被 self 拦截的请求不应新增 purchase_runs 行');

    // selected：只放行名单成员（成员乙），管理员不在名单被拦
    await setFeature(app, 'purchase_flow.write', { scope: 'selected', member_ids: [bId] });
    const selectedB = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      bKey,
      { title: '成员乙的采购', items: [{ shopping_item_id: 'shop-gate-b1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.equal(selectedB.status, 201, `selected 名单成员应可创建：${selectedB.status} ${selectedB.raw}`);
    assert.equal(String(selectedB.body.owner_id ?? bId), bId);
    const selectedAdmin = await call(
      app,
      'POST',
      '/api/purchase-flow/shopping-runs',
      ADMIN_KEY,
      { title: '管理员不在名单', items: [{ shopping_item_id: 'shop-gate-1' }] },
      { [WRITE_HEADER]: 'purchase_flow.write' },
    );
    assert.ok(isFeatureDisabled(selectedAdmin), `selected 下非名单管理员应 403 feature_disabled：${selectedAdmin.status} ${selectedAdmin.raw}`);
    assert.equal(countRuns(), 4);
    // 旧入口旧 payload（无能力头）在 selected 下对非名单成员仍照旧可用
    const selectedAdminOld = await call(app, 'POST', '/api/purchase-flow/shopping-runs', ADMIN_KEY, {
      title: '旧客户端无头仍可用',
      items: [{ shopping_item_id: 'shop-gate-1' }],
    });
    assert.equal(selectedAdminOld.status, 201, `旧客户端无能力头请求不受 selected 限制：${selectedAdminOld.status} ${selectedAdminOld.raw}`);

    // family 后纠错入口仍可用（关闭状态下也不受 feature_disabled 控制）
    await setFeature(app, 'purchase_flow.write', { scope: 'family' });
    const undoWhileOn = await call(app, 'POST', `/api/purchase-flow/shopping-runs/${baseRunId}/undo`, ADMIN_KEY, { expected_version: 1 });
    assertNotFeatureDisabled(undoWhileOn, '开启时 run undo');

    // --- receipt.write ---
    const previewHeaderOff = await call(
      app,
      'POST',
      '/api/purchase-flow/receipts/preview',
      ADMIN_KEY,
      { ...RECEIPT, save_draft: false },
      { [WRITE_HEADER]: 'receipt.write' },
    );
    assert.ok(isFeatureDisabled(previewHeaderOff), `receipt.write 默认关闭时带能力头的预览应 403：${previewHeaderOff.status} ${previewHeaderOff.raw}`);

    await setFeature(app, 'receipt.write', { scope: 'family' });
    const previewHeaderOn = await call(
      app,
      'POST',
      '/api/purchase-flow/receipts/preview',
      ADMIN_KEY,
      { ...RECEIPT, save_draft: false },
      { [WRITE_HEADER]: 'receipt.write' },
    );
    assert.equal(previewHeaderOn.status, 200, `开启后带能力头的小票预览应成功：${previewHeaderOn.status} ${previewHeaderOn.raw}`);

    await setFeature(app, 'receipt.write', { scope: 'off' });
    const oldReceiptClosed = await call(app, 'POST', '/api/receipts/commit', ADMIN_KEY, {});
    assertNotFeatureDisabled(oldReceiptClosed, '旧 /api/receipts/commit 无 association');
    const newReceiptClosed = await call(app, 'POST', '/api/receipts/commit', ADMIN_KEY, { association: { action: 'new' } });
    assert.ok(isFeatureDisabled(newReceiptClosed), `带 association 的 receipt commit 在关闭时应被 receipt.write 拦截：${newReceiptClosed.status} ${newReceiptClosed.raw}`);
    await setFeature(app, 'receipt.write', { scope: 'family' });
    const newReceiptOpen = await call(app, 'POST', '/api/receipts/commit', ADMIN_KEY, { association: { action: 'new' } });
    assertNotFeatureDisabled(newReceiptOpen, '开启后带 association 的 receipt commit');
    const oldPreviewWhileOn = await call(app, 'POST', '/api/purchase-flow/receipts/preview', ADMIN_KEY, { ...RECEIPT, save_draft: false });
    assert.equal(oldPreviewWhileOn.status, 200, `无能力头的旧预览不受影响：${oldPreviewWhileOn.status} ${oldPreviewWhileOn.raw}`);
    await setFeature(app, 'receipt.write', { scope: 'selected', member_ids: [bId] });
    const previewSelectedAdmin = await call(
      app,
      'POST',
      '/api/purchase-flow/receipts/preview',
      ADMIN_KEY,
      { ...RECEIPT, save_draft: false },
      { [WRITE_HEADER]: 'receipt.write' },
    );
    assert.ok(isFeatureDisabled(previewSelectedAdmin), `selected 名单外管理员带能力头应 403：${previewSelectedAdmin.status} ${previewSelectedAdmin.raw}`);
    const previewSelectedB = await call(
      app,
      'POST',
      '/api/purchase-flow/receipts/preview',
      bKey,
      { ...RECEIPT, receipt_id: 'rg-gate-b', save_draft: false },
      { [WRITE_HEADER]: 'receipt.write' },
    );
    assert.equal(previewSelectedB.status, 200, `selected 名单成员应可用：${previewSelectedB.status} ${previewSelectedB.raw}`);

    // --- import.commit ---
    await setFeature(app, 'import.commit', { scope: 'off' });
    const impOff = await call(app, 'POST', '/api/transactions/import/preview', ADMIN_KEY, { csv: IMPORT_CSV });
    assert.ok(isFeatureDisabled(impOff), `import.commit 关闭时导入预览应 403：${impOff.status} ${impOff.raw}`);
    await setFeature(app, 'import.commit', { scope: 'family' });
    const impOn = await call(app, 'POST', '/api/transactions/import/preview', ADMIN_KEY, { csv: IMPORT_CSV });
    assert.equal(impOn.status, 200, `开启后导入预览应成功：${impOn.status} ${impOn.raw}`);
    await setFeature(app, 'import.commit', { scope: 'off' });
    const oldImportClosed = await call(app, 'POST', '/api/transactions/import', ADMIN_KEY, { csv: IMPORT_CSV });
    assert.equal(oldImportClosed.status, 200, `旧 /api/transactions/import（无 associations）不应被拦截：${oldImportClosed.status} ${oldImportClosed.raw}`);
    const newImportClosed = await call(app, 'POST', '/api/transactions/import', ADMIN_KEY, { csv: IMPORT_CSV, associations: [] });
    assert.ok(isFeatureDisabled(newImportClosed), `带 associations 的导入在关闭时应被 import.commit 拦截：${newImportClosed.status} ${newImportClosed.raw}`);
    await setFeature(app, 'import.commit', { scope: 'family' });
    const newImportOpen = await call(app, 'POST', '/api/transactions/import', ADMIN_KEY, { csv: '', associations: [] });
    assertNotFeatureDisabled(newImportOpen, '开启后带 associations 的导入');
    const headerImportOff = await call(
      app,
      'POST',
      '/api/transactions/import',
      ADMIN_KEY,
      { csv: IMPORT_CSV },
      { [WRITE_HEADER]: 'import.commit' },
    );
    assertNotFeatureDisabled(headerImportOff, '开启后带能力头的导入');

    // --- ai.write ---
    await setFeature(app, 'ai.write', { scope: 'off' });
    const aiHeaderOff = await call(
      app,
      'POST',
      '/api/ai/inbox/ingest',
      ADMIN_KEY,
      { text: '午饭 25 元' },
      { [WRITE_HEADER]: 'ai.write' },
    );
    assert.ok(isFeatureDisabled(aiHeaderOff), `ai.write 关闭时带能力头投递应 403：${aiHeaderOff.status} ${aiHeaderOff.raw}`);
    const aiOldIngestOff = await call(app, 'POST', '/api/ai/inbox/ingest', ADMIN_KEY, { text: '旧客户端投递 25 元' });
    assert.ok(aiOldIngestOff.status >= 200 && aiOldIngestOff.status < 300, `旧 AI 投递（无头）应仍可用：${aiOldIngestOff.status} ${aiOldIngestOff.raw}`);
    await setFeature(app, 'ai.write', { scope: 'family' });
    const aiHeaderOn = await call(
      app,
      'POST',
      '/api/ai/inbox/ingest',
      ADMIN_KEY,
      { text: '午饭 25 元' },
      { [WRITE_HEADER]: 'ai.write' },
    );
    assert.ok(aiHeaderOn.status >= 200 && aiHeaderOn.status < 300, `开启后带能力头 AI 投递应成功：${aiHeaderOn.status} ${aiHeaderOn.raw}`);
    await setFeature(app, 'ai.write', { scope: 'off' });
    const aiAssocCommitOff = await call(app, 'POST', '/api/ai/inbox/batch-not-exist/commit', ADMIN_KEY, {
      sub_item_ids: ['tx_1'],
      edits: { tx_1: { associate_new: true } },
    });
    assert.ok(isFeatureDisabled(aiAssocCommitOff), `ai.write 关闭时带关联选择的提交应 403：${aiAssocCommitOff.status} ${aiAssocCommitOff.raw}`);
    await setFeature(app, 'ai.write', { scope: 'family' });
    const aiAssocCommitOn = await call(app, 'POST', '/api/ai/inbox/batch-not-exist/commit', ADMIN_KEY, {
      sub_item_ids: ['tx_1'],
      edits: { tx_1: { associate_new: true } },
    });
    assertNotFeatureDisabled(aiAssocCommitOn, '开启后带关联选择的 AI 提交');
    const aiUndo = await call(app, 'POST', '/api/ai/inbox/batch-not-exist/undo', ADMIN_KEY, {});
    assertNotFeatureDisabled(aiUndo, 'AI undo（纠错）');

    // --- payment_events.write ---
    await setFeature(app, 'payment_events.write', { scope: 'off' });
    const payHeaderOff = await call(
      app,
      'POST',
      '/api/payment-events/evt-gate-x/resolve',
      ADMIN_KEY,
      {},
      { [WRITE_HEADER]: 'payment_events.write' },
    );
    assert.ok(isFeatureDisabled(payHeaderOff), `payment_events.write 关闭时带能力头 resolve 应 403：${payHeaderOff.status} ${payHeaderOff.raw}`);
    const payOldResolveOff = await call(app, 'POST', '/api/payment-events/evt-gate-x/resolve', ADMIN_KEY, {});
    assertNotFeatureDisabled(payOldResolveOff, '旧 resolve（无 association、无能力头）');

    await setFeature(app, 'payment_events.write', { scope: 'family' });
    const payHeaderOn = await call(
      app,
      'POST',
      '/api/payment-events/evt-gate-x/resolve',
      ADMIN_KEY,
      {},
      { [WRITE_HEADER]: 'payment_events.write' },
    );
    assertNotFeatureDisabled(payHeaderOn, '开启后带能力头 resolve');
    assert.equal(payHeaderOn.status, 404, `不存在的支付事件在开启后应到业务层返回 404：${payHeaderOn.status} ${payHeaderOn.raw}`);

    await setFeature(app, 'payment_events.write', { scope: 'off' });
    const payAssocOff = await call(app, 'POST', '/api/payment-events/evt-gate-x/resolve', ADMIN_KEY, {
      association: { action: 'new' },
    });
    assert.ok(isFeatureDisabled(payAssocOff), `关闭时带 association 的 resolve 应 403：${payAssocOff.status} ${payAssocOff.raw}`);
    await setFeature(app, 'payment_events.write', { scope: 'family' });
    const payAssocOn = await call(app, 'POST', '/api/payment-events/evt-gate-x/resolve', ADMIN_KEY, {
      association: { action: 'new' },
    });
    assertNotFeatureDisabled(payAssocOn, '开启后带 association 的 resolve');
    const batchHeaderOff = await (async () => {
      await setFeature(app, 'payment_events.write', { scope: 'off' });
      return call(app, 'POST', '/api/payment-events/batch-resolve', ADMIN_KEY, { source: 'csv' }, {
        [WRITE_HEADER]: 'payment_events.write',
      });
    })();
    assert.ok(isFeatureDisabled(batchHeaderOff), `关闭时带能力头的 batch-resolve 应 403：${batchHeaderOff.status} ${batchHeaderOff.raw}`);
    await setFeature(app, 'payment_events.write', { scope: 'off' });
    const payRestore = await call(app, 'POST', '/api/payment-events/evt-gate-x/restore', ADMIN_KEY, {});
    assertNotFeatureDisabled(payRestore, 'restore（纠错）');
  } finally {
    await app.close();
  }
});

test.after(() => {
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});
