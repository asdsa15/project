/**
 * LifeOS 1.5.1 日历订阅（GET /api/export/ics）与网页看板（GET /dashboard）· 离线验收脚本
 *
 * 覆盖：
 *  1. 空库：/dashboard?token= 200 且四块都是「暂无」；/api/export/ics?token= 200 且 0 个 VEVENT；
 *     两个路由无 token / 坏 token → 401；只有这两个 GET 路径接受 ?token=（/api/export?token= 仍 401）
 *  2. ICS：VCALENDAR + 3 个 VEVENT（课程 / 考试 / 家庭纪念日）；
 *     课程 RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO;COUNT=2（单周，从 member_settings.term_start_date 推算）；
 *     考试为北京时间 Asia/Shanghai 单次日程；纪念日全天 + RRULE:FREQ=YEARLY；
 *     响应头 Content-Type / Content-Disposition / Cache-Control: no-store；
 *     可见性：exams 仅本人；courses（owner_write_family_read）与 family_events（shared）全家可读；
 *     课程没有 member_settings 时回退默认学期开始日；节次查不到作息的课程跳过；
 *     农历纪念日不用公历 YEARLY（只导出当天一次并在描述里说明）；
 *     文本转义 \\ , ; \n；长中文标题按 75 字节 UTF-8 安全折行（逐行严格解码 + 拼接还原原文）。
 *  3. 看板：标题 / 四块 / 数据口径 / 生成时间（北京时间）；
 *     待办只显示本人 + 共享（owner IS NULL）且未完成的前 10 条，不含他人私有 / 已完成；
 *     最新简报取本人或共享（owner IS NULL）的最新一期，不含他人私有；
 *     本月记账只统计本人、本月（北京时间）、已确认、未删除：收入/支出/结余（含 UTC 跨月边界、待确认、
 *     软删、上月、他人记账的排除断言）；购物清单全家共享未完成；
 *     用户文本 `<script>` 被转义（&lt;script&gt; 出现、原样不出现）；内联样式、无外链、viewport、CSP。
 *
 * 运行：用临时 tsconfig 编译到临时目录后 node 执行（见交付说明）；只使用临时目录里的 SQLite，
 * 不触碰真实 data/lifeos.db，全程不联网（globalThis.fetch 被替换为抛错）。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-export-ics-'));
process.env['DB_PATH'] = join(tmpDir, 'export-ics.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-export-ics-check-0123456789abcdef';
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
const { getDb, closeDb } = await import('../src/db/index.js');

type Json = Record<string, any>;

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const admin = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as Json;
assert.ok(admin?.id, '管理员账号应已创建');
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const ADMIN_ID = admin.id as string;
const MEMBER_B_ID = 'member-b';
const MEMBER_B_KEY = 'member-b-key-for-export-ics-check-0123456789abcdef';
const sha256 = (s: string): string => createHash('sha256').update(s, 'utf8').digest('hex');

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

function insert(table: string, row: Record<string, unknown>): void {
  const cols = Object.keys(row);
  const sql = `INSERT INTO ${table} (${cols.join(', ')}) VALUES (${cols.map(() => '?').join(', ')})`;
  db.prepare(sql).run(...cols.map((c) => row[c] as never));
}

const BASE_TS = '2026-12-01T00:00:00.000Z';
const tok = (path: string, token: string): string => `${path}${path.includes('?') ? '&' : '?'}token=${encodeURIComponent(token)}`;
async function get(path: string, headers: Record<string, string> = {}) {
  return app.inject({ method: 'GET', url: path, headers });
}

/** RFC 5545 反折行：CRLF + 单个空白 是续行标记，续行连同那个前导空格一起去掉。 */
function unfold(ics: string): string {
  return ics.replace(/\r\n[ \t]/g, '');
}
/** 取反折后的每个 VEVENT 块（块内仍是 CRLF 分隔的逻辑行）。 */
function eventBlocks(ics: string): string[] {
  return [...unfold(ics).matchAll(/BEGIN:VEVENT\r\n([\s\S]*?)\r\nEND:VEVENT/g)].map((m) => m[1] ?? '');
}
function blockWith(blocks: string[], needle: string): string {
  const b = blocks.find((x) => x.includes(needle));
  assert.ok(b, `找不到包含 ${needle} 的 VEVENT`);
  return b;
}

const utf8Fatal = new TextDecoder('utf-8', { fatal: true });
/** 整份 ICS 的物理行校验：CRLF 行尾、每行 ≤ 75 UTF-8 字节、逐行严格 UTF-8 可解码且无替换字符。 */
function assertFoldedIcsValid(ics: string): void {
  assert.ok(ics.endsWith('\r\n'), 'ICS 应以 CRLF 结束');
  assert.ok(!/[^\r]\n/.test(ics), '不允许裸 LF：行尾必须全部是 CRLF');
  assert.ok(ics.length > 0, 'ICS 不能为空');
  const rawLines = ics.slice(0, -2).split('\r\n');
  assert.ok(rawLines.length > 0, '至少应有一行');
  for (let i = 0; i < rawLines.length; i++) {
    const line = rawLines[i]!;
    assert.ok(!line.includes('\r'), `第 ${i + 1} 个物理行不应含 CR`);
    const bytes = Buffer.from(line, 'utf8');
    assert.ok(bytes.length <= 75, `第 ${i + 1} 个物理行 ${bytes.length} 字节 > 75：${line.slice(0, 30)}…`);
    const decoded = utf8Fatal.decode(bytes);
    assert.equal(decoded, line, `第 ${i + 1} 行严格 UTF-8 解码后应与原行一致`);
    assert.ok(!line.includes('\uFFFD'), `第 ${i + 1} 行含替换字符 U+FFFD（乱码）`);
  }
}
/** 取某个逻辑行（从以 prefix 开头的物理行开始，连同所有续行）的所有物理行。 */
function physicalLinesOf(ics: string, prefix: string): string[] {
  const raw = ics.slice(0, -2).split('\r\n');
  const idx = raw.findIndex((l) => l.startsWith(prefix));
  assert.ok(idx >= 0, `找不到以 ${prefix} 开头的物理行`);
  const group = [raw[idx]!];
  for (let i = idx + 1; i < raw.length && raw[i]!.startsWith(' '); i++) group.push(raw[i]!);
  return group;
}

