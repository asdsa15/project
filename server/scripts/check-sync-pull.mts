/**
 * P1-A 批量同步拉取端到端验收：npx tsx scripts/check-sync-pull.mts
 * 覆盖：
 *  - 数据集 0 / 1 / 499 / 500 / 501 / 1500 条：旧 GET /api/:resource keyset 与新 POST /api/sync/pull
 *    在静默状态下可见 ID、change_seq、软删集合与 sum(amount) 完全一致；
 *  - 翻页中途插入/更新/软删：本轮 H 上界快照不混入新写入，下一轮 after_seq=H 收敛；
 *  - 服务重启（closeDb + 重建 app）：实例 id 持久化不变，增量同步继续工作；
 *  - 序号回退模拟（after_seq 高于当前 H）→ rebuild_required；
 *  - 翻页中途权限撤回（trips visibility 变化 → 权限版本 bump）→ 旧游标 rebuild_required + 全量快照。
 */
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-sync-pull-'));
process.env['DB_PATH'] = join(tmp, 'initial.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-sync-pull-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '我';
process.env['RATE_LIMIT_PER_MIN'] = '100000';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');

const ADMIN = 'admin-key-for-sync-pull-check-0123456789abcdef';
const HDR = { 'x-api-key': ADMIN };

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

let app: any = null;
let db: any = null;

const inject = async (
  method: string,
  url: string,
  payload?: unknown,
  headers: Record<string, string> = HDR,
) => {
  const res = await app.inject({
    method,
    url,
    headers,
    ...(payload === undefined ? {} : { payload: payload as object }),
  });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = null;
  }
  return { status: res.statusCode, body, headers: res.headers as Record<string, unknown> };
};

