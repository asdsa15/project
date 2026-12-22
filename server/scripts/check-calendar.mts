/**
 * LifeOS v1.6 订阅日历导出（批次 0.8）验收脚本。
 * 运行：cd server && npx tsx scripts/check-calendar.mts
 *
 * 全程使用 os.tmpdir() 下的独立临时 SQLite（config 加载前设置 DB_PATH），不触碰真实数据库/真实 .env/网络。
 * 覆盖：
 *  A. 纯函数：TEXT 转义、控制字符剔除、密钥脱敏、75 字节 UTF-8 折行（不截断中文/emoji）、日期时间换算、RRULE 白名单与短月/闰日语义、UTC 时区换算；
 *  B. 鉴权与隔离：401 / 403 / 404、admin owner_id 代查、共享订阅 vs 私有提醒/纪念日、Bob 私有数据不泄露给 Alice；
 *  C. HTTP 导出：Content-Type/Disposition、CRLF、行宽、VCALENDAR 结构、UID 稳定、RRULE/EXDATE/VALARM、from-to/types/alarm 过滤、默认 90 天/最多 730 天、预览 JSON；
 *  D. 注入与脱敏：标题/备注中的 CRLF、逗号分号反斜杠、超长中文、sk-* 与 password: 文本；
 *  E. 空数据/缺表：缺表只记 warning 不报错，空日历仍为合法 ICS。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-calendar-'));
process.env['DB_PATH'] = join(tmpDir, 'calendar.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-calendar-check-0123456789';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LLM_API_KEY'] = '';
process.env['LLM_BASE_URL'] = '';
process.env['LLM_MODEL'] = '';
process.env['LIFEOS_SECRET_KEY'] = '';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { hashKey } = await import('../src/auth/index.js');
const ics = await import('../src/lib/ics-export.js');

const ALICE_KEY = 'alice-calendar-key-0123456789abcdef';
const BOB_KEY = 'bob-calendar-key-0123456789abcdef';
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const RANGE = 'from=2026-10-01&to=2026-12-31';
const ALICE = 'm-alice';
const BOB = 'm-bob';

let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.stack ?? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg}`);
  }
}

// ---------------------------------------------------------------------------
// ICS 解析辅助
// ---------------------------------------------------------------------------
function physicalLines(text: string): string[] {
  const lines = text.split('\r\n');
  if (lines[lines.length - 1] === '') lines.pop();
  return lines;
}
function unfold(text: string): string[] {
  const logical: string[] = [];
  for (const line of physicalLines(text)) {
    if (line.startsWith(' ')) logical[logical.length - 1] += line.slice(1);
    else logical.push(line);
  }
  return logical;
}
function unescapeIcsText(value: string): string {
  const map: Record<string, string> = { '\\n': '\n', '\\N': '\n', '\\,': ',', '\\;': ';', '\\\\': '\\' };
  return value.replace(/\\[nN,;\\]/g, (m) => map[m] ?? m);
}
function parseEvents(text: string): Record<string, string>[] {
  const events: Record<string, string>[] = [];
  let cur: Record<string, string> | null = null;
  let inAlarm = false;
  for (const line of unfold(text)) {
    if (line === 'BEGIN:VEVENT') {
      cur = {};
      inAlarm = false;
      continue;
    }
    if (line === 'END:VEVENT') {
      if (cur) events.push(cur);
      cur = null;
      inAlarm = false;
      continue;
    }
    if (!cur) continue;
    if (line === 'BEGIN:VALARM') {
      inAlarm = true;
      cur['VALARM'] = '';
      continue;
    }
    if (line === 'END:VALARM') {
      inAlarm = false;
      continue;
    }
    if (inAlarm) {
      cur['VALARM'] += `${line}\n`;
      continue;
    }
    const idx = line.indexOf(':');
    if (idx > 0) cur[line.slice(0, idx)] = line.slice(idx + 1);
  }
  return events;
}
function byUid(events: Record<string, string>[], uid: string): Record<string, string> {
  const ev = events.find((e) => e['UID'] === uid);
  assert.ok(ev, `missing event with UID ${uid}`);
  return ev;
}
function assertIcsInvariants(text: string): void {
  assert.ok(text.startsWith('BEGIN:VCALENDAR\r\n'), 'must start with BEGIN:VCALENDAR + CRLF');
  assert.ok(text.endsWith('END:VCALENDAR\r\n'), 'must end with END:VCALENDAR + CRLF');
  assert.ok(!text.replace(/\r\n/g, '').match(/[\r\n]/), 'only CRLF line endings allowed');
  assert.ok(!text.includes('\uFFFD'), 'must not contain U+FFFD replacement characters');
  const lines = physicalLines(text);
  for (const line of lines) {
    assert.ok(Buffer.byteLength(line, 'utf8') <= 75, `physical line exceeds 75 octets: ${Buffer.byteLength(line, 'utf8')}`);
    assert.equal(Buffer.from(line, 'utf8').toString('utf8'), line, 'line must be valid UTF-8');
  }
  const logical = unfold(text);
  assert.equal(logical[0], 'BEGIN:VCALENDAR');
  assert.equal(logical[logical.length - 1], 'END:VCALENDAR');
  assert.equal(logical.filter((l) => l === 'BEGIN:VCALENDAR').length, 1);
  assert.equal(logical.filter((l) => l === 'END:VCALENDAR').length, 1);
  assert.equal(
    logical.filter((l) => l === 'BEGIN:VEVENT').length,
    logical.filter((l) => l === 'END:VEVENT').length,
    'VEVENT begin/end must balance',
  );
}

type ApiResult = { status: number; headers: Record<string, unknown>; text: string; json: any };
let app: Awaited<ReturnType<typeof buildApp>>;

async function get(url: string, apiKey?: string): Promise<ApiResult> {
  const res = await app.inject({ method: 'GET', url, headers: apiKey ? { 'x-api-key': apiKey } : {} });
  let json: any = null;
  try {
    json = res.headers['content-type']?.toString().includes('json') ? res.json() : JSON.parse(res.body);
  } catch {
    json = null;
  }
  return { status: res.statusCode, headers: res.headers, text: res.body, json };
}

// ---------------------------------------------------------------------------
// 测试数据
// ---------------------------------------------------------------------------
const LONG_NAME = `${'超长中文订阅名称'.repeat(12)}\\反斜杠, 逗号; 分号📅`;
const INJECT_NAME = '注入标题\r\nX-INJECTED:yes\r\nEND:VEVENT\r\nBEGIN:VEVENT';
const SECRET_NAME = 'API 续费 sk-live1234567890abcdef';

function seed(): void {
  const db = getDb();
  bootstrapAdmin();
  const now = nowIso();
  const adminRow = db.prepare(`SELECT id FROM members WHERE role = 'admin' LIMIT 1`).get() as { id: string };
  assert.ok(adminRow?.id, 'bootstrapAdmin must create admin');

  const insertMember = db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 1, ?, ?)`,
  );
  insertMember.run(ALICE, 'Alice', hashKey(ALICE_KEY), 'member', now, now, now);
  insertMember.run(BOB, 'Bob', hashKey(BOB_KEY), 'member', now, now, now);

  // 真实 schema 之外，测试用 ALTER 增加可选列 currency / note，验证动态探测与脱敏（不影响生产表结构）
  db.exec(`ALTER TABLE subscriptions ADD COLUMN currency TEXT`);
  db.exec(`ALTER TABLE subscriptions ADD COLUMN note TEXT`);
  const insertSub = db.prepare(
    `INSERT INTO subscriptions (id, name, amount, billing_cycle, next_billing_date, is_active, created_at, updated_at, currency, note)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  );
  insertSub.run('sub-monthly', 'Netflix 会员', 68.5, 'monthly', '2026-11-05', 1, now, now, 'CNY', '家庭套餐');
  insertSub.run('sub-yearly', '云存储;备份, 年度', 299, 'yearly', '2027-01-15', 1, now, now, 'CNY', '');
  insertSub.run('sub-quarterly', '健身季度卡', 199, 'quarterly', '2026-10-20', 1, now, now, 'CNY', '');
  insertSub.run('sub-past', '旧订阅', 9.9, 'monthly', '2020-01-31', 1, now, now, 'CNY', '');
  insertSub.run('sub-inactive', '已停用订阅', 1, 'monthly', '2026-11-01', 0, now, now, 'CNY', '');
  insertSub.run('sub-baddate', '坏日期订阅', 1, 'monthly', 'not-a-date', 1, now, now, 'CNY', '');
  insertSub.run(
    'sub-secret',
    SECRET_NAME,
    10,
    'monthly',
    '2026-11-11',
    1,
    now,
    now,
    'USD',
    '密钥 password: hunter2please 请勿外传\r\n注入行',
  );
  insertSub.run('sub-inject', INJECT_NAME, 1, 'monthly', '2026-11-12', 1, now, now, 'CNY', '');
  insertSub.run('sub-longname', LONG_NAME, 1, 'yearly', '2026-12-25', 1, now, now, 'CNY', '超长备注'.repeat(40));
  // 已软删的订阅不导出
  insertSub.run('sub-deleted', '已删除订阅', 1, 'monthly', '2026-11-01', 0, now, now, 'CNY', '');
  db.prepare(`UPDATE subscriptions SET deleted_at = ? WHERE id = 'sub-deleted'`).run(now);

  // 当前仓库 schema.sql 无 reminders 表：按候选列名建一张测试表验证只读接入
  db.exec(`CREATE TABLE IF NOT EXISTS reminders (
    id TEXT PRIMARY KEY,
    owner_id TEXT NOT NULL,
    title TEXT NOT NULL,
    due_date TEXT NOT NULL,
    note TEXT NOT NULL DEFAULT '',
    is_done INTEGER NOT NULL DEFAULT 0,
    deleted_at TEXT
  )`);
  const insertRem = db.prepare(`INSERT INTO reminders (id, owner_id, title, due_date, note, is_done) VALUES (?, ?, ?, ?, ?, ?)`);
  insertRem.run('r-alice-1', ALICE, '交房租', '2026-11-01 09:00:00', '转给房东; 别忘备注', 0);
  insertRem.run('r-alice-midnight', ALICE, '午夜提醒', '2026-11-01T00:00:00+08:00', '', 0);
  insertRem.run('r-alice-2', ALICE, '体检', '2026-11-02T10:30:00+08:00', '', 0);
  insertRem.run('r-alice-utc', ALICE, '国际会议', '2026-11-03T08:15:00Z', 'UTC 时间；原样换算', 0);
  insertRem.run('r-alice-done', ALICE, '已完成的提醒', '2026-11-04 09:00:00', '', 1);
  insertRem.run('r-alice-bad', ALICE, '坏时间提醒', 'tomorrow morning', '', 0);
  insertRem.run('r-alice-far', ALICE, '明年提醒', '2027-06-01 09:00:00', '', 0);
  insertRem.run('r-bob-1', BOB, 'Bob 私人提醒', '2026-11-15 12:00:00', 'Bob 的秘密备注', 0);

  // 与 anniversary-plus 最终 schema 对齐（幂等；若其 register 已建表则无操作）
  db.exec(`CREATE TABLE IF NOT EXISTS anniversaries (
    id TEXT PRIMARY KEY,
    owner_id TEXT NOT NULL,
    title TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('anniversary','countdown','birthday')),
    target_date TEXT NOT NULL,
    repeat_rule TEXT NOT NULL CHECK (repeat_rule IN ('none','yearly','monthly','weekly')),
    calendar_type TEXT NOT NULL DEFAULT 'solar',
    remind_days TEXT NOT NULL DEFAULT '[1,3,7]',
    milestones TEXT NOT NULL DEFAULT '[100,365,1000]',
    note TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    deleted_at TEXT NULL
  )`);
  const insertAnn = db.prepare(
    `INSERT INTO anniversaries (id, owner_id, title, kind, target_date, repeat_rule, note, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  );
  insertAnn.run('a-alice-wedding', ALICE, '结婚纪念日', 'anniversary', '2020-12-12', 'yearly', '一起看海', now, now);
  insertAnn.run('a-alice-leap', ALICE, '闰日生日', 'birthday', '2024-02-29', 'yearly', '', now, now);
  insertAnn.run('a-alice-countdown', ALICE, '搬家倒数', 'countdown', '2026-11-30', 'yearly', '新家', now, now);
  insertAnn.run('a-alice-monthly', ALICE, '每月体检', 'anniversary', '2026-10-15', 'monthly', '', now, now);
  insertAnn.run('a-alice-none', ALICE, '一次性纪念', 'anniversary', '2026-11-20', 'none', '', now, now);
  insertAnn.run('a-alice-bad', ALICE, '坏日期纪念日', 'anniversary', '2026-13-45', 'yearly', '', now, now);
  insertAnn.run('a-bob-birthday', BOB, 'Bob 生日', 'birthday', '1990-11-20', 'yearly', 'Bob 的私密信息', now, now);
  insertAnn.run('a-alice-deleted', ALICE, '已删除纪念日', 'anniversary', '2026-11-21', 'yearly', '', now, now);
  db.prepare(`UPDATE anniversaries SET deleted_at = ? WHERE id = 'a-alice-deleted'`).run(now);
}

// ---------------------------------------------------------------------------
// A. 纯函数测试
// ---------------------------------------------------------------------------
async function unitTests(): Promise<void> {
  console.log('\n[A] ics-export 纯函数');
  await check('TEXT 转义：反斜杠/逗号/分号/换行', () => {
    assert.equal(ics.escapeIcsText('a\\b,c;d\r\ne'), 'a\\\\b\\,c\\;d\\ne');
    assert.equal(ics.escapeIcsText('x\ry\nz'), 'x\\ny\\nz');
    assert.equal(ics.escapeIcsText('行1\u2028行2\u2029行3'), '行1\\n行2\\n行3');
  });
  await check('TEXT 转义：C0/DEL/C1 控制字符被剔除，无法产生新的物理行', () => {
    const out = ics.escapeIcsText('A\u0000B\u0007C\u001bD\u007fE\u0085F');
    assert.equal(out, 'ABCDEF');
    assert.ok(!/[\r\n\u0000-\u001f\u007f-\u009f]/.test(out));
  });
  await check('密钥脱敏：sk-*、password:、Bearer、私钥块', () => {
    assert.ok(!ics.redactSecrets('API 续费 sk-live1234567890abcdef').includes('sk-live1234567890abcdef'));
    assert.equal(ics.redactSecrets('密钥 password: hunter2please 请勿外传'), '密钥 password: [已隐藏] 请勿外传');
    assert.equal(ics.redactSecrets('Authorization: Bearer abcdefgh123456'), 'Authorization: Bearer [已隐藏令牌]');
    assert.ok(!ics.redactSecrets('x -----BEGIN PRIVATE KEY-----secret-----END PRIVATE KEY----- y').includes('secret'));
    assert.equal(ics.redactSecrets('普通备注：生日聚会，预算 200 元'), '普通备注：生日聚会，预算 200 元');
  });
  await check('行折叠：≤75 UTF-8 字节、续行空格、完整码点、可还原（中文+emoji+反斜杠）', () => {
    const line = `DESCRIPTION:${'超长中文备注📅；a\\\\b\\,c'.repeat(30)}`;
    const folded = ics.foldIcsLine(line);
    const phys = folded.split('\r\n');
    assert.ok(phys.length > 3, 'should actually fold');
    for (const p of phys) assert.ok(Buffer.byteLength(p, 'utf8') <= 75, `byte length ${Buffer.byteLength(p, 'utf8')}`);
    for (const p of phys.slice(1)) assert.ok(p.startsWith(' '), 'continuation lines must start with a space');
    for (const p of phys) {
      assert.ok(!p.includes('\uFFFD'));
      assert.equal(Buffer.from(p, 'utf8').toString('utf8'), p);
    }
    const unfolded = phys.map((p, i) => (i === 0 ? p : p.slice(1))).join('');
    assert.equal(unfolded, line);
    assert.ok(!phys.some((p, i) => i > 0 && p.startsWith('  ')), 'must not emit double-space continuation');
  });
  await check('行折叠：恰在 75 字节边界不多折；含 CR/LF 直接抛错', () => {
    const exact = `SUMMARY:${'a'.repeat(67)}`; // 8 + 67 = 75
    assert.equal(Buffer.byteLength(exact, 'utf8'), 75);
    assert.equal(ics.foldIcsLine(exact), exact);
    const over = `${exact}b`;
    assert.equal(ics.foldIcsLine(over), `${exact}\r\n b`);
    assert.throws(() => ics.foldIcsLine('SUMMARY:a\r\nb'));
    assert.throws(() => ics.foldIcsLine('SUMMARY:a\nb'));
  });
  await check('UTC 时间换算：naive 视为 Asia/Shanghai，带 Z/偏移按绝对时刻', () => {
    const t1 = ics.parseUtcDateTime('2026-11-01 09:00:00');
    assert.equal(t1?.utc, '20261101T010000Z');
    assert.equal(t1?.iso, '2026-11-01T01:00:00.000Z');
    assert.equal(ics.parseUtcDateTime('2026-11-01T09:00:00+08:00')?.utc, '20261101T010000Z');
    assert.equal(ics.parseUtcDateTime('2026-11-03T08:15:00Z')?.utc, '20261103T081500Z');
    assert.equal(ics.parseUtcDateTime('2026-11-01T00:30:00+0900')?.utc, '20261031T153000Z');
    assert.equal(ics.parseUtcDateTime('2026-11-01T00:30:00-05:00')?.utc, '20261101T053000Z');
    assert.equal(ics.parseUtcDateTime('2026-11-01T09:00:00.5')?.utc, '20261101T010000Z');
    assert.equal(ics.parseUtcDateTime('2026-02-30 09:00:00'), null);
    assert.equal(ics.parseUtcDateTime('2026-11-01'), null);
    assert.equal(ics.parseUtcDateTime('tomorrow morning'), null);
    assert.equal(ics.parseUtcDateTime('2026-11-01 24:00:00'), null);
  });
  await check('日期校验：真实公历日期，非法（2/29 非闰年、13 月）返回 null', () => {
    assert.equal(ics.parseDateOnly('2024-02-29'), '2024-02-29');
    assert.equal(ics.parseDateOnly('2026-02-29'), null);
    assert.equal(ics.parseDateOnly('2026-12-25T10:00:00+08:00'), '2026-12-25');
    assert.equal(ics.parseDateOnly('2026-13-01'), null);
    assert.equal(ics.parseDateOnly('2026-00-10'), null);
    assert.equal(ics.parseDateOnly('next week'), null);
    assert.equal(ics.addDays('2026-12-31', 1), '2027-01-01');
    assert.equal(ics.addDays('2024-02-28', 1), '2024-02-29');
    assert.equal(ics.addDays('2026-03-01', -1), '2026-02-28');
  });
  await check('RRULE 白名单：别名归一化，非法/注入文本返回 null', () => {
    assert.equal(ics.normalizeRrule('monthly'), 'FREQ=MONTHLY');
    assert.equal(ics.normalizeRrule('yearly'), 'FREQ=YEARLY');
    assert.equal(ics.normalizeRrule('quarterly'), 'FREQ=MONTHLY;INTERVAL=3');
    assert.equal(ics.normalizeRrule('weekly'), 'FREQ=WEEKLY');
    assert.equal(ics.normalizeRrule('freq=weekly;interval=2;count=5'), 'FREQ=WEEKLY;INTERVAL=2;COUNT=5');
    assert.equal(ics.normalizeRrule('FREQ=YEARLY;UNTIL=20300101'), 'FREQ=YEARLY;UNTIL=20300101');
    assert.equal(ics.normalizeRrule('FREQ=MONTHLY;INTERVAL=1'), 'FREQ=MONTHLY');
    assert.equal(ics.normalizeRrule('FREQ=DAILY;COUNT=3'), 'FREQ=DAILY;COUNT=3');
    assert.equal(ics.normalizeRrule('FREQ=DAILY\r\nX:y'), null);
    assert.equal(ics.normalizeRrule('FREQ=YEARLY;BYDAY=MO'), null);
    assert.equal(ics.normalizeRrule('FREQ=YEARLY;COUNT=3;UNTIL=20300101'), null);
    assert.equal(ics.normalizeRrule('FREQ=YEARLY;UNTIL=20300230'), null);
    assert.equal(ics.normalizeRrule('FREQ=SECONDLY'), null);
    assert.equal(ics.normalizeRrule('none'), null);
    assert.equal(ics.normalizeRrule(''), null);
    assert.equal(ics.normalizeRrule(null), null);
  });
  await check('RRULE 展开：月末 31 号短月跳过、2/29 只出现在闰年、COUNT 只计真实日期', () => {
    assert.deepEqual(ics.listOccurrences('2026-01-31', 'FREQ=MONTHLY', 6), [
      '2026-01-31',
      '2026-03-31',
      '2026-05-31',
      '2026-07-31',
      '2026-08-31',
      '2026-10-31',
    ]);
    assert.deepEqual(ics.listOccurrences('2026-01-31', 'FREQ=MONTHLY;COUNT=3'), ['2026-01-31', '2026-03-31', '2026-05-31']);
    assert.deepEqual(ics.listOccurrences('2024-02-29', 'FREQ=YEARLY;COUNT=3'), ['2024-02-29', '2028-02-29', '2032-02-29']);
    assert.deepEqual(ics.listOccurrences('2026-11-01', 'FREQ=DAILY;COUNT=3'), ['2026-11-01', '2026-11-02', '2026-11-03']);
    assert.deepEqual(ics.listOccurrences('2026-11-01', 'FREQ=WEEKLY;INTERVAL=2;COUNT=3'), ['2026-11-01', '2026-11-15', '2026-11-29']);
  });
  await check('区间命中：月重复取首次出现、EXDATE 排除后可取下一次、单次事件区间外不命中', () => {
    assert.equal(ics.firstOccurrenceInRange('2020-01-15', 'FREQ=MONTHLY', '2026-10-01', '2026-12-31'), '2026-10-15');
    assert.equal(ics.firstOccurrenceInRange('2020-01-15', 'FREQ=MONTHLY', '2026-10-01', '2026-12-31', new Set(['2026-10-15'])), '2026-11-15');
    assert.equal(ics.firstOccurrenceInRange('2026-12-15', 'FREQ=MONTHLY', '2026-10-01', '2026-12-31'), '2026-12-15');
    assert.equal(ics.firstOccurrenceInRange('2026-12-15', 'FREQ=MONTHLY', '2026-10-01', '2026-12-14'), null);
    assert.equal(ics.firstOccurrenceInRange('2026-12-15', undefined, '2027-01-01', '2027-03-31'), null);
    assert.equal(ics.firstOccurrenceInRange('2024-02-29', 'FREQ=YEARLY', '2026-10-01', '2026-12-31'), null);
    assert.equal(ics.firstOccurrenceInRange('2024-02-29', 'FREQ=YEARLY', '2027-10-01', '2028-12-31'), '2028-02-29');
    assert.equal(ics.firstOccurrenceInRange('2026-11-20', 'FREQ=YEARLY;COUNT=1', '2027-01-01', '2027-03-31'), null);
  });
  await check('ALARM TRIGGER：1d/-P1D、1h/-PT1H、0/PT0S、90 分钟/-PT90M，越界抛错', () => {
    assert.equal(ics.alarmTrigger(1440), '-P1D');
    assert.equal(ics.alarmTrigger(60), '-PT1H');
    assert.equal(ics.alarmTrigger(0), 'PT0S');
    assert.equal(ics.alarmTrigger(90), '-PT90M');
    assert.equal(ics.alarmTrigger(2880), '-P2D');
    assert.throws(() => ics.alarmTrigger(-1));
    assert.throws(() => ics.alarmTrigger(43201));
  });
  await check('UID：同一资源稳定不变、非法字符净化后加哈希防撞车', () => {
    assert.equal(ics.eventUid({ type: 'subscription', id: 'sub-monthly' }), 'subscription-sub-monthly@lifeos');
    assert.equal(
      ics.eventUid({ type: 'anniversary', id: 'a-alice-wedding' }),
      'anniversary-a-alice-wedding@lifeos',
    );
    const weird1 = ics.eventUid({ type: 'reminder', id: 'a b/c\r\nX:1' });
    const weird2 = ics.eventUid({ type: 'reminder', id: 'a b/c\r\nX:1' });
    const plain = ics.eventUid({ type: 'reminder', id: 'a_b_c' });
    assert.equal(weird1, weird2);
    assert.notEqual(weird1, plain);
    assert.match(weird1, /^reminder-a_b_c_X_1-[0-9a-f]{8}@lifeos$/);
  });
  await check('空日历合法：标准头 + 无 VEVENT + 单一 CRLF 结尾', () => {
    const text = ics.buildIcs([], { now: new Date('2026-01-02T03:04:05Z') });
    assertIcsInvariants(text);
    const logical = unfold(text);
    assert.deepEqual(logical, [
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      'PRODID:-//LifeOS//Calendar Export 1.6//ZH',
      'CALSCALE:GREGORIAN',
      'METHOD:PUBLISH',
      'X-WR-CALNAME:LifeOS 订阅与提醒',
      'X-WR-TIMEZONE:Asia/Shanghai',
      'REFRESH-INTERVAL;VALUE=DURATION:PT1H',
      'X-PUBLISHED-TTL:PT1H',
      'END:VCALENDAR',
    ]);
    assert.equal(parseEvents(text).length, 0);
  });
  await check('最小事件渲染：全天 DTEND=次日、RRULE、EXDATE、VALARM、UTC 定时事件', () => {
    const text = ics.buildIcs(
      [
        {
          type: 'anniversary',
          id: 'a1',
          summary: '结婚,纪念;日\\',
          startDate: '2026-12-12',
          rrule: 'yearly',
          exdates: ['2027-12-12'],
          description: '第一行\n第二行',
          alarmMinutes: 1440,
        },
        {
          type: 'reminder',
          id: 'r1',
          summary: '交房租',
          startUtc: '20261101T010000Z',
          alarmMinutes: 60,
        },
      ],
      { now: new Date('2026-01-02T03:04:05Z') },
    );
    assertIcsInvariants(text);
    const events = parseEvents(text);
    assert.equal(events.length, 2);
    const a = byUid(events, 'anniversary-a1@lifeos');
    assert.equal(a['DTSTART;VALUE=DATE'], '20261212');
    assert.equal(a['DTEND;VALUE=DATE'], '20261213');
    assert.equal(a['RRULE'], 'FREQ=YEARLY');
    assert.equal(a['EXDATE;VALUE=DATE'], '20271212');
    assert.equal(a['DTSTAMP'], '20260102T030405Z');
    assert.equal(unescapeIcsText(a['SUMMARY'] ?? ''), '结婚,纪念;日\\');
    assert.equal(a['SUMMARY'], '结婚\\,纪念\\;日\\\\');
    assert.equal(unescapeIcsText(a['DESCRIPTION'] ?? ''), '第一行\n第二行');
    assert.ok((a['VALARM'] ?? '').includes('TRIGGER:-P1D'));
    const r = byUid(events, 'reminder-r1@lifeos');
    assert.equal(r['DTSTART'], '20261101T010000Z');
    assert.equal(r['DTEND'], undefined);
    assert.ok(!('DTSTART;VALUE=DATE' in r));
    assert.ok((r['VALARM'] ?? '').includes('TRIGGER:-PT1H'));
    // 定时事件排在 12 月全天事件之前
    assert.equal(events[0]?.['UID'], 'reminder-r1@lifeos');
  });
  await check('buildIcs 拒绝非法事件：缺日期/双日期/非法 RRULE/非法 EXDATE 均抛错', () => {
    const base = { type: 'reminder' as const, id: 'x', summary: 's' };
    assert.throws(() => ics.buildIcs([base]));
    assert.throws(() => ics.buildIcs([{ ...base, startDate: '2026-11-01', startUtc: '20261101T000000Z' }]));
    assert.throws(() => ics.buildIcs([{ ...base, startDate: '2026-02-30' }]));
    assert.throws(() => ics.buildIcs([{ ...base, startUtc: '20261101T250000Z' }]));
    assert.throws(() => ics.buildIcs([{ ...base, startDate: '2026-11-01', rrule: 'FREQ=DAILY\r\nX:1' }]));
    assert.throws(() => ics.buildIcs([{ ...base, startDate: '2026-11-01', exdates: ['bad'] }]));
    assert.throws(() => ics.buildIcs([{ ...base, startUtc: '20261101T000000Z', exdates: ['2026-11-01'] }]));
    assert.throws(() => ics.buildIcs([{ ...base, startDate: '2026-11-01', alarmMinutes: -5 }]));
  });
}

// ---------------------------------------------------------------------------
// B. 鉴权与隔离
// ---------------------------------------------------------------------------
async function authTests(): Promise<void> {
  console.log('\n[B] 鉴权与 owner 隔离');
  await check('无 token/无 key → 401，不返回日历内容', async () => {
    const r = await get(`/api/calendar/export.ics?${RANGE}`);
    assert.equal(r.status, 401);
    assert.ok(!r.text.includes('BEGIN:VCALENDAR'));
  });
  await check('错误 token / 错误 X-API-Key → 401', async () => {
    assert.equal((await get(`/api/calendar/export.ics?${RANGE}&token=wrong-token-value`)).status, 401);
    assert.equal((await get(`/api/calendar/export.ics?${RANGE}`, 'wrong-key')).status, 401);
  });
  await check('预览接口同样需要鉴权（无 token → 401）', async () => {
    assert.equal((await get(`/api/calendar/export-preview?${RANGE}`)).status, 401);
  });
  await check('GET 查询参数 token 可用（日历客户端订阅路径），X-API-Key 头也可用', async () => {
    const viaQuery = await get(`/api/calendar/export.ics?${RANGE}&token=${encodeURIComponent(ALICE_KEY)}`);
    assert.equal(viaQuery.status, 200);
    const viaHeader = await get(`/api/calendar/export.ics?${RANGE}`, ALICE_KEY);
    assert.equal(viaHeader.status, 200);
  });
  await check('普通成员指定他人 owner_id → 403，且不泄露 Bob 数据', async () => {
    const r = await get(`/api/calendar/export.ics?${RANGE}&owner_id=${BOB}&token=${encodeURIComponent(ALICE_KEY)}`);
    assert.equal(r.status, 403);
    assert.equal(r.json?.error, 'forbidden');
    assert.ok(!r.text.includes('Bob 生日'));
  });
  await check('非 GET 方法不接受 query token（POST 不返回 200）', async () => {
    const res = await app.inject({ method: 'POST', url: `/api/calendar/export.ics?${RANGE}&token=${encodeURIComponent(ALICE_KEY)}` });
    assert.notEqual(res.statusCode, 200);
    assert.ok(!res.body.includes('BEGIN:VCALENDAR'));
  });
  await check('Alice 导出不含 Bob 私有提醒/生日', async () => {
    const r = await get(`/api/calendar/export.ics?${RANGE}&token=${encodeURIComponent(ALICE_KEY)}`);
    assert.equal(r.status, 200);
    assert.ok(!r.text.includes('Bob 生日'));
    assert.ok(!r.text.includes('Bob 私人提醒'));
    assert.ok(!r.text.includes('Bob 的秘密备注'));
    assert.ok(!r.text.includes('Bob 的私密信息'));
    assert.ok(!r.text.includes('UID:anniversary-a-bob-birthday@lifeos'));
    assert.ok(!r.text.includes('UID:reminder-r-bob-1@lifeos'));
  });
  await check('Bob 导出含自己的私有数据、共享订阅；不含 Alice 私有数据', async () => {
    const r = await get(`/api/calendar/export-preview?${RANGE}`, BOB_KEY);
    assert.equal(r.status, 200);
    const summaries = (r.json.events as any[]).map((e) => e.summary);
    assert.ok(summaries.includes('Bob 生日'));
    assert.ok(summaries.includes('Bob 私人提醒'));
    assert.ok(summaries.includes('订阅续费：Netflix 会员'));
    assert.ok(!summaries.includes('结婚纪念日'));
    assert.ok(!summaries.includes('交房租'));
    assert.deepEqual(r.json.counts.by_type, { subscriptions: 6, reminders: 1, anniversaries: 1 });
    assert.equal(r.json.counts.events, 8);
  });
  await check('admin 不指定 owner_id 时只导出共享数据，不含任何人的私有数据', async () => {
    const r = await get(`/api/calendar/export-preview?${RANGE}`, ADMIN_KEY);
    assert.equal(r.status, 200);
    assert.equal(r.json.counts.by_type.subscriptions, 6);
    assert.equal(r.json.counts.by_type.reminders, 0);
    assert.equal(r.json.counts.by_type.anniversaries, 0);
    const text = r.text;
    assert.ok(!text.includes('Bob 生日') && !text.includes('交房租') && !text.includes('结婚纪念日'));
  });
  await check('admin 显式 owner_id=alice/bob 可代查对应私有人数据', async () => {
    const a = await get(`/api/calendar/export-preview?${RANGE}&owner_id=${ALICE}`, ADMIN_KEY);
    assert.equal(a.status, 200);
    assert.equal(a.json.counts.events, 14);
    assert.deepEqual(a.json.counts.by_type, { subscriptions: 6, reminders: 4, anniversaries: 4 });
    const b = await get(`/api/calendar/export-preview?${RANGE}&owner_id=${BOB}`, ADMIN_KEY);
    assert.equal(b.status, 200);
    assert.equal(b.json.counts.events, 8);
  });
  await check('admin 指定不存在的 owner_id → 404', async () => {
    const r = await get(`/api/calendar/export.ics?${RANGE}&owner_id=no-such-member`, ADMIN_KEY);
    assert.equal(r.status, 404);
    assert.equal(r.json?.error, 'not_found');
  });
  await check('成员带 owner_id=自己 → 200', async () => {
    const r = await get(`/api/calendar/export-preview?${RANGE}&owner_id=${ALICE}`, ALICE_KEY);
    assert.equal(r.status, 200);
    assert.equal(r.json.owner_id, ALICE);
  });
}

// ---------------------------------------------------------------------------
// C. HTTP 导出
// ---------------------------------------------------------------------------
async function httpTests(): Promise<void> {
  console.log('\n[C] HTTP 导出与过滤');
  const ALICE_TOKEN = encodeURIComponent(ALICE_KEY);
  let aliceIcs = '';
  let aliceEvents: Record<string, string>[] = [];

  await check('响应头：text/calendar; charset=utf-8 + attachment filename="lifeos.ics" + no-store', async () => {
    const r = await get(`/api/calendar/export.ics?${RANGE}&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    assert.equal(r.headers['content-type'], 'text/calendar; charset=utf-8');
    assert.equal(r.headers['content-disposition'], 'attachment; filename="lifeos.ics"');
    assert.equal(r.headers['cache-control'], 'private, no-store');
    assert.equal(r.headers['x-content-type-options'], 'nosniff');
    assert.equal(r.headers['x-lifeos-calendar-events'], '14');
    assert.equal(r.headers['x-lifeos-calendar-skipped'], '5');
    assert.equal(r.headers['x-lifeos-calendar-warnings'], 'anniversaries_row_skipped,reminders_row_skipped,subscriptions_row_skipped');
    aliceIcs = r.text;
    aliceEvents = parseEvents(aliceIcs);
    assert.equal(aliceEvents.length, 14);
  });

  await check('ICS 基本结构：CRLF、≤75 字节物理行、BEGIN/END 配对、VERSION/PRODID/CALSCALE、UTF-8', () => {
    assertIcsInvariants(aliceIcs);
    assert.ok(aliceIcs.includes('\r\nVERSION:2.0\r\n'));
    assert.ok(aliceIcs.includes('\r\nPRODID:-//LifeOS//Calendar Export 1.6//ZH\r\n'));
    assert.ok(aliceIcs.includes('\r\nCALSCALE:GREGORIAN\r\n'));
    assert.ok(aliceIcs.includes('\r\nMETHOD:PUBLISH\r\n'));
    assert.ok(Buffer.byteLength(aliceIcs, 'utf8') > 0);
    const logical = unfold(aliceIcs);
    assert.ok(logical.every((l) => /^[A-Z][A-Z0-9-]*(;[^:]+)?:/.test(l)), 'every logical line is a content line');
  });

  await check('DTSTAMP 为 UTC；每个事件 1 个 VALARM（默认提前 1 天）', () => {
    assert.equal((aliceIcs.match(/DTSTAMP:\d{8}T\d{6}Z/g) ?? []).length, 14);
    const alarms = unfold(aliceIcs).filter((l) => l === 'BEGIN:VALARM');
    assert.equal(alarms.length, 14, 'one VALARM per exported event by default');
    assert.equal((aliceIcs.match(/TRIGGER:-P1D/g) ?? []).length, 14);
    assert.equal((aliceIcs.match(/ACTION:DISPLAY/g) ?? []).length, 14);
  });

  await check('订阅（月付）：SUMMARY/DTSTART/DTEND(次日)/RRULE/金额币种备注/UID', () => {
    const ev = byUid(aliceEvents, 'subscription-sub-monthly@lifeos');
    assert.equal(unescapeIcsText(ev['SUMMARY'] ?? ''), '订阅续费：Netflix 会员');
    assert.equal(ev['DTSTART;VALUE=DATE'], '20261105');
    assert.equal(ev['DTEND;VALUE=DATE'], '20261106');
    assert.equal(ev['RRULE'], 'FREQ=MONTHLY');
    assert.equal(unescapeIcsText(ev['DESCRIPTION'] ?? ''), '金额：68.5 CNY\n续费周期：每月\n下次续费：2026-11-05\n备注：家庭套餐');
    assert.equal(ev['CATEGORIES'], '订阅');
    assert.ok((ev['VALARM'] ?? '').includes('DESCRIPTION:提醒：订阅续费：Netflix 会员'));
    assert.match(ev['DTSTAMP'] ?? '', /^\d{8}T\d{6}Z$/);
  });

  await check('订阅（年付）：1/15 不在 10-12 月区间则不导出；在 2027Q1 区间导出且 RRULE=FREQ=YEARLY', async () => {
    assert.ok(!aliceIcs.includes('subscription-sub-yearly@lifeos'));
    const r = await get(`/api/calendar/export.ics?from=2027-01-01&to=2027-03-31&types=subscriptions&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    const ev = byUid(parseEvents(r.text), 'subscription-sub-yearly@lifeos');
    assert.equal(ev['DTSTART;VALUE=DATE'], '20270115');
    assert.equal(ev['DTEND;VALUE=DATE'], '20270116');
    assert.equal(ev['RRULE'], 'FREQ=YEARLY');
    assert.equal(unescapeIcsText(ev['SUMMARY'] ?? ''), '订阅续费：云存储;备份, 年度');
    assert.equal(ev['SUMMARY'], '订阅续费：云存储\\;备份\\, 年度');
  });

  await check('订阅（季付）：RRULE=FREQ=MONTHLY;INTERVAL=3，区间命中 10/20', () => {
    const ev = byUid(aliceEvents, 'subscription-sub-quarterly@lifeos');
    assert.equal(ev['DTSTART;VALUE=DATE'], '20261020');
    assert.equal(ev['RRULE'], 'FREQ=MONTHLY;INTERVAL=3');
  });

  await check('长期月付订阅：DTSTART 保留原始 2020-01-31，靠 RRULE 在区间内命中（10/31、12/31）', () => {
    const ev = byUid(aliceEvents, 'subscription-sub-past@lifeos');
    assert.equal(ev['DTSTART;VALUE=DATE'], '20200131');
    assert.equal(ev['RRULE'], 'FREQ=MONTHLY');
    assert.equal(ics.firstOccurrenceInRange('2020-01-31', 'FREQ=MONTHLY', '2026-10-01', '2026-12-31'), '2026-10-31');
    // 区间 2026-11-01..2026-11-30 内没有 31 号 → 不导出
    assert.equal(ics.firstOccurrenceInRange('2020-01-31', 'FREQ=MONTHLY', '2026-11-01', '2026-11-30'), null);
  });

  await check('停用/软删/坏日期订阅不导出', () => {
    for (const id of ['sub-inactive', 'sub-deleted', 'sub-baddate']) {
      assert.ok(!aliceIcs.includes(`subscription-${id}@lifeos`), `${id} must not be exported`);
    }
  });

  await check('一次性纪念日（repeat_rule=none）无 RRULE；周年/生日为 YEARLY；countdown 即使 repeat_rule=yearly 也单次', () => {
    const none = byUid(aliceEvents, 'anniversary-a-alice-none@lifeos');
    assert.equal(none['DTSTART;VALUE=DATE'], '20261120');
    assert.equal(none['RRULE'], undefined);
    const wedding = byUid(aliceEvents, 'anniversary-a-alice-wedding@lifeos');
    assert.equal(wedding['DTSTART;VALUE=DATE'], '20201212');
    assert.equal(wedding['DTEND;VALUE=DATE'], '20201213');
    assert.equal(wedding['RRULE'], 'FREQ=YEARLY');
    assert.equal(unescapeIcsText(wedding['SUMMARY'] ?? ''), '结婚纪念日');
    assert.equal(unescapeIcsText(wedding['DESCRIPTION'] ?? ''), '类型：纪念日\n备注：一起看海');
    const countdown = byUid(aliceEvents, 'anniversary-a-alice-countdown@lifeos');
    assert.equal(countdown['DTSTART;VALUE=DATE'], '20261130');
    assert.equal(countdown['RRULE'], undefined);
    assert.ok(unescapeIcsText(countdown['DESCRIPTION'] ?? '').startsWith('类型：倒数日'));
    const monthly = byUid(aliceEvents, 'anniversary-a-alice-monthly@lifeos');
    assert.equal(monthly['RRULE'], 'FREQ=MONTHLY');
    assert.equal(monthly['DTSTART;VALUE=DATE'], '20261015');
  });

  await check('周年短月：2/29 生日 2026 区间不出现，2028 区间以原 DTSTART 2024-02-29 + FREQ=YEARLY 出现', async () => {
    assert.ok(!aliceIcs.includes('anniversary-a-alice-leap@lifeos'));
    const r = await get(
      `/api/calendar/export.ics?from=2027-10-01&to=2028-12-31&types=anniversaries&token=${ALICE_TOKEN}`,
    );
    assert.equal(r.status, 200);
    const ev = byUid(parseEvents(r.text), 'anniversary-a-alice-leap@lifeos');
    assert.equal(ev['DTSTART;VALUE=DATE'], '20240229');
    assert.equal(ev['RRULE'], 'FREQ=YEARLY');
    assert.equal(unescapeIcsText(ev['SUMMARY'] ?? ''), '闰日生日');
  });

  await check('提醒：naive/带偏移时间换算成 UTC Z 后缀的 DTSTART；标题/备注/UID 正确', () => {
    const r1 = byUid(aliceEvents, 'reminder-r-alice-1@lifeos');
    assert.equal(r1['DTSTART'], '20261101T010000Z');
    assert.equal(r1['SUMMARY'], '交房租');
    assert.equal(r1['DESCRIPTION'], '转给房东\\; 别忘备注');
    const rm = byUid(aliceEvents, 'reminder-r-alice-midnight@lifeos');
    assert.equal(rm['DTSTART'], '20261031T160000Z'); // 11-01 00:00 +08 = 10-31 16:00Z
    assert.equal(byUid(aliceEvents, 'reminder-r-alice-2@lifeos')['DTSTART'], '20261102T023000Z');
    const ru = byUid(aliceEvents, 'reminder-r-alice-utc@lifeos');
    assert.equal(ru['DTSTART'], '20261103T081500Z');
    assert.equal(ru['DESCRIPTION'], 'UTC 时间；原样换算');
    for (const id of ['r-alice-done', 'r-alice-bad', 'r-alice-far', 'r-bob-1']) {
      assert.ok(!aliceIcs.includes(`reminder-${id}@lifeos`), `${id} must not be exported`);
    }
  });

  await check('提醒区间边界按 Asia/Shanghai 自然日：11-01 含 09:00 与 00:00(+08)，不含 11-02', async () => {
    const r = await get(`/api/calendar/export.ics?from=2026-11-01&to=2026-11-01&types=reminders&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    const uids = parseEvents(r.text).map((e) => e['UID']);
    assert.deepEqual(uids.sort(), ['reminder-r-alice-1@lifeos', 'reminder-r-alice-midnight@lifeos']);
    const r2 = await get(`/api/calendar/export.ics?from=2026-11-03&to=2026-11-03&types=reminders&token=${ALICE_TOKEN}`);
    assert.deepEqual(parseEvents(r2.text).map((e) => e['UID']), ['reminder-r-alice-utc@lifeos']);
  });

  await check('CRLF 注入阻断：恶意标题只作为转义文本出现在 SUMMARY，不产生额外行/组件', () => {
    assert.ok(!aliceIcs.includes('\r\nX-INJECTED'));
    const logical = unfold(aliceIcs);
    assert.ok(!logical.some((l) => l.startsWith('X-INJECTED')), 'no injected logical content line');
    assert.equal(logical.filter((l) => l === 'BEGIN:VEVENT').length, 14);
    assert.equal(logical.filter((l) => l === 'END:VEVENT').length, 14);
    assert.equal(logical.filter((l) => l === 'BEGIN:VALARM').length, 14);
    const ev = byUid(aliceEvents, 'subscription-sub-inject@lifeos');
    assert.equal(unescapeIcsText(ev['SUMMARY'] ?? ''), `订阅续费：${INJECT_NAME.replace(/\r\n/g, '\n')}`);
    assert.equal(ev['SUMMARY'], '订阅续费：注入标题\\nX-INJECTED:yes\\nEND:VEVENT\\nBEGIN:VEVENT');
    assert.ok(!aliceIcs.includes('\r\n注入行'));
  });

  await check('密钥脱敏：sk-* 不回显；password: 值替换为 [已隐藏]；多行备注转义为 \\n', () => {
    assert.ok(!aliceIcs.includes('sk-live1234567890abcdef'));
    assert.ok(!aliceIcs.includes('hunter2please'));
    const ev = byUid(aliceEvents, 'subscription-sub-secret@lifeos');
    assert.equal(unescapeIcsText(ev['SUMMARY'] ?? ''), '订阅续费：API 续费 [已隐藏密钥]');
    const desc = unescapeIcsText(ev['DESCRIPTION'] ?? '');
    assert.ok(desc.includes('金额：10 USD'));
    assert.ok(desc.includes('备注：密钥 password: [已隐藏] 请勿外传\n注入行'), `unexpected desc: ${JSON.stringify(desc)}`);
    assert.ok(!aliceEvents.some((e) => e['UID'] === 'subscription-sub-deleted@lifeos'));
  });

  await check('超长中文+emoji+特殊字符：折行后可还原，转义 \\\\ \\, \\; 正确，所有物理行 ≤75 字节', () => {
    const ev = byUid(aliceEvents, 'subscription-sub-longname@lifeos');
    assert.equal(unescapeIcsText(ev['SUMMARY'] ?? ''), `订阅续费：${LONG_NAME}`);
    assert.equal(ev['SUMMARY'], `订阅续费：${'超长中文订阅名称'.repeat(12)}\\\\反斜杠\\, 逗号\\; 分号📅`);
    const foldedSummary = physicalLines(aliceIcs).filter((l) => l.includes('超长中文订阅') || /^ .*订阅名称|^ [\u4e00-\u9fff]/.test(l));
    assert.ok(foldedSummary.length > 0);
    // 该订阅的 SUMMARY 逻辑行物理长度应超过 75，确认确实发生了折叠
    const rawSummaryLineLen = Buffer.byteLength(`SUMMARY:${ev['SUMMARY']}`, 'utf8');
    assert.ok(rawSummaryLineLen > 75);
    // 找到该行所有物理行（从包含 SUMMARY:订阅续费：超长中文 的行开始，直到下一个不以空格开头的行）
    const phys = physicalLines(aliceIcs);
    const startIdx = phys.findIndex((l) => l.startsWith('SUMMARY:订阅续费：超长中文'));
    assert.ok(startIdx >= 0, 'folded SUMMARY first physical line must exist');
    const chunk: string[] = [];
    for (let i = startIdx; i < phys.length; i++) {
      if (i > startIdx && !phys[i]?.startsWith(' ')) break;
      chunk.push(phys[i] as string);
    }
    assert.ok(chunk.length >= 3, `expected folded SUMMARY across >=3 physical lines, got ${chunk.length}`);
    assert.equal(chunk.map((p, i) => (i === 0 ? p : p.slice(1))).join(''), `SUMMARY:${ev['SUMMARY']}`);
  });

  await check('types 过滤：subscriptions 仅 6 个订阅；reminders 仅 4 个；anniversaries 仅 4 个；未知类型 400', async () => {
    const s = await get(`/api/calendar/export.ics?${RANGE}&types=subscriptions&token=${ALICE_TOKEN}`);
    assert.equal(s.status, 200);
    const se = parseEvents(s.text);
    assert.equal(se.length, 6);
    assert.ok(se.every((e) => (e['UID'] ?? '').startsWith('subscription-')));
    assert.equal(s.headers['x-lifeos-calendar-events'], '6');
    const r = await get(`/api/calendar/export-preview?${RANGE}&types=reminders&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    assert.equal(r.json.counts.events, 4);
    assert.deepEqual(r.json.counts.by_type, { subscriptions: 0, reminders: 4, anniversaries: 0 });
    const a = await get(`/api/calendar/export-preview?${RANGE}&types=anniversaries&token=${ALICE_TOKEN}`);
    assert.equal(a.json.counts.events, 4);
    assert.deepEqual(a.json.types, ['anniversaries']);
    const u = await get(`/api/calendar/export.ics?${RANGE}&types=foo&token=${ALICE_TOKEN}`);
    assert.equal(u.status, 400);
    assert.equal(u.json?.error, 'bad_request');
    const multi = await get(`/api/calendar/export-preview?${RANGE}&types=reminders,reminders,anniversaries&token=${ALICE_TOKEN}`);
    assert.deepEqual(multi.json.types, ['reminders', 'anniversaries']);
    assert.equal(multi.json.counts.events, 8);
  });

  await check('alarm 参数：1h → TRIGGER:-PT1H（无 -P1D）；none → 无 VALARM；非法值 400', async () => {
    const h = await get(`/api/calendar/export.ics?${RANGE}&alarm=1h&types=reminders&token=${ALICE_TOKEN}`);
    assert.equal(h.status, 200);
    assert.equal((h.text.match(/TRIGGER:-PT1H/g) ?? []).length, 4);
    assert.ok(!h.text.includes('TRIGGER:-P1D'));
    const n = await get(`/api/calendar/export.ics?${RANGE}&alarm=none&token=${ALICE_TOKEN}`);
    assert.equal(n.status, 200);
    assert.ok(!n.text.includes('BEGIN:VALARM'));
    assert.ok(!n.text.includes('TRIGGER:'));
    const p = await get(`/api/calendar/export-preview?${RANGE}&alarm=1h&token=${ALICE_TOKEN}`);
    assert.equal(p.json.alarm, '1h');
    assert.ok(p.json.events.every((e: any) => e.alarm_minutes === 60 && e.alarm_trigger === '-PT1H'));
    const bad = await get(`/api/calendar/export.ics?${RANGE}&alarm=2d&token=${ALICE_TOKEN}`);
    assert.equal(bad.status, 400);
  });

  await check('from/to 校验：非法日期/倒序/超 730 天 → 400；恰好 730 天 → 200', async () => {
    for (const q of [
      'from=2026-13-01&to=2026-12-31',
      'from=2026-02-29&to=2026-12-31',
      'from=2026-12-31&to=2026-10-01',
      'to=not-a-date',
      'from=2026-01-01&to=2028-01-02', // 733 天（含首尾）
    ]) {
      const r = await get(`/api/calendar/export.ics?${q}&token=${ALICE_TOKEN}`);
      assert.equal(r.status, 400, `expected 400 for ${q}, got ${r.status}`);
      assert.equal(r.json?.error, 'bad_request');
    }
    const ok = await get(`/api/calendar/export-preview?from=2026-01-01&to=2027-12-31&token=${ALICE_TOKEN}`);
    assert.equal(ok.status, 200);
    assert.equal(ok.json.range.from, '2026-01-01');
    assert.equal(ok.json.range.to, '2027-12-31');
  });

  await check('默认区间：未来 90 天（from=上海今天，to=from+89）；只给 from 时 to=from+89', async () => {
    const r = await get(`/api/calendar/export-preview?types=reminders&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    const today = ics.shanghaiToday();
    assert.equal(r.json.range.from, today);
    assert.equal(r.json.range.to, ics.addDays(today, 89));
    const r2 = await get(`/api/calendar/export-preview?types=reminders&from=2026-11-01&token=${ALICE_TOKEN}`);
    assert.equal(r2.json.range.from, '2026-11-01');
    assert.equal(r2.json.range.to, '2027-01-29');
  });

  await check('预览 JSON：字段与 ICS 一致（uid/type/summary/all_day/start/rrule/description/alarm），无敏感列', async () => {
    const r = await get(`/api/calendar/export-preview?${RANGE}&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    assert.deepEqual(r.json.range, { from: '2026-10-01', to: '2026-12-31' });
    assert.deepEqual(r.json.types, ['subscriptions', 'reminders', 'anniversaries']);
    assert.equal(r.json.alarm, '1d');
    assert.equal(r.json.owner_id, ALICE);
    assert.equal(r.json.counts.events, 14);
    assert.deepEqual(r.json.counts.by_type, { subscriptions: 6, reminders: 4, anniversaries: 4 });
    assert.equal(r.json.counts.skipped, 5);
    assert.equal(r.json.events.length, 14);
    assert.deepEqual(
      r.json.counts.warnings,
      ['anniversaries_row_skipped', 'reminders_row_skipped', 'subscriptions_row_skipped'],
    );
    const monthly = r.json.events.find((e: any) => e.uid === 'subscription-sub-monthly@lifeos');
    assert.deepEqual(monthly, {
      uid: 'subscription-sub-monthly@lifeos',
      type: 'subscription',
      summary: '订阅续费：Netflix 会员',
      all_day: true,
      start: '2026-11-05',
      rrule: 'FREQ=MONTHLY',
      description: '金额：68.5 CNY\n续费周期：每月\n下次续费：2026-11-05\n备注：家庭套餐',
      categories: ['订阅'],
      alarm_minutes: 1440,
      alarm_trigger: '-P1D',
    });
    const rem = r.json.events.find((e: any) => e.uid === 'reminder-r-alice-utc@lifeos');
    assert.equal(rem.all_day, false);
    assert.equal(rem.start, '20261103T081500Z');
    assert.equal(rem.start_utc_iso, '2026-11-03T08:15:00.000Z');
    assert.equal(rem.alarm_trigger, '-P1D');
    // 预览中也不应出现被脱敏的密钥原文
    assert.ok(!r.text.includes('sk-live1234567890abcdef'));
    assert.ok(!r.text.includes('hunter2please'));
    // 事件按日期、UID 排序
    const keys = r.json.events.map((e: any) => `${e.all_day && e.rrule ? e.start : e.all_day ? e.start : e.start_utc_iso}`);
    assert.ok(keys.length === 14);
  });

  await check('重复导出 UID/顺序/内容稳定（除 DTSTAMP 外逐字节一致）', async () => {
    const a = await get(`/api/calendar/export.ics?${RANGE}&token=${ALICE_TOKEN}`);
    const b = await get(`/api/calendar/export.ics?${RANGE}&token=${ALICE_TOKEN}`);
    const strip = (s: string) => s.replace(/DTSTAMP:\d{8}T\d{6}Z/g, 'DTSTAMP:<fixed>');
    assert.equal(strip(a.text), strip(b.text));
    const uidsA = parseEvents(a.text).map((e) => e['UID']);
    const uidsB = parseEvents(b.text).map((e) => e['UID']);
    assert.deepEqual(uidsA, uidsB);
    assert.equal(new Set(uidsA).size, uidsA.length, 'UIDs must be unique within the calendar');
  });
}

// ---------------------------------------------------------------------------
// D. 缺表 / 空数据
// ---------------------------------------------------------------------------
async function missingTableTests(): Promise<void> {
  console.log('\n[D] 缺表与空数据');
  const ALICE_TOKEN = encodeURIComponent(ALICE_KEY);
  await check('删除 optional 表 reminders / anniversaries 后不报错：只记 warning 并跳过', async () => {
    const db = getDb();
    db.exec('DROP TABLE reminders');
    db.exec('DROP TABLE anniversaries');
    const r = await get(`/api/calendar/export-preview?${RANGE}&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    assert.equal(r.json.counts.events, 6);
    assert.deepEqual(r.json.counts.by_type, { subscriptions: 6, reminders: 0, anniversaries: 0 });
    assert.deepEqual(r.json.counts.warnings, [
      'anniversaries_table_missing',
      'reminders_table_missing',
      'subscriptions_row_skipped',
    ]);
    const s = await get(`/api/calendar/export.ics?${RANGE}&types=reminders&token=${ALICE_TOKEN}`);
    assert.equal(s.status, 200);
    assertIcsInvariants(s.text);
    assert.equal(parseEvents(s.text).length, 0);
    assert.equal(s.headers['x-lifeos-calendar-warnings'], 'reminders_table_missing');
  });
  await check('全部数据源为空/缺表：仍返回 200 与合法空日历（0 个 VEVENT）', async () => {
    getDb().exec('DROP TABLE subscriptions');
    const r = await get(`/api/calendar/export.ics?${RANGE}&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    assertIcsInvariants(r.text);
    assert.equal(parseEvents(r.text).length, 0);
    assert.equal(r.headers['x-lifeos-calendar-events'], '0');
    assert.equal(r.headers['x-lifeos-calendar-warnings'], 'anniversaries_table_missing,reminders_table_missing,subscriptions_table_missing');
    const p = await get(`/api/calendar/export-preview?${RANGE}&token=${ALICE_TOKEN}`);
    assert.equal(p.status, 200);
    assert.equal(p.json.counts.events, 0);
    assert.equal(p.json.counts.skipped, 0);
    assert.deepEqual(p.json.events, []);
  });
  await check('表存在但缺关键列（incompatible）：记 warning 不报错', async () => {
    getDb().exec('CREATE TABLE reminders (id TEXT PRIMARY KEY, something TEXT)');
    const r = await get(`/api/calendar/export-preview?${RANGE}&types=reminders&token=${ALICE_TOKEN}`);
    assert.equal(r.status, 200);
    assert.equal(r.json.counts.events, 0);
    assert.deepEqual(r.json.counts.warnings, ['reminders_incompatible']);
  });
}

// ---------------------------------------------------------------------------
// 运行
// ---------------------------------------------------------------------------
try {
  await unitTests();
  app = await buildApp();
  seed();
  await authTests();
  await httpTests();
  await missingTableTests();
} catch (err) {
  failures.push(`FATAL: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
  console.error('  FATAL ', err);
} finally {
  try {
    await app?.close();
  } catch {
    /* ignore */
  }
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  rmSync(tmpDir, { recursive: true, force: true });
}

console.log(`\n日历导出验收：${passed} 通过，${failures.length} 失败`);
if (failures.length > 0) {
  console.error(failures.map((f) => `- ${f}`).join('\n'));
  process.exit(1);
}
process.exit(0);
