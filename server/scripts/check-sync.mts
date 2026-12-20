/**
 * 增量同步 keyset 协议独立回归：npx tsx scripts/check-sync.mts
 * 覆盖：2111 条同时刻数据翻页期间新增/软删/改排序字段、游标幂等重试、
 *       逐条 ID/金额/change_seq 对账、旧 since/offset 协议兼容、ETag 304、
 *       游标校验、旧 schema 迁移幂等与触发器覆盖 INSERT/UPDATE/软删除。
 */
import { mkdtempSync, readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-sync-'));
process.env['DB_PATH'] = join(tmp, 'sync.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-sync-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '我';
process.env['RATE_LIMIT_PER_MIN'] = '100000';

import Database from 'better-sqlite3';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, migrateChangeSeq, migrateExtraColumns } = await import('../src/db/index.js');

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

const ADMIN = 'admin-key-for-sync-check-0123456789abcdef';
const H = { 'x-api-key': ADMIN };
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;

const page = async (url: string, headers: Record<string, string> = H) => {
  const res = await app.inject({ method: 'GET', url, headers });
  return { status: res.statusCode, body: res.body ? res.json() : null, headers: res.headers, raw: res };
};

// ---------- 1. 2111 条同一时间戳的旧写入路径（直接 SQL 插入，验证 INSERT 触发器） ----------
const TS = '2026-01-01T00:00:00.000Z';
const ins = db.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at)
   VALUES (?, ?, ?, 'expense', 'check', 'manual', 'confirmed', ?, ?, ?, ?)`,
);
const ids: string[] = [];
db.transaction(() => {
  for (let i = 0; i < 2111; i += 1) {
    const id = `tx-${String(i).padStart(5, '0')}`;
    ids.push(id);
    ins.run(id, adminId, 1000 + i / 100, `row-${i}`, TS, TS, TS);
  }
})();
const afterInsert = db
  .prepare('SELECT COUNT(*) AS c, COUNT(DISTINCT change_seq) AS d, MIN(change_seq) AS mn, MAX(change_seq) AS mx FROM transactions')
  .get() as { c: number; d: number; mn: number; mx: number };
expect('触发器：2111 条插入各分配唯一递增 change_seq', afterInsert.c === 2111 && afterInsert.d === 2111 && afterInsert.mn >= 1 && afterInsert.mx >= 2111, JSON.stringify(afterInsert));

// ---------- 2. 翻页：第 1、2 页各 500 条 ----------
const p1 = await page('/api/transactions?limit=500&after_seq=0');
expect('keyset 第 1 页返回 500 条 + next_cursor + has_more', p1.status === 200 && p1.body.rows.length === 500 && typeof p1.body.next_cursor === 'string' && p1.body.has_more === true, JSON.stringify({ s: p1.status, n: p1.body?.rows?.length, body: p1.raw.body.slice(0, 150) }));
const p2 = await page(`/api/transactions?limit=500&cursor=${encodeURIComponent(p1.body.next_cursor)}`);
expect('keyset 第 2 页返回 500 条 + next_cursor + has_more', p2.status === 200 && p2.body.rows.length === 500 && typeof p2.body.next_cursor === 'string' && p2.body.has_more === true);

// 记录已读集合，确保没有重复
const seen = new Set<string>();
const collected: Array<Record<string, unknown>> = [];
let firstTwoDup = false;
for (const row of [...p1.body.rows, ...p2.body.rows]) {
  if (seen.has(String(row.id))) firstTwoDup = true;
  seen.add(String(row.id));
  collected.push(row);
}
expect('第 1-2 页 1000 条 ID 互不重复', !firstTwoDup && collected.length === 1000, `collected=${collected.length}`);
const cursor2: string = p2.body.next_cursor;

// ---------- 3. 第 2 页之后并发：新增 1 条、软删 1 条未读行、改 1 条未读行的排序字段 ----------
const newId = 'tx-new-00001';
const putNew = await app.inject({
  method: 'PUT', url: '/api/transactions', headers: H,
  payload: { id: newId, amount: 888.88, type: 'expense', occurred_at: '2025-01-01T00:00:00.000Z', note: 'concurrent-new' },
});
expect('翻页期间新增 1 条成功（201）', putNew.statusCode === 201, `status=${putNew.statusCode}`);

const delId = 'tx-01200';
const delRes = await app.inject({ method: 'DELETE', url: `/api/transactions/${delId}`, headers: H });
expect('翻页期间软删 1 条未读行成功', delRes.statusCode === 200 && delRes.json().deleted === true, `status=${delRes.statusCode}`);

const updId = 'tx-01500';
const putUpd = await app.inject({
  method: 'PUT', url: '/api/transactions', headers: H,
  payload: { id: updId, amount: 555.55, type: 'expense', occurred_at: '2027-01-01T00:00:00.000Z', note: 'concurrent-updated-sort-field' },
});
expect('翻页期间改 1 条未读行排序字段/updated_at 成功', putUpd.statusCode === 200, `status=${putUpd.statusCode}`);

// ---------- 4. 模拟断网重试同一 cursor：响应必须完全一致，且不会重复入集 ----------
const retryA = await page(`/api/transactions?limit=500&cursor=${encodeURIComponent(cursor2)}`);
const retryB = await page(`/api/transactions?limit=500&cursor=${encodeURIComponent(cursor2)}`);
expect(
  '断网重试同一 cursor：两次响应逐字节一致（幂等）',
  retryA.status === 200 && retryB.status === 200 && retryA.raw.body === retryB.raw.body && retryA.body.rows.length > 0,
);

const collectPage = (body: { rows: Array<Record<string, unknown>> }): boolean => {
  let ok = true;
  for (const row of body.rows) {
    const id = String(row.id);
    if (seen.has(id)) { ok = false; continue; }
    seen.add(id);
    collected.push(row);
  }
  return ok;
};
expect('重试后的第 3 页无重复行', collectPage(retryA.body));

let cur: string | null = retryA.body.has_more ? retryA.body.next_cursor : null;
let pages = 3;
let noDup = true;
let lastPage = retryA.body;
while (cur !== null && pages < 30) {
  const pg = await page(`/api/transactions?limit=500&cursor=${encodeURIComponent(cur)}`);
  if (pg.status !== 200) { expect(`继续翻页 page=${pages} 状态 200`, false, `status=${pg.status} body=${pg.raw.body.slice(0, 200)}`); break; }
  if (!collectPage(pg.body)) noDup = false;
  lastPage = pg.body;
  pages += 1;
  cur = pg.body.has_more ? pg.body.next_cursor : null;
  if (!pg.body.has_more) break;
}
expect('按 cursor 读完所有页：逐页无重复 ID', noDup);
const expectedIds = new Set([...ids, newId]);
const missing = [...expectedIds].filter((id) => !seen.has(id));
const extra = [...seen].filter((id) => !expectedIds.has(id));
expect(
  '最终 ID 集合不重不漏（2111 原有 + 1 新增，软删行仍在）',
  missing.length === 0 && extra.length === 0 && seen.size === 2112 && collected.length === 2112,
  `seen=${seen.size} collected=${collected.length} missing=${missing.slice(0, 5).join(',')} extra=${extra.slice(0, 5).join(',')}`,
);
expect('最后一页 has_more=false 且 next_cursor 指向最后一行', lastPage.has_more === false && typeof lastPage.next_cursor === 'string' && lastPage.rows.length > 0, JSON.stringify({ has_more: lastPage.has_more, next_cursor: lastPage.next_cursor }));
const endPage = await page(`/api/transactions?limit=500&cursor=${encodeURIComponent(lastPage.next_cursor)}`);
expect('用最后一页 next_cursor 再取：空页、has_more=false、next_cursor=null', endPage.status === 200 && endPage.body.rows.length === 0 && endPage.body.has_more === false && endPage.body.next_cursor === null, JSON.stringify(endPage.body));

// ---------- 5. 逐条对 ID、金额、版本（change_seq/updated_at/deleted_at） ----------
const dbRows = new Map<string, Record<string, unknown>>();
for (const r of db.prepare('SELECT id, amount, change_seq, updated_at, deleted_at, occurred_at FROM transactions').all() as Array<Record<string, unknown>>) {
  dbRows.set(String(r.id), r);
}
let mismatch = 0;
let firstMismatch = '';
let seqMonotonic = true;
let prevSeq = -1;
for (const row of collected) {
  const id = String(row.id);
  const d = dbRows.get(id);
  if (!d) { mismatch += 1; firstMismatch ||= `${id}: missing in db`; continue; }
  for (const key of ['amount', 'change_seq', 'updated_at', 'deleted_at', 'occurred_at']) {
    if ((row[key] ?? null) !== (d[key] ?? null)) {
      mismatch += 1;
      firstMismatch ||= `${id}.${key}: got ${String(row[key])} want ${String(d[key])}`;
    }
  }
  const s = Number(row.change_seq);
  if (!(s > prevSeq)) seqMonotonic = false;
  prevSeq = s;
}
expect('逐条对账：ID 对应行的金额/版本/updated_at/deleted_at 全部与数据库一致', mismatch === 0, `mismatch=${mismatch} first=${firstMismatch}`);
expect('输出按 change_seq 严格递增（无跳回、无重复）', seqMonotonic);
const delRow = collected.find((r) => r.id === delId);
expect('被软删的未读行仍出现在新协议结果中且带 deleted_at', !!delRow && typeof delRow['deleted_at'] === 'string' && delRow['deleted_at'].length > 0, JSON.stringify(delRow ?? null).slice(0, 200));
const updRow = collected.find((r) => r.id === updId);
expect(
  '被改排序字段的未读行只出现一次，金额/occurred_at/change_seq 为最新值',
  !!updRow && updRow['amount'] === 555.55 && updRow['occurred_at'] === '2027-01-01T00:00:00.000Z' && Number(updRow['change_seq']) > Number(afterInsert.mx) && collected.filter((r) => r.id === updId).length === 1,
  JSON.stringify(updRow ?? null).slice(0, 240),
);
expect('新增行出现在后续页且金额正确', collected.some((r) => r.id === newId && r['amount'] === 888.88));

// ---------- 6. 游标/ETag/旧协议兼容 ----------
const badCursor = await page('/api/transactions?limit=10&cursor=not-a-cursor');
expect('非法 cursor 返回 400 invalid_cursor', badCursor.status === 400 && (badCursor.body?.error ?? badCursor.body?.code) === 'invalid_cursor', `status=${badCursor.status} body=${badCursor.raw.body.slice(0, 120)}`);
const crossRes = await page(`/api/goals?limit=10&cursor=${encodeURIComponent(p1.body.next_cursor)}`);
expect('把 transactions 的 cursor 用于 goals 返回 400', crossRes.status === 400 && (crossRes.body?.error ?? crossRes.body?.code) === 'invalid_cursor', `status=${crossRes.status}`);
const mixed = await page(`/api/transactions?cursor=${encodeURIComponent(p1.body.next_cursor)}&after_seq=0`);
expect('cursor 与 after_seq 同时传入返回 400', mixed.status === 400 && (mixed.body?.error ?? mixed.body?.code) === 'invalid_query', `status=${mixed.status}`);
const mixSince = await page(`/api/transactions?cursor=${encodeURIComponent(p1.body.next_cursor)}&since=${encodeURIComponent(TS)}`);
expect('旧 since 与新 cursor 混用返回 400', mixSince.status === 400 && (mixSince.body?.error ?? mixSince.body?.code) === 'invalid_query', `status=${mixSince.status}`);

const first = await page('/api/transactions?limit=10&after_seq=0');
expect('after_seq=0 从最早序号开始并返回 change_seq 字段', first.status === 200 && first.body.rows.length === 10 && typeof first.body.rows[0].change_seq === 'number' && first.body.rows[0].change_seq < first.body.rows[9].change_seq);
const tag = String(first.headers['etag'] ?? '');
const notMod = await page('/api/transactions?limit=10&after_seq=0', { ...H, 'if-none-match': tag });
expect('ETag/If-None-Match 仍返回 304（空响应体）', tag.length > 0 && notMod.status === 304 && !notMod.raw.body, `status=${notMod.status} tag=${tag}`);
const afterMax = await page(`/api/transactions?limit=10&after_seq=${Math.max(...collected.map((r) => Number(r.change_seq)))}`);
expect('after_seq=最大序号返回空页', afterMax.status === 200 && afterMax.body.rows.length === 0 && afterMax.body.has_more === false && afterMax.body.next_cursor === null);

// 旧协议（since/offset/includeDeleted）保持原结构与语义
const legacyOff = await page('/api/transactions?limit=100&offset=0');
expect(
  '旧协议 offset 分页结构保持不变（cursor=updated_at 字符串、next_offset=100、无 next_cursor）',
  legacyOff.status === 200 && legacyOff.body.rows.length === 100 && typeof legacyOff.body.cursor === 'string' && !Number.isNaN(Date.parse(legacyOff.body.cursor)) && legacyOff.body.next_offset === 100 && !('next_cursor' in legacyOff.body),
  JSON.stringify({ status: legacyOff.status, n: legacyOff.body?.rows?.length, cursor: legacyOff.body?.cursor, next_offset: legacyOff.body?.next_offset }),
);
const legacySince = await page(`/api/transactions?since=${encodeURIComponent('2000-01-01T00:00:00.000Z')}&includeDeleted=1&limit=2000`);
expect(
  '旧 since+includeDeleted 协议仍工作（首 2000 条、next_offset=2000、不返回新字段）',
  legacySince.status === 200 && legacySince.body.rows.length === 2000 && legacySince.body.next_offset === 2000 && !('has_more' in legacySince.body) && !('next_cursor' in legacySince.body),
  JSON.stringify({ status: legacySince.status, n: legacySince.body?.rows?.length, next_offset: legacySince.body?.next_offset }),
);
const legacySince2 = await page(`/api/transactions?since=${encodeURIComponent('2000-01-01T00:00:00.000Z')}&includeDeleted=1&limit=2000&offset=2000`);
expect(
  '旧 since 协议第 2 页翻完剩余行（2000 + 112 = 2112）且含带 deleted_at 的软删行',
  legacySince2.status === 200 && legacySince2.body.rows.length === 112 && legacySince2.body.next_offset === null &&
    legacySince2.body.rows.some((r: { id: string; deleted_at: string | null }) => r.id === delId && r.deleted_at !== null),
  JSON.stringify({ n: legacySince2.body?.rows?.length, next_offset: legacySince2.body?.next_offset }),
);

// ---------- 7. 导出 keyset：按排序字段（含 DESC）+ 主键完整导出、无重无漏 ----------
const expJson = await page('/api/export?format=json');
const expTx = (expJson.body?.data?.transactions ?? []) as Array<Record<string, unknown>>;
const expIds = new Set(expTx.map((r) => String(r.id)));
const expMissing = [...expectedIds].filter((id) => !expIds.has(id) && id !== delId);
expect(
  'JSON 导出 transactions 完整（2112 - 1 软删 = 2111 条，无重无漏、排除软删行）',
  expJson.status === 200 && expTx.length === 2111 && expIds.size === 2111 && !expIds.has(delId) && expMissing.length === 0,
  `status=${expJson.status} n=${expTx.length} unique=${expIds.size} missing=${expMissing.slice(0, 3).join(',')}`,
);
let expOrdered = true;
for (let i = 1; i < expTx.length; i += 1) {
  const a = expTx[i - 1]!; const b = expTx[i]!;
  const ao = String(a.occurred_at); const bo = String(b.occurred_at);
  if (ao < bo || (ao === bo && String(a.id) > String(b.id))) expOrdered = false;
}
expect('JSON 导出按 occurred_at DESC + id ASC 严格有序（keyset 未跳行）', expOrdered);
const expCsvRes = await app.inject({ method: 'GET', url: '/api/export?format=csv&resource=transactions', headers: H });
const csvLines = expCsvRes.body.split('\r\n').filter((l) => l.length > 0);
expect(
  'CSV 导出同样走 keyset（表头 + 2111 行，含新增排除软删）',
  expCsvRes.statusCode === 200 && csvLines.length === 2112 && expCsvRes.body.includes(newId) && !expCsvRes.body.includes(`${delId},`),
  `status=${expCsvRes.statusCode} lines=${csvLines.length}`,
);

// ---------- 7b. todos.completed_at / occurred_at 写层归一 / briefings.weather_meta_json ----------
const putTodo = (payload: Record<string, unknown>) =>
  app.inject({ method: 'PUT', url: '/api/todos', headers: H, payload });
const td1 = await putTodo({ id: 'todo-c1', title: '完成时间测试', is_completed: 1 });
const done1 = db.prepare(`SELECT is_completed, completed_at, due_date FROM todos WHERE id = 'todo-c1'`).get() as { is_completed: number; completed_at: string | null; due_date: string | null };
expect(
  'todos：首次勾选完成（只传 is_completed=1）写入 completed_at（UTC Z）',
  td1.statusCode === 201 && done1.is_completed === 1 && typeof done1.completed_at === 'string' && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/.test(done1.completed_at),
  JSON.stringify({ status: td1.statusCode, row: done1, body: td1.body.slice(0, 160) }),
);
await putTodo({ id: 'todo-c1', title: '完成时间测试-编辑其他字段', is_completed: 1, is_top_focus: 1 });
const done2 = db.prepare(`SELECT is_completed, completed_at FROM todos WHERE id = 'todo-c1'`).get() as { is_completed: number; completed_at: string | null };
expect('todos：已完成行再次保存 is_completed=1 保留原 completed_at', done2.is_completed === 1 && done2.completed_at === done1.completed_at, JSON.stringify(done2));
await putTodo({ id: 'todo-c1', title: '完成时间测试', is_completed: 0 });
const undone = db.prepare(`SELECT is_completed, completed_at FROM todos WHERE id = 'todo-c1'`).get() as { is_completed: number; completed_at: string | null };
expect('todos：is_completed=0/false 清除 completed_at', undone.is_completed === 0 && undone.completed_at === null, JSON.stringify(undone));
await putTodo({ id: 'todo-c1', title: '完成时间测试', is_completed: true, completed_at: '2026-03-01T08:00:00+08:00' });
const redone = db.prepare(`SELECT is_completed, completed_at FROM todos WHERE id = 'todo-c1'`).get() as { is_completed: number; completed_at: string | null };
expect('todos：再次完成可用入参合法 completed_at 并归一为 UTC ISO', redone.is_completed === 1 && redone.completed_at === '2026-03-01T00:00:00.000Z', JSON.stringify(redone));
const td2 = await putTodo({ id: 'todo-c2', title: '未完成待办', due_date: '2026-12-25' });
const fresh = db.prepare(`SELECT is_completed, completed_at, due_date FROM todos WHERE id = 'todo-c2'`).get() as { is_completed: number; completed_at: string | null; due_date: string | null };
expect('todos：未完成新行 completed_at 为 null，纯日期 due_date 保持原样', td2.statusCode === 201 && fresh.is_completed === 0 && fresh.completed_at === null && fresh.due_date === '2026-12-25', JSON.stringify(fresh));

const putTx = (payload: Record<string, unknown>) =>
  app.inject({ method: 'PUT', url: '/api/transactions', headers: H, payload });
const tzTx = await putTx({ id: 'tx-tz-1', amount: 1.5, type: 'expense', occurred_at: '2026-12-19T23:30:00+08:00' });
const tzRow = db.prepare(`SELECT occurred_at FROM transactions WHERE id = 'tx-tz-1'`).get() as { occurred_at: string } | undefined;
expect('transactions：带偏移 ISO 的 occurred_at 归一为 UTC Z', tzTx.statusCode === 201 && tzRow?.occurred_at === '2026-12-19T15:30:00.000Z', JSON.stringify({ status: tzTx.statusCode, row: tzRow, body: tzTx.body.slice(0, 140) }));
const dayTx = await putTx({ id: 'tx-tz-2', amount: 2.5, type: 'expense', occurred_at: '2026-12-20' });
const dayRow = db.prepare(`SELECT occurred_at FROM transactions WHERE id = 'tx-tz-2'`).get() as { occurred_at: string } | undefined;
expect('transactions：纯日期 occurred_at 保持原样不强行补时间', dayTx.statusCode === 201 && dayRow?.occurred_at === '2026-12-20', JSON.stringify(dayRow));
const badTx = await putTx({ id: 'tx-tz-3', amount: 3.5, type: 'expense', occurred_at: 'not-a-date' });
expect('transactions：非法 occurred_at 保持非法并返回 400', badTx.statusCode === 400, `status=${badTx.statusCode}`);

db.prepare(
  `INSERT INTO daily_briefings (id, owner_id, brief_date, weather_tip, weather_meta_json, status, created_at, updated_at) VALUES ('brief-meta-1', ?, '2026-12-19', '晴', '{"temp":12}', 'ok', ?, ?)`,
).run(adminId, TS, TS);
const briefRes = await page('/api/briefings?after_seq=0&limit=10');
const briefRow = (briefRes.body?.rows as Array<Record<string, unknown>> | undefined)?.find((r) => r.id === 'brief-meta-1');
expect('briefings：同步接口带出 weather_meta_json（fields 已补列）', briefRes.status === 200 && briefRow?.['weather_meta_json'] === '{"temp":12}', JSON.stringify(briefRow ?? briefRes.raw.body.slice(0, 160)));
const aiActionsDdl = db.prepare(`SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'ai_actions'`).get() as { sql: string } | undefined;
const aiActionsIdx = db.prepare(`SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'ai_actions' AND name IN ('idx_ai_actions_member','idx_ai_actions_message')`).all() as Array<{ name: string }>;
expect('ai_actions 表与两个索引已创建（新库 schema / 旧库幂等建表）', !!aiActionsDdl && aiActionsDdl.sql.includes('payload_json') && aiActionsIdx.length === 2, JSON.stringify({ table: !!aiActionsDdl, idx: aiActionsIdx }));

// ---------- 8. 旧 schema 库迁移两次：幂等、不丢数据、触发器补齐 ----------
const legacyPath = join(tmp, 'legacy.db');
const legacy = new Database(legacyPath);
const newSchema = readFileSync(new URL('../src/db/schema.sql', import.meta.url), 'utf8');
const oldSchema = newSchema
  .replace(/,\r?\n\s*change_seq\s+INTEGER NOT NULL DEFAULT 0/g, '')
  .replace(/\r?\n\s*weather_meta_json\s+TEXT,[^\r\n]*/g, '')
  .replace(/\r?\n\s*completed_at\s+TEXT,[^\r\n]*/g, '')
  // 1.4.6 新增列：旧库样本不含，交给 migrateExtraColumns 补齐
  .replace(/\r?\n\s*weather_province\s+TEXT,[^\r\n]*/g, '')
  .replace(/\r?\n\s*weather_district\s+TEXT,[^\r\n]*/g, '')
  .replace(/\r?\n\s*photo_urls_json\s+TEXT,[^\r\n]*/g, '');
expect(
  '旧 schema 样本构造：不含 change_seq / completed_at / weather_meta_json / weather_province / weather_district / photo_urls_json 列',
  !oldSchema.includes('change_seq') && !oldSchema.includes('completed_at') && !oldSchema.includes('weather_meta_json') &&
    !oldSchema.includes('weather_province') && !oldSchema.includes('weather_district') && !oldSchema.includes('photo_urls_json'),
);
legacy.exec(oldSchema);
legacy.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES ('m1','我','hash1','admin','2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z')`,
).run();
const oldIns = legacy.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at, deleted_at) VALUES (?, 'm1', ?, 'expense', ?, ?, ?, ?)`,
);
oldIns.run('old-1', 11.5, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-02T00:00:00.000Z', null);
oldIns.run('old-2', 22.5, '2026-01-02T00:00:00.000Z', '2026-01-02T00:00:00.000Z', '2026-01-01T00:00:00.000Z', null);
oldIns.run('old-3', 33.5, '2026-01-03T00:00:00.000Z', '2026-01-03T00:00:00.000Z', '2026-01-03T00:00:00.000Z', '2026-02-01T00:00:00.000Z');
legacy.prepare(`INSERT INTO daily_metrics (owner_id, metric_date, sleep_duration_min, created_at, updated_at) VALUES ('m1','2026-01-01',420,'2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z'), ('m1','2026-01-02',430,'2026-01-02T00:00:00.000Z','2026-01-02T00:00:00.000Z')`).run();
legacy.prepare(`INSERT INTO member_settings (owner_id, theme, created_at, updated_at) VALUES ('m1','dark','2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z')`).run();
legacy.prepare(`INSERT INTO todos (id, owner_id, title, created_at, updated_at) VALUES ('todo-1','m1','旧待办','2026-01-01T00:00:00.000Z','2026-01-05T00:00:00.000Z')`).run();

migrateChangeSeq(legacy);
migrateExtraColumns(legacy);
migrateChangeSeq(legacy);
migrateExtraColumns(legacy);
const hasCol = (d: Database.Database, table: string, col: string) =>
  (d.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>).some((c) => c.name === col);
expect(
  '旧库迁移（幂等执行两次）补齐 todos.completed_at、daily_briefings.weather_meta_json、member_settings.weather_province/weather_district、trips.photo_urls_json',
  hasCol(legacy, 'todos', 'completed_at') && hasCol(legacy, 'daily_briefings', 'weather_meta_json') &&
    hasCol(legacy, 'member_settings', 'weather_province') && hasCol(legacy, 'member_settings', 'weather_district') &&
    hasCol(legacy, 'trips', 'photo_urls_json'),
);
// 全新库 schema 同样具备 1.4.6 新列
expect(
  '全新库 schema 含 member_settings.weather_province/weather_district 与 trips.photo_urls_json',
  hasCol(db, 'member_settings', 'weather_province') && hasCol(db, 'member_settings', 'weather_district') && hasCol(db, 'trips', 'photo_urls_json'),
);
const legacySnap = (d: Database.Database) => ({
  tx: d.prepare('SELECT id, amount, deleted_at, change_seq FROM transactions ORDER BY id').all() as Array<{ id: string; amount: number; deleted_at: string | null; change_seq: number }>,
  metrics: d.prepare('SELECT owner_id, metric_date, change_seq FROM daily_metrics ORDER BY metric_date').all() as Array<{ owner_id: string; metric_date: string; change_seq: number }>,
  settings: d.prepare('SELECT owner_id, change_seq FROM member_settings').all() as Array<{ owner_id: string; change_seq: number }>,
  todos: d.prepare('SELECT id, change_seq FROM todos').all() as Array<{ id: string; change_seq: number }>,
  counter: (d.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value,
});
const snap = legacySnap(legacy);
expect(
  '旧库迁移：所有表行数/金额/软删状态保留',
  snap.tx.length === 3 && snap.metrics.length === 2 && snap.settings.length === 1 && snap.todos.length === 1 &&
    snap.tx.find((r) => r.id === 'old-1')?.amount === 11.5 && snap.tx.find((r) => r.id === 'old-3')?.deleted_at !== null,
);
const allSeqs = [...snap.tx, ...snap.metrics, ...snap.settings, ...snap.todos].map((r) => r.change_seq);
expect(
  '旧库迁移：全部历史行回填唯一 change_seq（全局递增，按 updated_at 排序）',
  allSeqs.every((s) => Number.isInteger(s) && s > 0) && new Set(allSeqs).size === allSeqs.length &&
    snap.tx.find((r) => r.id === 'old-2')!.change_seq < snap.tx.find((r) => r.id === 'old-1')!.change_seq &&
    snap.tx.find((r) => r.id === 'old-1')!.change_seq < snap.tx.find((r) => r.id === 'old-3')!.change_seq &&
    snap.counter === Math.max(...allSeqs),
  JSON.stringify({ snap, max: Math.max(...allSeqs) }),
);
const beforeSecond = legacySnap(legacy);
migrateChangeSeq(legacy);
migrateExtraColumns(legacy);
const afterSecond = legacySnap(legacy);
expect('旧库连续执行两次迁移：change_seq 与计数器完全不变（补列幂等）', JSON.stringify(beforeSecond) === JSON.stringify(afterSecond));

const oldStyleInsert = legacy.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at) VALUES ('old-4','m1',44.5,'expense','2026-01-04T00:00:00.000Z','2026-01-04T00:00:00.000Z','2026-01-04T00:00:00.000Z')`,
);
oldStyleInsert.run();
const seqNew = (legacy.prepare(`SELECT change_seq FROM transactions WHERE id='old-4'`).get() as { change_seq: number }).change_seq;
legacy.prepare(`UPDATE transactions SET amount = 55.5 WHERE id='old-4'`).run();
const seqUpd = (legacy.prepare(`SELECT change_seq FROM transactions WHERE id='old-4'`).get() as { change_seq: number }).change_seq;
legacy.prepare(`UPDATE transactions SET deleted_at = '2026-03-01T00:00:00.000Z', updated_at = '2026-03-01T00:00:00.000Z' WHERE id='old-4'`).run();
const seqDel = (legacy.prepare(`SELECT change_seq FROM transactions WHERE id='old-4'`).get() as { change_seq: number }).change_seq;
expect(
  '迁移后的触发器覆盖 INSERT / 普通 UPDATE / 软删除 UPDATE（序号严格递增）',
  seqNew > snap.counter && seqUpd > seqNew && seqDel > seqUpd,
  `new=${seqNew} upd=${seqUpd} del=${seqDel} base=${snap.counter}`,
);
legacy.close();