/** 全新隔离库 + 重新 buildApp；返回 adminId 与当前 app/db */
async function freshDb(name: string): Promise<{ adminId: string; counter: () => number }> {
  if (app) {
    await app.close();
    app = null;
  }
  closeDb();
  process.env['DB_PATH'] = join(tmp, `${name}.db`);
  bootstrapAdmin();
  app = await buildApp();
  db = getDb();
  const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;
  return {
    adminId,
    counter: () => (db.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value,
  };
}

function insertTxs(ownerId: string, count: number, prefix = 'tx', pad = 5): string[] {
  const stmt = db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, 'expense', 'check', 'manual', 'confirmed', ?, ?, ?, ?)`,
  );
  const ts = '2026-06-01T00:00:00.000Z';
  const ids: string[] = [];
  db.transaction(() => {
    for (let i = 0; i < count; i += 1) {
      const id = `${prefix}-${String(i).padStart(pad, '0')}`;
      ids.push(id);
      stmt.run(id, ownerId, Math.round((100 + i / 100) * 100) / 100, `row-${i}`, ts, ts, ts);
    }
  })();
  return ids;
}

/** 旧接口分页拉全量（GET /api/:resource keyset） */
async function fetchAllOld(resource: string): Promise<{ rows: any[]; pages: number }> {
  const rows: any[] = [];
  let pages = 0;
  let res = await inject('GET', `/api/${resource}?after_seq=0&limit=500`);
  if (res.status !== 200) throw new Error(`old ${resource} status=${res.status}`);
  pages += 1;
  rows.push(...(res.body.rows ?? []));
  let guard = 0;
  while (res.body.has_more && guard < 50) {
    guard += 1;
    const cursor = encodeURIComponent(String(res.body.next_cursor));
    res = await inject('GET', `/api/${resource}?limit=500&cursor=${cursor}`);
    if (res.status !== 200) throw new Error(`old ${resource} page status=${res.status}`);
    pages += 1;
    rows.push(...(res.body.rows ?? []));
  }
  return { rows, pages };
}

/** 新批量接口分页拉全量（POST /api/sync/pull） */
async function fetchAllBatch(
  resource: string,
  afterSeq = 0,
  extra: Record<string, unknown> = {},
): Promise<{
  rows: any[];
  pages: number;
  statuses: string[];
  sameH: boolean;
  lastItem: any;
  H: number | null;
}> {
  const rows: any[] = [];
  const statuses: string[] = [];
  let pages = 0;
  let sameH = true;
  let res = await inject('POST', '/api/sync/pull', {
    protocol: 1,
    ...extra,
    resources: [{ resource, after_seq: afterSeq }],
  });
  if (res.status !== 200) throw new Error(`batch ${resource} status=${res.status}`);
  let item = res.body.results[0];
  const H: number | null = item.next_seq;
  pages += 1;
  statuses.push(item.status);
  rows.push(...(item.rows ?? []));
  let guard = 0;
  while (item.has_more && item.next_cursor && guard < 50) {
    guard += 1;
    res = await inject('POST', '/api/sync/pull', {
      protocol: 1,
      resources: [{ resource, cursor: item.next_cursor }],
    });
    if (res.status !== 200) throw new Error(`batch ${resource} page status=${res.status}`);
    item = res.body.results[0];
    pages += 1;
    statuses.push(item.status);
    if (item.next_seq !== H) sameH = false;
    rows.push(...(item.rows ?? []));
  }
  return { rows, pages, statuses, sameH, lastItem: item, H };
}

const sumAmount = (rows: any[]): number =>
  Math.round(rows.reduce((acc, r) => acc + Number(r.amount ?? 0), 0) * 100);

// ===========================================================================
// 1) 数据集 0 / 1 / 499 / 500 / 501 / 1500：新旧端点在静默状态下结果等价
// ===========================================================================
for (const n of [0, 1, 499, 500, 501, 1500]) {
  const { adminId } = await freshDb(`dataset-${n}`);
  const inserted = insertTxs(adminId, n);

  const oldAll = await fetchAllOld('transactions');
  const newAll = await fetchAllBatch('transactions');

  const oldIds = oldAll.rows.map((r) => String(r.id)).sort();
  const newIds = newAll.rows.map((r) => String(r.id)).sort();
  const expectedPages = Math.max(1, Math.ceil(n / 500));
  const shapeOk =
    oldIds.length === n &&
    newIds.length === n &&
    newIds.every((id, i) => id === oldIds[i]) &&
    newAll.pages === expectedPages &&
    newAll.sameH === true &&
    newAll.lastItem.has_more === false &&
    newAll.lastItem.next_cursor === null &&
    (n === 0 ? newAll.statuses[0] === 'unchanged' : newAll.statuses.every((s) => s === 'ok'));
  expect(
    `数据集 ${n}：旧 keyset 与新批量均取全 ${n} 行且分页/终态正确`,
    shapeOk,
    JSON.stringify({
      old: oldIds.length,
      neu: newIds.length,
      oldPages: oldAll.pages,
      newPages: newAll.pages,
      statuses: newAll.statuses,
      sameH: newAll.sameH,
      lastHasMore: newAll.lastItem.has_more,
    }),
  );

  const seqOf = (rows: any[]) => {
    const m = new Map<string, unknown>();
    for (const r of rows) m.set(String(r.id), r.change_seq);
    return m;
  };
  const oldSeq = seqOf(oldAll.rows);
  const newSeq = seqOf(newAll.rows);
  const seqSame = newIds.every((id) => newSeq.get(id) === oldSeq.get(id));
  const oldDeleted = oldAll.rows.filter((r) => r.deleted_at !== null && r.deleted_at !== undefined).map((r) => String(r.id)).sort();
  const newDeleted = newAll.rows.filter((r) => r.deleted_at !== null && r.deleted_at !== undefined).map((r) => String(r.id)).sort();
  const deletedSame = JSON.stringify(oldDeleted) === JSON.stringify(newDeleted);
  const sumSame = sumAmount(oldAll.rows) === sumAmount(newAll.rows);
  const changeSeqMonotonic = newAll.rows.every((r, i) => i === 0 || Number(r.change_seq) >= Number(newAll.rows[i - 1].change_seq));
  expect(
    `数据集 ${n}：可见 ID / change_seq / 软删集合 / sum(amount) 与旧端点完全一致`,
    seqSame && deletedSame && sumSame && changeSeqMonotonic && newIds.length === inserted.length,
    JSON.stringify({
      seqSame,
      deletedSame,
      sumOld: sumAmount(oldAll.rows),
      sumNew: sumAmount(newAll.rows),
      changeSeqMonotonic,
    }),
  );
}

// ===========================================================================
// 2) 翻页中途插入 / 更新 / 软删：H 上界快照本轮不混入，下一轮 after_seq=H 收敛
// ===========================================================================
{
  const { adminId, counter } = await freshDb('mid-pagination');
  insertTxs(adminId, 1500, 'mtx');
  const H1 = counter();

  const p1 = await inject('POST', '/api/sync/pull', {
    protocol: 1,
    resources: [{ resource: 'transactions', after_seq: 0 }],
  });
  let item = p1.body.results[0];
  const round1Rows: any[] = [...item.rows];
  expect(
    '中途写入：第 1 页 500 行 + has_more + 游标 + next_seq=H',
    p1.status === 200 && item.status === 'ok' && item.rows.length === 500 && item.has_more === true &&
      typeof item.next_cursor === 'string' && item.next_seq === H1,
    JSON.stringify({ status: item.status, n: item.rows?.length, has_more: item.has_more, next_seq: item.next_seq, H1 }),
  );

  // 翻页中途：新增 1 行、更新 1 条未读行、软删 1 条未读行
  const ts = '2026-06-01T00:00:00.000Z';
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at)
     VALUES ('mtx-new', ?, 888.88, 'expense', 'check', 'manual', 'confirmed', 'new-mid', ?, ?, ?)`,
  ).run(adminId, ts, ts, ts);
  db.prepare(`UPDATE transactions SET amount = 777.77, updated_at = '2099-01-01T00:00:00.000Z' WHERE id = 'mtx-01000'`).run();
  db.prepare(`UPDATE transactions SET deleted_at = ?, updated_at = '2099-01-01T00:00:00.000Z' WHERE id = 'mtx-01100'`).run(ts);

  let sameH = true;
  let guard = 0;
  while (item.has_more && item.next_cursor && guard < 20) {
    guard += 1;
    const pg = await inject('POST', '/api/sync/pull', {
      protocol: 1,
      resources: [{ resource: 'transactions', cursor: item.next_cursor }],
    });
    item = pg.body.results[0];
    if (item.next_seq !== H1) sameH = false;
    round1Rows.push(...(item.rows ?? []));
  }
  const round1Ids = new Set(round1Rows.map((r) => String(r.id)));
  expect(
    '中途写入：本轮始终以 H 为上界，新行/被更新行/被软删行本轮均不出现（1498 行）',
    sameH && round1Rows.length === 1498 && !round1Ids.has('mtx-new') && !round1Ids.has('mtx-01000') && !round1Ids.has('mtx-01100') &&
      item.has_more === false && item.next_cursor === null && item.next_seq === H1,
    JSON.stringify({ sameH, n: round1Rows.length, hasNew: round1Ids.has('mtx-new'), hasUpd: round1Ids.has('mtx-01000'), hasDel: round1Ids.has('mtx-01100'), next_seq: item.next_seq, H1 }),
  );

  // 下一轮：after_seq = H1，三处变化全部收敛
  const round2 = await fetchAllBatch('transactions', H1);
  const r2 = new Map<string, any>(round2.rows.map((r) => [String(r.id), r]));
  expect(
    '中途写入：下一轮 after_seq=H 收敛（新增/更新值/软删 deleted_at 全部拿到）',
    round2.rows.length === 3 && r2.get('mtx-new')?.amount === 888.88 && r2.get('mtx-01000')?.amount === 777.77 &&
      typeof r2.get('mtx-01100')?.deleted_at === 'string' && round2.sameH === true && round2.lastItem.next_seq === counter(),
    JSON.stringify({ n: round2.rows.length, ids: [...r2.keys()], H: round2.H, counter: counter() }),
  );

  // =========================================================================
  // 3) 服务重启：实例 id 持久化不变，增量继续工作
  // =========================================================================
  const meBefore = await inject('GET', '/api/me');
  const instanceBefore = meBefore.body.instance;
  const H2 = counter();
  await app.close();
  app = null;
  closeDb();
  app = await buildApp();
  db = getDb();
  const meAfter = await inject('GET', '/api/me');
  const hzAfter = await inject('GET', '/healthz', undefined, {});
  const diagAfter = await inject('GET', '/api/diagnostics/health');
  expect(
    '重启：实例 id 与代次持久化不变（/api/me 与鉴权诊断 /api/diagnostics/health 一致；/healthz 最小化）',
    typeof instanceBefore === 'string' && instanceBefore.length > 0 &&
      meAfter.status === 200 && meAfter.body.instance === instanceBefore &&
      meAfter.body.generation === 1 && hzAfter.status === 200 && hzAfter.body.status === 'ok' &&
      hzAfter.body.instance === undefined && hzAfter.body.version === undefined &&
      diagAfter.status === 200 && diagAfter.body.instance === instanceBefore && diagAfter.body.generation === 1,
    JSON.stringify({ before: instanceBefore, me: meAfter.body?.instance, hz: hzAfter.body, diag: diagAfter.body?.instance, gen: diagAfter.body?.generation }),
  );

  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at)
     VALUES ('mtx-after-restart', ?, 66.6, 'expense', 'check', 'manual', 'confirmed', 'after-restart', ?, ?, ?)`,
  ).run(adminId, ts, ts, ts);
  const incAfterRestart = await inject('POST', '/api/sync/pull', {
    protocol: 1,
    instance: instanceBefore,
    resources: [{ resource: 'transactions', after_seq: H2 }],
  });
  const ar = incAfterRestart.body.results[0];
  expect(
    '重启：增量同步继续工作（instance 一致不触发重建，after_seq=H 拉取重启后新行）',
    incAfterRestart.status === 200 && incAfterRestart.body.instance_changed === false &&
      ar.status === 'ok' && ar.rows.length === 1 && ar.rows[0].id === 'mtx-after-restart' && ar.next_seq === counter(),
    JSON.stringify({ instance_changed: incAfterRestart.body?.instance_changed, status: ar?.status, ids: ar?.rows?.map((r: any) => r.id) }),
  );

  // =========================================================================
  // 4) 序号回退模拟：after_seq 高于当前 H → rebuild_required
  // =========================================================================
  const Hnow = counter();
  const regress = await inject('POST', '/api/sync/pull', {
    protocol: 1,
    resources: [{ resource: 'transactions', after_seq: Hnow + 1000 }],
  });
  const rr = regress.body.results[0];
  expect(
    '序号回退：after_seq > H → rebuild_required（无行、has_more=false、next_seq=H）',
    regress.status === 200 && rr.status === 'rebuild_required' && rr.rows.length === 0 && rr.has_more === false &&
      rr.next_cursor === null && rr.next_seq === Hnow,
    JSON.stringify({ status: rr?.status, n: rr?.rows?.length, next_seq: rr?.next_seq, Hnow }),
  );
}

// ===========================================================================
// 5) 翻页中途权限撤回：trips visibility 变化 bump 权限版本 → 旧游标 rebuild_required
// ===========================================================================
{
  const { adminId, counter } = await freshDb('perm-revoke');
  const ts = '2026-06-01T00:00:00.000Z';
  const insTrip = db.prepare(
    `INSERT INTO trips (id, city_name, start_date, owner_id, visibility, rev, created_at, updated_at)
     VALUES (?, ?, '2026-07-01', ?, 'family', 1, ?, ?)`,
  );
  db.transaction(() => {
    for (let i = 0; i < 501; i += 1) insTrip.run(`bulk-${String(i).padStart(4, '0')}`, '城', adminId, ts, ts);
  })();

  const page1 = await inject('POST', '/api/sync/pull', {
    protocol: 1,
    resources: [{ resource: 'trips', after_seq: 0 }],
  });
  const pr1 = page1.body.results[0];
  const me0 = await inject('GET', '/api/me');
  expect(
    '权限撤回：翻页前 trips 游标建立（500 行 + has_more，perm_versions.trips=0）',
    page1.status === 200 && pr1.status === 'ok' && pr1.rows.length === 500 && pr1.has_more === true &&
      String(pr1.next_cursor).startsWith('p1.') && me0.body.perm_versions?.trips === 0,
    JSON.stringify({ status: pr1?.status, n: pr1?.rows?.length, perm: me0.body?.perm_versions }),
  );
  const Hbefore = counter();
  const cursorBefore: string = pr1.next_cursor;

  // 行程可见性 family → self：真实 HTTP 写入触发全员 trips 权限版本 +1
  const revoke = await inject('PUT', '/api/trips', { id: 'bulk-0000', visibility: 'self', rev: 1 });
  const me1 = await inject('GET', '/api/me');
  expect(
    '权限撤回：visibility 变化后权限版本 bump 到 1',
    revoke.status === 200 && me1.body.perm_versions?.trips === 1,
    JSON.stringify({ status: revoke.status, body: revoke.body, perm: me1.body?.perm_versions }),
  );

  const stale = await inject('POST', '/api/sync/pull', {
    protocol: 1,
    resources: [{ resource: 'trips', cursor: cursorBefore }],
  });
  const sr = stale.body.results[0];
  expect(
    '权限撤回：旧游标被拒 rebuild_required（无行）',
    stale.status === 200 && sr.status === 'rebuild_required' && sr.rows.length === 0 && sr.has_more === false &&
      sr.next_cursor === null,
    JSON.stringify({ status: sr?.status, n: sr?.rows?.length, has_more: sr?.has_more }),
  );

  // 已知旧权限版本 + after_seq=当前水位 → 强制 after_seq=0 全量快照并标记 perm_changed
  const Hafter = counter();
  const forced = await inject('POST', '/api/sync/pull', {
    protocol: 1,
    perm_versions: { trips: 0 },
    resources: [{ resource: 'trips', after_seq: Hafter }],
  });
  const fr = forced.body.results[0];
  const forcedRows = [...(fr.rows ?? [])];
  let forcedItem = fr;
  let forcedGuard = 0;
  while (forcedItem.has_more && forcedItem.next_cursor && forcedGuard < 10) {
    forcedGuard += 1;
    const pg = await inject('POST', '/api/sync/pull', {
      protocol: 1,
      resources: [{ resource: 'trips', cursor: forcedItem.next_cursor }],
    });
    forcedItem = pg.body.results[0];
    forcedRows.push(...(forcedItem.rows ?? []));
  }
  expect(
    '权限撤回：旧端带 perm_versions.trips=0 从 after_seq 全量重建（perm_changed=true，含全部 501 条可见行程）',
    forced.status === 200 && forced.body.perm_versions?.trips === 1 && fr.status === 'ok' &&
      fr.perm_changed === true && fr.rows.length === 500 && fr.has_more === true &&
      forcedRows.length === 501 && forcedItem.has_more === false && forcedItem.next_cursor === null &&
      forcedItem.next_seq === Hafter,
    JSON.stringify({ perm_changed: fr?.perm_changed, n: forcedRows.length, has_more: forcedItem?.has_more, next_seq: forcedItem?.next_seq, Hafter }),
  );
}

if (app) await app.close();
closeDb();

const failed = checks.filter((c) => !c.ok);
console.log(`\n总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
