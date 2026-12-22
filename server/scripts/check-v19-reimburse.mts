/**
 * LifeOS v1.9 验收脚本 T21（npx tsx scripts/check-v19-reimburse.mts）
 * 覆盖 §4.3 闭环 3「垫付 / 报销 / 核销 / 退款统一口径」：
 *   A. 垫付 600（其中 500 可报）→ 报销单 expected=50000 分：
 *        - 分两次到账 300、200：净消费恒为 100；待报销应收 200 → 0；普通收入 0（到账不算收入）；
 *        - reports.collectReportFacts / budgets / ai-data.buildLifeContext / reconcile / trends / 纯函数 computePeriodFinance 同口径；
 *   B. 垫付 600（500 可报）→ 到账 300（partial）→ 核销剩余 200：净消费 300、应收 0、核销计入个人消费；
 *   C. 退款：支出 200 餐饮 + refund 50（related_txn_no=交易）+ refund 10（related_txn_no=分类）：
 *        净消费视角餐饮 150（−10 后 140）、现金流视角保留原值 200 且退款 50/10 单列；报销/退款不串收入；
 *   D. 旧口径（无报销/无退款）成员 C：各端数字与旧版直接求和完全一致；退款/报销不计入普通收入；
 *   E. 隐私：成员 B/C 看不到、改不了、结算不了、核销不了 A 的报销单（一律 404）；B/C 的 reports/ai-data/reconcile 不含他人报销；
 *   F. 金额边界与状态机：超结算 400、0/负/小数/非数字 400、已 settled 再 settle 409、已 written_off 再 settle 409、
 *      写核销金额≠剩余 400、已核销/已结算不可改 expected（409）、有结算不可删（409）、软删后恢复原消费口径。
 * 使用 mkdtempSync 创建的临时 SQLite 文件，绝不触碰真实 data/lifeos.db。
 */
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-v19-reimburse-'));
process.env['DB_PATH'] = join(tmp, 'v19-reimburse.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-v19-reimburse-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { generateApiKey, hashKey } = await import('../src/auth/index.js');
const reports = await import('../src/lib/reports.js');
const { buildLifeContext } = await import('../src/lib/ai-data.js');
const reimb = await import('../src/modules/v19/reimburse.js');

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

const ADMIN = process.env['LIFEOS_ADMIN_KEY']!;
bootstrapAdmin();
const app = await buildApp();
// lead 可能尚未在 app.ts 注册财务路由 → 脚本内自行补齐（已注册则跳过，避免重复路由）
if (!app.hasRoute({ method: 'POST', url: '/api/reimbursements' })) {
  const fin = await import('../src/routes/v19-finance.js');
  fin.registerV19FinanceRoutes(app);
  console.log('NOTE  app.ts 未注册 v19-finance 路由，脚本内已临时 registerV19FinanceRoutes(app)');
}
const db = getDb();

const adminId = (db.prepare(`SELECT id FROM members ORDER BY created_at ASC, id ASC LIMIT 1`).get() as { id: string }).id;
const nowIsoStr = new Date().toISOString();
const keyB = generateApiKey();
const keyC = generateApiKey();
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
).run('m-b', '小美', hashKey(keyB), nowIsoStr, nowIsoStr, nowIsoStr);
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
).run('m-c', '小刚', hashKey(keyC), nowIsoStr, nowIsoStr, nowIsoStr);
const HA = { 'x-api-key': ADMIN, 'content-type': 'application/json' };
const HB = { 'x-api-key': keyB, 'content-type': 'application/json' };
const HC = { 'x-api-key': keyC, 'content-type': 'application/json' };

type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any
const get = (url: string, h: Record<string, string>) => app.inject({ method: 'GET', url, headers: h });
const post = (url: string, h: Record<string, string>, payload?: unknown) =>
  app.inject({ method: 'POST', url, headers: h, payload: payload as Json });
const patch = (url: string, h: Record<string, string>, payload?: unknown) =>
  app.inject({ method: 'PATCH', url, headers: h, payload: payload as Json });
// DELETE 不带 body：不能携带 content-type: application/json（Fastify 会报 Body cannot be empty）
const del = (url: string, h: Record<string, string>) => app.inject({ method: 'DELETE', url, headers: { 'x-api-key': h['x-api-key'] } });
const bodyOf = (res: { body: string }): Json => {
  try {
    return JSON.parse(res.body);
  } catch {
    return { raw: res.body };
  }
};
const isErr = (j: Json, code?: string): boolean =>
  typeof j?.error === 'string' && typeof j?.message === 'string' && (code === undefined || j.error === code);

// ---- 时间：以真实当前时间所在上海自然月为测试月，固定 NOW ----
const NOW = new Date();
const ymdParts = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' })
  .formatToParts(NOW)
  .reduce<Record<string, string>>((acc, p) => ((acc[p.type] = p.value), acc), {});
const todayYmd = `${ymdParts['year']}-${ymdParts['month']}-${ymdParts['day']}`;
const monthKey = todayYmd.slice(0, 7);
const dayIso = (d: number, hour = 12): string =>
  new Date(`${monthKey}-${String(d).padStart(2, '0')}T${String(hour).padStart(2, '0')}:00:00+08:00`).toISOString();
const PERIOD = reports.resolveReportPeriod('monthly', { period: monthKey }, NOW);
const NOW_TS = NOW.toISOString();
console.log(`INFO  测试月 ${monthKey}（今天 ${todayYmd}，上海时区）`);

// ---- 工具：账本/口径探针 ----
const factsOf = (ownerId: string) => reports.collectReportFacts(db, ownerId, PERIOD, NOW);
const finOf = (ownerId: string) => reimb.computePeriodFinance(db, ownerId, PERIOD.start_utc[0], PERIOD.start_utc[1]);
const aiOf = (ownerId: string, name: string, message = '这个月花了多少') =>
  buildLifeContext(db, { ownerId, memberName: name, message, nowMs: NOW.getTime() }).text;
const recvOf = (ownerId: string) => reimb.summarizeReceivables(reimb.loadOwnerReimbLedger(db, ownerId));
const reconcileOf = async (key: string): Promise<{ status: number; j: Json }> => {
  const r = await get('/api/reconcile/today', { 'x-api-key': key });
  return { status: r.statusCode, j: bodyOf(r) };
};
const trendOf = (ownerId: string, view?: 'net' | 'cash') =>
  reports.getReportTrendsForMember(ownerId, { granularity: 'month', anchor: todayYmd, now: NOW, view });
const catOf = (list: Array<{ category: string; amount: number; count: number }>, category: string) =>
  list.find((c) => c.category === category);
const near = (a: unknown, b: number): boolean => Math.abs(Number(a) - b) < 0.0001;
const budget = (ownerId: string, category: string, amount: number): void => {
  db.prepare(`INSERT INTO budgets (id, owner_id, month, category, amount, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`).run(
    `bg-${ownerId}-${category}`,
    ownerId,
    monthKey,
    category,
    amount,
    NOW_TS,
    NOW_TS,
  );
};
const insTx = db.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, category, kind, related_txn_no, source, confirm_status, note, occurred_at, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, ?, ?, 'manual', 'confirmed', ?, ?, ?, ?, NULL)`,
);
const addTx = (
  id: string,
  ownerId: string,
  amount: number,
  type: 'expense' | 'income',
  category: string,
  opts: { kind?: string; related?: string | null; note?: string; at?: string } = {},
): void => {
  insTx.run(id, ownerId, amount, type, category, opts.kind ?? 'payment', opts.related ?? null, opts.note ?? null, opts.at ?? dayIso(10), NOW_TS, NOW_TS);
};
const txCount = (id: string): number => (db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE id = ?`).get(id) as { c: number }).c;

let failed = 0;
const summary = (): void => {
  failed = checks.filter((c) => !c.ok).length;
  console.log(`\n===== 汇总：通过 ${checks.length - failed} 项，失败 ${failed} 项 =====`);
};