// ===========================================================================
section('1. 空库：看板四块「暂无」、ICS 无事件、token 鉴权');
const EMPTY_DB_ICS = await get(tok('/api/export/ics', ADMIN_KEY));
let emptyIcs = '';
await check('空库 GET /api/export/ics?token=<admin> → 200、text/calendar、0 个 VEVENT', () => {
  assert.equal(EMPTY_DB_ICS.statusCode, 200, EMPTY_DB_ICS.body.slice(0, 200));
  assert.equal(EMPTY_DB_ICS.headers['content-type'], 'text/calendar; charset=utf-8');
  assert.equal(EMPTY_DB_ICS.headers['content-disposition'], 'inline; filename="lifeos.ics"');
  assert.equal(EMPTY_DB_ICS.headers['cache-control'], 'no-store');
  emptyIcs = EMPTY_DB_ICS.body;
  assert.ok(emptyIcs.startsWith('BEGIN:VCALENDAR\r\nVERSION:2.0\r\n'), '应以 VCALENDAR + VERSION:2.0 开头');
  assert.ok(emptyIcs.includes('PRODID:-//LifeOS//'), '应有 PRODID');
  assert.ok(emptyIcs.includes('BEGIN:VTIMEZONE\r\nTZID:Asia/Shanghai'), '应带 Asia/Shanghai 的 VTIMEZONE');
  assert.ok(emptyIcs.trimEnd().endsWith('END:VCALENDAR'), '应以 END:VCALENDAR 结束');
  assert.equal((emptyIcs.match(/BEGIN:VEVENT/g) ?? []).length, 0, '空库不应有 VEVENT');
  assert.equal((emptyIcs.match(/END:VEVENT/g) ?? []).length, 0);
});
await check('空库 ICS 的物理行全部 CRLF、≤75 字节、逐行严格 UTF-8', () => {
  assertFoldedIcsValid(emptyIcs);
});