// ---------- 9. 已迁移主库再次启动（重复执行迁移）保持幂等 ----------
const beforeRestart = (db.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value;
const sampleBefore = db.prepare(`SELECT change_seq FROM transactions WHERE id = 'tx-01500'`).get() as { change_seq: number };
await app.close();
closeDb();
const db2 = getDb();
const afterRestartCounter = (db2.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value;
const sampleAfter = db2.prepare(`SELECT change_seq FROM transactions WHERE id = 'tx-01500'`).get() as { change_seq: number };
expect(
  '启动迁移二次执行幂等：计数器与已有行 change_seq 不变',
  beforeRestart === afterRestartCounter && sampleBefore.change_seq === sampleAfter.change_seq,
  `counter ${beforeRestart}->${afterRestartCounter}, sample ${sampleBefore.change_seq}->${sampleAfter.change_seq}`,
);
closeDb();

// ---------- 10. 1.5.0 数据可靠性：next_seq / 单资源 503 / 回收站 / 恢复 ----------
const app2 = await buildApp();
const db3 = getDb();
const FAMILY_KEY = 'family-key-for-sync-check-0123456789abcdef';
const HF = { 'x-api-key': FAMILY_KEY };
const T10 = '2026-05-01T00:00:00.000Z';
db3
  .prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
     VALUES ('fam-1', '家人', ?, 'member', ?, 1, ?, ?)`,
  )
  .run(createHash('sha256').update(FAMILY_KEY, 'utf8').digest('hex'), T10, T10, T10);

const call = async (
  method: 'GET' | 'POST' | 'PUT' | 'DELETE',
  url: string,
  payload?: unknown,
  headers: Record<string, string> = H,
) => {
  const res = await app2.inject({
    method,
    url,
    headers,
    ...(payload === undefined ? {} : { payload: payload as object }),
  });
  let body: Record<string, any> | null = null;
  try {
    body = res.body ? (res.json() as Record<string, any>) : null;
  } catch {
    body = null;
  }
  return { status: res.statusCode, body };
};
const counterNow = () => (db3.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value;

// ---- 10.1 after_seq / 传统分页均返回 next_seq，且可用于下一次增量拉取 ----
{
  const seq0 = counterNow();
  // 先写一条待办（唯一键带时间戳，避免与旧用例冲突）
  const put = await call('PUT', '/api/todos', { id: 'ns-todo-1', title: 'next_seq 验证' });
  const seqAfterPut = counterNow();
  expect('next_seq：PUT todos 成功且 sync_counter 前进', put.status === 201 || put.status === 200, JSON.stringify(put.body));
  expect('next_seq：写入后计数器前进', seqAfterPut > seq0, `${seq0} -> ${seqAfterPut}`);

  const p1 = await call('GET', '/api/todos?after_seq=0');
  const rows1 = (p1.body?.rows ?? []) as Array<Record<string, unknown>>;
  expect(
    'next_seq：after_seq=0 响应带 next_seq 且等于当前计数器、>= 所有返回行 change_seq 与游标序号',
    p1.status === 200 && p1.body?.next_seq === seqAfterPut && rows1.every((r) => Number(r['change_seq']) <= seqAfterPut) &&
      rows1.some((r) => r['id'] === 'ns-todo-1'),
    JSON.stringify({ status: p1.status, next_seq: p1.body?.next_seq, counter: seqAfterPut, n: rows1.length }),
  );
  const cursorPage = await call('GET', '/api/todos?cursor=' + encodeURIComponent(String(p1.body?.next_cursor ?? '')));
  expect(
    'next_seq：cursor 翻页同样返回 next_seq',
    p1.body?.next_cursor ? cursorPage.status === 200 && cursorPage.body?.next_seq === seqAfterPut : p1.body?.has_more === false,
    JSON.stringify({ status: cursorPage.status, next_seq: cursorPage.body?.next_seq }),
  );
  const legacyPage = await call('GET', '/api/todos?limit=500');
  expect(
    'next_seq：旧协议（limit/offset）也返回 next_seq，原字段不变',
    legacyPage.status === 200 && legacyPage.body?.next_seq === seqAfterPut && Array.isArray(legacyPage.body?.rows) &&
      'next_offset' in (legacyPage.body ?? {}),
    JSON.stringify({ next_seq: legacyPage.body?.next_seq, keys: Object.keys(legacyPage.body ?? {}) }),
  );
  const empty = await call('GET', `/api/todos?after_seq=${seqAfterPut}`);
  expect(
    'next_seq：after_seq=当前计数器返回空页且 next_seq 不回退',
    empty.status === 200 && (empty.body?.rows as unknown[]).length === 0 && empty.body?.next_seq === seqAfterPut,
    JSON.stringify(empty.body),
  );
  // 用上次 next_seq 作为 after_seq 拉增量：新写入应恰好出现
  const put2 = await call('PUT', '/api/todos', { id: 'ns-todo-1', title: 'next_seq 验证（改）' });
  const seq2 = counterNow();
  const inc = await call('GET', `/api/todos?after_seq=${seqAfterPut}`);
  const incRows = (inc.body?.rows ?? []) as Array<Record<string, unknown>>;
  expect(
    'next_seq：以上次 next_seq 作 after_seq 的增量拉取拿到新版本且 seq 单调',
    seq2 > seqAfterPut && put2.status === 200 && inc.status === 200 && inc.body?.next_seq === seq2 &&
      incRows.length === 1 && incRows[0]?.['id'] === 'ns-todo-1' && incRows[0]?.['title'] === 'next_seq 验证（改）' &&
      Number(incRows[0]?.['change_seq']) > seqAfterPut,
    JSON.stringify({ status: put2.status, next_seq: inc.body?.next_seq, seq2, rows: incRows.length }),
  );
}

// ---- 10.2 单资源容错：某个资源表不可用时只影响该资源，返回 503 resource_unavailable ----
{
  db3.exec('ALTER TABLE todos RENAME TO todos__unavailable_tmp');
  const badList = await call('GET', '/api/todos?after_seq=0');
  expect(
    '503：todos 表不可用时 GET /api/todos 返回 503 resource_unavailable（含 resource）',
    badList.status === 503 && badList.body?.error === 'resource_unavailable' && badList.body?.code === 'resource_unavailable' &&
      badList.body?.resource === 'todos',
    JSON.stringify({ status: badList.status, body: badList.body }),
  );
  const badGet = await call('GET', '/api/todos/ns-todo-1');
  const badPut = await call('PUT', '/api/todos', { id: 'ns-todo-2', title: '不可用' });
  const badDel = await call('DELETE', '/api/todos/ns-todo-1');
  const badRestore = await call('POST', '/api/todos/ns-todo-1/restore');
  expect(
    '503：todos 不可用时单条读/写/删/恢复均返回 503 resource_unavailable，不冒 500',
    [badGet, badPut, badDel, badRestore].every((r) => r.status === 503 && r.body?.error === 'resource_unavailable'),
    JSON.stringify([badGet, badPut, badDel, badRestore].map((r) => ({ s: r.status, e: r.body?.error }))),
  );
  const okOther = await call('GET', '/api/transactions?limit=5');
  expect('503 隔离：同一时刻其他资源（transactions）仍正常返回 200', okOther.status === 200, `status=${okOther.status}`);
  const recWithBad = await call('GET', '/api/recycle');
  expect(
    '503 隔离：回收站列表跳过不可用资源，仍返回 200 与 items 数组',
    recWithBad.status === 200 && Array.isArray(recWithBad.body?.items),
    JSON.stringify({ status: recWithBad.status, body: recWithBad.body }),
  );
  db3.exec('ALTER TABLE todos__unavailable_tmp RENAME TO todos');
  const recovered = await call('GET', '/api/todos/ns-todo-1');
  expect('503 恢复：表恢复后 GET /api/todos/ns-todo-1 回到 200', recovered.status === 200 && recovered.body?.row?.id === 'ns-todo-1', `status=${recovered.status}`);
}

// ---- 10.3 回收站列表：软删行、可见性、摘要、排序、鉴权 ----
{
  const insTodo = db3.prepare(
    `INSERT INTO todos (id, owner_id, title, created_at, updated_at, deleted_at) VALUES (?, ?, ?, ?, ?, ?)`,
  );
  insTodo.run('rc-a', adminId, '回收站测试待办', T10, T10, '2026-05-01T00:00:00.000Z');
  insTodo.run('rc-b', 'fam-1', '家人的待办', T10, T10, '2026-05-02T00:00:00.000Z');
  insTodo.run('rc-shared', null, '共享待办', T10, T10, '2026-05-03T00:00:00.000Z');
  insTodo.run('rc-live', adminId, '活跃待办', T10, T10, null);

  const recAdmin = await call('GET', '/api/recycle');
  const adminItems = (recAdmin.body?.items ?? []) as Array<Record<string, any>>;
  const adminIds = adminItems.map((i) => i['id']);
  const itemA = adminItems.find((i) => i['id'] === 'rc-a');
  const recFam = await call('GET', '/api/recycle', undefined, HF);
  const famItems = (recFam.body?.items ?? []) as Array<Record<string, any>>;
  const famIds = famItems.map((i) => i['id']);
  expect(
    '回收站：admin 看到自己的 + 共享（owner_id NULL）软删行，看不到家人私有行与活跃行',
    recAdmin.status === 200 && adminIds.includes('rc-a') && adminIds.includes('rc-shared') &&
      !adminIds.includes('rc-b') && !adminIds.includes('rc-live'),
    JSON.stringify(adminIds),
  );
  expect(
    '回收站：家人看到自己的 + 共享软删行，看不到 admin 的私有行',
    recFam.status === 200 && famIds.includes('rc-b') && famIds.includes('rc-shared') && !famIds.includes('rc-a'),
    JSON.stringify(famIds),
  );
  expect(
    '回收站：item 字段完整（resource/id/title=中文资源名/summary 含待办标题/deleted_at/updated_at）',
    itemA?.['resource'] === 'todos' && itemA?.['title'] === '待办' && String(itemA?.['summary'] ?? '').includes('回收站测试待办') &&
      itemA?.['deleted_at'] === '2026-05-01T00:00:00.000Z' && itemA?.['updated_at'] === T10,
    JSON.stringify(itemA),
  );
  const delTimes = adminItems.map((i) => String(i['deleted_at']));
  expect(
    '回收站：按 deleted_at 倒序排列（新删除在前）',
    delTimes.every((t, i) => i === 0 || delTimes[i - 1]! >= t),
    JSON.stringify(delTimes.slice(0, 8)),
  );
  const recAnon = await call('GET', '/api/recycle', undefined, {});
  expect('回收站：未登录访问返回 401', recAnon.status === 401, `status=${recAnon.status}`);
}

// ---- 10.4 恢复接口：权限、幂等、404、唯一冲突 409、触发器推进 change_seq ----
{
  // 家人恢复 admin 的软删待办 → 404（不泄露存在性，与不存在同响应）；行仍为软删
  const famRestoreA = await call('POST', '/api/todos/rc-a/restore', undefined, HF);
  const rowA = db3.prepare(`SELECT deleted_at FROM todos WHERE id = 'rc-a'`).get() as { deleted_at: string | null };
  expect(
    '恢复权限：家人恢复 admin 私有软删行 → 404 not_found，行仍处于回收站',
    famRestoreA.status === 404 && famRestoreA.body?.error === 'not_found' && rowA.deleted_at !== null,
    JSON.stringify({ status: famRestoreA.status, body: famRestoreA.body }),
  );
  const missing = await call('POST', '/api/todos/no-such-row/restore');
  expect(
    '恢复：不存在的主键 → 404 not_found',
    missing.status === 404 && missing.body?.error === 'not_found',
    JSON.stringify({ status: missing.status, body: missing.body }),
  );

  const seqBeforeRestore = counterNow();
  const restoreShared = await call('POST', '/api/todos/rc-shared/restore');
  const restoredSeq = (db3.prepare(`SELECT change_seq, deleted_at FROM todos WHERE id = 'rc-shared'`).get() as { change_seq: number; deleted_at: string | null });
  expect(
    '恢复：admin 恢复共享软删行 → 200 restored=true，deleted_at 置空，change_seq 推进且 > 旧计数器',
    restoreShared.status === 200 && restoreShared.body?.restored === true && restoreShared.body?.resource === 'todos' &&
      restoreShared.body?.item?.id === 'rc-shared' && restoredSeq.deleted_at === null && restoredSeq.change_seq > seqBeforeRestore,
    JSON.stringify({ status: restoreShared.status, body: restoreShared.body, restoredSeq, seqBeforeRestore }),
  );
  const afterRestoreGet = await call('GET', '/api/todos/rc-shared');
  expect('恢复：恢复后立即可通过 GET /api/todos/:id 读到', afterRestoreGet.status === 200 && afterRestoreGet.body?.row?.id === 'rc-shared', `status=${afterRestoreGet.status}`);

  const seqIdem = counterNow();
  const again = await call('POST', '/api/todos/rc-shared/restore');
  const seqIdemAfter = counterNow();
  expect(
    '恢复幂等：对已活跃行再次恢复 → 200 restored=false，不写库、change_seq/计数器不变',
    again.status === 200 && again.body?.restored === false && seqIdemAfter === seqIdem,
    JSON.stringify({ status: again.status, body: again.body, seqIdem, seqIdemAfter }),
  );

  // 家人恢复自己的软删行成功
  const famOwn = await call('POST', '/api/todos/rc-b/restore', undefined, HF);
  expect('恢复权限：家人恢复自己的软删行 → 200 restored=true', famOwn.status === 200 && famOwn.body?.restored === true, JSON.stringify(famOwn.body));
  // 家人恢复 owner_id 为 NULL 的共享软删行成功（hybrid 共享行）
  db3.prepare(`INSERT INTO todos (id, owner_id, title, created_at, updated_at, deleted_at) VALUES ('rc-shared-2', NULL, '共享待办2', ?, ?, '2026-05-04T00:00:00.000Z')`).run(T10, T10);
  const famShared = await call('POST', '/api/todos/rc-shared-2/restore', undefined, HF);
  expect('恢复权限：家人可恢复 owner_id 为空的共享软删行', famShared.status === 200 && famShared.body?.restored === true, JSON.stringify(famShared.body));
  // 已恢复的行不再出现在回收站
  const recAfter = await call('GET', '/api/recycle');
  const idsAfter = ((recAfter.body?.items ?? []) as Array<Record<string, any>>).filter((i) => i['resource'] === 'todos').map((i) => i['id']);
  expect(
    '回收站：已恢复行移出列表，仍在回收站的 admin 行保留',
    idsAfter.includes('rc-a') && !idsAfter.includes('rc-shared') && !idsAfter.includes('rc-b'),
    JSON.stringify(idsAfter),
  );

  // 唯一索引冲突：恢复 dedup_hash 与活跃行相同的软删交易 → 409 unique_conflict，行仍软删
  const insTx = db3.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, dedup_hash, occurred_at, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, 'expense', ?, ?, ?, ?, ?)`,
  );
  insTx.run('rc-tx-1', adminId, 12.5, 'rc-dup-hash', T10, T10, T10, null);
  insTx.run('rc-tx-2', adminId, 12.5, 'rc-dup-hash', T10, T10, T10, '2026-05-05T00:00:00.000Z');
  const conflict = await call('POST', '/api/transactions/rc-tx-2/restore');
  const tx2Row = db3.prepare(`SELECT deleted_at FROM transactions WHERE id = 'rc-tx-2'`).get() as { deleted_at: string | null };
  expect(
    '恢复冲突：dedup_hash 与活跃行相同 → 409 unique_conflict，原软删行保持不变',
    conflict.status === 409 && conflict.body?.error === 'unique_conflict' && tx2Row.deleted_at === '2026-05-05T00:00:00.000Z',
    JSON.stringify({ status: conflict.status, body: conflict.body }),
  );
  // 活跃行删除后冲突解除，恢复成功
  const delActive = await call('DELETE', '/api/transactions/rc-tx-1');
  const conflictGone = await call('POST', '/api/transactions/rc-tx-2/restore');
  expect(
    '恢复冲突解除：活跃行软删后恢复成功 → 200 restored=true',
    delActive.status === 200 && conflictGone.status === 200 && conflictGone.body?.restored === true &&
      conflictGone.body?.item?.summary?.includes('¥12.5'),
    JSON.stringify({ del: delActive.status, status: conflictGone.status, body: conflictGone.body }),
  );

  // 恢复后的行通过 after_seq 增量同步带新 change_seq 出现
  const incAfterRestore = await call('GET', `/api/todos?after_seq=${restoredSeq.change_seq - 1}`);
  const incIds = ((incAfterRestore.body?.rows ?? []) as Array<Record<string, unknown>>).map((r) => r['id']);
  expect(
    '恢复联动同步：以恢复前序号 after_seq 可增量拉到刚恢复的行（带新 change_seq）',
    incAfterRestore.status === 200 && incIds.includes('rc-shared') && incAfterRestore.body?.next_seq === counterNow(),
    JSON.stringify({ status: incAfterRestore.status, incIds, next_seq: incAfterRestore.body?.next_seq }),
  );

  // 只读（server 生成）资源未注册恢复路由：POST /api/briefings/x/restore → 404
  const roRestore = await call('POST', '/api/briefings/whatever/restore');
  expect('恢复：只读资源不提供恢复路由（404）', roRestore.status === 404, `status=${roRestore.status}`);
}

await app2.close();
closeDb();

const failed = checks.filter((c) => !c.ok);
console.log(`\n总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
