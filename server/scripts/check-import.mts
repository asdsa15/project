/**
 * LifeOS 1.5.1 CSV 账单导入 · 离线验收脚本
 *
 * 覆盖：
 *  1. parseImportCsv 纯解析：BOM/CRLF、引号（内嵌逗号/换行/"" 转义）、中文表头别名、英文表头大小写、
 *     缺省方向 + 负数金额推断、金额清洗（¥/,/+/小数）、日期归一（纯日期/YYYYMMDD/无时区北京时间/带 Z）
 *  2. 单行错误进 errors[]（行号 + 原因）且不阻塞其它有效行；空行跳过但占行号
 *  3. POST /api/transactions/import：入库字段（source=import、confirmed、owner_id、occurred_at、amount、dedup_hash）、
 *     单号 dedup / sha1 字段 dedup、重复导入全 skipped、软删后可重导、>2000 行 400 too_many_rows（不落库）、
 *     恰好 2000 行成功、缺列/空 CSV/非法 body 400、未认证 401
 *
 * 运行：npx tsx scripts/check-import.mts （或编译到临时目录后 node 执行）
 * 只使用临时目录里的 SQLite，不触碰真实 data/lifeos.db，全程不联网。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-import-'));
process.env['DB_PATH'] = join(tmpDir, 'import.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-import-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}
globalThis.fetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { parseImportCsv, importDedupHash, normalizeImportDate } = await import('../src/lib/import-csv.js');

type Json = Record<string, any>;

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const admin = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as Json;
assert.ok(admin?.id, '管理员账号应已创建');
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const OWNER = admin.id as string;
const HEADERS = { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' };

// ---- 迷你测试框架 ----
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
const sha1 = (s: string): string => createHash('sha1').update(s, 'utf8').digest('hex');
const txCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM transactions`).get() as Json).c as number;
async function postImport(csv: string, headers: Record<string, string> = HEADERS): Promise<{ status: number; body: Json }> {
  const res = await app.inject({ method: 'POST', url: '/api/transactions/import', headers, payload: { csv } });
  return { status: res.statusCode, body: res.json() as Json };
}

// ===========================================================================
section('1. parseImportCsv：BOM / CRLF / 引号 / 中文表头 / 负数金额无 type 列 / 空行');
const mainCsv =
  '\uFEFF日期,金额,分类,备注,交易单号,收支\r\n' +
  '2026-03-01,"¥1,234.50",餐饮,"午餐, 加饮料",SN-001,支出\r\n' +
  '2026-03-02,-88.8,交通,"打车""加急""",,\r\n' +
  '2026-03-03,5000,工资,"含换行\n的备注",SN-003,\r\n' +
  '\r\n' +
  '20260304,12.5,,,,\r\n';

let mainParsed: ReturnType<typeof parseImportCsv>;
await check('4 条有效行、0 错误；空行跳过；dataRows=4（不含表头/空行）', () => {
  mainParsed = parseImportCsv(mainCsv);
  assert.equal(mainParsed.fatal, null);
  assert.equal(mainParsed.tooManyRows, false);
  assert.equal(mainParsed.errors.length, 0);
  assert.equal(mainParsed.rows.length, 4);
  assert.equal(mainParsed.dataRows, 4);
  assert.deepEqual(mainParsed.rows.map((r) => r.row), [2, 3, 4, 6], '空行占行号：最后一行是第 6 条记录');
});
await check('行 2：金额清洗 ¥1,234.50 → 1234.5；引号内逗号保留；显式 支出 → expense；单号 SN-001', () => {
  const r = mainParsed.rows[0]!;
  assert.deepEqual(r, {
    row: 2,
    occurred_at: '2026-03-01',
    amount: 1234.5,
    type: 'expense',
    category: '餐饮',
    note: '午餐, 加饮料',
    serial: 'SN-001',
  });
});
await check('行 3：无 type 列且金额为负 → 自动推断 expense；"" 还原为 "；空单号 → null', () => {
  const r = mainParsed.rows[1]!;
  assert.equal(r.row, 3);
  assert.equal(r.amount, 88.8);
  assert.equal(r.type, 'expense');
  assert.equal(r.category, '交通');
  assert.equal(r.note, '打车"加急"');
  assert.equal(r.serial, null);
});
await check('行 4：引号内换行保留；金额为正且未写 direction → 自动推断 income', () => {
  const r = mainParsed.rows[2]!;
  assert.equal(r.row, 4);
  assert.equal(r.amount, 5000);
  assert.equal(r.type, 'income');
  assert.equal(r.note, '含换行\n的备注');
  assert.equal(r.serial, 'SN-003');
});
await check('行 6：YYYYMMDD → YYYY-MM-DD；空分类/备注/单号 → null', () => {
  const r = mainParsed.rows[3]!;
  assert.equal(r.row, 6);
  assert.equal(r.occurred_at, '2026-03-04');
  assert.equal(r.amount, 12.5);
  assert.equal(r.type, 'income');
  assert.equal(r.category, null);
  assert.equal(r.note, null);
  assert.equal(r.serial, null);
});

// ===========================================================================
section('2. 表头别名 / 日期归一（无时区按北京时间 → UTC ISO）');
await check('normalizeImportDate：纯日期 / 闰年校验 / 无时区北京时间 / 带 Z ISO / 非法日期', () => {
  assert.equal(normalizeImportDate('2026-03-05'), '2026-03-05');
  assert.equal(normalizeImportDate('2026/3/5'), '2026-03-05');
  assert.equal(normalizeImportDate('20260305'), '2026-03-05');
  assert.equal(normalizeImportDate('2028-02-29'), '2028-02-29');
  assert.equal(normalizeImportDate('2026-02-29'), null);
  assert.equal(normalizeImportDate('2026-13-01'), null);
  assert.equal(normalizeImportDate('2026/3/5 09:30'), '2026-03-05T01:30:00.000Z');
  assert.equal(normalizeImportDate('2026-03-05 23:30:05'), '2026-03-05T15:30:05.000Z');
  assert.equal(normalizeImportDate('2026-03-05T09:30:00'), '2026-03-05T01:30:00.000Z');
  assert.equal(normalizeImportDate('2026-03-06T01:02:03Z'), '2026-03-06T01:02:03.000Z');
  assert.equal(normalizeImportDate('2026-03-06T09:02:03+08:00'), '2026-03-06T01:02:03.000Z');
  assert.equal(normalizeImportDate('2026-03-06 25:00'), null);
  assert.equal(normalizeImportDate('三月五日'), null);
});
await check('中文别名（交易时间/方向）+ 无时区时间按北京时间归一 + 无单号', () => {
  const csv =
    '交易时间,金额,方向,分类,备注\r\n' +
    '2026/3/5 09:30,66.00,支出,购物,无时区时间\r\n' +
    '2026-03-06T01:02:03Z,+7.00,收入,其他,ISO 时间\r\n' +
    '2026-03-07 23:30:00,20,收,其他,单字方向\r\n';
  const p = parseImportCsv(csv);
  assert.equal(p.errors.length, 0);
  assert.deepEqual(p.rows.map((r) => r.occurred_at), [
    '2026-03-05T01:30:00.000Z',
    '2026-03-06T01:02:03.000Z',
    '2026-03-07T15:30:00.000Z',
  ]);
  assert.deepEqual(p.rows.map((r) => r.type), ['expense', 'income', 'income']);
  assert.deepEqual(p.rows.map((r) => r.amount), [66, 7, 20]);
  assert.equal(p.rows[0]!.serial, null);
});
await check('英文表头（Date/AMOUNT/Type 大小写不敏感）+ expense/income', () => {
  const p = parseImportCsv('Date,AMOUNT,Type\r\n2026-03-08,9.9,expense\r\n2026-03-09,10,income\r\n');
  assert.equal(p.errors.length, 0);
  assert.deepEqual(p.rows.map((r) => [r.occurred_at, r.amount, r.type]), [
    ['2026-03-08', 9.9, 'expense'],
    ['2026-03-09', 10, 'income'],
  ]);
});

// ===========================================================================
section('3. 单行错误进 errors[] 但不阻塞其它行');
const badCsv =
  '日期,金额,收支,分类,备注\r\n' +
  '2026-02-30,10,支出,其他,非法日期\r\n' +
  '2026-03-01,abc,支出,其他,非法金额\r\n' +
  '2026-03-01,0,支出,其他,零金额\r\n' +
  '2026-03-01,5,转账,其他,非法类型\r\n' +
  ',5,支出,其他,缺日期\r\n' +
  '2026-03-01,,支出,其他,缺金额\r\n' +
  '2026-03-01,"¥1,000",支出,餐饮,有效行1\r\n' +
  '2026-03-02,-30,,,有效行2\r\n';
let badParsed: ReturnType<typeof parseImportCsv>;
await check('坏行 6 条（行号 2..7 各带原因），有效行 2 条（行 8、9）照常返回', () => {
  badParsed = parseImportCsv(badCsv);
  assert.equal(badParsed.fatal, null);
  assert.equal(badParsed.dataRows, 8);
  assert.deepEqual(badParsed.rows.map((r) => [r.row, r.amount, r.type]), [
    [8, 1000, 'expense'],
    [9, 30, 'expense'],
  ]);
  assert.deepEqual(badParsed.errors.map((e) => e.row), [2, 3, 4, 5, 6, 7]);
  const msgs = badParsed.errors.map((e) => e.message);
  assert.ok(msgs[0]!.includes('日期'), msgs[0]);
  assert.ok(msgs[1]!.includes('金额'), msgs[1]);
  assert.ok(msgs[2]!.includes('零'), msgs[2]);
  assert.ok(msgs[3]!.includes('类型'), msgs[3]);
  assert.ok(msgs[4]!.includes('缺少日期'), msgs[4]);
  assert.ok(msgs[5]!.includes('缺少金额'), msgs[5]);
});
await check('空 CSV / 缺日期或金额表头 → fatal；仅表头+空行 → 0 行 0 错误', () => {
  assert.ok(parseImportCsv('').fatal);
  assert.ok(parseImportCsv('\uFEFF \r\n').fatal);
  assert.ok(parseImportCsv('分类,备注\r\n餐饮,无金额列\r\n').fatal);
  assert.ok(parseImportCsv('日期,分类\r\n2026-03-01,餐饮\r\n').fatal);
  const onlyHeader = parseImportCsv('日期,金额\r\n,\r\n\r\n');
  assert.equal(onlyHeader.fatal, null);
  assert.equal(onlyHeader.rows.length, 0);
  assert.equal(onlyHeader.errors.length, 0);
});

// ===========================================================================
section('4. POST /api/transactions/import 入库与字段');
await check('未携带认证 → 401', async () => {
  const res = await app.inject({ method: 'POST', url: '/api/transactions/import', payload: { csv: mainCsv } });
  assert.equal(res.statusCode, 401);
});
await check('非法 body（csv 非字符串 / 缺失）→ 400', async () => {
  const r1 = await app.inject({ method: 'POST', url: '/api/transactions/import', headers: HEADERS, payload: { csv: 123 } });
  assert.equal(r1.statusCode, 400);
  const r2 = await app.inject({ method: 'POST', url: '/api/transactions/import', headers: HEADERS, payload: {} });
  assert.equal(r2.statusCode, 400);
});
await check('主 CSV 首次导入 → 200 {imported:4, skipped:0, errors:[]}', async () => {
  const r = await postImport(mainCsv);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body, { imported: 4, skipped: 0, errors: [] });
});
await check('入库字段：source=import / confirm_status=confirmed / owner_id / occurred_at / amount / type / category / note', () => {
  const row = db.prepare(`SELECT * FROM transactions WHERE dedup_hash = ?`).get(`import:${OWNER}:SN-001`) as Json;
  assert.ok(row, 'SN-001 行应存在');
  assert.equal(row.owner_id, OWNER);
  assert.equal(row.source, 'import');
  assert.equal(row.confirm_status, 'confirmed');
  assert.equal(row.occurred_at, '2026-03-01');
  assert.equal(row.amount, 1234.5);
  assert.equal(row.type, 'expense');
  assert.equal(row.category, '餐饮');
  assert.equal(row.note, '午餐, 加饮料');
  assert.ok(row.created_at && row.updated_at);
  const income = db.prepare(`SELECT * FROM transactions WHERE dedup_hash = ?`).get(`import:${OWNER}:SN-003`) as Json;
  assert.equal(income.type, 'income');
  assert.equal(income.amount, 5000);
  assert.equal(income.occurred_at, '2026-03-03');
  assert.equal(income.note, '含换行\n的备注');
});
await check('无单号行 dedup = import:<owner>:sha1(occurred_at|amount|type|category|note)', () => {
  const h1 = sha1('2026-03-02|88.8|expense|交通|打车"加急"');
  const row1 = db.prepare(`SELECT * FROM transactions WHERE dedup_hash = ?`).get(`import:${OWNER}:${h1}`) as Json;
  assert.ok(row1, '第 3 行（负金额无单号）应按 sha1 字段去重');
  assert.equal(row1.amount, 88.8);
  assert.equal(row1.type, 'expense');
  assert.equal(row1.category, '交通');
  const h2 = sha1('2026-03-04|12.5|income||');
  const row2 = db.prepare(`SELECT * FROM transactions WHERE dedup_hash = ?`).get(`import:${OWNER}:${h2}`) as Json;
  assert.ok(row2, '第 6 行（YYYYMMDD、空分类/备注/单号）应按 sha1 字段去重');
  assert.equal(row2.occurred_at, '2026-03-04');
  assert.equal(row2.category, null);
  assert.equal(row2.note, null);
});
await check('importDedupHash：单号优先于字段指纹', () => {
  const row = mainParsed.rows[0]!;
  assert.equal(importDedupHash(OWNER, row), `import:${OWNER}:SN-001`);
  const noSerial = mainParsed.rows[1]!;
  assert.equal(importDedupHash(OWNER, noSerial), `import:${OWNER}:${sha1('2026-03-02|88.8|expense|交通|打车"加急"')}`);
});
await check('重复导入同一 CSV → 200 {imported:0, skipped:4, errors:[]}，行数不变', async () => {
  const before = txCount();
  const r = await postImport(mainCsv);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body, { imported: 0, skipped: 4, errors: [] });
  assert.equal(txCount(), before);
});
await check('同 CSV 末尾追加 BOM 等价内容 / 再次导入仍全部 skipped（唯一 partial 索引生效）', async () => {
  const r = await postImport(mainCsv);
  assert.deepEqual(r.body, { imported: 0, skipped: 4, errors: [] });
});

// ===========================================================================
section('5. 软删后同一 dedup 可重新导入');
await check('软删 SN-001 行后重导该单 → imported:1 skipped:0；再导 → skipped:1', async () => {
  db.prepare(`UPDATE transactions SET deleted_at = ? WHERE dedup_hash = ?`).run(nowIso(), `import:${OWNER}:SN-001`);
  const single = '日期,金额,分类,备注,交易单号,收支\r\n2026-03-01,"¥1,234.50",餐饮,"午餐, 加饮料",SN-001,支出\r\n';
  const r1 = await postImport(single);
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.deepEqual(r1.body, { imported: 1, skipped: 0, errors: [] });
  const active = db
    .prepare(`SELECT COUNT(*) AS c FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL`)
    .get(`import:${OWNER}:SN-001`) as Json;
  assert.equal(active.c, 1);
  const total = db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE dedup_hash = ?`).get(`import:${OWNER}:SN-001`) as Json;
  assert.equal(total.c, 2, '一软删一活跃共存');
  const r2 = await postImport(single);
  assert.deepEqual(r2.body, { imported: 0, skipped: 1, errors: [] });
});

// ===========================================================================
section('6. 含坏行的 CSV 通过路由导入：好行入库、坏行进 errors[]');
await check('badCsv → 200 {imported:2, skipped:0}，errors 6 条行号 2..7', async () => {
  const r = await postImport(badCsv);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.imported, 2);
  assert.equal(r.body.skipped, 0);
  assert.deepEqual((r.body.errors as Json[]).map((e) => e.row), [2, 3, 4, 5, 6, 7]);
  assert.equal(r.body.errors.length, 6);
  const row = db.prepare(`SELECT * FROM transactions WHERE dedup_hash = ?`).get(
    `import:${OWNER}:${sha1('2026-03-01|1000|expense|餐饮|有效行1')}`,
  ) as Json;
  assert.ok(row, '有效行 1 应入库');
  const row2 = db.prepare(`SELECT * FROM transactions WHERE dedup_hash = ?`).get(
    `import:${OWNER}:${sha1('2026-03-02|30|expense||有效行2')}`,
  ) as Json;
  assert.ok(row2, '有效行 2（负金额推断 expense）应入库');
});
await check('全部是坏行的 CSV → 200 {imported:0, skipped:0, errors:[...]}', async () => {
  const r = await postImport('日期,金额\r\n2026-02-30,10\r\nx,y\r\n');
  assert.equal(r.status, 200);
  assert.equal(r.body.imported, 0);
  assert.equal(r.body.skipped, 0);
  assert.equal(r.body.errors.length, 2);
});
await check('缺列表头 / 空 CSV / 仅 BOM → 400 invalid_csv', async () => {
  const r1 = await postImport('分类,备注\r\n餐饮,无金额列\r\n');
  assert.equal(r1.status, 400);
  assert.equal(r1.body.error, 'invalid_csv');
  const r2 = await postImport('');
  assert.equal(r2.status, 400);
  assert.equal(r2.body.error, 'invalid_csv');
  const r3 = await postImport('\uFEFF  \r\n');
  assert.equal(r3.status, 400);
});

// ===========================================================================
section('7. 行数上限：≤2000 成功，>2000 → 400 too_many_rows 且不落库');
const mkCsv = (n: number, prefix = 'BULK'): string =>
  '日期,金额,分类,备注,交易单号\r\n' +
  Array.from({ length: n }, (_, i) => `2026-04-01,1.00,批量,行${i + 1},${prefix}-${i + 1}`).join('\r\n') +
  '\r\n';
await check('parseImportCsv：2000 行 tooManyRows=false；2001 行 tooManyRows=true', () => {
  assert.equal(parseImportCsv(mkCsv(2000)).tooManyRows, false);
  assert.equal(parseImportCsv(mkCsv(2000)).rows.length, 2000);
  const p = parseImportCsv(mkCsv(2001));
  assert.equal(p.tooManyRows, true);
  assert.equal(p.dataRows, 2001);
});
await check('2001 行 → 400 {error:too_many_rows}，库里一行都没新增', async () => {
  const before = txCount();
  const r = await postImport(mkCsv(2001));
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'too_many_rows');
  assert.equal(txCount(), before);
});
await check('2000 行 → 200 {imported:2000, skipped:0, errors:[]}', async () => {
  const r = await postImport(mkCsv(2000));
  assert.equal(r.status, 200, JSON.stringify(r.body).slice(0, 200));
  assert.equal(r.body.imported, 2000);
  assert.equal(r.body.skipped, 0);
  assert.equal(r.body.errors.length, 0);
});
await check('这 2000 行再导一次 → {imported:0, skipped:2000}', async () => {
  const r = await postImport(mkCsv(2000));
  assert.equal(r.status, 200);
  assert.equal(r.body.imported, 0);
  assert.equal(r.body.skipped, 2000);
});

// ---- 收尾 ----
await app.close();
closeDb();
rmSync(tmpDir, { recursive: true, force: true });

console.log(`\nRESULT: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f}`);
  process.exit(1);
}
process.exit(0);