const EMPTY_DB_DASH = await get(tok('/dashboard', ADMIN_KEY));
let emptyHtml = '';
await check('空库 GET /dashboard?token=<admin> → 200、text/html、标题、四块 + 4 处「暂无」', () => {
  assert.equal(EMPTY_DB_DASH.statusCode, 200, EMPTY_DB_DASH.body.slice(0, 200));
  assert.equal(EMPTY_DB_DASH.headers['content-type'], 'text/html; charset=utf-8');
  assert.equal(EMPTY_DB_DASH.headers['cache-control'], 'no-store');
  emptyHtml = EMPTY_DB_DASH.body;
  assert.ok(emptyHtml.includes('<h1>LifeOS 看板</h1>'), '缺少看板标题');
  assert.ok(emptyHtml.startsWith('<!doctype html>'), '应为完整 HTML 文档');
  for (const t of ['今日待办', '最新简报', '本月记账汇总', '购物清单']) assert.ok(emptyHtml.includes(t), `缺少区块 ${t}`);
  assert.equal((emptyHtml.match(/暂无/g) ?? []).length, 4, '空库时四块应各显示一处「暂无」');
  assert.ok(emptyHtml.includes('数据口径') && emptyHtml.includes('生成时间：') && emptyHtml.includes('北京时间'), '缺少底部口径/生成时间');
});
await check('看板 HTML：viewport、内联 <style>、无外链、无脚本、CSP 兜底', () => {
  assert.ok(emptyHtml.includes('<meta name="viewport" content="width=device-width, initial-scale=1">'), '缺少 viewport');
  assert.ok(emptyHtml.includes('<style>') && emptyHtml.includes('</style>'), '应有内联样式');
  assert.ok(!/<link\b/i.test(emptyHtml), '不允许 <link> 外链');
  assert.ok(!/\bsrc\s*=/i.test(emptyHtml), '不允许 src= 外链资源');
  assert.ok(!/https?:\/\//i.test(emptyHtml), '不允许任何 http(s) 外链');
  assert.ok(!/<script\b/i.test(emptyHtml), '看板不应有脚本');
  assert.ok((emptyHtml.match(/<main>/g) ?? []).length === 1, '应有唯一 main');
  const csp = String(EMPTY_DB_DASH.headers['content-security-policy'] ?? '');
  assert.ok(csp.includes("default-src 'none'"), `CSP 应默认拒绝一切外部资源：${csp}`);
  assert.ok(csp.includes("style-src 'unsafe-inline'"), 'CSP 应只放行内联样式');
  assert.equal(EMPTY_DB_DASH.headers['x-content-type-options'], 'nosniff');
});

await check('无 token：/api/export/ics 与 /dashboard 均 401', async () => {
  const a = await get('/api/export/ics');
  const b = await get('/dashboard');
  assert.equal(a.statusCode, 401, `ics 无 token 应 401：${a.statusCode} ${a.body.slice(0, 120)}`);
  assert.equal(b.statusCode, 401, `dashboard 无 token 应 401：${b.statusCode} ${b.body.slice(0, 120)}`);
});
await check('坏 token：/api/export/ics?token=bad 与 /dashboard?token=bad 均 401（且不泄漏日历/看板内容）', async () => {
  const a = await get(tok('/api/export/ics', 'wrong-token-xxxx'));
  const b = await get(tok('/dashboard', 'wrong-token-xxxx'));
  assert.equal(a.statusCode, 401);
  assert.equal(b.statusCode, 401);
  assert.ok(!a.body.includes('BEGIN:VCALENDAR'), '401 响应不应带 ICS 内容');
  assert.ok(!b.body.includes('LifeOS 看板'), '401 响应不应带看板内容');
  const c = await get('/api/export/ics?token=');
  assert.equal(c.statusCode, 401, '空 token 应 401');
});
await check('?token= 只对这两个 GET 路径生效：/api/export?token=<admin> 仍 401', async () => {
  const r = await get(tok('/api/export', ADMIN_KEY));
  assert.equal(r.statusCode, 401, `/api/export 不应接受 query token：${r.statusCode}`);
});

// ===========================================================================
section('2. ICS：课程 / 考试 / 家庭纪念日 + 可见性 + 转义');
insert('members', {
  id: MEMBER_B_ID,
  name: '成员B',
  api_key_hash: sha256(MEMBER_B_KEY),
  role: 'member',
  joined_at: BASE_TS,
  is_active: 1,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
// 管理员（A）的学期开始日：2026-02-23（周一），与客户端默认值 2026-09-07 不同，用来验证确实读了 member_settings
insert('member_settings', { owner_id: ADMIN_ID, term_start_date: '2026-02-23', created_at: BASE_TS, updated_at: BASE_TS });

// 课程 c-1：周一第 1-2 节，第 1-4 周单周（第 1、3 周 → 2026-02-23、2026-03-09）
insert('courses', {
  id: 'c-1',
  owner_id: ADMIN_ID,
  name: '高等数学（上）',
  teacher: '李老师',
  location: '教三楼 201',
  weekday: 1,
  start_period: 1,
  end_period: 2,
  start_week: 1,
  end_week: 4,
  parity: 'odd',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
// 考试 exam-1（A 的私有）：日期 + 含 \ , ; 换行的备注
const EXAM_NOTES = '复习, 第一章; 做错题\n第二行 \\ 结束';
insert('exams', {
  id: 'exam-1',
  owner_id: ADMIN_ID,
  name: '概率论',
  exam_date: '2026-12-28',
  notes: EXAM_NOTES,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
// B 的私有考试：A 的日历里不应出现
insert('exams', {
  id: 'exam-b',
  owner_id: MEMBER_B_ID,
  name: '线性代数小测',
  exam_date: '2026-12-30',
  notes: null,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
// 家庭事件（shared）：结婚纪念日，每年重复，全天
insert('family_events', {
  id: 'event-1',
  owner_id: ADMIN_ID,
  title: '结婚纪念日',
  event_date: '2026-10-01',
  lunar_flag: 0,
  repeat_yearly: 1,
  category: '纪念日',
  notes: '每年一起拍一张合照',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});

const ICS_A = await get(tok('/api/export/ics', ADMIN_KEY));
let ics = '';
await check('A 的 ICS：200、Content-Type / Content-Disposition / Cache-Control: no-store', () => {
  assert.equal(ICS_A.statusCode, 200, ICS_A.body.slice(0, 200));
  assert.equal(ICS_A.headers['content-type'], 'text/calendar; charset=utf-8');
  assert.equal(ICS_A.headers['content-disposition'], 'inline; filename="lifeos.ics"');
  assert.equal(ICS_A.headers['cache-control'], 'no-store');
  ics = ICS_A.body;
  assert.ok(ics.startsWith('BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//LifeOS//Calendar Export 1.5.1//ZH\r\n'), 'VCALENDAR 头不符');
});
await check('A 的 ICS：恰好 3 个 VEVENT（本人课程 + 本人考试 + 家庭纪念日），不含 B 的私有考试', () => {
  assert.equal((ics.match(/BEGIN:VEVENT/g) ?? []).length, 3, '应有 3 个 VEVENT');
  assert.equal((ics.match(/END:VEVENT/g) ?? []).length, 3);
  assert.ok(ics.includes('SUMMARY:高等数学（上）'));
  assert.ok(ics.includes('SUMMARY:考试：概率论'));
  assert.ok(ics.includes('SUMMARY:结婚纪念日'));
  assert.ok(!ics.includes('线性代数小测'), '不应导出 B 的私有考试');
  assert.ok(!ics.includes('exam-exam-b@lifeos'), '不应出现 B 私考试的 UID');
});
await check('课程：每周重复 RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO;COUNT=2，DTSTART 由 term_start_date 推得 2026-02-23 08:00（TZID=Asia/Shanghai）', () => {
  const blocks = eventBlocks(ics);
  const b = blockWith(blocks, 'UID:course-c-1@lifeos');
  assert.ok(b.includes('DTSTART;TZID=Asia/Shanghai:20260223T080000'), `课程 DTSTART 不符：${b}`);
  assert.ok(b.includes('DTEND;TZID=Asia/Shanghai:20260223T094000'), '课程 DTEND 应为第 2 节 09:40');
  assert.ok(b.includes('RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO;COUNT=2'), `课程 RRULE 不符：${b}`);
  assert.ok(b.includes('SUMMARY:高等数学（上）'));
  assert.ok(b.includes('LOCATION:教三楼 201'));
  assert.ok(b.includes('教师：李老师'), '描述应含教师');
  assert.ok(b.includes('CATEGORIES:课程'));
  assert.ok(b.includes('DTSTAMP:') && /DTSTAMP:\d{8}T\d{6}Z/.test(b), '缺少 UTC 的 DTSTAMP');
  assert.ok(ics.includes('BEGIN:VTIMEZONE\r\nTZID:Asia/Shanghai\r\n'), '缺少 Asia/Shanghai VTIMEZONE');
  assert.ok(ics.includes('TZOFFSETTO:+0800'));
});
await check('考试：单次日程（无 RRULE）、全天 2026-12-28（DTEND 为次日排他）；备注按 \\ , ; \\n 转义', () => {
  const b = blockWith(eventBlocks(ics), 'UID:exam-exam-1@lifeos');
  assert.ok(b.includes('DTSTART;VALUE=DATE:20261228'), `考试 DTSTART 不符：${b}`);
  assert.ok(b.includes('DTEND;VALUE=DATE:20261229'), '全天事件 DTEND 应为次日');
  assert.ok(!b.includes('RRULE'), '考试不应有 RRULE');
  assert.ok(b.includes('SUMMARY:考试：概率论'));
  assert.ok(b.includes('DESCRIPTION:复习\\, 第一章\\; 做错题\\n第二行 \\\\ 结束'), `考试备注转义不符：${b}`);
});
await check('家庭纪念日：全天 + RRULE:FREQ=YEARLY，DTEND 次日', () => {
  const b = blockWith(eventBlocks(ics), 'UID:event-event-1@lifeos');
  assert.ok(/DTSTART;VALUE=DATE:\d{8}/.test(b), '纪念日应为 VALUE=DATE 全天');
  assert.ok(b.includes('DTSTART;VALUE=DATE:20261001'));
  assert.ok(b.includes('DTEND;VALUE=DATE:20261002'));
  assert.ok(b.includes('RRULE:FREQ=YEARLY'), `纪念日应有 FREQ=YEARLY：${b}`);
  assert.ok(b.includes('SUMMARY:结婚纪念日'));
  assert.ok(b.includes('DESCRIPTION:分类：纪念日\\n每年一起拍一张合照\\n每年重复'), `纪念日描述不符：${b}`);
});
await check('整份 ICS 折行合法：每物理行 ≤75 字节、严格 UTF-8、CRLF', () => {
  assertFoldedIcsValid(ics);
});

const ICS_B = await get(tok('/api/export/ics', MEMBER_B_KEY));
await check('B 的 ICS：共享课程/家庭事件可见，只含 B 自己的考试（不含 A 的私有考试）', () => {
  assert.equal(ICS_B.statusCode, 200, ICS_B.body.slice(0, 200));
  const b = ICS_B.body;
  assert.equal((b.match(/BEGIN:VEVENT/g) ?? []).length, 3);
  assert.ok(b.includes('SUMMARY:高等数学（上）'), 'courses 为全家可读，B 应看到 A 的课程');
  assert.ok(b.includes('SUMMARY:结婚纪念日'), 'family_events 为共享，B 应看到纪念日');
  assert.ok(b.includes('SUMMARY:考试：线性代数小测'), 'B 应看到自己的考试');
  assert.ok(!b.includes('概率论'), 'B 不应看到 A 的私有考试');
  assert.ok(!b.includes('exam-exam-1@lifeos'));
});
await check('X-API-Key 请求头同样可访问（路由不依赖 query token）', async () => {
  const a = await get('/api/export/ics', { 'x-api-key': ADMIN_KEY });
  const b = await get('/dashboard', { 'x-api-key': ADMIN_KEY });
  assert.equal(a.statusCode, 200);
  assert.equal(b.statusCode, 200);
  assert.ok(a.body.includes('BEGIN:VCALENDAR'));
  assert.ok(b.body.includes('<h1>LifeOS 看板</h1>'));
});

// ===========================================================================
section('3. 看板：四块数据 + 可见性 + 口径 + XSS 转义');
const bjNow = new Date(Date.now() + 8 * 60 * 60 * 1000);
const Y = bjNow.getUTCFullYear();
const MO = bjNow.getUTCMonth() + 1;
const pad2 = (n: number): string => (n < 10 ? `0${n}` : String(n));
const MONTH_KEY = `${Y}-${pad2(MO)}`;
const PREV_FIRST = new Date(Date.UTC(Y, MO - 2, 1));
const PREV_KEY = PREV_FIRST.toISOString().slice(0, 7);
const PREV_LAST_DAY = new Date(Date.UTC(Y, MO - 1, 0)).getUTCDate();
const PREV_LAST = `${PREV_KEY}-${pad2(PREV_LAST_DAY)}`;

const XSS_TODO = '续费 <script>alert("x")</script> & 备份';
insert('todos', {
  id: 'todo-1',
  owner_id: ADMIN_ID,
  title: '完成体检预约',
  due_date: '2026-12-22',
  is_completed: 0,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('todos', {
  id: 'todo-xss',
  owner_id: ADMIN_ID,
  title: XSS_TODO,
  due_date: '2026-12-21',
  is_completed: 0,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('todos', {
  id: 'todo-shared',
  owner_id: null,
  title: '全家大扫除',
  due_date: '2026-12-23',
  is_completed: 0,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('todos', {
  id: 'todo-b',
  owner_id: MEMBER_B_ID,
  title: 'B的私密待办',
  due_date: '2026-12-21',
  is_completed: 0,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('todos', {
  id: 'todo-done',
  owner_id: ADMIN_ID,
  title: '已完成的不显示',
  due_date: '2026-12-21',
  is_completed: 1,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('todos', {
  id: 'todo-deleted',
  owner_id: ADMIN_ID,
  title: '已删除待办不显示',
  due_date: '2026-12-21',
  is_completed: 0,
  deleted_at: '2026-12-02T00:00:00.000Z',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});

// 简报：A 最新 12-20（杭州，ok）；A 旧 12-19；共享（owner NULL）12-18（partial，无 weather_tip）；
// B 自己的旧简报 12-17（秘密城市）→ B 可见的最新应为共享那期 12-18。
insert('daily_briefings', {
  id: 'brief-a-new',
  owner_id: ADMIN_ID,
  brief_date: '2026-12-20',
  city: '杭州',
  province: '浙江',
  district: '西湖区',
  weather_tip: '今天多云，记得带伞',
  status: 'ok',
  created_at: BASE_TS,
  updated_at: '2026-12-20T02:00:00.000Z',
});
insert('daily_briefings', {
  id: 'brief-a-old',
  owner_id: ADMIN_ID,
  brief_date: '2026-12-19',
  city: '旧城',
  province: null,
  district: null,
  weather_tip: '旧简报不应出现',
  status: 'ok',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('daily_briefings', {
  id: 'brief-shared',
  owner_id: null,
  brief_date: '2026-12-18',
  city: '共享城市',
  province: '江苏',
  district: null,
  weather_tip: null,
  status: 'partial',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('daily_briefings', {
  id: 'brief-b',
  owner_id: MEMBER_B_ID,
  brief_date: '2026-12-17',
  city: '秘密城市',
  province: null,
  district: null,
  weather_tip: 'B 的旧简报',
  status: 'ok',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});

// 记账（A 本人，本月）：收入 8000（UTC 时间）+ 100（纯日期）；支出 123.45 + 76.55 + 0.01（上月最后一天 16:30Z = 本月 1 日 00:30 北京）
// 排除：待确认 999、软删 888、上月 500、上月最后一天 23:30 北京（15:30Z）的 77.77、B 的待确认 9999
insert('transactions', {
  id: 'tx-1',
  owner_id: ADMIN_ID,
  amount: 8000,
  type: 'income',
  category: '工资',
  occurred_at: `${MONTH_KEY}-05T01:00:00.000Z`,
  confirm_status: 'confirmed',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-2',
  owner_id: ADMIN_ID,
  amount: 100,
  type: 'income',
  category: '其他',
  occurred_at: `${MONTH_KEY}-20`,
  confirm_status: 'confirmed',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-3',
  owner_id: ADMIN_ID,
  amount: 123.45,
  type: 'expense',
  category: '餐饮',
  occurred_at: `${MONTH_KEY}-06T12:00:00.000Z`,
  confirm_status: 'confirmed',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-4',
  owner_id: ADMIN_ID,
  amount: 76.55,
  type: 'expense',
  category: '交通',
  occurred_at: `${MONTH_KEY}-08 20:00:00`, // 无时区 → 北京时间墙上时间
  confirm_status: 'confirmed',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-5',
  owner_id: ADMIN_ID,
  amount: 0.01,
  type: 'expense',
  category: '其他',
  occurred_at: `${PREV_LAST}T16:30:00.000Z`, // 北京时间本月 1 日 00:30 → 属于本月
  confirm_status: 'confirmed',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-pending',
  owner_id: ADMIN_ID,
  amount: 999,
  type: 'expense',
  category: '待确认',
  occurred_at: `${MONTH_KEY}-09T04:00:00.000Z`,
  confirm_status: 'pending',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-deleted',
  owner_id: ADMIN_ID,
  amount: 888,
  type: 'expense',
  category: '已删',
  occurred_at: `${MONTH_KEY}-09T04:00:00.000Z`,
  confirm_status: 'confirmed',
  deleted_at: '2026-12-10T00:00:00.000Z',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-prev',
  owner_id: ADMIN_ID,
  amount: 500,
  type: 'expense',
  category: '上月',
  occurred_at: `${PREV_KEY}-20T04:00:00.000Z`,
  confirm_status: 'confirmed',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-boundary-prev',
  owner_id: ADMIN_ID,
  amount: 77.77,
  type: 'expense',
  category: '上月',
  occurred_at: `${PREV_LAST}T15:30:00.000Z`, // 北京时间上月最后一天 23:30 → 不属于本月
  confirm_status: 'confirmed',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
insert('transactions', {
  id: 'tx-b',
  owner_id: MEMBER_B_ID,
  amount: 9999,
  type: 'expense',
  category: 'B',
  occurred_at: `${MONTH_KEY}-09T04:00:00.000Z`,
  confirm_status: 'pending',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});

insert('shopping_items', {
  id: 'shop-1',
  owner_id: ADMIN_ID,
  title: '牛奶',
  qty: '2 盒',
  is_done: 0,
  created_at: '2026-12-18T00:00:00.000Z',
  updated_at: BASE_TS,
});
insert('shopping_items', {
  id: 'shop-done',
  owner_id: ADMIN_ID,
  title: '已买鸡蛋',
  qty: '10 个',
  is_done: 1,
  created_at: '2026-12-19T00:00:00.000Z',
  updated_at: BASE_TS,
});
insert('shopping_items', {
  id: 'shop-b',
  owner_id: MEMBER_B_ID,
  title: '面包',
  qty: '1 袋',
  is_done: 0,
  created_at: '2026-12-20T00:00:00.000Z',
  updated_at: BASE_TS,
});

const DASH_A = await get(tok('/dashboard', ADMIN_KEY));
let htmlA = '';
await check('A 的看板：200、text/html、标题/四块/底部口径与北京时间生成时间', () => {
  assert.equal(DASH_A.statusCode, 200);
  htmlA = DASH_A.body;
  assert.ok(htmlA.includes('<h1>LifeOS 看板</h1>'));
  for (const t of ['今日待办', '最新简报', '本月记账汇总', '购物清单']) assert.ok(htmlA.includes(t));
  assert.ok(htmlA.includes('数据口径'));
  assert.ok(/生成时间：\d{4}-\d{2}-\d{2} \d{2}:\d{2}（北京时间）/.test(htmlA), '底部应有北京时间生成时间');
  assert.ok(htmlA.includes('管理员'), '页头应显示当前成员名');
});
await check('今日待办：本人 + 共享未完成可见；B 私有 / 已完成 / 已删除不显示', () => {
  assert.ok(htmlA.includes('完成体检预约'), '应显示本人待办');
  assert.ok(htmlA.includes('全家大扫除'), '应显示 owner IS NULL 的共享待办（hybrid）');
  assert.ok(htmlA.includes('截止 2026-12-22'), '应显示截止日期');
  assert.ok(!htmlA.includes('B的私密待办'), '不应显示他人私有待办');
  assert.ok(!htmlA.includes('已完成的不显示'), '不应显示已完成待办');
  assert.ok(!htmlA.includes('已删除待办不显示'), '不应显示已软删待办');
});
await check('XSS：待办标题里的 <script> 被转义（&lt;script&gt; 出现、原样 <script 不出现，并转义 & 与引号）', () => {
  assert.ok(htmlA.includes('&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;'), '应出现转义后的 script 文本');
  assert.ok(htmlA.includes('&amp; 备份'), '& 应转义为 &amp;');
  assert.ok(htmlA.includes('续费 &lt;script&gt;'), '待办标题应被转义输出');
  assert.ok(!htmlA.includes('<script'), '原样 <script 不应出现');
  assert.ok(!/<script\b/i.test(htmlA), '不得出现任何 script 标签');
});
await check('最新简报：取 A 本人最新一期（2026-12-20 · 杭州 · 天气 tip），不显示旧简报 / 共享旧简报 / B 私有', () => {
  assert.ok(htmlA.includes('今天多云，记得带伞'), '应显示 weather_tip');
  assert.ok(htmlA.includes('2026-12-20'), '应显示 brief_date');
  assert.ok(htmlA.includes('杭州'), '应显示城市');
  assert.ok(htmlA.includes('浙江'), '应显示省级地区');
  assert.ok(htmlA.includes('已生成'), '应显示状态文本');
  assert.ok(!htmlA.includes('旧简报不应出现'), '不应显示更旧的一期');
  assert.ok(!htmlA.includes('共享城市'), 'A 有更新的本人简报时不应显示 12-18 的共享简报');
  assert.ok(!htmlA.includes('秘密城市'), '不应显示 B 的私有简报');
});
await check('本月记账（仅本人、已确认、北京时间本月）：收入 ¥8,100.00 / 支出 ¥200.01 / 结余 ¥7,899.99', () => {
  assert.ok(htmlA.includes('¥8,100.00'), '本月收入合计应为 ¥8,100.00');
  assert.ok(htmlA.includes('¥200.01'), '本月支出合计应为 ¥200.01（含北京月初 00:30 的那笔 0.01）');
  assert.ok(htmlA.includes('¥7,899.99'), '结余应为 ¥7,899.99');
  assert.ok(htmlA.includes('收入合计') && htmlA.includes('支出合计') && htmlA.includes('结余'));
  assert.ok(htmlA.includes('仅本人'), '页面应有「仅本人」口径说明');
});
await check('本月记账排除项：待确认 999 / 软删 888 / 上月 500 / 上月最后一天 23:30 北京 77.77 / B 的 9999 均不出现', () => {
  for (const s of ['¥999.00', '¥888.00', '¥500.00', '¥77.77', '¥9,999.00']) {
    assert.ok(!htmlA.includes(s), `不应出现的金额：${s}`);
  }
});
await check('购物清单：全家共享未完成 → 显示「牛奶」「面包」，不显示已买「鸡蛋」', () => {
  assert.ok(htmlA.includes('牛奶') && htmlA.includes('2 盒'), '应显示牛奶及数量');
  assert.ok(htmlA.includes('面包') && htmlA.includes('1 袋'), '应显示 B 添加的共享购物项');
  assert.ok(!htmlA.includes('已买鸡蛋'), '不应显示已完成购物项');
});

const DASH_B = await get(tok('/dashboard', MEMBER_B_KEY));
await check('B 的看板：待办只看本人+共享；简报取共享 12-18（partial → 「部分生成」）；记账为空显示「暂无」', () => {
  assert.equal(DASH_B.statusCode, 200);
  const h = DASH_B.body;
  assert.ok(h.includes('成员B'));
  assert.ok(h.includes('全家大扫除'), 'B 应看到共享待办');
  assert.ok(!h.includes('完成体检预约'), 'B 不应看到 A 的私有待办');
  assert.ok(!h.includes('续费 &lt;script&gt;'), 'B 不应看到 A 的私有待办');
  assert.ok(h.includes('共享城市'), 'B 应看到 owner IS NULL 的共享简报');
  assert.ok(h.includes('2026-12-18'));
  assert.ok(h.includes('部分生成'), '无 weather_tip 时应显示状态文本');
  assert.ok(!h.includes('秘密城市'), '共享简报更新，不应显示 B 自己 12-17 的旧简报');
  assert.ok(!h.includes('杭州'), 'B 不应看到 A 的私有简报');
  assert.ok(h.includes('暂无'), 'B 本月没有已确认记账 → 应为「暂无」');
  assert.ok(!h.includes('¥9,999.00'), 'B 的待确认记账不应统计');
  assert.ok(h.includes('牛奶') && h.includes('面包') && !h.includes('已买鸡蛋'));
});

// ===========================================================================
section('4. ICS：长中文标题 75 字节折行、农历纪念日、B 的课程回退默认学期、非法节次跳过');
const LONG_TITLE =
  '全家一起去西湖边看日出并拍摄一年一度的全家福纪念照片，带上相机、三脚架；还有热乎乎的豆浆和刚出炉的烧饼，' +
  '再沿着苏堤慢慢走回北山街，一路上把这一年里每个人的笑容都认认真真地记下来，回家以后做成一本厚厚的相册送给爷爷奶奶当新年礼物';
assert.ok(Buffer.byteLength(`SUMMARY:${LONG_TITLE}`, 'utf8') > 300, '测试标题应足够长，确保会折成多行');
const LONG_RAW_DESC = '出门前检查：雨伞, 外套; 相机 \\ 充电器\n备用电池';
insert('family_events', {
  id: 'ev-long',
  owner_id: ADMIN_ID,
  title: LONG_TITLE,
  event_date: '2026-11-08',
  lunar_flag: 0,
  repeat_yearly: 0,
  category: '纪念日',
  notes: LONG_RAW_DESC,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
// 农历纪念日：repeat_yearly=1 + lunar_flag=1 → 不写公历 YEARLY，只导当天一次并提示
insert('family_events', {
  id: 'event-lunar',
  owner_id: ADMIN_ID,
  title: '奶奶农历生日',
  event_date: '2026-03-01',
  lunar_flag: 1,
  repeat_yearly: 1,
  category: '生日',
  notes: null,
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
// B 的课程（owner_write_family_read → A 也能看到）；B 没有 member_settings → 回退默认学期 2026-09-07（周一）
insert('courses', {
  id: 'c-b',
  owner_id: MEMBER_B_ID,
  name: '大学英语',
  teacher: null,
  location: '外语楼 105',
  weekday: 2,
  start_period: 9,
  end_period: 10,
  start_week: 1,
  end_week: 2,
  parity: 'all',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});
// 节次 13-14 查不到默认作息 → 按约定跳过，不臆造时间
insert('courses', {
  id: 'c-bad',
  owner_id: ADMIN_ID,
  name: '节次非法的课（应跳过）',
  teacher: null,
  location: null,
  weekday: 3,
  start_period: 13,
  end_period: 14,
  start_week: 1,
  end_week: 2,
  parity: 'all',
  created_at: BASE_TS,
  updated_at: BASE_TS,
});

const ICS_A2 = await get(tok('/api/export/ics', ADMIN_KEY));
let ics2 = '';
await check('新增后 A 的 ICS：6 个 VEVENT（3 基线 + 长标题事件 + 农历生日 + B 的共享课程），节次 13 的课程被跳过', () => {
  assert.equal(ICS_A2.statusCode, 200);
  ics2 = ICS_A2.body;
  assert.equal((ics2.match(/BEGIN:VEVENT/g) ?? []).length, 6, '应为 6 个 VEVENT');
  assert.ok(!ics2.includes('节次非法的课'), '节次查不到作息的课程应跳过');
  assert.ok(!ics2.includes('course-c-bad@lifeos'), '不应出现被跳过课程的 UID');
  assert.ok(ics2.includes('SUMMARY:大学英语'), 'A 应看到 B 的课程（courses 全家可读）');
  assert.ok(ics2.includes('SUMMARY:奶奶农历生日'));
});
await check('B 的课程：缺少 member_settings 时回退默认学期 2026-09-07 → 第 1 周周二 2026-09-08 19:00–20:40，RRULE 每周 COUNT=2', () => {
  const b = blockWith(eventBlocks(ics2), 'UID:course-c-b@lifeos');
  assert.ok(b.includes('DTSTART;TZID=Asia/Shanghai:20260908T190000'), `DTSTART 不符：${b}`);
  assert.ok(b.includes('DTEND;TZID=Asia/Shanghai:20260908T204000'), `DTEND 不符：${b}`);
  assert.ok(b.includes('RRULE:FREQ=WEEKLY;INTERVAL=1;BYDAY=TU;COUNT=2'), `RRULE 不符：${b}`);
  assert.ok(b.includes('LOCATION:外语楼 105'));
  assert.ok(!b.includes('教师：'), 'teacher 为空时不应输出教师行');
});
await check('农历纪念日：回退为单次全天事件（不写 FREQ=YEARLY），描述说明农历原因', () => {
  const b = blockWith(eventBlocks(ics2), 'UID:event-event-lunar@lifeos');
  assert.ok(b.includes('DTSTART;VALUE=DATE:20260301'));
  assert.ok(b.includes('DTEND;VALUE=DATE:20260302'));
  assert.ok(!b.includes('RRULE'), '农历纪念日不应使用公历 YEARLY 规则');
  assert.ok(b.includes('农历'), '描述应提示农历纪念日需手动按农历重复');
});
await check('整份 ICS 全部物理行 ≤75 字节、CRLF、逐行严格 UTF-8（含超长中文标题）', () => {
  assertFoldedIcsValid(ics2);
  assert.ok(ics2.includes('\r\n '), '长标题折行后应出现以空格开头的续行');
});
await check('长中文标题：折行的每个物理行严格解码后去掉续行前导空格并拼接 == 原文 SUMMARY 逻辑行', () => {
  const group = physicalLinesOf(ics2, 'SUMMARY:全家一起去西湖边看日出');
  assert.ok(group.length >= 5, `长标题应折成多行，实际 ${group.length} 行`);
  for (const line of group) {
    assert.ok(Buffer.byteLength(line, 'utf8') <= 75, `折行后单行超过 75 字节：${Buffer.byteLength(line, 'utf8')}`);
    // 严格 UTF-8 解码（fatal）：若折行把多字节字符 / 代理对切断，这里会直接抛错
    assert.equal(utf8Fatal.decode(Buffer.from(line, 'utf8')), line, '单个物理行严格 UTF-8 解码失败（出现乱码）');
    assert.ok(!line.includes('\uFFFD'), '物理行不应含替换字符');
  }
  const rebuilt = group.map((l, i) => (i === 0 ? l : l.slice(1))).join('');
  assert.equal(rebuilt, `SUMMARY:${LONG_TITLE}`, '折行拼接后应完整还原原始标题');
  assert.ok(unfold(ics2).includes(`SUMMARY:${LONG_TITLE}`), '反折行后应出现完整 SUMMARY 逻辑行');
});
await check('长标题事件的备注转义 + 反折行还原：\\ , ; \\n 与逗号/分号/换行', () => {
  const blocks = eventBlocks(ics2);
  const b = blockWith(blocks, 'UID:event-ev-long@lifeos');
  const expectedDesc = '分类：纪念日\\n出门前检查：雨伞\\, 外套\\; 相机 \\\\ 充电器\\n备用电池';
  assert.ok(b.includes(`DESCRIPTION:${expectedDesc}`), `备注转义/还原不符：${b}`);
  assert.ok(b.includes('DTSTART;VALUE=DATE:20261108') && b.includes('DTEND;VALUE=DATE:20261109'));
  assert.ok(!b.includes('RRULE'), '非周年家庭事件应为单次日程');
});
await check('B 的 ICS：6 个 VEVENT（3 基线 + 长标题/农历事件 + B 的课程），仍不含 A 的私有考试', async () => {
  const r = await get(tok('/api/export/ics', MEMBER_B_KEY));
  assert.equal(r.statusCode, 200);
  assert.equal((r.body.match(/BEGIN:VEVENT/g) ?? []).length, 6);
  assert.ok(r.body.includes('SUMMARY:大学英语'));
  assert.ok(r.body.includes('SUMMARY:结婚纪念日'));
  assert.ok(!r.body.includes('概率论'));
  assertFoldedIcsValid(r.body);
});

// ===========================================================================
section('5. 看板：今日待办取未完成的前 10 条（按截止日期由近到远）');
for (let i = 1; i <= 12; i++) {
  insert('todos', {
    id: `todo-limit-${pad2(i)}`,
    owner_id: ADMIN_ID,
    title: `限额测试待办-${pad2(i)}`,
    due_date: `2027-01-${pad2(i)}`,
    is_completed: 0,
    created_at: BASE_TS,
    updated_at: BASE_TS,
  });
}
const DASH_LIMIT = await get(tok('/dashboard', ADMIN_KEY));
await check('插入 12 条更晚到期的未完成待办后：只显示前 10 条（原有 3 条 + 01..07），08..12 被截断', () => {
  assert.equal(DASH_LIMIT.statusCode, 200);
  const h = DASH_LIMIT.body;
  const shown = h.match(/限额测试待办-\d{2}/g) ?? [];
  assert.equal(shown.length, 7, `原有 3 条 + 应恰好出现 7 条限额测试待办，实际 ${shown.length}`);
  for (let i = 1; i <= 7; i++) assert.ok(h.includes(`限额测试待办-${pad2(i)}`), `应显示第 ${i} 条`);
  for (let i = 8; i <= 12; i++) assert.ok(!h.includes(`限额测试待办-${pad2(i)}`), `第 ${i} 条不应出现（超出前 10）`);
  const itemCount = (h.match(/<li><span class="item-title">/g) ?? []).length;
  // 待办卡片 10 条 + 购物清单 2 条（牛奶、面包）= 12 个列表项
  assert.equal(itemCount, 12, `列表项总数应为 10（待办上限）+ 2（购物）= 12，实际 ${itemCount}`);
  // 原有的 3 条更早到期的待办仍然保留（它们才是真正的前 3 条）
  assert.ok(h.includes('完成体检预约') && h.includes('全家大扫除'));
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