try {
  /* =====================================================================================
   * 一、鉴权、查询参数校验；成员 A：报销单 CRUD 与未结算前口径
   * ===================================================================================== */
  console.log('\n--- 一、鉴权 / 查询参数 / CRUD 基础 ---');
  {
    const noAuth = await get('/api/reimbursements', { 'content-type': 'application/json' });
    expect('未带 X-API-Key → 401', noAuth.statusCode === 401, `status=${noAuth.statusCode}`);
    const badStatus = await get('/api/reimbursements?status=bogus', HA);
    expect('status=bogus → 400 invalid_query', badStatus.statusCode === 400 && isErr(bodyOf(badStatus), 'invalid_query'), badStatus.body);
    const badDel = await get('/api/reimbursements?include_deleted=maybe', HA);
    expect('include_deleted=maybe → 400 invalid_query', badDel.statusCode === 400 && isErr(bodyOf(badDel), 'invalid_query'), badDel.body);

    const empty = bodyOf(await get('/api/reimbursements', HA));
    expect(
      'A 初始列表：items=[]、count=0、summary.all=0、receivables.total_cents=0',
      Array.isArray(empty.items) && empty.items.length === 0 && empty.count === 0 && empty.summary?.all === 0 && empty.receivables?.total_cents === 0,
      JSON.stringify({ count: empty.count, summary: empty.summary, recv: empty.receivables?.total_cents }),
    );

    // 源交易：出差垫付 600 元（个人先行垫付，其中 500 可报销）
    addTx('a-t1', adminId, 600, 'expense', '差旅', { note: '出差垫付酒店（其中 500 可报销）', at: dayIso(10) });
    budget(adminId, '总预算', 150);
    budget(adminId, '差旅', 120);

    const f0 = factsOf(adminId);
    const r0 = await reconcileOf(ADMIN);
    const t0 = trendOf(adminId);
    expect(
      '无报销单基线：facts.finance.expense=600、income=0、receivables.total_cents=0；reconcile month_spent=600、month_income=0、receivables=0；trends totals.expense=600',
      near(f0.finance.expense, 600) &&
        near(f0.finance.income, 0) &&
        f0.receivables.total_cents === 0 &&
        f0.receivables.outstanding_count === 0 &&
        r0.status === 200 &&
        near(r0.j.month_spent, 600) &&
        near(r0.j.month_income, 0) &&
        r0.j.receivables === 0 &&
        r0.j.receivables_cents === 0 &&
        r0.j.month_reimbursed_offset === 0 &&
        r0.j.month_written_off_added === 0 &&
        near(t0.totals.expense, 600) &&
        near(t0.totals.income, 0) &&
        near(t0.cash.totals.expense, 600),
      JSON.stringify({ f: f0.finance.expense, r: r0.j, t: t0.totals }),
    );

    // 创建：非法入参
    const badCreates: Array<[string, unknown, number]> = [
      ['缺 title → 400', { expected_amount_cents: 5000 }, 400],
      ['expected_amount_cents=0 → 400', { title: 'x', expected_amount_cents: 0 }, 400],
      ['expected_amount_cents 负数 → 400', { title: 'x', expected_amount_cents: -500 }, 400],
      ['expected_amount_cents 小数分 → 400', { title: 'x', expected_amount_cents: 12.5 }, 400],
      ['expected_amount_cents 非数字 → 400', { title: 'x', expected_amount_cents: 'abc' }, 400],
      ['due_date 非法 → 400', { title: 'x', expected_amount_cents: 100, due_date: '2026-13-40' }, 400],
      ['attachment_url 非 http(s) → 400', { title: 'x', expected_amount_cents: 100, attachment_url: 'javascript:alert(1)' }, 400],
      ['source_txn_id 不存在 → 404', { title: 'x', expected_amount_cents: 100, source_txn_id: 'no-such-txn' }, 404],
      ['source_txn_id 属于他人（B 的交易）→ 404', { title: 'x', expected_amount_cents: 100, source_txn_id: 'b-t-office' }, 404],
    ];
    let okBad = true;
    let badDetail = '';
    for (const [name, payload, status] of badCreates) {
      const rr = await post('/api/reimbursements', HA, payload);
      const jj = bodyOf(rr);
      if (rr.statusCode !== status || !isErr(jj)) {
        okBad = false;
        badDetail += `${name}: status=${rr.statusCode} body=${rr.body}; `;
      }
    }
    expect('创建报销单非法入参：400/404 且错误格式 {error,message}（9 种）', okBad, badDetail);

    // 创建（未结算，用于测试 PATCH / DELETE / 软删恢复口径）
    const cr = await post('/api/reimbursements', HA, {
      title: '可删除的垫付',
      expected_amount_cents: 4000,
      source_txn_id: 'a-t1',
      counterparty: '同事',
      due_date: '2026-12-31',
      note: '待确认',
      attachment_url: 'https://example.com/receipt.jpg',
    });
    const rdel = bodyOf(cr);
    expect(
      '创建报销单 → 201：status=open、expected 4000、settled 0、written_off 0、remaining 4000、expected_amount 40、source_txn.id=a-t1、settlements=[]、owner 随当前成员',
      cr.statusCode === 201 &&
        rdel.status === 'open' &&
        rdel.expected_amount_cents === 4000 &&
        rdel.settled_amount_cents === 0 &&
        rdel.written_off_cents === 0 &&
        rdel.remaining_cents === 4000 &&
        near(rdel.expected_amount, 40) &&
        rdel.remaining_amount === 40 &&
        rdel.source_txn_id === 'a-t1' &&
        rdel.source_txn?.id === 'a-t1' &&
        Array.isArray(rdel.settlements) &&
        rdel.settlements.length === 0 &&
        typeof rdel.id === 'string' &&
        rdel.owner_id === undefined,
      cr.body,
    );
    const rdelId = String(rdel.id ?? '');
    db.prepare(`UPDATE reimbursements SET created_at = created_at WHERE id = ?`).run(rdelId);

    // 未结算时：可报销部分 40 从个人消费扣除 → 600-40=560；应收 4000 分单列；income 不变
    {
      const f = factsOf(adminId);
      const r = await reconcileOf(ADMIN);
      const tx = aiOf(adminId, '管理员');
      expect(
        '创建报销单（未结算）：净消费=560（600-40）、普通收入=0、分类差旅=560、预算总已用=560、应收 40 元（4000 分）单列',
        near(f.finance.expense, 560) &&
          near(f.finance.income, 0) &&
          near(f.finance.categories.find((c: Json) => c.category === '差旅')?.amount, 560) &&
          f.receivables.total_cents === 4000 &&
          f.receivables.outstanding_count === 1 &&
          f.receivables.open_count === 1 &&
          near(f.budgets.total_spent, 560) &&
          near(f.budgets.total_budget, 150) &&
          near(f.budgets.remaining, -410) &&
          f.budgets.over_budget === true,
        JSON.stringify({ exp: f.finance.expense, inc: f.finance.income, cats: f.finance.categories, recv: f.receivables, b: f.budgets.total_spent }),
      );
      expect(
        '创建报销单（未结算）：reconcile month_spent=560、month_reimbursed_offset=40、receivables=40、receivables_cents=4000、receivables_count=1、month_income=0',
        r.status === 200 &&
          near(r.j.month_spent, 560) &&
          near(r.j.month_reimbursed_offset, 40) &&
          r.j.receivables === 40 &&
          r.j.receivables_cents === 4000 &&
          r.j.receivables_count === 1 &&
          near(r.j.month_income, 0) &&
          near(r.j.month_cash_expense, 600),
        JSON.stringify(r.j),
      );
      expect(
        '创建报销单（未结算）：ai-data 账本行含「支出 ¥560.00 / 收入 ¥0.00 / 1 笔」「差旅 ¥560.00（100%，1 笔）」「待报销应收 ¥40.00（1 笔未结清」',
        tx.includes('支出 ¥560.00 / 收入 ¥0.00 / 1 笔') && tx.includes('差旅 ¥560.00（100%，1 笔）') && tx.includes('待报销应收 ¥40.00（1 笔未结清'),
        tx,
      );
    }

    // PATCH：未结算时可改 expected_amount_cents；元数据可改
    const p1 = await patch(`/api/reimbursements/${rdelId}`, HA, { expected_amount_cents: 5500 });
    const pj1 = bodyOf(p1);
    expect('PATCH（未结算）expected_amount_cents 4000→5500 → 200 且口径同步（净消费 545、应收 55）', p1.statusCode === 200 && pj1.expected_amount_cents === 5500 && near(factsOf(adminId).finance.expense, 545) && factsOf(adminId).receivables.total_cents === 5500, p1.body);
    const p2 = await patch(`/api/reimbursements/${rdelId}`, HA, { expected_amount_cents: 4000, title: '可删除的垫付（已改）', counterparty: '老王', note: '改了备注', due_date: '2027-01-15' });
    const pj2 = bodyOf(p2);
    expect(
      'PATCH 元数据（title/counterparty/note/due_date）+ expected 改回 4000 → 200，净消费恢复 560、应收 4000',
      p2.statusCode === 200 &&
        pj2.title === '可删除的垫付（已改）' &&
        pj2.counterparty === '老王' &&
        pj2.note === '改了备注' &&
        pj2.due_date === '2027-01-15' &&
        pj2.expected_amount_cents === 4000 &&
        pj2.status === 'open' &&
        near(factsOf(adminId).finance.expense, 560) &&
        factsOf(adminId).receivables.total_cents === 4000,
      p2.body,
    );
    const pBad = await patch(`/api/reimbursements/${rdelId}`, HA, { expected_amount_cents: 0 });
    expect('PATCH expected_amount_cents=0 → 400', pBad.statusCode === 400 && isErr(bodyOf(pBad)), pBad.body);

    // 详情 + 列表
    const g1 = await get(`/api/reimbursements/${rdelId}`, HA);
    const gj1 = bodyOf(g1);
    expect('GET /:id 详情：expected 4000、settled 0、written_off 0、remaining 4000、source_txn 嵌入', g1.statusCode === 200 && gj1.id === rdelId && gj1.expected_amount_cents === 4000 && gj1.remaining_cents === 4000 && gj1.source_txn?.id === 'a-t1' && gj1.source_txn?.amount === 600, g1.body);
    const listOpen = bodyOf(await get('/api/reimbursements?status=open', HA));
    expect('列表 ?status=open：含该 open 单；summary.open=1、outstanding=1、receivable_total_cents=4000', listOpen.count === 1 && listOpen.items[0]?.id === rdelId && listOpen.summary.open === 1 && listOpen.summary.outstanding === 1 && listOpen.summary.receivable_total_cents === 4000 && listOpen.summary.receivable_total === 40, JSON.stringify(listOpen.summary));
    const listPartial = bodyOf(await get('/api/reimbursements?status=partial', HA));
    expect('列表 ?status=partial：不含 open 单（count=0）', listPartial.count === 0);
    const listSettled = bodyOf(await get('/api/reimbursements?status=settled', HA));
    expect('列表 ?status=settled：不含 open 单（count=0）', listSettled.count === 0);

    // 软删（无结算）
    const d1 = await del(`/api/reimbursements/${rdelId}`, HA);
    const dj1 = bodyOf(d1);
    expect('DELETE（无结算）→ 200 {ok:true, id, deleted_at}', d1.statusCode === 200 && dj1.ok === true && dj1.id === rdelId && typeof dj1.deleted_at === 'string', d1.body);
    const g2 = await get(`/api/reimbursements/${rdelId}`, HA);
    expect('软删后 GET /:id → 404 reimbursement_not_found', g2.statusCode === 404 && isErr(bodyOf(g2), 'reimbursement_not_found'), g2.body);
    const listAfterDel = bodyOf(await get('/api/reimbursements', HA));
    expect('软删后默认列表：count=0、summary.all=0（不计入应收）', listAfterDel.count === 0 && listAfterDel.summary.all === 0 && listAfterDel.receivables.total_cents === 0, JSON.stringify({ c: listAfterDel.count, s: listAfterDel.summary }));
    const listWithDel = bodyOf(await get('/api/reimbursements?include_deleted=true', HA));
    expect('include_deleted=true：items 含软删单（count=1、deleted_at 非空），summary.all 仍按有效单=0', listWithDel.count === 1 && listWithDel.items[0]?.id === rdelId && typeof listWithDel.items[0]?.deleted_at === 'string' && listWithDel.summary.all === 0, JSON.stringify({ c: listWithDel.count, s: listWithDel.summary }));
    const d2 = await del(`/api/reimbursements/${rdelId}`, HA);
    expect('重复 DELETE → 200 already_deleted=true（幂等）', d2.statusCode === 200 && bodyOf(d2).already_deleted === true && bodyOf(d2).ok === true, d2.body);
    const fDel = factsOf(adminId);
    expect('软删后口径恢复：净消费 600、应收 0、普通收入 0；reconcile month_spent=600、receivables_cents=0', near(fDel.finance.expense, 600) && fDel.receivables.total_cents === 0 && near(fDel.finance.income, 0) && near((await reconcileOf(ADMIN)).j.month_spent, 600) && (await reconcileOf(ADMIN)).j.receivables_cents === 0, JSON.stringify({ e: fDel.finance.expense, r: fDel.receivables.total_cents }));
    const delB = await del(`/api/reimbursements/${rdelId}`, HB);
    expect('成员 B 删除 A 的已软删报销单 → 404（不泄露存在性）', delB.statusCode === 404, delB.body);
  }

  /* =====================================================================================
   * 二、成员 A 主场景：垫付 600（500 可报）→ 分两次到账 300、200
   * ===================================================================================== */
  console.log('\n--- 二、A 主场景：垫付 600（500 可报）→ 到账 300 → 到账 200 ---');
  const r1Res = await post('/api/reimbursements', HA, {
    title: '出差垫付',
    expected_amount_cents: 50000,
    source_txn_id: 'a-t1',
    counterparty: '公司财务',
    due_date: '2026-12-31',
    note: '酒店住宿',
    attachment_url: 'https://example.com/invoice.jpg',
  });
  const r1 = bodyOf(r1Res);
  const R1 = String(r1.id ?? '');
  expect('A 创建报销单 R1（expected=50000 分，source=a-t1）→ 201 open', r1Res.statusCode === 201 && R1.length > 0 && r1.status === 'open' && r1.expected_amount_cents === 50000 && r1.settled_amount_cents === 0 && r1.remaining_cents === 50000 && r1.source_txn?.id === 'a-t1', r1Res.body);

  // 创建后（未到账）：净消费 100、应收 500、收入 0
  {
    const f = factsOf(adminId);
    const r = await reconcileOf(ADMIN);
    const tx = aiOf(adminId, '管理员');
    const t = trendOf(adminId);
    expect(
      'A 到账前：facts 净消费=100、普通收入=0、净额=-100、差旅分类=100、receivables=500 元/50000 分/1 笔未结清',
      near(f.finance.expense, 100) &&
        near(f.finance.income, 0) &&
        near(f.finance.net, -100) &&
        f.finance.expense_count === 1 &&
        f.finance.income_count === 0 &&
        f.finance.categories.length === 1 &&
        f.finance.categories[0].category === '差旅' &&
        near(f.finance.categories[0].amount, 100) &&
        f.finance.income_categories.length === 0 &&
        f.receivables.total === 500 &&
        f.receivables.total_cents === 50000 &&
        f.receivables.count === 1 &&
        f.receivables.outstanding_count === 1 &&
        f.receivables.open_count === 1,
      JSON.stringify({ f: f.finance, recv: f.receivables }),
    );
    const totalB = f.budgets.items.find((b: Json) => b.category === '总预算');
    const travelB = f.budgets.items.find((b: Json) => b.category === '差旅');
    expect(
      'A 到账前：预算按净消费口径 — 总预算 150/已用 100/剩余 50/used_pct 66.7/未超支；差旅预算 120/已用 100/剩余 20/83.3/接近上限/未超支',
      near(f.budgets.total_budget, 150) &&
        near(f.budgets.total_spent, 100) &&
        near(f.budgets.remaining, 50) &&
        near(f.budgets.used_pct, 66.7) &&
        f.budgets.over_budget === false &&
        totalB === undefined &&
        near(travelB?.budget, 120) &&
        near(travelB?.spent, 100) &&
        near(travelB?.remaining, 20) &&
        near(travelB?.used_pct, 83.3) &&
        travelB?.over_budget === false &&
        travelB?.near_limit === true &&
        travelB?.status === '接近上限',
      JSON.stringify(f.budgets),
    );
    expect(
      'A 到账前：reconcile month=当月、month_spent=100、month_income=0、receivables=500/50000 分/1 笔、month_reimbursed_offset=500、month_written_off_added=0、month_cash_expense=600、month_refund=0',
      r.status === 200 &&
        r.j.month === monthKey &&
        near(r.j.month_spent, 100) &&
        near(r.j.month_income, 0) &&
        r.j.receivables === 500 &&
        r.j.receivables_cents === 50000 &&
        r.j.receivables_count === 1 &&
        near(r.j.month_reimbursed_offset, 500) &&
        near(r.j.month_written_off_added, 0) &&
        near(r.j.month_cash_expense, 600) &&
        near(r.j.month_refund, 0),
      JSON.stringify(r.j),
    );
    expect(
      'A 到账前：ai-data 账本行含「支出 ¥100.00 / 收入 ¥0.00 / 1 笔」「分类 Top1：差旅 ¥100.00（100%，1 笔）」「总预算 ¥150.00 已用 ¥100.00（67%）」「差旅 ¥120.00 已用 ¥100.00（83%，超支风险）」「待报销应收 ¥500.00（1 笔未结清」',
      tx.includes('支出 ¥100.00 / 收入 ¥0.00 / 1 笔') &&
        tx.includes('分类 Top1：差旅 ¥100.00（100%，1 笔）') &&
        tx.includes('总预算 ¥150.00 已用 ¥100.00（67%）') &&
        tx.includes('差旅 ¥120.00 已用 ¥100.00（83%，超支风险）') &&
        tx.includes('- 应收｜待报销应收 ¥500.00（1 笔未结清，单独列示，不计入支出/收入）'),
      tx,
    );
    expect(
      'A 到账前：trends(net) totals.expense=100/income=0/net=-100/count=1、reimbursed_offset=500、categories 差旅 100；cash totals.expense=600/income=0；budget.total_spent=100',
      t.view === 'net' &&
        near(t.totals.expense, 100) &&
        near(t.totals.income, 0) &&
        near(t.totals.net, -100) &&
        t.totals.count === 1 &&
        near(t.totals.reimbursed_offset, 500) &&
        t.totals.refund_total === undefined &&
        t.categories.length === 1 &&
        t.categories[0].category === '差旅' &&
        near(t.categories[0].amount, 100) &&
        near(t.cash.totals.expense, 600) &&
        near(t.cash.totals.income, 0) &&
        near(t.budget.total_spent, 100),
      JSON.stringify({ tot: t.totals, cash: t.cash.totals, cats: t.categories }),
    );
  }

  // 结算入参校验（状态不变）
  {
    const cases: Array<[string, unknown, number]> = [
      ['缺 amount_cents → 400', { txn_id: null }, 400],
      ['amount_cents=0 → 400', { amount_cents: 0 }, 400],
      ['amount_cents 负数 → 400', { amount_cents: -100 }, 400],
      ['amount_cents 小数 → 400', { amount_cents: 12.5 }, 400],
      ['amount_cents 非数字 → 400', { amount_cents: 'abc' }, 400],
      ['结算超过 remaining（60000 > 50000）→ 400 amount_exceeds_remaining', { amount_cents: 60000 }, 400],
      ['txn_id 不存在 → 404 txn_not_found', { amount_cents: 30000, txn_id: 'no-such-txn' }, 404],
      ['txn_id 属于他人（B 的收入）→ 404 txn_not_found', { amount_cents: 30000, txn_id: 'b-i-1' }, 404],
      ['txn_id 为支出交易 → 400 txn_not_income', { amount_cents: 30000, txn_id: 'a-t1' }, 400],
    ];
    let ok = true;
    let detail = '';
    for (const [name, payload, status] of cases) {
      const rr = await post(`/api/reimbursements/${R1}/settle`, HA, payload);
      const jj = bodyOf(rr);
      if (rr.statusCode !== status || !isErr(jj)) {
        ok = false;
        detail += `${name}: status=${rr.statusCode} body=${rr.body}; `;
      } else if (name.includes('amount_exceeds_remaining') && (jj.error !== 'amount_exceeds_remaining' || jj.remaining_cents !== 50000)) {
        ok = false;
        detail += `${name}: code/extra 不符 body=${rr.body}; `;
      } else if (name.includes('txn_not_found') && jj.error !== 'txn_not_found') {
        ok = false;
        detail += `${name}: code=${jj.error}; `;
      } else if (name.includes('txn_not_income') && jj.error !== 'txn_not_income') {
        ok = false;
        detail += `${name}: code=${jj.error}; `;
      }
    }
    expect('settle 非法入参：0/负/小数/非数字/超剩余/非法 txn_id 均 400/404 且错误码正确（9 种，不落结算）', ok, detail);
    const g = bodyOf(await get(`/api/reimbursements/${R1}`, HA));
    expect('非法 settle 后状态不变：settled=0、remaining=50000、open、settlements=[]', g.status === 'open' && g.settled_amount_cents === 0 && g.remaining_cents === 50000 && g.settlements.length === 0, g.status);
  }

  // 第一次到账 300（关联 A 的 income 交易 a-inc-1）
  addTx('a-inc-1', adminId, 300, 'income', '报销', { note: '公司打款 300', at: dayIso(12) });
  {
    // 未关联 settlement 前：这笔 income 暂按普通收入统计（普通收入 300、消费 100）
    const fPre = factsOf(adminId);
    expect('到账交易 a-inc-1 在 settle 关联前暂按普通收入 300 统计（对照）', near(fPre.finance.income, 300) && fPre.receivables.total_cents === 50000, JSON.stringify({ inc: fPre.finance.income }));
  }
  const settle1Res = await post(`/api/reimbursements/${R1}/settle`, HA, { amount_cents: 30000, txn_id: 'a-inc-1', settled_at: dayIso(12) });
  const s1 = bodyOf(settle1Res);
  expect(
    '第一次到账 300（settle 30000 分 + txn_id=a-inc-1）→ 200：status=partial、settled=30000、remaining=20000、written_off=0、settlements 1 条含 txn_id、settlement.amount=300',
    settle1Res.statusCode === 200 &&
      s1.status === 'partial' &&
      s1.settled_amount_cents === 30000 &&
      s1.remaining_cents === 20000 &&
      s1.written_off_cents === 0 &&
      near(s1.settled_amount, 300) &&
      near(s1.remaining_amount, 200) &&
      Array.isArray(s1.settlements) &&
      s1.settlements.length === 1 &&
      s1.settlements[0].txn_id === 'a-inc-1' &&
      s1.settlements[0].amount_cents === 30000 &&
      near(s1.settlements[0].amount, 300) &&
      typeof s1.settlements[0].settled_at === 'string' &&
      typeof s1.settlement?.id === 'string' &&
      s1.settlement.amount_cents === 30000 &&
      s1.settlement.txn_id === 'a-inc-1',
    settle1Res.body,
  );
  {
    const txn = db.prepare(`SELECT note FROM transactions WHERE id = 'a-inc-1'`).get() as { note: string };
    expect('到账交易备注追加【报销到账:出差垫付】标记且保留原备注', txn.note.includes('公司打款 300') && txn.note.includes('【报销到账:出差垫付】'), txn.note);
    const f = factsOf(adminId);
    const r = await reconcileOf(ADMIN);
    const tx = aiOf(adminId, '管理员');
    const t = trendOf(adminId);
    expect(
      'A 到账 300 后：净消费=100、普通收入=0（到账不计收入）、income_count=0、income_categories=[]、应收=200 元/20000 分/1 笔、差旅=100',
      near(f.finance.expense, 100) &&
        near(f.finance.income, 0) &&
        f.finance.expense_count === 1 &&
        f.finance.income_count === 0 &&
        f.finance.income_categories.length === 0 &&
        near(f.finance.categories[0]?.amount, 100) &&
        f.receivables.total_cents === 20000 &&
        near(f.receivables.total, 200) &&
        f.receivables.outstanding_count === 1 &&
        f.receivables.partial_count === 1 &&
        near(f.budgets.total_spent, 100) &&
        near(f.budgets.items.find((b: Json) => b.category === '差旅')?.spent, 100),
      JSON.stringify({ f: f.finance, recv: f.receivables }),
    );
    expect(
      'A 到账 300 后：reconcile month_spent=100、month_income=0、month_cash_expense=600、month_reimbursed_offset=500、month_written_off_added=0、receivables=200/20000 分/1 笔',
      near(r.j.month_spent, 100) &&
        near(r.j.month_income, 0) &&
        near(r.j.month_cash_expense, 600) &&
        near(r.j.month_reimbursed_offset, 500) &&
        near(r.j.month_written_off_added, 0) &&
        r.j.receivables === 200 &&
        r.j.receivables_cents === 20000 &&
        r.j.receivables_count === 1,
      JSON.stringify(r.j),
    );
    expect(
      'A 到账 300 后：ai-data 含「支出 ¥100.00 / 收入 ¥0.00 / 1 笔」「待报销应收 ¥200.00（1 笔未结清」，不含「收入 ¥300.00」「报销 ¥300.00」',
      tx.includes('支出 ¥100.00 / 收入 ¥0.00 / 1 笔') && tx.includes('待报销应收 ¥200.00（1 笔未结清') && !tx.includes('收入 ¥300.00') && !tx.includes('报销 ¥300.00'),
      tx,
    );
    expect(
      'A 到账 300 后：trends net totals.expense=100/income=0/reimbursed_offset=500；cash totals.expense=600/income=300/settlement_received=300/refund 未出现',
      near(t.totals.expense, 100) &&
        near(t.totals.income, 0) &&
        near(t.totals.reimbursed_offset, 500) &&
        t.totals.settlement_received === undefined &&
        near(t.cash.totals.expense, 600) &&
        near(t.cash.totals.income, 300) &&
        near(t.cash.totals.settlement_received, 300) &&
        t.cash.totals.refund_total === undefined,
      JSON.stringify({ net: t.totals, cash: t.cash.totals }),
    );
    // 纯函数口径函数直测（单笔交易粒度）
    const row = db.prepare(`SELECT * FROM transactions WHERE id = 'a-t1'`).get() as Json;
    const reimbRow = db.prepare(`SELECT * FROM reimbursements WHERE id = ?`).get(R1) as Json;
    const effect = reimb.reimbursementEffect(reimbRow, db.prepare(`SELECT * FROM reimbursement_settlements WHERE reimbursement_id = ?`).all(R1) as Json[]);
    const personal = reimb.personalConsumptionOfTxn(row, reimbRow);
    expect(
      '纯函数：reimbursementEffect → status=partial、expected=50000、settled=30000、written_off=0、remaining=20000、receivable=20000；personalConsumptionOfTxn(a-t1, R1)=100',
      effect.status === 'partial' &&
        effect.expected_cents === 50000 &&
        effect.settled_cents === 30000 &&
        effect.written_off_cents === 0 &&
        effect.remaining_cents === 20000 &&
        near(effect.expected_yuan, 500) &&
        near(effect.settled_yuan, 300) &&
        near(effect.written_off_yuan, 0) &&
        near(effect.remaining_yuan, 200) &&
        near(personal, 100),
      JSON.stringify({ effect, personal }),
    );
  }

  // 隐私：B 看不到 A 的报销；B 的 reports/ai-data/reconcile 不含 A 的报销
  console.log('\n--- 二·隐私：成员 B 隔离 ---');
  {
    addTx('b-t-office', 'm-b', 600, 'expense', '办公', { note: 'B 的办公采购垫付（其中 500 可报销）', at: dayIso(10) });
    addTx('b-i-1', 'm-b', 300, 'income', '报销', { note: 'B 公司打款', at: dayIso(12) });
    const lb = bodyOf(await get('/api/reimbursements', HB));
    expect('B 列表：看不到 A 的 R1（items=[]、count=0、receivables 全 0）', lb.count === 0 && lb.items.length === 0 && lb.summary.all === 0 && lb.receivables.total_cents === 0, JSON.stringify(lb));
    const fb = factsOf('m-b');
    const rb = await reconcileOf(keyB);
    const tb = aiOf('m-b', '小美');
    expect(
      'B 的 reports facts/ai-data/reconcile 不含 A 的报销：receivables.total_cents=0、无「待报销应收」行、reconcile receivables_cents=0、B 自身净消费=600（尚无 B 的报销单）',
      fb.receivables.total_cents === 0 &&
        fb.receivables.items.length === 0 &&
        near(fb.finance.expense, 600) &&
        !tb.includes('待报销应收') &&
        rb.j.receivables_cents === 0 &&
        rb.j.receivables_count === 0 &&
        near(rb.j.month_spent, 600) &&
        near(rb.j.month_reimbursed_offset, 0) &&
        near(trendOf('m-b').totals.expense, 600) &&
        trendOf('m-b').totals.reimbursed_offset === undefined,
      JSON.stringify({ fb: fb.receivables.total_cents, exp: fb.finance.expense, r: { spent: rb.j.month_spent, recv: rb.j.receivables_cents } }),
    );
    const cross: Array<[string, () => Promise<{ statusCode: number; body: string }>]> = [
      ['B GET A 的报销单 → 404', () => get(`/api/reimbursements/${R1}`, HB)],
      ['B PATCH A 的报销单 → 404', () => patch(`/api/reimbursements/${R1}`, HB, { title: '越权改名' })],
      ['B PATCH A 的 expected → 404', () => patch(`/api/reimbursements/${R1}`, HB, { expected_amount_cents: 1 })],
      ['B DELETE A 的报销单 → 404', () => del(`/api/reimbursements/${R1}`, HB)],
      ['B 对 A 的报销单 settle → 404', () => post(`/api/reimbursements/${R1}/settle`, HB, { amount_cents: 100 })],
      ['B 对 A 的报销单 write-off → 404', () => post(`/api/reimbursements/${R1}/write-off`, HB, {})],
    ];
    let okCross = true;
    let crossDetail = '';
    for (const [name, fn] of cross) {
      const rr = await fn();
      if (rr.statusCode !== 404) {
        okCross = false;
        crossDetail += `${name}: status=${rr.statusCode} body=${rr.body}; `;
      }
    }
    expect('跨成员访问一律 404（GET/PATCH/DELETE/settle/write-off 共 6 种）', okCross, crossDetail);
    const gA = bodyOf(await get(`/api/reimbursements/${R1}`, HA));
    expect('越权尝试后 A 的报销单未被改动：title=出差垫付、expected=50000、settled=30000、status=partial、settlements=1', gA.title === '出差垫付' && gA.expected_amount_cents === 50000 && gA.settled_amount_cents === 30000 && gA.status === 'partial' && gA.settlements.length === 1, JSON.stringify({ t: gA.title, e: gA.expected_amount_cents, s: gA.settled_amount_cents, st: gA.status }));
    const crossTxn = await post(`/api/reimbursements/${R1}/settle`, HA, { amount_cents: 100, txn_id: 'b-i-1' });
    expect('A 用 B 的 income 交易关联 settle → 404 txn_not_found', crossTxn.statusCode === 404 && isErr(bodyOf(crossTxn), 'txn_not_found'), crossTxn.body);

    // 已有到账（partial）后：PATCH expected → 409；DELETE → 409；元数据仍可改；write-off 金额不符 → 400
    const pExp = await patch(`/api/reimbursements/${R1}`, HA, { expected_amount_cents: 60000 });
    expect('A PATCH 已结算单 expected_amount_cents → 409 reimbursement_locked', pExp.statusCode === 409 && isErr(bodyOf(pExp), 'reimbursement_locked'), pExp.body);
    const pSame = await patch(`/api/reimbursements/${R1}`, HA, { expected_amount_cents: 50000 });
    expect('A PATCH 已结算单 expected 传相同值（无变化）→ 200 允许', pSame.statusCode === 200 && bodyOf(pSame).expected_amount_cents === 50000, pSame.body);
    const pMeta = await patch(`/api/reimbursements/${R1}`, HA, { note: '酒店住宿（发票已交）', counterparty: '财务部小王' });
    expect('A PATCH 已结算单元数据（note/counterparty）→ 200 允许且结算数据不变', pMeta.statusCode === 200 && bodyOf(pMeta).note === '酒店住宿（发票已交）' && bodyOf(pMeta).counterparty === '财务部小王' && bodyOf(pMeta).settled_amount_cents === 30000 && bodyOf(pMeta).status === 'partial', pMeta.body);
    const dRej = await del(`/api/reimbursements/${R1}`, HA);
    expect('A DELETE 已有结算记录的报销单 → 409 reimbursement_has_settlements（不软删、不级联删结算）', dRej.statusCode === 409 && isErr(bodyOf(dRej), 'reimbursement_has_settlements'), dRej.body);
    const settleCount = (db.prepare(`SELECT COUNT(*) AS c FROM reimbursement_settlements WHERE reimbursement_id = ?`).get(R1) as { c: number }).c;
    expect('被拒删除后：报销单仍在、结算记录仍 1 条', settleCount === 1 && (await get(`/api/reimbursements/${R1}`, HA)).statusCode === 200);
    const woBad0 = await post(`/api/reimbursements/${R1}/write-off`, HA, { amount_cents: 0 });
    expect('write-off amount_cents=0 → 400 invalid_amount', woBad0.statusCode === 400 && isErr(bodyOf(woBad0)), woBad0.body);
    const woBad = await post(`/api/reimbursements/${R1}/write-off`, HA, { amount_cents: 10000 });
    expect('write-off amount_cents=10000 ≠ 剩余 20000 → 400 amount_must_equal_remaining（extra.remaining_cents=20000）', woBad.statusCode === 400 && isErr(bodyOf(woBad), 'amount_must_equal_remaining') && bodyOf(woBad).remaining_cents === 20000, woBad.body);
    const woBadNeg = await post(`/api/reimbursements/${R1}/write-off`, HA, { amount_cents: -5 });
    expect('write-off amount_cents 负数 → 400', woBadNeg.statusCode === 400 && isErr(bodyOf(woBadNeg)), woBadNeg.body);
    const gAfter = bodyOf(await get(`/api/reimbursements/${R1}`, HA));
    expect('被拒 write-off 后状态不变：仍 partial、written_off=0、remaining=20000', gAfter.status === 'partial' && gAfter.written_off_cents === 0 && gAfter.remaining_cents === 20000, JSON.stringify({ st: gAfter.status, w: gAfter.written_off_cents, r: gAfter.remaining_cents }));
  }

  // 第二次到账 200（不关联交易）→ settled
  const settle2Res = await post(`/api/reimbursements/${R1}/settle`, HA, { amount_cents: 20000, settled_at: dayIso(15) });
  const s2 = bodyOf(settle2Res);
  expect(
    '第二次到账 200（settle 20000）→ 200：status=settled、settled=50000、remaining=0、written_off=0、settlements=2 条（第 2 条 txn_id=null）',
    settle2Res.statusCode === 200 &&
      s2.status === 'settled' &&
      s2.settled_amount_cents === 50000 &&
      s2.remaining_cents === 0 &&
      s2.written_off_cents === 0 &&
      near(s2.settled_amount, 500) &&
      near(s2.remaining_amount, 0) &&
      s2.settlements.length === 2 &&
      s2.settlements[1].txn_id === null &&
      s2.settlements[1].amount_cents === 20000 &&
      s2.settlement?.amount_cents === 20000,
    settle2Res.body,
  );
  {
    const f = factsOf(adminId);
    const r = await reconcileOf(ADMIN);
    const tx = aiOf(adminId, '管理员');
    const t = trendOf(adminId);
    const listSettled = bodyOf(await get('/api/reimbursements?status=settled', HA));
    const listOpen = bodyOf(await get('/api/reimbursements?status=open', HA));
    expect(
      'A 全部到账后：净消费=100、普通收入=0、应收=0（total_cents=0、outstanding_count=0）、差旅=100、预算总已用=100/剩余 50',
      near(f.finance.expense, 100) &&
        near(f.finance.income, 0) &&
        f.finance.income_count === 0 &&
        f.receivables.total_cents === 0 &&
        f.receivables.total === 0 &&
        f.receivables.outstanding_count === 0 &&
        f.receivables.settled_count === 1 &&
        near(f.finance.categories[0]?.amount, 100) &&
        near(f.budgets.total_spent, 100) &&
        near(f.budgets.remaining, 50) &&
        f.budgets.over_budget === false,
      JSON.stringify({ e: f.finance.expense, i: f.finance.income, recv: f.receivables, b: f.budgets.total_spent }),
    );
    expect(
      'A 全部到账后：reconcile month_spent=100、month_income=0、receivables=0/0 分/0 笔、month_reimbursed_offset=500、month_cash_expense=600',
      near(r.j.month_spent, 100) && near(r.j.month_income, 0) && r.j.receivables === 0 && r.j.receivables_cents === 0 && r.j.receivables_count === 0 && near(r.j.month_reimbursed_offset, 500) && near(r.j.month_cash_expense, 600),
      JSON.stringify(r.j),
    );
    expect(
      'A 全部到账后：ai-data 含「支出 ¥100.00 / 收入 ¥0.00 / 1 笔」与「待报销应收 ¥200.00」不再出现；含预算「总预算 ¥150.00 已用 ¥100.00（67%）」',
      tx.includes('支出 ¥100.00 / 收入 ¥0.00 / 1 笔') && tx.includes('差旅 ¥100.00（100%，1 笔）') && !tx.includes('待报销应收') && tx.includes('总预算 ¥150.00 已用 ¥100.00（67%）') && !tx.includes('收入 ¥500.00'),
      tx,
    );
    expect(
      'A 全部到账后：trends net totals.expense=100/income=0/reimbursed_offset=500；cash totals.expense=600/income=300/settlement_received=300',
      near(t.totals.expense, 100) && near(t.totals.income, 0) && near(t.totals.reimbursed_offset, 500) && near(t.cash.totals.expense, 600) && near(t.cash.totals.income, 300) && near(t.cash.totals.settlement_received, 300),
      JSON.stringify({ net: t.totals, cash: t.cash.totals }),
    );
    expect(
      '列表过滤：?status=settled 含 R1（count=1、summary.settled=1、outstanding=0、receivable_total_cents=0）；?status=open/partial 均为 0',
      listSettled.count === 1 && listSettled.items[0]?.id === R1 && listSettled.summary.settled === 1 && listSettled.summary.outstanding === 0 && listSettled.summary.receivable_total_cents === 0 && listOpen.count === 0 && bodyOf(await get('/api/reimbursements?status=partial', HA)).count === 0,
      JSON.stringify(listSettled.summary),
    );
    const again = await post(`/api/reimbursements/${R1}/settle`, HA, { amount_cents: 1 });
    expect('已 settled 再 settle → 409 reimbursement_settled', again.statusCode === 409 && isErr(bodyOf(again), 'reimbursement_settled'), again.body);
    const againTxn = await post(`/api/reimbursements/${R1}/settle`, HA, { amount_cents: 1, txn_id: 'a-inc-1' });
    expect('已 settled 再 settle（带 txn_id）→ 409 reimbursement_settled', againTxn.statusCode === 409 && isErr(bodyOf(againTxn), 'reimbursement_settled'), againTxn.body);
    const woSettled = await post(`/api/reimbursements/${R1}/write-off`, HA, {});
    expect('已 settled 再 write-off → 409 reimbursement_settled', woSettled.statusCode === 409 && isErr(bodyOf(woSettled), 'reimbursement_settled'), woSettled.body);
    const g = bodyOf(await get(`/api/reimbursements/${R1}`, HA));
    expect('被拒后 R1 仍为 settled、settlements 仍 2 条', g.status === 'settled' && g.settlements.length === 2 && g.settled_amount_cents === 50000, JSON.stringify({ st: g.status, n: g.settlements.length }));
  }

  /* =====================================================================================
   * 三、成员 B：垫付 600（500 可报）→ 到账 300（partial）→ 核销剩余 200 → 净消费 300、应收 0
   * ===================================================================================== */
  console.log('\n--- 三、B 核销场景：垫付 600（500 可报）→ 到账 300 → 核销剩余 200 ---');
  const brRes = await post('/api/reimbursements', HB, { title: '公司采购垫付', expected_amount_cents: 50000, source_txn_id: 'b-t-office', note: '办公用品' });
  const br = bodyOf(brRes);
  const BR = String(br.id ?? '');
  expect('B 创建报销单（expected=50000，source=b-t-office）→ 201 open', brRes.statusCode === 201 && BR.length > 0 && br.status === 'open' && br.source_txn?.id === 'b-t-office', brRes.body);
  {
    const f = factsOf('m-b');
    expect('B 创建后（未到账）：净消费=100（600-500）、应收=500 元/50000 分；b-i-1 暂按普通收入 300（对照）', near(f.finance.expense, 100) && f.receivables.total_cents === 50000 && near(f.finance.income, 300), JSON.stringify({ e: f.finance.expense, i: f.finance.income, r: f.receivables.total_cents }));
  }
  const bs1Res = await post(`/api/reimbursements/${BR}/settle`, HB, { amount_cents: 30000, txn_id: 'b-i-1', settled_at: dayIso(12) });
  const bs1 = bodyOf(bs1Res);
  expect('B 第一次到账 300（txn_id=b-i-1）→ 200 partial：settled=30000、remaining=20000、written_off=0', bs1Res.statusCode === 200 && bs1.status === 'partial' && bs1.settled_amount_cents === 30000 && bs1.remaining_cents === 20000 && bs1.written_off_cents === 0 && bs1.settlements.length === 1 && bs1.settlements[0].txn_id === 'b-i-1', bs1Res.body);
  {
    const f = factsOf('m-b');
    const r = await reconcileOf(keyB);
    const tb = aiOf('m-b', '小美');
    expect(
      'B 到账 300 后（核销前）：净消费=100、普通收入=0（b-i-1 为报销到账不计收入）、应收=200 元/20000 分/1 笔、分类办公=100',
      near(f.finance.expense, 100) && near(f.finance.income, 0) && f.finance.income_count === 0 && f.finance.income_categories.length === 0 && near(f.finance.categories.find((c: Json) => c.category === '办公')?.amount, 100) && f.receivables.total_cents === 20000 && near(f.receivables.total, 200) && f.receivables.partial_count === 1,
      JSON.stringify({ e: f.finance.expense, i: f.finance.income, r: f.receivables, c: f.finance.categories }),
    );
    expect(
      'B 到账 300 后：reconcile month_spent=100、month_income=0、receivables=200/20000 分/1 笔、month_reimbursed_offset=500、month_written_off_added=0、month_cash_expense=600',
      near(r.j.month_spent, 100) && near(r.j.month_income, 0) && r.j.receivables === 200 && r.j.receivables_cents === 20000 && r.j.receivables_count === 1 && near(r.j.month_reimbursed_offset, 500) && near(r.j.month_written_off_added, 0) && near(r.j.month_cash_expense, 600),
      JSON.stringify(r.j),
    );
    expect(
      'B 到账 300 后：ai-data 含「支出 ¥100.00 / 收入 ¥0.00 / 1 笔」「办公 ¥100.00（100%，1 笔）」「待报销应收 ¥200.00（1 笔未结清」',
      tb.includes('支出 ¥100.00 / 收入 ¥0.00 / 1 笔') && tb.includes('办公 ¥100.00（100%，1 笔）') && tb.includes('待报销应收 ¥200.00（1 笔未结清') && !tb.includes('收入 ¥300.00'),
      tb,
    );
  }

  let woRes = await post(`/api/reimbursements/${BR}/write-off`, HB, {});
  let wo = bodyOf(woRes);
  expect(
    'B 核销（缺省 amount_cents=剩余 20000）→ 200：status=written_off、written_off=20000（written_off_amount=200）、remaining=0、remaining_amount=0、settled=30000、idempotent=false、note 含【核销】标记',
    woRes.statusCode === 200 &&
      wo.status === 'written_off' &&
      wo.written_off_cents === 20000 &&
      near(wo.written_off_amount, 200) &&
      wo.remaining_cents === 0 &&
      near(wo.remaining_amount, 0) &&
      wo.settled_amount_cents === 30000 &&
      wo.settlements.length === 1 &&
      wo.idempotent === false &&
      typeof wo.note === 'string' &&
      wo.note.includes('【核销】'),
    woRes.body,
  );
  {
    const f = factsOf('m-b');
    const r = await reconcileOf(keyB);
    const tb = aiOf('m-b', '小美');
    const t = trendOf('m-b');
    const listWo = bodyOf(await get('/api/reimbursements?status=written_off', HB));
    const listPartial = bodyOf(await get('/api/reimbursements?status=partial', HB));
    expect(
      'B 核销剩余 200 后：净消费=300（600-500+200）、普通收入=0、应收=0、分类办公=300、预算 total_spent=300',
      near(f.finance.expense, 300) && near(f.finance.income, 0) && f.finance.income_count === 0 && f.receivables.total_cents === 0 && f.receivables.total === 0 && f.receivables.outstanding_count === 0 && f.receivables.written_off_count === 1 && f.finance.categories.length === 1 && f.finance.categories[0].category === '办公' && near(f.finance.categories[0].amount, 300) && near(f.budgets.total_spent, 300),
      JSON.stringify({ e: f.finance.expense, i: f.finance.income, recv: f.receivables, cats: f.finance.categories }),
    );
    expect(
      'B 核销后：reconcile month_spent=300、month_income=0、month_reimbursed_offset=500、month_written_off_added=200、receivables=0/0 分/0 笔、month_cash_expense=600',
      near(r.j.month_spent, 300) && near(r.j.month_income, 0) && near(r.j.month_reimbursed_offset, 500) && near(r.j.month_written_off_added, 200) && r.j.receivables === 0 && r.j.receivables_cents === 0 && r.j.receivables_count === 0 && near(r.j.month_cash_expense, 600),
      JSON.stringify(r.j),
    );
    expect(
      'B 核销后：ai-data 含「支出 ¥300.00 / 收入 ¥0.00 / 1 笔」「办公 ¥300.00（100%，1 笔）」，无「待报销应收」',
      tb.includes('支出 ¥300.00 / 收入 ¥0.00 / 1 笔') && tb.includes('办公 ¥300.00（100%，1 笔）') && !tb.includes('待报销应收'),
      tb,
    );
    expect(
      'B 核销后：trends net totals.expense=300/income=0/net=-300/written_off_added=200/reimbursed_offset=500；cash totals.expense=600/income=300/settlement_received=300',
      near(t.totals.expense, 300) && near(t.totals.income, 0) && near(t.totals.net, -300) && near(t.totals.written_off_added, 200) && near(t.totals.reimbursed_offset, 500) && !('settlement_received' in t.totals) && near(t.cash.totals.expense, 600) && near(t.cash.totals.income, 300) && near(t.cash.totals.settlement_received, 300) && t.cash.totals.written_off_added === undefined,
      JSON.stringify({ net: t.totals, cash: t.cash.totals }),
    );
    expect(
      'B 列表过滤：?status=written_off 含该单（summary.written_off=1、settled=0、outstanding=0、receivable_total_cents=0）；?status=partial 不含（count=0）',
      listWo.count === 1 && listWo.items[0]?.id === BR && listWo.summary.written_off === 1 && listWo.summary.settled === 0 && listWo.summary.outstanding === 0 && listWo.summary.receivable_total_cents === 0 && listPartial.count === 0,
      JSON.stringify({ c: listWo.count, s: listWo.summary, cp: listPartial.count }),
    );
    const woAgain = await post(`/api/reimbursements/${BR}/write-off`, HB, {});
    const wj2 = bodyOf(woAgain);
    expect('已核销再次 write-off → 200 幂等（idempotent=true、written_off_cents 仍 20000、note 不重复追加）', woAgain.statusCode === 200 && wj2.idempotent === true && wj2.status === 'written_off' && wj2.written_off_cents === 20000 && (wj2.note.match(/【核销】/g) ?? []).length === 1, woAgain.body);
    const settleAfterWo = await post(`/api/reimbursements/${BR}/settle`, HB, { amount_cents: 100 });
    expect('已 written_off 再 settle → 409 reimbursement_written_off', settleAfterWo.statusCode === 409 && isErr(bodyOf(settleAfterWo), 'reimbursement_written_off'), settleAfterWo.body);
    const pExpWo = await patch(`/api/reimbursements/${BR}`, HB, { expected_amount_cents: 60000 });
    expect('已核销 PATCH expected_amount_cents → 409 reimbursement_locked', pExpWo.statusCode === 409 && isErr(bodyOf(pExpWo), 'reimbursement_locked'), pExpWo.body);
    const pNoteWo = await patch(`/api/reimbursements/${BR}`, HB, { note: '办公用品（剩余已核销）' });
    expect('已核销 PATCH 元数据 note → 200 允许，状态仍 written_off、written_off_cents 仍 20000', pNoteWo.statusCode === 200 && bodyOf(pNoteWo).note === '办公用品（剩余已核销）' && bodyOf(pNoteWo).status === 'written_off' && bodyOf(pNoteWo).written_off_cents === 20000, pNoteWo.body);
    const dWo = await del(`/api/reimbursements/${BR}`, HB);
    expect('已核销（有结算记录）DELETE → 409 reimbursement_has_settlements', dWo.statusCode === 409 && isErr(bodyOf(dWo), 'reimbursement_has_settlements'), dWo.body);
  }

  /* =====================================================================================
   * 四、成员 B：退款场景 — 支出 200 餐饮 + refund 50（指向交易）+ refund 10（指向分类）
   * ===================================================================================== */
  console.log('\n--- 四、退款场景：支出 200 餐饮 + refund 50（related=交易）+ refund 10（related=分类） ---');
  addTx('b-t-food', 'm-b', 200, 'expense', '餐饮', { note: '朋友聚餐', at: dayIso(14) });
  addTx('b-refund-1', 'm-b', 50, 'income', '餐饮', { kind: 'refund', related: 'b-t-food', note: '退款：聚餐退回 50', at: dayIso(15) });
  addTx('b-refund-2', 'm-b', 10, 'income', '餐饮', { kind: 'refund', related: '餐饮', note: '按分类退款 10', at: dayIso(16) });
  budget('m-b', '总预算', 500);
  budget('m-b', '办公', 250);
  budget('m-b', '餐饮', 100);
  {
    const fin = finOf('m-b');
    const office = catOf(fin.categories, '办公');
    const food = catOf(fin.categories, '餐饮');
    expect(
      '纯函数 computePeriodFinance(B)：净消费 expense=440（办公 300 + 餐饮 140）、普通收入=0、income_count=0；raw 支出 800（办公 600 + 餐饮 200）；退款合计 60；cash_income=360（300 到账 + 50 + 10）；reimbursed_offset=500、written_off_added=200、settlement_income_excluded=300',
      near(fin.expense, 440) &&
        near(office?.amount, 300) &&
        office?.count === 1 &&
        near(food?.amount, 140) &&
        food?.count === 3 &&
        near(fin.income, 0) &&
        fin.income_count === 0 &&
        fin.income_categories.length === 0 &&
        near(fin.cash_expense, 800) &&
        fin.cash_expense_count === 2 &&
        near(fin.cash_income, 360) &&
        fin.cash_income_count === 3 &&
        near(catOf(fin.cash_categories, '餐饮')?.amount, 200) &&
        near(catOf(fin.cash_categories, '办公')?.amount, 600) &&
        near(fin.refund_total, 60) &&
        near(fin.reimbursed_offset, 500) &&
        near(fin.written_off_added, 200) &&
        near(fin.settlement_income_excluded, 300),
      JSON.stringify(fin),
    );
    const f = factsOf('m-b');
    expect(
      'B facts（退款后）：finance.expense=440、income=0、net=-440、expense_count=4、income_count=0；分类 办公 300（1 笔）/ 餐饮 140（3 笔）；income_categories=[]',
      near(f.finance.expense, 440) &&
        near(f.finance.income, 0) &&
        near(f.finance.net, -440) &&
        f.finance.expense_count === 4 &&
        f.finance.income_count === 0 &&
        f.finance.income_categories.length === 0 &&
        near(f.finance.categories.find((c: Json) => c.category === '办公')?.amount, 300) &&
        f.finance.categories.find((c: Json) => c.category === '办公')?.count === 1 &&
        near(f.finance.categories.find((c: Json) => c.category === '餐饮')?.amount, 140) &&
        f.finance.categories.find((c: Json) => c.category === '餐饮')?.count === 3,
      JSON.stringify(f.finance),
    );
    expect(
      'B 预算（净消费口径）：总预算 500/已用 440/剩余 60/88%/未超支；办公 250/已用 300/超支；餐饮 100/已用 140/超支（140%）',
      near(f.budgets.total_budget, 500) &&
        near(f.budgets.total_spent, 440) &&
        near(f.budgets.remaining, 60) &&
        near(f.budgets.used_pct, 88) &&
        f.budgets.over_budget === false &&
        near(f.budgets.items.find((b: Json) => b.category === '办公')?.spent, 300) &&
        f.budgets.items.find((b: Json) => b.category === '办公')?.over_budget === true &&
        near(f.budgets.items.find((b: Json) => b.category === '办公')?.used_pct, 120) &&
        f.budgets.items.find((b: Json) => b.category === '办公')?.status === '超支' &&
        near(f.budgets.items.find((b: Json) => b.category === '餐饮')?.spent, 140) &&
        f.budgets.items.find((b: Json) => b.category === '餐饮')?.over_budget === true &&
        near(f.budgets.items.find((b: Json) => b.category === '餐饮')?.used_pct, 140) &&
        f.budgets.items.find((b: Json) => b.category === '餐饮')?.status === '超支',
      JSON.stringify(f.budgets),
    );
    const r = await reconcileOf(keyB);
    expect(
      'B reconcile（退款后）：month_spent=440、month_income=0、month_refund=60、month_cash_expense=800、month_reimbursed_offset=500、month_written_off_added=200、receivables=0、receivables_cents=0、receivables_count=0',
      r.status === 200 &&
        r.j.month === monthKey &&
        near(r.j.month_spent, 440) &&
        near(r.j.month_income, 0) &&
        near(r.j.month_refund, 60) &&
        near(r.j.month_cash_expense, 800) &&
        near(r.j.month_reimbursed_offset, 500) &&
        near(r.j.month_written_off_added, 200) &&
        r.j.receivables === 0 &&
        r.j.receivables_cents === 0 &&
        r.j.receivables_count === 0,
      JSON.stringify(r.j),
    );
    const tb = aiOf('m-b', '小美');
    expect(
      'B ai-data 月总结（退款后）：含「支出 ¥440.00 / 收入 ¥0.00 / 4 笔」「办公 ¥300.00（68%，1 笔）」「餐饮 ¥140.00（32%，3 笔）」「总预算 ¥500.00 已用 ¥440.00（88%，超支风险）」「办公 ¥250.00 已用 ¥300.00（120%，已超支）」「餐饮 ¥100.00 已用 ¥140.00（140%，已超支）」，不含「待报销应收」',
      tb.includes('支出 ¥440.00 / 收入 ¥0.00 / 4 笔') &&
        tb.includes('办公 ¥300.00（68%，1 笔）') &&
        tb.includes('餐饮 ¥140.00（32%，3 笔）') &&
        tb.includes('总预算 ¥500.00 已用 ¥440.00（88%，超支风险）') &&
        tb.includes('办公 ¥250.00 已用 ¥300.00（120%，已超支）') &&
        tb.includes('餐饮 ¥100.00 已用 ¥140.00（140%，已超支）') &&
        !tb.includes('待报销应收') &&
        !tb.includes('¥60.00 / 收入'),
      tb,
    );
    const tc = aiOf('m-b', '小美', '这个月餐饮花了多少');
    expect(
      'B ai-data 餐饮单分类：含「餐饮 支出 ¥140.00 / 收入 ¥0.00（3 笔，占总支出的 32%）」「预算：餐饮 ¥100.00 已用 ¥140.00（140%，已超支）」',
      tc.includes('餐饮 支出 ¥140.00 / 收入 ¥0.00（3 笔，占总支出的 32%）') && tc.includes('预算：餐饮 ¥100.00 已用 ¥140.00（140%，已超支）'),
      tc,
    );
    // 趋势：双视角
    const t = trendOf('m-b');
    const lastNet = t.net.expense_trend[t.net.expense_trend.length - 1];
    const lastCash = t.cash.expense_trend[t.cash.expense_trend.length - 1];
    expect(
      'trends(net)：view=net、totals.expense=440/income=0/net=-440/count=4/refund_total=60/reimbursed_offset=500/written_off_added=200；categories=[办公 300, 餐饮 140]；cash totals.expense=800/income=360/net=-440/refund_total=60/settlement_received=300；cash.categories=[办公 600, 餐饮 200]',
      t.view === 'net' &&
        t.granularity === 'month' &&
        t.buckets === 6 &&
        near(t.totals.expense, 440) &&
        near(t.totals.income, 0) &&
        near(t.totals.net, -440) &&
        t.totals.count === 4 &&
        near(t.totals.refund_total, 60) &&
        near(t.totals.reimbursed_offset, 500) &&
        near(t.totals.written_off_added, 200) &&
        t.totals.settlement_received === undefined &&
        t.categories.length === 2 &&
        t.categories[0].category === '办公' &&
        near(t.categories[0].amount, 300) &&
        near(t.categories[0].share_pct, 68.2) &&
        t.categories[0].color_index === 0 &&
        t.categories[1].category === '餐饮' &&
        near(t.categories[1].amount, 140) &&
        near(t.categories[1].share_pct, 31.8) &&
        near(t.cash.totals.expense, 800) &&
        near(t.cash.totals.income, 360) &&
        near(t.cash.totals.net, -440) &&
        near(t.cash.totals.refund_total, 60) &&
        near(t.cash.totals.settlement_received, 300) &&
        t.cash.totals.reimbursed_offset === undefined &&
        t.cash.categories.length === 2 &&
        t.cash.categories[0].category === '办公' &&
        near(t.cash.categories[0].amount, 600) &&
        t.cash.categories[1].category === '餐饮' &&
        near(t.cash.categories[1].amount, 200) &&
        near(t.budget.total_spent, 440) &&
        near(t.budget.total_budget, 500) &&
        t.has_data === true,
      JSON.stringify({ net: t.totals, cash: t.cash.totals, cats: t.categories, ccats: t.cash.categories }),
    );
    expect(
      'trends 当月桶：net.expense_trend[5] → key=当月、expense=440、income=0、net=-440、count=4、refund=60、reimbursed_offset=500、written_off_added=200；cash.expense_trend[5] → expense=800、income=360、net=-440、count=5、refund=60、settlement_received=300（无 reimbursed_offset/written_off_added）',
      lastNet.key === monthKey &&
        near(lastNet.expense, 440) &&
        near(lastNet.income, 0) &&
        near(lastNet.net, -440) &&
        lastNet.count === 4 &&
        near(lastNet.refund, 60) &&
        near(lastNet.reimbursed_offset, 500) &&
        near(lastNet.written_off_added, 200) &&
        lastNet.settlement_received === undefined &&
        lastCash.key === monthKey &&
        near(lastCash.expense, 800) &&
        near(lastCash.income, 360) &&
        near(lastCash.net, -440) &&
        lastCash.count === 5 &&
        near(lastCash.refund, 60) &&
        near(lastCash.settlement_received, 300) &&
        lastCash.reimbursed_offset === undefined &&
        lastCash.written_off_added === undefined,
      JSON.stringify({ lastNet, lastCash }),
    );
    const tCash = trendOf('m-b', 'cash');
    expect(
      'trends(view=cash)：view=cash、顶层 totals=现金流（expense 800/income 360）、顶层 categories=[办公 600, 餐饮 200]，同时 net 仍为净消费视角（totals.expense=440、categories=[办公 300, 餐饮 140]）',
      tCash.view === 'cash' &&
        near(tCash.totals.expense, 800) &&
        near(tCash.totals.income, 360) &&
        near(tCash.categories[0].amount, 600) &&
        near(tCash.net.totals.expense, 440) &&
        near(tCash.net.totals.income, 0) &&
        near(tCash.cash.totals.expense, 800) &&
        near(tCash.budget.total_spent, 440),
      JSON.stringify({ view: tCash.view, tot: tCash.totals, cats: tCash.categories, netTot: tCash.net.totals }),
    );
    // HTTP 趋势端点
    const htNet = await get(`/api/reports/trends?granularity=month&anchor=${todayYmd}`, HB);
    const hjNet = bodyOf(htNet);
    const htCash = await get(`/api/reports/trends?granularity=month&anchor=${todayYmd}&view=cash`, HB);
    const hjCash = bodyOf(htCash);
    const htBad = await get(`/api/reports/trends?granularity=month&anchor=${todayYmd}&view=bogus`, HB);
    expect(
      'HTTP GET /api/reports/trends（B）：默认 view=net → 200、totals.expense=440、cash.totals.income=360、net.totals.expense=440、budget.total_spent=440',
      htNet.statusCode === 200 && hjNet.view === 'net' && near(hjNet.totals?.expense, 440) && near(hjNet.cash?.totals?.income, 360) && near(hjNet.net?.totals?.expense, 440) && near(hjNet.budget?.total_spent, 440),
      htNet.body.slice(0, 400),
    );
    expect(
      'HTTP GET /api/reports/trends?view=cash（B）→ 200、view=cash、totals.expense=800、totals.income=360、categories[0]=办公 600、net.totals.expense=440',
      htCash.statusCode === 200 && hjCash.view === 'cash' && near(hjCash.totals?.expense, 800) && near(hjCash.totals?.income, 360) && hjCash.categories?.[0]?.category === '办公' && near(hjCash.categories?.[0]?.amount, 600) && near(hjCash.net?.totals?.expense, 440) && near(hjCash.cash?.totals?.expense, 800),
      htCash.body.slice(0, 400),
    );
    expect('HTTP GET /api/reports/trends?view=bogus → 400 invalid_query', htBad.statusCode === 400 && isErr(bodyOf(htBad), 'invalid_query'), htBad.body);
  }

  /* =====================================================================================
   * 五、成员 C：旧口径（无报销、无退款）数字不变；并验证与 A/B 隔离
   * ===================================================================================== */
  console.log('\n--- 五、成员 C 旧口径兼容（无报销 / 无退款） ---');
  {
    addTx('c-t-1', 'm-c', 120, 'expense', '交通', { note: '地铁/打车', at: dayIso(9) });
    addTx('c-t-2', 'm-c', 80, 'expense', '餐饮', { note: '午饭', at: dayIso(10) });
    addTx('c-i-1', 'm-c', 500, 'income', '工资', { note: '工资到账', at: dayIso(11) });
    const f = factsOf('m-c');
    const r = await reconcileOf(keyC);
    const tc = aiOf('m-c', '小刚');
    const t = trendOf('m-c');
    const lastNet = t.net.expense_trend[t.net.expense_trend.length - 1];
    expect(
      'C（旧口径）facts：expense=200、income=500、net=300、expense_count=2、income_count=1；分类 交通 120 / 餐饮 80；收入分类 工资 500；receivables.total_cents=0；budgets.has_any=false',
      near(f.finance.expense, 200) &&
        near(f.finance.income, 500) &&
        near(f.finance.net, 300) &&
        f.finance.expense_count === 2 &&
        f.finance.income_count === 1 &&
        f.finance.categories.length === 2 &&
        near(f.finance.categories.find((c: Json) => c.category === '交通')?.amount, 120) &&
        near(f.finance.categories.find((c: Json) => c.category === '餐饮')?.amount, 80) &&
        f.finance.income_categories.length === 1 &&
        f.finance.income_categories[0].category === '工资' &&
        near(f.finance.income_categories[0].amount, 500) &&
        f.receivables.total_cents === 0 &&
        f.budgets.has_any === false,
      JSON.stringify({ fin: f.finance, recv: f.receivables.total_cents, hasAny: f.budgets.has_any }),
    );
    expect(
      'C（旧口径）reconcile：month_spent=200、month_income=500、month_refund=0、month_cash_expense=200、month_reimbursed_offset=0、month_written_off_added=0、receivables=0/0 分/0 笔',
      r.status === 200 && near(r.j.month_spent, 200) && near(r.j.month_income, 500) && near(r.j.month_refund, 0) && near(r.j.month_cash_expense, 200) && near(r.j.month_reimbursed_offset, 0) && near(r.j.month_written_off_added, 0) && r.j.receivables === 0 && r.j.receivables_cents === 0 && r.j.receivables_count === 0 && r.j.month === monthKey,
      JSON.stringify(r.j),
    );
    expect(
      'C（旧口径）ai-data：含「支出 ¥200.00 / 收入 ¥500.00 / 3 笔」「交通 ¥120.00（60%，1 笔）」「餐饮 ¥80.00（40%，1 笔）」「预算：未设置」，不含「待报销应收」',
      tc.includes('支出 ¥200.00 / 收入 ¥500.00 / 3 笔') &&
        tc.includes('交通 ¥120.00（60%，1 笔）') &&
        tc.includes('餐饮 ¥80.00（40%，1 笔）') &&
        tc.includes('预算：未设置') &&
        !tc.includes('待报销应收'),
      tc,
    );
    expect(
      'C（旧口径）trends：net 与 cash 完全一致（expense 200/income 500/net 300/count 3；categories 交通 120、餐饮 80）；当月桶不含 refund/reimbursed_offset/written_off_added/settlement_received 字段',
      t.view === 'net' &&
        near(t.totals.expense, 200) &&
        near(t.totals.income, 500) &&
        near(t.totals.net, 300) &&
        t.totals.count === 3 &&
        t.totals.refund_total === undefined &&
        t.totals.reimbursed_offset === undefined &&
        t.totals.written_off_added === undefined &&
        t.categories.length === 2 &&
        t.categories[0].category === '交通' &&
        near(t.categories[0].amount, 120) &&
        near(t.categories[1].amount, 80) &&
        near(t.cash.totals.expense, 200) &&
        near(t.cash.totals.income, 500) &&
        near(t.cash.totals.net, 300) &&
        t.cash.totals.count === 3 &&
        t.cash.totals.refund_total === undefined &&
        t.cash.totals.settlement_received === undefined &&
        lastNet.count === 3 &&
        !('refund' in lastNet) &&
        !('reimbursed_offset' in lastNet) &&
        !('written_off_added' in lastNet) &&
        !('settlement_received' in lastNet),
      JSON.stringify({ tot: t.totals, cash: t.cash.totals, lastNet }),
    );
    const lc = bodyOf(await get('/api/reimbursements', HC));
    expect('C 列表为空（无报销单、receivables 全 0）', lc.count === 0 && lc.items.length === 0 && lc.receivables.total_cents === 0, JSON.stringify(lc.summary));
    const crossC = await Promise.all([get(`/api/reimbursements/${R1}`, HC), patch(`/api/reimbursements/${BR}`, HC, { title: 'x' }), post(`/api/reimbursements/${BR}/write-off`, HC, {})]);
    expect('C 访问 A/B 的报销单 → 全部 404', crossC.every((x) => x.statusCode === 404), crossC.map((x) => x.statusCode).join(','));
    // 快照式对照：旧版直接 SQL 求和（type='expense' / type='income'）与净消费一致
    const rawExp = (db.prepare(`SELECT COALESCE(SUM(amount),0) AS s FROM transactions WHERE owner_id='m-c' AND deleted_at IS NULL AND confirm_status='confirmed' AND type='expense' AND occurred_at >= ? AND occurred_at < ?`).get(PERIOD.start_utc[0], PERIOD.start_utc[1]) as { s: number }).s;
    const rawInc = (db.prepare(`SELECT COALESCE(SUM(amount),0) AS s FROM transactions WHERE owner_id='m-c' AND deleted_at IS NULL AND confirm_status='confirmed' AND type='income' AND occurred_at >= ? AND occurred_at < ?`).get(PERIOD.start_utc[0], PERIOD.start_utc[1]) as { s: number }).s;
    expect('C：统一口径 expense/income 与旧版 SQL 直接求和（200 / 500）逐分一致', near(rawExp, f.finance.expense) && near(rawInc, f.finance.income) && rawExp === 200 && rawInc === 500, `raw=${rawExp}/${rawInc} unified=${f.finance.expense}/${f.finance.income}`);
  }

  /* =====================================================================================
   * 六、其余边界：未知 id / 非法 id / 无源交易报销单 / open→全核销 / 过度结算后补齐
   * ===================================================================================== */
  console.log('\n--- 六、其它边界 ---');
  {
    const g404 = await get('/api/reimbursements/does-not-exist', HA);
    expect('GET 未知 id → 404 reimbursement_not_found', g404.statusCode === 404 && isErr(bodyOf(g404), 'reimbursement_not_found'), g404.body);
    const p404 = await patch('/api/reimbursements/does-not-exist', HA, { title: 'x' });
    expect('PATCH 未知 id → 404', p404.statusCode === 404 && isErr(bodyOf(p404)), p404.body);
    const s404 = await post('/api/reimbursements/does-not-exist/settle', HA, { amount_cents: 100 });
    expect('POST 未知 id /settle → 404', s404.statusCode === 404 && isErr(bodyOf(s404)), s404.body);
    const w404 = await post('/api/reimbursements/does-not-exist/write-off', HA, {});
    expect('POST 未知 id /write-off → 404', w404.statusCode === 404 && isErr(bodyOf(w404)), w404.body);
    const d404 = await del('/api/reimbursements/does-not-exist', HA);
    expect('DELETE 未知 id → 404', d404.statusCode === 404 && isErr(bodyOf(d404)), d404.body);
    const longId = 'x'.repeat(200);
    const gBadId = await get(`/api/reimbursements/${longId}`, HA);
    // Fastify maxParamLength（默认 100）在进入 handler 前拦截超长路径参数 → 414 FST_ERR_MAX_PARAM_LENGTH；
    // 路由层 requireIdParam 的 >128/空白 校验作为纵深防御保留（超长在上层已被框架拒绝，不会触达 DB）。
    expect(
      '超长 id（200 字符）→ 414（Fastify maxParamLength 拦截，未触达 DB）',
      gBadId.statusCode === 414 && bodyOf(gBadId)?.code === 'FST_ERR_MAX_PARAM_LENGTH',
      `${gBadId.statusCode} ${gBadId.body}`,
    );
    const blankId = await get('/api/reimbursements/%20', HA);
    expect('空白 id（%20）→ 400 invalid_id', blankId.statusCode === 400 && isErr(bodyOf(blankId), 'invalid_id'), blankId.body);

    // 无源交易（source_txn_id 可省略）：不影响个人消费，仅应收/核销
    const fxBefore = factsOf(adminId).finance.expense;
    const crNoSrc = await post('/api/reimbursements', HA, { title: '无源交易应收（借款）', expected_amount_cents: 10000 });
    const rNoSrc = bodyOf(crNoSrc);
    const NS = String(rNoSrc.id ?? '');
    expect('创建无 source_txn_id 报销单 → 201：source_txn_id=null、source_txn=null、open、expected=10000', crNoSrc.statusCode === 201 && rNoSrc.source_txn_id === null && rNoSrc.source_txn === null && rNoSrc.status === 'open' && rNoSrc.expected_amount_cents === 10000, crNoSrc.body);
    expect('无源交易报销单创建后：个人净消费不变（仍 100），应收增加 100 元', near(factsOf(adminId).finance.expense, fxBefore) && factsOf(adminId).receivables.total_cents === 10000 && near(factsOf(adminId).receivables.total, 100), JSON.stringify({ e: factsOf(adminId).finance.expense, r: factsOf(adminId).receivables.total_cents }));
    // 部分结算 60 元 → 再超结算 50 元（> 剩余 40）→ 400；再补齐 40 → settled
    const st1 = await post(`/api/reimbursements/${NS}/settle`, HA, { amount_cents: 6000 });
    expect('无源报销单结算 6000 → 200 partial、remaining 4000', st1.statusCode === 200 && bodyOf(st1).status === 'partial' && bodyOf(st1).remaining_cents === 4000 && bodyOf(st1).settled_amount_cents === 6000, st1.body);
    const stOver = await post(`/api/reimbursements/${NS}/settle`, HA, { amount_cents: 5000 });
    const stOverJ = bodyOf(stOver);
    expect('部分结算后再超结算（5000 > 剩余 4000）→ 400 amount_exceeds_remaining，extra.remaining_cents=4000，不落结算', stOver.statusCode === 400 && isErr(stOverJ, 'amount_exceeds_remaining') && stOverJ.remaining_cents === 4000, stOver.body);
    const st2 = await post(`/api/reimbursements/${NS}/settle`, HA, { amount_cents: 4000 });
    expect('补齐剩余 4000 → 200 settled、remaining 0、settled 10000、settlements 2 条；A 应收回到 0', st2.statusCode === 200 && bodyOf(st2).status === 'settled' && bodyOf(st2).remaining_cents === 0 && bodyOf(st2).settled_amount_cents === 10000 && bodyOf(st2).settlements.length === 2 && factsOf(adminId).receivables.total_cents === 0, st2.body);

    // open（0 结算）→ 直接全额核销：written_off_cents = expected；无源交易不影响消费，应收归零
    const crOpenWo = await post('/api/reimbursements', HA, { title: '直接核销（无结算）', expected_amount_cents: 2000 });
    const rOpenWo = bodyOf(crOpenWo);
    const OW = String(rOpenWo.id ?? '');
    expect('open 状态应收 20 元单列（receivables.total_cents=2000）', crOpenWo.statusCode === 201 && factsOf(adminId).receivables.total_cents === 2000, JSON.stringify(factsOf(adminId).receivables));
    const woOpen = await post(`/api/reimbursements/${OW}/write-off`, HA, {});
    const woOpenJ = bodyOf(woOpen);
    expect('open（0 结算）直接 write-off → 200 written_off：written_off_cents=2000、settled=0、remaining=0、written_off_amount=20、settlements=[]', woOpen.statusCode === 200 && woOpenJ.status === 'written_off' && woOpenJ.written_off_cents === 2000 && woOpenJ.settled_amount_cents === 0 && woOpenJ.remaining_cents === 0 && near(woOpenJ.written_off_amount, 20) && woOpenJ.settlements.length === 0, woOpen.body);
    expect('直接核销后：应收归零（total_cents=0、outstanding_count=0）、个人净消费不变（无源交易不参与消费）', factsOf(adminId).receivables.total_cents === 0 && factsOf(adminId).receivables.outstanding_count === 0 && near(factsOf(adminId).finance.expense, 100), JSON.stringify({ recv: factsOf(adminId).receivables.total_cents, e: factsOf(adminId).finance.expense }));
  }
} catch (err) {
  failed += 1;
  console.error('\nUNEXPECTED ERROR:', err);
  checks.push({ name: '脚本未抛异常', ok: false, detail: String(err) });
} finally {
  summary();
  try {
    await app.close();
  } catch {
    /* ignore */
  }
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}
process.exit(failed > 0 ? 1 : 0);
