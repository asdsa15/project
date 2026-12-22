/**
 * LifeOS v1.6 · C 手环/健康数据接入 · 离线验收脚本
 *
 * 覆盖：
 *  1. 纯函数：日期容错（BOM/中文/多种格式/Excel 序列号/月日推断）、数值清洗（千分位/单位后缀）、
 *     睡眠时长换算（小时/分钟/时长串/hh:mm）、范围校验
 *  2. CSV 解析与导入：BOM、说明行、中文表头、引号内逗号、多种日期格式、小时单位列、跳过原因
 *     （invalid_value / empty / invalid_date / invalid_csv）、缺列报错、制表符/分号分隔
 *  3. 跨午夜睡眠归属醒来日；缺失日不补零（查询与 DB 都不存在该日行）；真实 0 保留为 0
 *  4. 来源优先级冲突：厂商 SDK > CSV > 截图识图 > 人工；低优先级只补空不覆盖；同优先级按记录时间取新；
 *     相同数据 skipped/unchanged；跨来源覆盖清空旧设备名；软删后复活
 *  5. 旧库迁移：旧 daily_metrics（source CHECK 仅 auto/manual、无新列）迁移幂等、保留旧数据、回填优先级
 *  6. HTTP：鉴权 401、查询范围/参数错误 400、手动补录/CSV 导入/统计与跳过原因、latest、非法指标
 *  7. 成员隔离：成员 B 看不到成员 A 的健康数据，显式 owner_id/member_id 越权 403，写入不串成员
 *  8. 截图 AI 识图：未配置 503 可降级；mock 视觉 LLM（本地假服务，不联网）成功/代码块 JSON/乱码/上游失败；
 *     识图只提取不落库；提示词含 5 键白名单与 null 约束；越权 403
 *  9. AI 摘要：buildLifeContext 的 health 域包含「近 7 天手环/健康」且只统计非空值
 *
 * 运行：npx tsx scripts/check-health.mts
 * 只使用临时目录里的 SQLite；假 LLM 监听 127.0.0.1 随机端口；不触碰真实 data/lifeos.db、不访问外网。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-health-'));
process.env['DB_PATH'] = join(tmpDir, 'health.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-health-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}

// ---- 本地假视觉 LLM（OpenAI 兼容 /chat/completions）----
type FakeMode = 'ok' | 'garbage' | 'codefence' | 'error';
const fake: { mode: FakeMode; requests: Array<{ url: string; body: any }> } = { mode: 'ok', requests: [] };
const OK_FIELDS = { date: '2026-12-19', steps: 8532, resting_hr: 61, sleep_score: 88, sleep_minutes: '7小时25分' };
function fakeContent(): string {
  if (fake.mode === 'garbage') return '抱歉，我无法读取这张图片。';
  if (fake.mode === 'codefence') return '```json\n' + JSON.stringify(OK_FIELDS) + '\n```';
  return JSON.stringify(OK_FIELDS);
}
const llmServer = createServer((req, res) => {
  let raw = '';
  req.on('data', (c: Buffer) => {
    raw += c.toString('utf8');
  });
  req.on('end', () => {
    let body: any = null;
    try {
      body = JSON.parse(raw);
    } catch {
      body = null;
    }
    fake.requests.push({ url: req.url ?? '', body });
    if (fake.mode === 'error') {
      res.writeHead(500, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'fake upstream boom', type: 'server_error' } }));
      return;
    }
    const payload = {
      id: 'chatcmpl-health-check',
      object: 'chat.completion',
      created: Math.floor(Date.now() / 1000),
      model: 'check-model',
      choices: [{ index: 0, message: { role: 'assistant', content: fakeContent() }, finish_reason: 'stop' }],
      usage: { prompt_tokens: 120, completion_tokens: 20, total_tokens: 140 },
    };
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify(payload));
  });
});
await new Promise<void>((resolve) => llmServer.listen(0, '127.0.0.1', () => resolve()));
const llmPort = (llmServer.address() as AddressInfo).port;
const closeLlm = () => new Promise<void>((resolve) => llmServer.close(() => resolve()));

// ---- 动态 import 业务模块 ----
const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, migrateDailyMetrics } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');
const { isLlmConfigured } = await import('../src/lib/llm.js');
const H = await import('../src/lib/health.js');
const { buildLifeContext } = await import('../src/lib/ai-data.js');
const BetterSqlite3 = (await import('better-sqlite3')).default;

type Json = Record<string, any>;

// ---- 测试框架 ----
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  ok   ${name}`);
  } catch (err) {
    failures.push(name);
    const msg = err instanceof Error ? err.stack ?? err.message : String(err);
    console.log(`  FAIL ${name}\n       ${msg.split('\n').slice(0, 6).join('\n       ')}`);
  }
}
function section(title: string): void {
  console.log(`\n== ${title} ==`);
}
const brief = (v: unknown): string => JSON.stringify(v).slice(0, 500);

// ---- 启动 ----
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const admin = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as Json;
assert.ok(admin?.id, '管理员账号应已创建');
const OWNER = admin.id as string;
const MEMBER2_KEY = 'member2-key-for-health-check-0123456789abcdef';
const MEMBER2 = 'member-health-check-2';
{
  const now = new Date().toISOString();
  db.prepare(
    'INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?,?,?,?,?,?,?)',
  ).run(MEMBER2, '妈妈', createHash('sha256').update(MEMBER2_KEY).digest('hex'), 'member', now, now, now);
}

const TODAY = H.todayYmd();
const D = (k: number): string => H.addDaysYmd(TODAY, k);

type InjectRes = { statusCode: number; body: Json | null; raw: string };
async function call(method: 'GET' | 'POST', url: string, payload?: unknown, key: string | null = ADMIN_KEY): Promise<InjectRes> {
  const headers: Record<string, string> = { 'content-type': 'application/json' };
  if (key !== null) headers['x-api-key'] = key;
  const res = await app.inject({
    method,
    url,
    headers,
    ...(payload === undefined ? {} : { payload: JSON.stringify(payload) }),
  });
  let body: Json | null = null;
  try {
    body = res.json() as Json;
  } catch {
    body = null;
  }
  return { statusCode: res.statusCode, body, raw: res.body };
}
function expectStatus(r: InjectRes, status: number, hint: string): Json {
  assert.equal(r.statusCode, status, `${hint}: 期望 HTTP ${status}，实际 ${r.statusCode}，响应 ${r.raw.slice(0, 300)}`);
  return r.body ?? {};
}
const dbRow = (date: string, owner: string = OWNER): Json | undefined =>
  db.prepare('SELECT * FROM daily_metrics WHERE owner_id = ? AND metric_date = ?').get(owner, date) as Json | undefined;

const PNG_B64 =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

/* ========================================================================== */
/* 一、纯函数                                                                  */
/* ========================================================================== */
section('一、纯函数：日期 / 数值 / 睡眠时长 / 范围校验');

await check('normalizeDate：BOM、中文、斜杠/点号/紧凑格式、带时间、Excel 序列号、月日推断、非法日期', () => {
  const t = '2026-12-20';
  const cases: Array<[unknown, string | null]> = [
    ['\uFEFF2026-12-14', '2026-12-14'],
    ['2026/12/14 08:30', '2026-12-14'],
    ['2026.1.5', '2026-01-05'],
    ['2026年3月9日', '2026-03-09'],
    ['20261214', '2026-12-14'],
    ['12/14/2026', '2026-12-14'],
    ['25/12/2026', '2026-12-25'],
    ['2026-12-14T23:30:00Z', '2026-12-14'],
    [46370, '2026-12-14'],
    ['2026-02-30', null],
    ['2026-13-01', null],
    ['not-a-date', null],
    ['', null],
    [null, null],
  ];
  for (const [raw, want] of cases) {
    assert.equal(H.normalizeDate(raw, { today: t }), want, `normalizeDate(${JSON.stringify(raw)})`);
  }
  assert.equal(H.normalizeDate('12月20日', { today: '2026-12-20' }), '2026-12-20', '月日：今天');
  assert.equal(H.normalizeDate('12月20日', { today: '2027-01-05' }), '2026-12-20', '月日：比今天晚视为去年');
});

await check('parseHealthInt：千分位/单位后缀/全角/空值占位/非数字', () => {
  assert.equal(H.parseHealthInt('8,532 步'), 8532);
  assert.equal(H.parseHealthInt('61 次/分'), 61);
  assert.equal(H.parseHealthInt('88分'), 88);
  assert.equal(H.parseHealthInt('１２，０００'), 12000);
  assert.equal(H.parseHealthInt('—'), null);
  assert.equal(H.parseHealthInt('暂无'), null);
  assert.equal(H.parseHealthInt(''), null);
  assert.equal(H.parseHealthInt('abc'), null);
  assert.equal(H.parseHealthInt(null), null);
});

await check('sleepMinutesFromValue：小时/分钟/时长串/hh:mm/小数/越界', () => {
  assert.equal(H.sleepMinutesFromValue('7小时25分'), 445);
  assert.equal(H.sleepMinutesFromValue('7h30m'), 450);
  assert.equal(H.sleepMinutesFromValue('07:30'), 450);
  assert.equal(H.sleepMinutesFromValue('450分钟'), 450);
  assert.equal(H.sleepMinutesFromValue(7.5, 'auto'), 450);
  assert.equal(H.sleepMinutesFromValue(450, 'auto'), 450);
  assert.equal(H.sleepMinutesFromValue('8', 'hour'), 480);
  assert.equal(H.sleepMinutesFromValue('450', 'min'), 450);
  assert.equal(H.sleepMinutesFromValue('7.5小时'), 450);
  assert.equal(H.sleepMinutesFromValue('0分钟'), 0);
  assert.equal(H.sleepMinutesFromValue('25:00'), null);
  assert.equal(H.sleepMinutesFromValue('abc'), null);
  assert.equal(H.sleepMinutesFromValue('25小时'), null);
});

await check('来源优先级：厂商 SDK > CSV 导入 > 截图识图 > 自动 > 手动，共 6 种来源', () => {
  assert.deepEqual([...H.HEALTH_SOURCES].sort(), ['auto', 'csv_import', 'health_connect', 'huawei_health', 'manual', 'screenshot_ai']);
  assert.ok(H.SOURCE_PRIORITY['huawei_health'] > H.SOURCE_PRIORITY['health_connect']);
  assert.ok(H.SOURCE_PRIORITY['health_connect'] > H.SOURCE_PRIORITY['csv_import']);
  assert.ok(H.SOURCE_PRIORITY['csv_import'] > H.SOURCE_PRIORITY['screenshot_ai']);
  assert.ok(H.SOURCE_PRIORITY['screenshot_ai'] > H.SOURCE_PRIORITY['auto']);
  assert.ok(H.SOURCE_PRIORITY['auto'] > H.SOURCE_PRIORITY['manual']);
  assert.equal(H.priorityForSource('csv_import'), 40);
  assert.equal(H.healthSourceLabel('csv_import'), 'CSV 导入');
  assert.equal(H.isHealthSource('huawei_sdk'), false);
});

await check('validateRawHealthRecord：范围/整数/缺指标/非法日期；合法记录其余字段为 null', () => {
  assert.match(H.metricRangeError('steps', 300000) ?? '', /步数/);
  assert.match(H.metricRangeError('resting_hr', 5) ?? '', /静息心率/);
  assert.match(H.metricRangeError('sleep_score', 101) ?? '', /睡眠评分/);
  assert.match(H.metricRangeError('sleep_minutes', 1441) ?? '', /睡眠时长/);
  assert.equal(H.metricRangeError('steps', 8000), null);

  const ok = H.validateRawHealthRecord({ date: '2026-12-01', steps: 8000 });
  assert.equal(ok.errors.length, 0, brief(ok.errors));
  assert.ok(ok.record);
  assert.deepEqual(
    { date: ok.record.date, steps: ok.record.steps, resting_hr: ok.record.resting_hr, sleep_score: ok.record.sleep_score, sleep_minutes: ok.record.sleep_minutes },
    { date: '2026-12-01', steps: 8000, resting_hr: null, sleep_score: null, sleep_minutes: null },
  );

  const empty = H.validateRawHealthRecord({ date: '2026-12-01' });
  assert.equal(empty.record, null);
  assert.match(empty.errors.join('；'), /至少填写一项健康指标/);
  const frac = H.validateRawHealthRecord({ date: '2026-12-01', steps: 8000.5 });
  assert.equal(frac.record, null);
  assert.match(frac.errors.join('；'), /整数/);
  const badDate = H.validateRawHealthRecord({ date: '2026-02-30', steps: 100 });
  assert.equal(badDate.record, null);
  assert.ok(badDate.errors.length > 0);
});

/* ========================================================================== */
/* 二、CSV 解析 + 入库（lib 层，固定历史日期与固定 now）                       */
/* ========================================================================== */
section('二、CSV 解析与入库：BOM/中文表头/多日期格式/跳过原因/跨午夜/缺失不补零');

const csvMain = [
  '\uFEFF华为运动健康 健康数据导出',
  '导出时间：2026-12-20 08:00',
  '日期,步数,静息心率,睡眠评分,睡眠时长(小时),设备',
  '2026/11/02,"8,532 步",61 次/分,88,7.5小时,华为手环 9',
  '2026年11月3日,10230,58,92,07:30,华为手环 9',
  '20261104,0,62,0,0分钟,华为手环 9',
  '2026.11.05,abc,60,80,7小时,华为手环 9',
  '2026-11-06,,,,,华为手环 9',
  '2026-11-07,5000,,81,,华为手环 9',
].join('\r\n');

await check('parseHealthCsv：6 条数据行，2 行跳过（invalid_value / empty），行号与表格一致', () => {
  const parsed = H.parseHealthCsv(csvMain, { now: '2026-11-08T00:00:00.000Z', device: '华为手环 9' });
  assert.equal(parsed.total, 6);
  assert.equal(parsed.rows.length, 6);
  const skipped = parsed.rows.filter((r) => r.skip);
  assert.deepEqual(skipped.map((r) => [r.row, r.skip?.code]), [
    [7, 'invalid_value'],
    [8, 'empty'],
  ]);
  const r4 = parsed.rows[0]!;
  assert.ok(r4.record);
  assert.equal(r4.row, 4);
  assert.equal(r4.date, '2026-11-02');
  assert.deepEqual(
    { steps: r4.record.steps, resting_hr: r4.record.resting_hr, sleep_score: r4.record.sleep_score, sleep_minutes: r4.record.sleep_minutes },
    { steps: 8532, resting_hr: 61, sleep_score: 88, sleep_minutes: 450 },
  );
  assert.equal(r4.record.source, 'csv_import');
  assert.equal(r4.record.source_device, '华为手环 9');
  const r5 = parsed.rows[1]!;
  assert.equal(r5.date, '2026-11-03', '中文年月日 + 07:30 小时列 → 11-03 / 450');
  assert.equal(r5.record?.sleep_minutes, 450);
  assert.equal(parsed.rows[2]!.date, '2026-11-04', '紧凑日期 YYYYMMDD');
  assert.equal(parsed.rows[4]!.date, '2026-11-06');
  assert.equal(parsed.rows[4]!.skip?.code, 'empty');
  assert.equal(parsed.rows[5]!.date, '2026-11-07');
  assert.equal(parsed.rows[5]!.record?.steps, 5000);
  assert.equal(parsed.rows[5]!.record?.resting_hr, null);
  assert.equal(parsed.rows[5]!.record?.sleep_score, 81);
  assert.equal(parsed.rows[5]!.record?.sleep_minutes, null);
});

await check('parseHealthCsv：制表符/分号分隔、英文表头、缺列/空内容抛 HealthCsvError', () => {
  const tab = H.parseHealthCsv('日期\t睡眠时长\n2026-11-02\t7小时30分', {});
  assert.equal(tab.rows[0]?.record?.sleep_minutes, 450);
  const semi = H.parseHealthCsv('date;steps;resting_hr;sleep_score\n2026-11-02;8000;60;85', {});
  assert.equal(semi.rows[0]?.record?.steps, 8000);
  assert.equal(semi.rows[0]?.record?.resting_hr, 60);
  assert.equal(semi.rows[0]?.record?.sleep_score, 85);
  assert.equal(semi.rows[0]?.record?.source_device, 'CSV 文件');
  assert.throws(() => H.parseHealthCsv('a,b\n1,2', {}), H.HealthCsvError, '无日期列/指标列');
  assert.throws(() => H.parseHealthCsv('日期,备注\n2026-11-02,x', {}), H.HealthCsvError, '缺健康指标列');
  assert.throws(() => H.parseHealthCsv('  \uFEFF \n', {}), H.HealthCsvError, '空内容');
  const badDate = H.parseHealthCsv('日期,步数\n2026-02-30,5000', {});
  assert.equal(badDate.rows[0]?.skip?.code, 'invalid_date');
});

let summary1: Json = {};
await check('importHealthCsv：4 条新增 + 2 条跳过，日期升序去重，sleep_duration_min 同步写入', () => {
  summary1 = H.importHealthCsv(db, OWNER, csvMain, { now: '2026-12-20T10:00:00.000Z', device: '华为手环 9' }) as unknown as Json;
  assert.deepEqual(
    { total: summary1.total, inserted: summary1.inserted, updated: summary1.updated, merged: summary1.merged, skipped: summary1.skipped },
    { total: 6, inserted: 4, updated: 0, merged: 0, skipped: 2 },
  );
  assert.deepEqual(summary1.dates, ['2026-11-02', '2026-11-03', '2026-11-04', '2026-11-07']);
  assert.deepEqual(summary1.skipped_rows.map((s: Json) => [s.row, s.code]), [
    [7, 'invalid_value'],
    [8, 'empty'],
  ]);
  assert.equal(summary1.source, 'csv_import');
  assert.equal(typeof summary1.skipped_rows[0].reason, 'string');
  assert.ok(summary1.skipped_rows[0].reason.length > 0);
  // 旧字段同步：sleep_duration_min 与 sleep_minutes 同值
  assert.equal(dbRow('2026-11-02')?.['sleep_duration_min'], 450);
  assert.equal(dbRow('2026-11-02')?.['sleep_minutes'], 450);
  assert.equal(dbRow('2026-11-02')?.['source_priority'], 40);
  assert.equal(dbRow('2026-11-02')?.['recorded_at'], '2026-12-20T10:00:00.000Z');
  // 跳过的行没有落库
  assert.equal(dbRow('2026-11-05'), undefined);
  assert.equal(dbRow('2026-11-06'), undefined);
});

await check('跨午夜睡眠：23:40 → 次日 07:05（醒来时间列）归属醒来日 2026-11-01，前一日不产生行', () => {
  const csv = ['睡眠开始时间,醒来时间,睡眠时长', '2026-10-31 23:40,2026-11-01 07:05,7小时25分'].join('\n');
  const parsed = H.parseHealthCsv(csv, {});
  assert.equal(parsed.total, 1);
  assert.equal(parsed.rows[0]?.date, '2026-11-01');
  assert.equal(parsed.rows[0]?.record?.sleep_minutes, 445);
  const s = H.importHealthCsv(db, OWNER, csv, { now: '2026-12-20T10:00:00.000Z', device: '华为手环 9' }) as unknown as Json;
  assert.deepEqual({ inserted: s.inserted, skipped: s.skipped, dates: s.dates }, { inserted: 1, skipped: 0, dates: ['2026-11-01'] });
  assert.equal(dbRow('2026-11-01')?.['sleep_minutes'], 445);
  assert.equal(dbRow('2026-11-01')?.['sleep_duration_min'], 445);
  assert.equal(dbRow('2026-10-31'), undefined, '睡眠开始日不产生记录');
  const oct = H.listHealthDays(db, OWNER, '2026-10-25', '2026-10-31');
  assert.equal(oct.length, 0);
  // 跨午夜 CSV 的另一形式：只有「日期」列但值是醒来时间戳
  const p2 = H.parseHealthCsv('日期,睡眠时长\n2026-10-31 23:40,7小时\n2026-11-01 07:05,6小时30分', {});
  assert.equal(p2.rows[0]?.date, '2026-10-31');
  assert.equal(p2.rows[1]?.date, '2026-11-01', '带时间戳的日期列取书写日期');
});

await check('缺失日不补零 + 真实 0 保留：listHealthDays 只返回真实存在的行', () => {
  const days = H.listHealthDays(db, OWNER, '2026-11-01', '2026-11-08');
  assert.deepEqual(days.map((d) => d.date), ['2026-11-01', '2026-11-02', '2026-11-03', '2026-11-04', '2026-11-07']);
  const byDate = new Map(days.map((d) => [d.date, d]));
  const d01 = byDate.get('2026-11-01')!;
  assert.deepEqual(
    { steps: d01.steps, resting_hr: d01.resting_hr, sleep_score: d01.sleep_score, sleep_minutes: d01.sleep_minutes },
    { steps: null, resting_hr: null, sleep_score: null, sleep_minutes: 445 },
    '只有睡眠的日期，其它指标为 null 而非 0',
  );
  assert.equal(d01.source, 'csv_import');
  assert.equal(d01.source_label, 'CSV 导入');
  assert.equal(d01.source_device, '华为手环 9');
  assert.equal(d01.source_priority, 40);
  const d02 = byDate.get('2026-11-02')!;
  assert.deepEqual(
    { steps: d02.steps, resting_hr: d02.resting_hr, sleep_score: d02.sleep_score, sleep_minutes: d02.sleep_minutes },
    { steps: 8532, resting_hr: 61, sleep_score: 88, sleep_minutes: 450 },
  );
  const d03 = byDate.get('2026-11-03')!;
  assert.deepEqual(
    { steps: d03.steps, resting_hr: d03.resting_hr, sleep_score: d03.sleep_score, sleep_minutes: d03.sleep_minutes },
    { steps: 10230, resting_hr: 58, sleep_score: 92, sleep_minutes: 450 },
  );
  const d04 = byDate.get('2026-11-04')!;
  assert.deepEqual(
    { steps: d04.steps, resting_hr: d04.resting_hr, sleep_score: d04.sleep_score, sleep_minutes: d04.sleep_minutes },
    { steps: 0, resting_hr: 62, sleep_score: 0, sleep_minutes: 0 },
    '真实录入的 0 要保留',
  );
  const d07 = byDate.get('2026-11-07')!;
  assert.deepEqual(
    { steps: d07.steps, resting_hr: d07.resting_hr, sleep_score: d07.sleep_score, sleep_minutes: d07.sleep_minutes },
    { steps: 5000, resting_hr: null, sleep_score: 81, sleep_minutes: null },
  );
  for (const missing of ['2026-11-05', '2026-11-06', '2026-11-08']) {
    assert.equal(byDate.has(missing), false, `${missing} 是缺失日，不应补零`);
    assert.equal(dbRow(missing), undefined, `${missing} 不应有行`);
  }
  // 全空健康指标的旧行（只有屏幕时间/作息）不应出现在健康时间线
  db.prepare(
    `INSERT INTO daily_metrics (owner_id, metric_date, screen_time_min, source, source_priority, created_at, updated_at)
     VALUES (?,?,?,?,?,?,?)`,
  ).run(OWNER, '2026-11-08', 120, 'auto', 20, '2026-11-09T00:00:00.000Z', '2026-11-09T00:00:00.000Z');
  const after = H.listHealthDays(db, OWNER, '2026-11-01', '2026-11-08');
  assert.equal(after.some((d) => d.date === '2026-11-08'), false, '无任何健康指标的旧行不返回');
  db.prepare('DELETE FROM daily_metrics WHERE owner_id=? AND metric_date=?').run(OWNER, '2026-11-08');
});

await check('软删后复活：同一 (owner, date) 重新 upsert 不触发主键冲突，deleted_at 清空', () => {
  db.prepare(`UPDATE daily_metrics SET deleted_at = ? WHERE owner_id = ? AND metric_date = ?`).run('2026-12-01T00:00:00.000Z', OWNER, '2026-11-07');
  assert.equal(H.listHealthDays(db, OWNER, '2026-11-07', '2026-11-07').length, 0);
  const out = H.upsertHealthRecord(db, OWNER, {
    date: '2026-11-07', steps: 5000, resting_hr: 59, sleep_score: 81, sleep_minutes: null,
    source: 'manual', source_device: null, recorded_at: null,
  }, '2026-12-20T10:30:00.000Z');
  assert.equal(out.action, 'inserted');
  const row = dbRow('2026-11-07');
  assert.equal(row?.['deleted_at'], null);
  assert.equal(row?.['resting_hr'], 59);
  assert.equal(row?.['steps'], 5000);
  assert.equal(H.listHealthDays(db, OWNER, '2026-11-07', '2026-11-07').length, 1);
});

/* ========================================================================== */
/* 三、旧库迁移                                                                */
/* ========================================================================== */
section('三、旧库迁移：旧 daily_metrics（无新列、source CHECK 仅 auto/manual）幂等升级');

await check('migrateDailyMetrics：补列 + 放宽 source CHECK + 保留旧值 + 回填 source_priority + 可重复执行', () => {
  const mem = new BetterSqlite3(':memory:');
  try {
    mem.exec(`
      CREATE TABLE members (id TEXT PRIMARY KEY);
      INSERT INTO members (id) VALUES ('u1');
      CREATE TABLE daily_metrics (
        owner_id          TEXT NOT NULL,
        metric_date       TEXT NOT NULL,
        sleep_start       TEXT,
        sleep_end         TEXT,
        sleep_duration_min INTEGER,
        screen_time_min   INTEGER,
        top_apps_json     TEXT,
        source            TEXT NOT NULL DEFAULT 'auto' CHECK (source IN ('auto','manual')),
        created_at        TEXT NOT NULL,
        updated_at        TEXT NOT NULL,
        deleted_at        TEXT,
        PRIMARY KEY (owner_id, metric_date)
      );
    `);
    mem.prepare(`INSERT INTO daily_metrics (owner_id, metric_date, sleep_duration_min, screen_time_min, source, created_at, updated_at)
      VALUES (?,?,?,?,?,?,?)`).run('u1', '2026-11-29', 400, 90, 'auto', '2026-11-30T00:00:00.000Z', '2026-11-30T00:00:00.000Z');
    mem.prepare(`INSERT INTO daily_metrics (owner_id, metric_date, sleep_duration_min, source, created_at, updated_at)
      VALUES (?,?,?,?,?,?)`).run('u1', '2026-11-30', 420, 'manual', '2026-11-30T00:00:00.000Z', '2026-11-30T00:00:00.000Z');
    // 旧 CHECK 必须拒绝 csv_import
    assert.throws(() => mem.prepare(`INSERT INTO daily_metrics (owner_id, metric_date, source, created_at, updated_at) VALUES (?,?,?,?,?)`).run('u1', '2026-12-01', 'csv_import', 'x', 'x'));

    migrateDailyMetrics(mem as any);
    const cols = (mem.prepare('PRAGMA table_info(daily_metrics)').all() as Json[]).map((c) => c['name']);
    for (const c of ['steps', 'resting_hr', 'sleep_score', 'sleep_minutes', 'source_device', 'source_priority', 'recorded_at', 'change_seq']) {
      assert.ok(cols.includes(c), `迁移后缺少列 ${c}`);
    }
    assert.equal(mem.prepare('SELECT COUNT(*) AS n FROM daily_metrics WHERE owner_id = ?').get('u1')?.['n'], 2, '旧行保留');
    const autoRow = mem.prepare(`SELECT * FROM daily_metrics WHERE metric_date = ?`).get('2026-11-29') as Json;
    assert.equal(autoRow['sleep_duration_min'], 400);
    assert.equal(autoRow['screen_time_min'], 90);
    assert.equal(autoRow['source'], 'auto');
    assert.equal(autoRow['source_priority'], 20, '旧 auto 行回填优先级 20');
    assert.equal(autoRow['steps'], null);
    const manualRow = mem.prepare(`SELECT * FROM daily_metrics WHERE metric_date = ?`).get('2026-11-30') as Json;
    assert.equal(manualRow['sleep_duration_min'], 420);
    assert.equal(manualRow['source'], 'manual');
    assert.equal(manualRow['source_priority'], 10, '旧 manual 行回填优先级 10');

    // 新 CHECK 接受 csv_import；幂等再跑一次不丢数据
    mem.prepare(`INSERT INTO daily_metrics (owner_id, metric_date, source, source_priority, steps, created_at, updated_at) VALUES (?,?,?,?,?,?,?)`)
      .run('u1', '2026-12-01', 'csv_import', 40, 8000, 'x', 'x');
    migrateDailyMetrics(mem as any);
    assert.equal((mem.prepare('SELECT COUNT(*) AS n FROM daily_metrics').get() as Json)['n'], 3, '重复迁移幂等');
    const days = H.listHealthDays(mem as any, 'u1', '2026-11-01', '2026-11-30');
    assert.deepEqual(days.map((d) => [d.date, d.sleep_minutes, d.source, d.source_priority]), [
      ['2026-11-29', 400, 'auto', 20],
      ['2026-11-30', 420, 'manual', 10],
    ]);
    // 迁移后的旧行上可以正常走优先级 upsert
    const out = H.upsertHealthRecord(mem as any, 'u1', {
      date: '2026-11-30', steps: 9000, resting_hr: null, sleep_score: null, sleep_minutes: null,
      source: 'csv_import', source_device: '华为手环 9', recorded_at: null,
    }, '2026-12-20T10:00:00.000Z');
    assert.equal(out.action, 'updated');
    const after = mem.prepare(`SELECT * FROM daily_metrics WHERE metric_date = ?`).get('2026-11-30') as Json;
    assert.equal(after['steps'], 9000);
    assert.equal(after['sleep_minutes'], 420, 'CSV 未给睡眠时长 → 保留旧 sleep_duration_min 并回填 sleep_minutes');
    assert.equal(after['source'], 'csv_import');
  } finally {
    mem.close();
  }
});

/* ========================================================================== */
/* 四、来源优先级冲突（lib 层，admin，2026-11-10..18 独立日期）                 */
/* ========================================================================== */
section('四、来源优先级冲突：厂商 SDK > CSV > 截图 > 自动 > 手动；同优先级按时间；低优先级只补空');

function rec(
  date: string,
  source: any,
  values: Partial<Pick<H.HealthRecordInput, 'steps' | 'resting_hr' | 'sleep_score' | 'sleep_minutes'>>,
  extra: Partial<Pick<H.HealthRecordInput, 'source_device' | 'recorded_at'>> = {},
): H.HealthRecordInput {
  return {
    date,
    steps: values.steps ?? null,
    resting_hr: values.resting_hr ?? null,
    sleep_score: values.sleep_score ?? null,
    sleep_minutes: values.sleep_minutes ?? null,
    source,
    source_device: extra.source_device ?? null,
    recorded_at: extra.recorded_at ?? null,
  };
}
const T0 = '2026-12-20T08:00:00.000Z';
const T1 = '2026-12-20T09:00:00.000Z';
const T_LATE = '2030-01-01T00:00:00.000Z';

await check('厂商 SDK 行：低优先级 CSV（即使时间更新）不覆盖，skipped/lower_priority', () => {
  const d = '2026-11-10';
  const p1 = H.upsertHealthRecord(db, OWNER, rec(d, 'huawei_health', { steps: 8000, resting_hr: 60, sleep_score: 85, sleep_minutes: 450 }, { source_device: '华为手环 9', recorded_at: T0 }), T0);
  assert.equal(p1.action, 'inserted');
  const p2 = H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 9999, resting_hr: 99, sleep_score: 11, sleep_minutes: 60 }, { source_device: 'CSV 文件', recorded_at: T_LATE }), '2026-12-21T00:00:00.000Z');
  assert.equal(p2.action, 'skipped');
  assert.equal(p2.code, 'lower_priority');
  assert.equal(p2.source, 'huawei_health');
  const row = dbRow(d)!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['source'], row['source_device'], row['source_priority']], [8000, 60, 85, 450, 'huawei_health', '华为手环 9', 60]);
  assert.equal(row['recorded_at'], T0, '被跳过时不改 recorded_at');
});

await check('低优先级来源只补 NULL 字段（merged/filled_missing），保留原来源/设备/recorded_at', () => {
  const d = '2026-11-11';
  H.upsertHealthRecord(db, OWNER, rec(d, 'huawei_health', { steps: 12000, resting_hr: 55 }, { source_device: '华为手环 9', recorded_at: T0 }), T0);
  const out = H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 1, resting_hr: 200, sleep_score: 90, sleep_minutes: 430 }, { source_device: 'CSV 文件', recorded_at: T_LATE }), '2026-12-21T00:00:00.000Z');
  assert.equal(out.action, 'merged');
  assert.equal(out.code, 'filled_missing');
  assert.equal(out.source, 'huawei_health');
  const row = dbRow(d)!;
  assert.deepEqual(
    [row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['sleep_duration_min'], row['source'], row['source_device'], row['source_priority'], row['recorded_at']],
    [12000, 55, 90, 430, 430, 'huawei_health', '华为手环 9', 60, T0],
  );
});

await check('同优先级（CSV vs CSV）：记录时间更新 → updated；更旧 → skipped/older_conflict；相同数据 → unchanged', () => {
  const d = '2026-11-12';
  H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 5000, resting_hr: 62, sleep_score: 70, sleep_minutes: 400 }, { source_device: '华为手环 9', recorded_at: T0 }), T0);
  // 人工即使 recorded_at 更晚，优先级低也不能覆盖
  const m = H.upsertHealthRecord(db, OWNER, rec(d, 'manual', { steps: 5555, resting_hr: 65, sleep_score: 75, sleep_minutes: 410 }, { recorded_at: T_LATE }), '2026-12-21T00:00:00.000Z');
  assert.equal(m.action, 'skipped');
  assert.equal(m.code, 'lower_priority');
  // 同优先级、时间更新 → 覆盖非空字段，空字段保留原值，设备缺失沿用
  const n = H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 5200 }, { recorded_at: T1 }), T1);
  assert.equal(n.action, 'updated');
  let row = dbRow(d)!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['source'], row['source_device'], row['recorded_at']], [5200, 62, 70, 400, 'csv_import', '华为手环 9', T1]);
  // 相同优先级、时间更旧 → 不改任何字段
  const o = H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 9999, resting_hr: 50, sleep_score: 50, sleep_minutes: 300 }, { recorded_at: T0 }), T0);
  assert.equal(o.action, 'skipped');
  assert.equal(o.code, 'older_conflict');
  row = dbRow(d)!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['recorded_at']], [5200, 62, 70, 400, T1]);
  // 相同优先级、时间相同或更新但值完全相同 → unchanged
  const same = H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 5200, resting_hr: 62, sleep_score: 70, sleep_minutes: 400 }, { recorded_at: T1 }), T1);
  assert.equal(same.action, 'skipped');
  assert.equal(same.code, 'unchanged');
  assert.match(same.reason ?? '', /数据无变化/);
});

await check('人工补空字段（merged），保持 CSV 来源与 recorded_at；跨来源被覆盖时旧设备名清空', () => {
  // 人工补空
  const d1 = '2026-11-13';
  H.upsertHealthRecord(db, OWNER, rec(d1, 'csv_import', { steps: 6000 }, { recorded_at: T0 }), T0);
  const fill = H.upsertHealthRecord(db, OWNER, rec(d1, 'manual', { steps: 1, resting_hr: 59, sleep_minutes: 420 }, { recorded_at: T_LATE }), '2026-12-21T00:00:00.000Z');
  assert.equal(fill.action, 'merged');
  assert.equal(fill.code, 'filled_missing');
  const r1 = dbRow(d1)!;
  assert.deepEqual([r1['steps'], r1['resting_hr'], r1['sleep_score'], r1['sleep_minutes'], r1['source'], r1['source_priority'], r1['recorded_at']], [6000, 59, null, 420, 'csv_import', 40, T0]);

  // 高优先级覆盖：CSV → 华为运动健康，未带设备名时清空旧设备
  const d2 = '2026-11-14';
  H.upsertHealthRecord(db, OWNER, rec(d2, 'csv_import', { steps: 100, resting_hr: 70, sleep_score: 60, sleep_minutes: 300 }, { source_device: 'HUAWEI Band 9', recorded_at: T0 }), T0);
  const up = H.upsertHealthRecord(db, OWNER, rec(d2, 'huawei_health', { steps: 8800, sleep_minutes: 440 }, { source_device: null, recorded_at: T1 }), T1);
  assert.equal(up.action, 'updated');
  const r2 = dbRow(d2)!;
  assert.deepEqual([r2['steps'], r2['resting_hr'], r2['sleep_score'], r2['sleep_minutes'], r2['source'], r2['source_device'], r2['source_priority'], r2['recorded_at']], [8800, 70, 60, 440, 'huawei_health', null, 60, T1]);
});

await check('health_connect（50）介于厂商 SDK 与 CSV 之间；CSV 不能覆盖它，SDK 可以覆盖它', () => {
  const d = '2026-11-15';
  H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 2000, resting_hr: 72, sleep_score: 55, sleep_minutes: 380 }, { source_device: 'CSV 文件', recorded_at: T0 }), T0);
  const hc = H.upsertHealthRecord(db, OWNER, rec(d, 'health_connect', { steps: 9500 }, { source_device: '小米手环 9', recorded_at: T0 }), T0);
  assert.equal(hc.action, 'updated');
  let row = dbRow(d)!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['source'], row['source_device'], row['source_priority']], [9500, 72, 55, 380, 'health_connect', '小米手环 9', 50]);
  const csv = H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 1, resting_hr: 80 }, { recorded_at: T_LATE }), '2026-12-21T00:00:00.000Z');
  assert.equal(csv.action, 'skipped');
  assert.equal(csv.code, 'lower_priority');
  row = dbRow(d)!;
  assert.equal(row['steps'], 9500);
  const sdk = H.upsertHealthRecord(db, OWNER, rec(d, 'huawei_health', { steps: 9800, resting_hr: null, sleep_score: null, sleep_minutes: null }, { source_device: '华为手环 9', recorded_at: T1 }), T1);
  assert.equal(sdk.action, 'updated');
  row = dbRow(d)!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['source'], row['source_device'], row['source_priority']], [9800, 72, 'huawei_health', '华为手环 9', 60]);
});

await check('截图识图（30）高于人工（10）、低于 CSV（40）：人工被覆盖、截图仅能补 CSV 的空字段', () => {
  const d = '2026-11-16';
  H.upsertHealthRecord(db, OWNER, rec(d, 'manual', { steps: 3000, resting_hr: 68, sleep_score: 75, sleep_minutes: 390 }, { recorded_at: T_LATE }), '2026-12-21T00:00:00.000Z');
  const ai = H.upsertHealthRecord(db, OWNER, rec(d, 'screenshot_ai', { steps: 3100, resting_hr: 66, sleep_score: null, sleep_minutes: 400 }, { recorded_at: T0 }), T0);
  assert.equal(ai.action, 'updated');
  let row = dbRow(d)!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['source'], row['source_priority']], [3100, 66, 75, 400, 'screenshot_ai', 30]);
  // CSV 覆盖截图行，但 CSV 只带步数 → 其它字段保留截图的
  const csv = H.upsertHealthRecord(db, OWNER, rec(d, 'csv_import', { steps: 3200 }, { recorded_at: T0 }), T0);
  assert.equal(csv.action, 'updated');
  row = dbRow(d)!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['source'], row['source_priority']], [3200, 66, 75, 400, 'csv_import', 40]);
  // 截图只能补 CSV 的空字段
  const d2 = '2026-11-17';
  H.upsertHealthRecord(db, OWNER, rec(d2, 'csv_import', { steps: 7000 }, { recorded_at: T0 }), T0);
  const ai2 = H.upsertHealthRecord(db, OWNER, rec(d2, 'screenshot_ai', { steps: 9999, sleep_score: 82, sleep_minutes: 450 }, { recorded_at: T1 }), T1);
  assert.equal(ai2.action, 'merged');
  assert.equal(ai2.code, 'filled_missing');
  assert.equal(ai2.source, 'csv_import');
  const r2 = dbRow(d2)!;
  assert.deepEqual(
    [r2['steps'], r2['resting_hr'], r2['sleep_score'], r2['sleep_minutes'], r2['source'], r2['source_priority'], r2['recorded_at']],
    [7000, null, 82, 450, 'csv_import', 40, T0],
    '截图识图值只补 CSV 的空字段，不覆盖步数/来源/记录时间',
  );
});

/* ========================================================================== */
/* 五、HTTP：鉴权 / 查询 / 导入 / 补录 / latest                                */
/* ========================================================================== */
section('五、HTTP：鉴权、查询、导入统计、手动补录、latest、错误码');

await check('鉴权：无 key / 错 key 401；GET /api/health/daily 返回已导入的 11 月数据（5 天，缺失日不出现）', async () => {
  const noKey = await call('GET', '/api/health/daily?from=2026-11-01&to=2026-11-08', undefined, null);
  assert.equal(noKey.statusCode, 401);
  const badKey = await call('GET', '/api/health/daily', undefined, 'wrong-key-000000');
  assert.equal(badKey.statusCode, 401);
  const r = await call('GET', '/api/health/daily?from=2026-11-01&to=2026-11-08');
  const b = expectStatus(r, 200, 'daily');
  assert.equal(b['from'], '2026-11-01');
  assert.equal(b['to'], '2026-11-08');
  assert.equal(b['count'], 5);
  assert.equal(typeof b['llm_configured'], 'boolean', 'llm_configured 只作提示，取决于运行环境是否配置了大模型');
  assert.deepEqual(b['days'].map((d: Json) => d.date), ['2026-11-01', '2026-11-02', '2026-11-03', '2026-11-04', '2026-11-07']);
  const d04 = b['days'][3];
  assert.equal(d04.date, '2026-11-04');
  assert.strictEqual(d04.steps, 0, '真实 0 原样返回（不是 null/缺字段）');
  assert.strictEqual(d04.sleep_score, 0);
  assert.strictEqual(d04.sleep_minutes, 0);
  // 11-07 这一行在第二节"软删后复活"用例里以 resting_hr 59 / sleep_score 81 重新 upsert 过
  const d07 = b['days'][4];
  assert.strictEqual(d07.resting_hr, 59);
  assert.strictEqual(d07.sleep_score, 81);
  assert.strictEqual(d07.steps, 5000);
  assert.strictEqual(d07.sleep_minutes, null, '未提供的睡眠时长保持 null（不是 0）');
  for (const d of b['days']) {
    for (const k of ['steps', 'resting_hr', 'sleep_score', 'sleep_minutes']) assert.ok(k in d, `day 缺少字段 ${k}`);
  }
  assert.equal(b['days'].some((d: Json) => ['2026-11-05', '2026-11-06', '2026-11-08'].includes(d.date)), false);
});

await check('查询参数校验：非法日期 400 invalid_date、from>to 400 invalid_range、跨度过大 400 range_too_large、days=0 400', async () => {
  let b = expectStatus(await call('GET', '/api/health/daily?from=bad&to=2026-11-08'), 400, 'from=bad');
  assert.equal(b['error'], 'invalid_date');
  b = expectStatus(await call('GET', '/api/health/daily?from=2026-11-08&to=2026-11-01'), 400, 'from>to');
  assert.equal(b['error'], 'invalid_range');
  b = expectStatus(await call('GET', '/api/health/daily?from=2025-01-01&to=2026-12-31'), 400, 'range too large');
  assert.equal(b['error'], 'range_too_large');
  b = expectStatus(await call('GET', '/api/health/daily?days=0'), 400, 'days=0');
  assert.equal(b['error'], 'invalid_body');
  b = expectStatus(await call('GET', '/api/health/latest?on_or_before=2026-99-99'), 400, 'bad on_or_before');
  assert.equal(b['error'], 'invalid_date');
});

await check('POST /api/health/records：手动补录插入（最近 7 天窗口用 D(-3)），返回 outcome+day', async () => {
  const r = await call('POST', '/api/health/records', { date: D(-3), steps: 6000, resting_hr: 64, sleep_score: 80, sleep_minutes: 420 });
  const b = expectStatus(r, 200, 'manual insert');
  assert.equal(b['outcome'].action, 'inserted');
  assert.equal(b['outcome'].source, 'manual');
  assert.equal(b['outcome'].date, D(-3));
  assert.equal(b['day'].date, D(-3));
  assert.equal(b['day'].steps, 6000);
  assert.equal(b['day'].resting_hr, 64);
  assert.equal(b['day'].sleep_score, 80);
  assert.equal(b['day'].sleep_minutes, 420);
  assert.equal(b['day'].source, 'manual');
  assert.equal(b['day'].source_label, '手动录入');
  assert.equal(b['day'].source_priority, 10);
  assert.equal(b['day'].source_device, null);
  assert.equal(dbRow(D(-3))?.['sleep_duration_min'], 420, '旧列 sleep_duration_min 同步');
});

await check('截图识图结果（source=screenshot_ai）可经 /records 保存；优先于人工、低于 CSV', async () => {
  // D(-2) 先人工录入
  let b = expectStatus(await call('POST', '/api/health/records', { date: D(-2), steps: 7500, sleep_minutes: 400 }), 200, 'manual D(-2)');
  assert.equal(b['outcome'].action, 'inserted');
  // 同一天截图识图结果覆盖人工
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-2), source: 'screenshot_ai', steps: 7600, resting_hr: 66, sleep_score: 86, sleep_minutes: 410 }), 200, 'screenshot D(-2)');
  assert.equal(b['outcome'].action, 'updated');
  assert.equal(b['outcome'].source, 'screenshot_ai');
  assert.equal(b['day'].steps, 7600);
  assert.equal(b['day'].source, 'screenshot_ai');
  assert.equal(b['day'].source_priority, 30);
  assert.equal(b['day'].resting_hr, 66);
});

await check('POST /api/health/import：CSV 覆盖人工（priority 40>10/30）；返回统计与 skipped_rows（冲突原因）', async () => {
  // D(-2)：CSV 完整数据覆盖截图行
  const csvD2 = `date,steps,resting_hr,sleep_score,sleep_minutes\n${D(-2)},7777,66,85,410\n`;
  let b = expectStatus(await call('POST', '/api/health/import', { csv: csvD2, device: '华为手环 9' }), 200, 'import D(-2)');
  assert.deepEqual({ inserted: b['inserted'], updated: b['updated'], skipped: b['skipped'], total: b['total'] }, { inserted: 0, updated: 1, skipped: 0, total: 1 });
  assert.equal(b['source'], 'csv_import');
  assert.equal(b['source_label'], 'CSV 导入');
  assert.equal(b['dates'][0], D(-2));
  const row = dbRow(D(-2))!;
  assert.deepEqual([row['steps'], row['resting_hr'], row['sleep_score'], row['sleep_minutes'], row['source'], row['source_priority'], row['source_device']], [7777, 66, 85, 410, 'csv_import', 40, '华为手环 9']);

  // 人工再补 → 低优先级跳过，skipped_rows 带原因
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-2), steps: 1111 }), 200, 'manual lower D(-2)');
  assert.equal(b['outcome'].action, 'skipped');
  assert.equal(b['outcome'].code, 'lower_priority');
  assert.equal(b['day'].steps, 7777, '人工低优先级没有覆盖 CSV');
  assert.equal(b['day'].source, 'csv_import');

  // D(-1)：CSV 只有步数
  const csvD1 = `date,steps\n${D(-1)},4000\n`;
  b = expectStatus(await call('POST', '/api/health/import', { csv: csvD1 }), 200, 'import D(-1)');
  assert.equal(b['inserted'], 1);
  assert.equal(dbRow(D(-1))?.['source_device'], 'CSV 文件', '未给 device 时用默认设备标签');
  // D(-4)：导入 → 同 CSV 再导（数据无变化 unchanged）→ 更新 → 带更旧 recorded_at 的冲突 older_conflict
  const csvD4a = `date,steps,resting_hr\n${D(-4)},3000,70\n`;
  b = expectStatus(await call('POST', '/api/health/import', { csv: csvD4a }), 200, 'import D(-4) #1');
  assert.equal(b['inserted'], 1);
  b = expectStatus(await call('POST', '/api/health/import', { csv: csvD4a }), 200, 'import D(-4) #2');
  assert.deepEqual({ inserted: b['inserted'], updated: b['updated'], skipped: b['skipped'] }, { inserted: 0, updated: 0, skipped: 1 });
  assert.equal(b['outcomes'][0].code, 'unchanged');
  assert.deepEqual(b['skipped_rows'].map((s: Json) => s.code), ['unchanged']);
  b = expectStatus(await call('POST', '/api/health/import', { csv: `date,steps,resting_hr\n${D(-4)},3500,70\n` }), 200, 'import D(-4) #3');
  assert.equal(b['updated'], 1);
  b = expectStatus(await call('POST', '/api/health/import', { csv: `date,steps,resting_hr,recorded_at\n${D(-4)},2800,75,2020-01-01T00:00:00Z\n` }), 200, 'import D(-4) older');
  assert.equal(b['skipped'], 1);
  assert.equal(b['outcomes'][0].code, 'older_conflict');
  assert.deepEqual(b['skipped_rows'].map((s: Json) => [s.row, s.code]), [[2, 'older_conflict']]);
  assert.ok(String(b['skipped_rows'][0].reason).includes('记录时间更早'));
  const r4 = dbRow(D(-4))!;
  assert.deepEqual([r4['steps'], r4['resting_hr']], [3500, 70]);

  // D(-5)：带 device 的一条 CSV（写入默认近 7 天窗口）
  b = expectStatus(await call('POST', '/api/health/import', { csv: `date,steps,resting_hr\n${D(-5)},9300,61\n`, device: '华为手环 9' }), 200, 'import D(-5)');
  assert.equal(b['inserted'], 1);
  assert.equal(dbRow(D(-5))?.['source_device'], '华为手环 9');
});

await check('低优先级只补空：D(-1) 人工补静息心率、截图补睡眠时长 → merged；再覆盖步数被跳过', async () => {
  let b = expectStatus(await call('POST', '/api/health/records', { date: D(-1), resting_hr: 58 }), 200, 'manual fill D(-1)');
  assert.equal(b['outcome'].action, 'merged');
  assert.equal(b['outcome'].code, 'filled_missing');
  assert.equal(b['outcome'].source, 'csv_import');
  assert.deepEqual([b['day'].steps, b['day'].resting_hr, b['day'].sleep_score, b['day'].sleep_minutes, b['day'].source], [4000, 58, null, null, 'csv_import']);

  b = expectStatus(await call('POST', '/api/health/records', { date: D(-1), source: 'screenshot_ai', steps: 12000, sleep_minutes: 460 }), 200, 'screenshot fill D(-1)');
  assert.equal(b['outcome'].action, 'merged');
  assert.equal(b['outcome'].code, 'filled_missing');
  assert.equal(b['outcome'].source, 'csv_import');
  assert.equal(b['outcome'].source_label, 'CSV 导入');
  assert.deepEqual([b['day'].steps, b['day'].resting_hr, b['day'].sleep_score, b['day'].sleep_minutes, b['day'].source, b['day'].source_priority, b['day'].source_device], [4000, 58, null, 460, 'csv_import', 40, 'CSV 文件']);
  assert.equal(dbRow(D(-1))?.['sleep_duration_min'], 460, '补齐的 sleep_minutes 同步旧列');

  b = expectStatus(await call('POST', '/api/health/records', { date: D(-1), source: 'screenshot_ai', steps: 13000 }), 200, 'screenshot lower D(-1)');
  assert.equal(b['outcome'].action, 'skipped');
  assert.equal(b['outcome'].code, 'lower_priority');
  assert.equal(b['day'].steps, 4000);
  // DB 只有 1 行（没有因多来源重复插入）
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM daily_metrics WHERE owner_id=? AND metric_date=?').get(OWNER, D(-1)) as Json)['n'], 1);
});

await check('HTTP 导入的逐行跳过原因：invalid_value / empty / valid 同文件混合', async () => {
  const csv = ['日期,步数,睡眠时长', '2026-10-20,5000,7小时', '2026-10-21,abc,', '2026-10-22,,', '2026-10-23,100,7小时'].join('\n');
  const b = expectStatus(await call('POST', '/api/health/import', { csv, filename: '华为运动健康_导出.csv' }), 200, 'import with skips');
  assert.deepEqual({ total: b['total'], inserted: b['inserted'], updated: b['updated'], skipped: b['skipped'] }, { total: 4, inserted: 2, updated: 0, skipped: 2 });
  assert.deepEqual(b['dates'], ['2026-10-20', '2026-10-23']);
  assert.deepEqual(b['skipped_rows'].map((s: Json) => [s.row, s.date, s.code]), [[3, '2026-10-21', 'invalid_value'], [4, '2026-10-22', 'empty']]);
  for (const s of b['skipped_rows']) assert.ok(typeof s.reason === 'string' && s.reason.length > 0, '跳过项必须带中文原因');
  const day = dbRow('2026-10-20')!;
  assert.equal(day['steps'], 5000);
  assert.equal(day['sleep_minutes'], 420);
  assert.equal(day['sleep_duration_min'], 420);
  assert.equal(day['source_device'], '华为运动健康_导出.csv', '未传 device 时用文件名作来源设备标签');
  assert.equal(dbRow('2026-10-21'), undefined);
  assert.equal(dbRow('2026-10-22'), undefined);
});

await check('HTTP 导入/补录的错误码：空 CSV/无表头 400 invalid_csv；非法指标/日期/recorded_at/source 400', async () => {
  let b = expectStatus(await call('POST', '/api/health/import', { csv: '   \uFEFF ' }), 400, 'blank csv');
  assert.equal(b['error'], 'invalid_csv');
  b = expectStatus(await call('POST', '/api/health/import', { csv: 'foo,bar\n1,2' }), 400, 'no header csv');
  assert.equal(b['error'], 'invalid_csv');
  b = expectStatus(await call('POST', '/api/health/import', {}), 400, 'missing csv field');
  assert.equal(b['error'], 'invalid_body');
  b = expectStatus(await call('POST', '/api/health/import', { csv: '日期,步数\n2026-10-01,100', owner_id: 'someone-else' }), 403, 'import with owner_id');
  assert.equal(b['error'], 'forbidden');

  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), steps: 300000 }), 400, 'steps out of range');
  assert.equal(b['error'], 'invalid_metric');
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), resting_hr: 5 }), 400, 'hr out of range');
  assert.equal(b['error'], 'invalid_metric');
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), sleep_score: 101 }), 400, 'score out of range');
  assert.equal(b['error'], 'invalid_metric');
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), sleep_minutes: 1441 }), 400, 'sleep out of range');
  assert.equal(b['error'], 'invalid_metric');
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), steps: 12.5 }), 400, 'non-integer');
  assert.equal(b['error'], 'invalid_metric');
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3) }), 400, 'no metrics');
  assert.equal(b['error'], 'invalid_metric');
  b = expectStatus(await call('POST', '/api/health/records', { date: '2026-02-30', steps: 100 }), 400, 'bad date');
  assert.ok(['invalid_date', 'invalid_metric'].includes(b['error']));
  // 同优先级（人工）新请求只改步数：未传的指标保留原值
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), steps: 100 }), 200, 'manual same-priority update');
  assert.equal(b['outcome'].action, 'updated');
  assert.equal(b['day'].steps, 100);
  assert.equal(b['day'].resting_hr, 64, '未传的指标保留原值');
  assert.equal(b['day'].sleep_score, 80);
  assert.equal(b['day'].sleep_minutes, 420);
  // 再写回 6000（now 更新 → 覆盖），供后面 latest 断言
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), steps: 6000, resting_hr: 64, sleep_score: 80, sleep_minutes: 420 }), 200, 'restore D(-3)');
  assert.equal(b['outcome'].action, 'updated');
  assert.equal(b['day'].steps, 6000);
  assert.equal(b['day'].resting_hr, 64);
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), steps: 100, recorded_at: 'not-a-time' }), 400, 'bad recorded_at');
  assert.equal(b['error'], 'invalid_recorded_at');
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), steps: 100, source: 'csv_import' }), 400, 'disallowed source');
  assert.equal(b['error'], 'invalid_body');
  // 同优先级但记录时间更早 → 不覆盖（older_conflict），D(-3) 保持 6000
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-3), steps: 100, recorded_at: '2020-01-01T00:00:00Z' }), 200, 'manual older recorded_at');
  assert.equal(b['outcome'].action, 'skipped');
  assert.equal(b['outcome'].code, 'older_conflict');
  assert.equal(b['day'].steps, 6000);
  assert.equal(b['day'].resting_hr, 64);
});

await check('GET /api/health/latest：返回不晚于今天的最近一条完整字段；on_or_before 截断；缺失日不补零', async () => {
  let b = expectStatus(await call('GET', '/api/health/latest'), 200, 'latest');
  assert.equal(b['latest'].date, D(-1));
  assert.deepEqual([b['latest'].steps, b['latest'].resting_hr, b['latest'].sleep_score, b['latest'].sleep_minutes], [4000, 58, null, 460]);
  assert.equal(b['latest'].source, 'csv_import');
  assert.equal(b['latest'].source_label, 'CSV 导入');
  assert.equal(b['latest'].source_device, 'CSV 文件');
  assert.equal(b['latest'].source_priority, 40);
  assert.ok(typeof b['latest'].updated_at === 'string' && b['latest'].updated_at.length > 0);
  assert.ok(typeof b['latest'].recorded_at === 'string' && b['latest'].recorded_at.length > 0);
  assert.equal(typeof b['llm_configured'], 'boolean');

  b = expectStatus(await call('GET', `/api/health/latest?on_or_before=${D(-3)}`), 200, 'latest on_or_before D(-3)');
  assert.equal(b['latest'].date, D(-3));
  assert.equal(b['latest'].steps, 6000);
  assert.equal(b['latest'].source, 'manual');

  // on_or_before 只截断上界、不设下界：D(-10) 之前 12 月窗口无数据，但管理员 11 月有历史行 → 返回 11 月最近一条
  b = expectStatus(await call('GET', `/api/health/latest?on_or_before=${D(-10)}`), 200, 'latest on_or_before D(-10)');
  assert.equal(b['latest'].date, '2026-11-17', '截止到 D(-10) 的最近一条是第四节写入的 2026-11-17（不会凭空补 D(-10)..TODAY 的 0 值）');
  assert.notEqual(b['latest'].date, D(-10));
  // 有下界语义的「窗口内无数据」：2026 年以前没有任何行 → latest 为 null，不补零
  b = expectStatus(await call('GET', '/api/health/latest?on_or_before=2020-01-01'), 200, 'latest on_or_before 2020-01-01');
  assert.equal(b['latest'], null, '没有任何健康数据时 latest 为 null（不补零）');

  // 默认近 7 天：D(-6)..TODAY，只含已有行（D(-5)..D(-1) 五天），不含缺失的 D(-6) 与今天
  b = expectStatus(await call('GET', '/api/health/daily'), 200, 'daily default');
  assert.equal(b['to'], TODAY);
  assert.equal(b['from'], D(-6));
  assert.deepEqual(b['days'].map((d: Json) => d.date), [D(-5), D(-4), D(-3), D(-2), D(-1)].sort());
  assert.equal(b['days'].some((d: Json) => d.date === TODAY), false, '今天缺失 → 不出现，不补 0');
  assert.equal(b['days'].some((d: Json) => d.date === D(-6)), false, 'D(-6) 缺失 → 不出现，不补 0');
});

/* ========================================================================== */
/* 六、成员隔离                                                                */
/* ========================================================================== */
section('六、成员隔离：成员 B 看不到/改不了成员 A 的健康数据');

await check('成员 B 查询自己的范围为 0 条、latest 为 null；查询 11 月读不到 A 的 5 天数据', async () => {
  let r = await call('GET', '/api/health/daily?from=2026-11-01&to=2026-11-30', undefined, MEMBER2_KEY);
  let b = expectStatus(r, 200, 'member2 nov daily');
  assert.equal(b['count'], 0);
  assert.deepEqual(b['days'], []);
  b = expectStatus(await call('GET', '/api/health/latest', undefined, MEMBER2_KEY), 200, 'member2 latest');
  assert.equal(b['latest'], null);
  b = expectStatus(await call('GET', '/api/health/daily', undefined, MEMBER2_KEY), 200, 'member2 default daily');
  assert.equal(b['count'], 0);
});

await check('越权：成员 B 显式带 A 的 owner_id / member_id（查询/最新/补录/导入/识图）一律 403', async () => {
  const qs = [
    `/api/health/daily?owner_id=${encodeURIComponent(OWNER)}`,
    `/api/health/daily?member_id=${encodeURIComponent(OWNER)}`,
    `/api/health/latest?owner_id=${encodeURIComponent(OWNER)}`,
    `/api/health/latest?member_id=${encodeURIComponent(OWNER)}`,
  ];
  for (const url of qs) {
    const b = expectStatus(await call('GET', url, undefined, MEMBER2_KEY), 403, `GET ${url}`);
    assert.equal(b['error'], 'forbidden');
  }
  let b = expectStatus(await call('POST', '/api/health/records', { date: D(-1), steps: 100 }, MEMBER2_KEY), 200, 'member2 own record');
  assert.equal(b['outcome'].action, 'inserted');
  assert.equal(b['day'].owner_id ?? MEMBER2, MEMBER2);
  // 成员 B 试图覆盖 A 的记录：403 且 A 的数据不变
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-1), steps: 999999 % 200000, owner_id: OWNER }, MEMBER2_KEY), 403, 'member2 write A');
  assert.equal(b['error'], 'forbidden');
  b = expectStatus(await call('POST', '/api/health/records', { date: D(-1), steps: 12345, member_id: OWNER }, MEMBER2_KEY), 403, 'member2 write A via member_id');
  b = expectStatus(await call('POST', '/api/health/import', { csv: `日期,步数\n${D(-1)},12345`, owner_id: OWNER }, MEMBER2_KEY), 403, 'member2 import as A');
  assert.equal(b['error'], 'forbidden');

  // A 的数据没被 B 的写入影响；B 只看到自己的 1 条
  const a = expectStatus(await call('GET', '/api/health/latest'), 200, 'A latest after B writes');
  assert.equal(a['latest'].date, D(-1));
  assert.equal(a['latest'].steps, 4000, 'A 的步数未被越权写入改动');
  const b2 = expectStatus(await call('GET', '/api/health/daily', undefined, MEMBER2_KEY), 200, 'B daily after own record');
  assert.deepEqual(b2['days'].map((d: Json) => [d.date, d.steps, d.source, d.source_priority]), [[D(-1), 100, 'manual', 10]]);
  // A 的默认近 7 天仍为 5 条（D(-5)..D(-1)，没有 B 的行混入）
  const a2 = expectStatus(await call('GET', '/api/health/daily'), 200, 'A daily after B writes');
  assert.deepEqual(a2['days'].map((d: Json) => d.date), [D(-5), D(-4), D(-3), D(-2), D(-1)].sort());
  assert.equal(a2['days'].some((d: Json) => d.steps === 100), false, 'B 的 100 步没有混入 A 的时间线');
  assert.equal(dbRow(D(-1), MEMBER2)?.['steps'], 100, 'B 的记录落在 B 自己名下');
});

/* ========================================================================== */
/* 七、截图 AI 识图（mock 视觉 LLM）                                           */
/* ========================================================================== */
section('七、截图 AI 识图：未配置 503 降级、mock LLM 提取白名单字段、只提取不落库、失败降级');

// 真实运行环境的 process.env 可能已配置大模型（.env）：本节测试前把 LLM 相关变量全部清空并重置
// 模型抽象层（lib/llm/layer.ts 的 resetLlmLayerForTests），使「未配置」与「mock」两种情况都确定可控，
// 绝不向真实模型供应商发请求。
const llmInternal = (await import('../src/lib/llm/index.js')) as unknown as {
  resetLlmLayerForTests: () => void;
};
function resetLlmForTest(): void {
  const drop = /^(LLM_PROFILES?$|LLM_API_KEY$|LLM_BASE_URL$|LLM_MODEL$|LLM_STATE_PERSIST$|LLM_PROFILE_|FEATURE_MODEL_MAP$|LLM_FALLBACK_ORDER$|LLM_SHADOW_MAP$|LLM_GRAY_MAP$|LLM_PROMPT_VERSION)/;
  for (const k of Object.keys(process.env)) if (drop.test(k)) delete process.env[k];
  env.LLM_API_KEY = undefined;
  env.LLM_BASE_URL = undefined;
  env.LLM_MODEL = undefined;
  env.LLM_PROFILES = undefined;
  env.FEATURE_MODEL_MAP = undefined;
  env.LLM_SHADOW_MAP = undefined;
  env.LLM_GRAY_MAP = undefined;
  env.LLM_FALLBACK_ORDER = undefined;
  env.LLM_STATE_PERSIST = '0';
  process.env.LLM_STATE_PERSIST = '0';
  llmInternal.resetLlmLayerForTests();
}

await check('未配置大模型：POST /api/health/recognize 503 llm_not_configured（提示可手动补录/CSV），且不调用网络', async () => {
  resetLlmForTest();
  assert.equal(isLlmConfigured(), false);
  const before = fake.requests.length;
  const r = await call('POST', '/api/health/recognize', { image_base64: PNG_B64, mime: 'image/png' });
  const b = expectStatus(r, 503, 'recognize unconfigured');
  assert.equal(b['error'], 'llm_not_configured');
  assert.match(String(b['message']), /手动补录/);
  assert.match(String(b['message']), /导入 CSV/);
  assert.equal(fake.requests.length, before, '未配置时不得请求模型');
  const meta = expectStatus(await call('GET', '/api/health/meta'), 200, 'meta');
  assert.equal(meta['llm_configured'], false);
  assert.equal(meta['sdk_sync'], false, '不接华为 SDK');
});

await check('提示词：5 键白名单 + 全部可为 null + 不要编造 + 醒来日 + 今天日期；消息含 image_url data URL', () => {
  const msgs = H.buildHealthRecognizeMessages('data:image/png;base64,AAAA', '2026-12-20');
  assert.equal(msgs.length, 2);
  assert.equal(msgs[0]!.role, 'system');
  const sys = String(msgs[0]!.content);
  for (const k of ['"date"', '"steps"', '"resting_hr"', '"sleep_score"', '"sleep_minutes"']) assert.ok(sys.includes(k), `提示词缺少键 ${k}`);
  assert.match(sys, /不要编造/);
  assert.match(sys, /醒来日/);
  assert.match(sys, /2026-12-20/);
  assert.match(sys, /null/);
  assert.match(sys, /静息心率/);
  const user = msgs[1]!.content as any[];
  assert.ok(Array.isArray(user));
  const img = user.find((p) => p.type === 'image_url');
  assert.ok(img);
  assert.equal(img.image_url.url, 'data:image/png;base64,AAAA');
});

await check('纯函数：normalizeRecognizedHealth 全字段/代码块 JSON/缺字段/乱码/越界/别名，不确定一律 null 并给 warnings', () => {
  let o = H.normalizeRecognizedHealth({ date: '2026-12-19', steps: '8,532 步', resting_hr: '61 次/分', sleep_score: '88 分', sleep_minutes: '7小时25分' }, { today: '2026-12-20' });
  assert.deepEqual(o.fields, { date: '2026-12-19', steps: 8532, resting_hr: 61, sleep_score: 88, sleep_minutes: 445 });
  assert.equal(o.warnings.length, 0, brief(o.warnings));

  o = H.parseRecognizedHealthContent('```json\n{"date":"2026-12-19","steps":8532,"resting_hr":61,"sleep_score":88,"sleep_minutes":445}\n```', { today: '2026-12-20' });
  assert.deepEqual(o.fields, { date: '2026-12-19', steps: 8532, resting_hr: 61, sleep_score: 88, sleep_minutes: 445 });

  o = H.normalizeRecognizedHealth(null, { today: '2026-12-20' });
  assert.deepEqual(o.fields, { date: null, steps: null, resting_hr: null, sleep_score: null, sleep_minutes: null });
  assert.match(o.warnings[0] ?? '', /未能从图片中识别出健康数据/);
  o = H.normalizeRecognizedHealth('not json' as any, { today: '2026-12-20' });
  assert.equal(o.fields.steps, null);
  o = H.normalizeRecognizedHealth([], { today: '2026-12-20' });
  assert.equal(o.fields.steps, null);

  // 缺字段/占位符 → null + 提示核对
  o = H.normalizeRecognizedHealth({ date: '2026-12-19', steps: '8000步', resting_hr: '--', sleep_score: null, sleep_minutes: '未知' }, { today: '2026-12-20' });
  assert.deepEqual(o.fields, { date: '2026-12-19', steps: 8000, resting_hr: null, sleep_score: null, sleep_minutes: null });
  assert.ok(o.warnings.some((w) => w.includes('部分字段未在图片中明确显示')), brief(o.warnings));

  // 日期不确定 → null + 警告
  o = H.normalizeRecognizedHealth({ date: '昨天', steps: 5000 }, { today: '2026-12-20' });
  assert.equal(o.fields.date, null);
  assert.ok(o.warnings.some((w) => w.includes('日期无法识别')), brief(o.warnings));
  assert.equal(o.fields.steps, 5000);

  // 越界 → null + 警告；全部指标无效时给降级提示
  o = H.normalizeRecognizedHealth({ date: '2026-12-19', steps: 999999 }, { today: '2026-12-20' });
  assert.equal(o.fields.steps, null);
  assert.ok(o.warnings.some((w) => w.includes('步数')), brief(o.warnings));
  assert.ok(o.warnings.some((w) => w.includes('未能从图片中识别出有效的健康指标')), brief(o.warnings));

  // 小数睡眠时长按小时（auto）：7.5 → 450；别名键也能识别
  o = H.normalizeRecognizedHealth({ metric_date: '2026-12-19', sleep_duration_min: '7.5', step_count: 6000, resting_heart_rate: 62 }, { today: '2026-12-20' });
  assert.deepEqual(o.fields, { date: '2026-12-19', steps: 6000, resting_hr: 62, sleep_score: null, sleep_minutes: 450 });

  assert.throws(() => H.parseRecognizedHealthContent('抱歉，我无法读取这张图片。', { today: '2026-12-20' }), /JSON|json/);
});

await check('启用 mock 视觉 LLM 后：/api/health/recognize 返回 5 个白名单字段（sleep_minutes 字符串归一为 445 分钟），只提取不落库', async () => {
  // 只配置旧三元组（映射为 main profile），指向本地 mock；重置层后生效
  env.LLM_API_KEY = 'check-key';
  env.LLM_BASE_URL = `http://127.0.0.1:${llmPort}`;
  env.LLM_MODEL = 'check-model';
  process.env.LLM_API_KEY = 'check-key';
  process.env.LLM_BASE_URL = `http://127.0.0.1:${llmPort}`;
  process.env.LLM_MODEL = 'check-model';
  llmInternal.resetLlmLayerForTests();
  assert.equal(isLlmConfigured(), true);
  const beforeRows = (db.prepare('SELECT COUNT(*) AS n FROM daily_metrics').get() as Json)['n'];
  // 注意：mock 返回的 date 是 '2026-12-19'，恰好等于 D(-1)，管理员这一天已有一条真实数据行；
  // 识图只提取不落库 → 这条既有行必须原样保留（不能被 8532 步/61 心率等识图结果覆盖），也不能新增行。
  const d1Before = dbRow(D(-1));
  const beforeReq = fake.requests.length;
  const r = await call('POST', '/api/health/recognize', { image_base64: `data:image/png;base64,${PNG_B64}`, mime: 'image/png' });
  const b = expectStatus(r, 200, 'recognize ok');
  assert.deepEqual(Object.keys(b['fields']).sort(), ['date', 'resting_hr', 'sleep_minutes', 'sleep_score', 'steps']);
  assert.deepEqual(b['fields'], { date: '2026-12-19', steps: 8532, resting_hr: 61, sleep_score: 88, sleep_minutes: 445 });
  assert.deepEqual(b['warnings'], []);
  assert.equal(b['llm_configured'], true);
  assert.equal(b['model'], 'check-model');
  assert.equal(b['usage'].total_tokens, 140);

  assert.equal(fake.requests.length, beforeReq + 1, '应恰好多一次 mock LLM 请求');
  const req = fake.requests[fake.requests.length - 1]!;
  assert.match(req.url, /\/chat\/completions$/);
  assert.equal(req.body.model, 'check-model');
  assert.equal(req.body.temperature, 0.1);
  assert.equal(req.body.max_tokens, 800);
  assert.deepEqual(req.body.response_format, { type: 'json_object' });
  assert.equal(req.body.messages.length, 2);
  assert.equal(req.body.messages[0].role, 'system');
  const parts = req.body.messages[1].content;
  assert.ok(Array.isArray(parts));
  const imgPart = parts.find((p: Json) => p.type === 'image_url');
  assert.ok(imgPart, '请求应带 image_url 内容块');
  assert.ok(String(imgPart.image_url.url).startsWith('data:image/png;base64,'), 'data URL 前缀只保留一次且 mime 正确');
  assert.ok(!String(imgPart.image_url.url).includes('data:image/png;base64,data:'), 'data URL 不应重复前缀');
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM daily_metrics').get() as Json)['n'], beforeRows, '识图只提取不落库');
  assert.deepEqual(dbRow(D(-1)), d1Before, '识图结果（2026-12-19 == D(-1)）不得写入/覆盖既有 daily_metrics 行');
  assert.equal(dbRow(D(-1))?.['steps'], 4000, 'D(-1) 行仍是原值 4000 步，而不是识图的 8532');
  const usage = db.prepare(`SELECT COUNT(*) AS n FROM model_usage WHERE owner_id = ? AND feature = 'form-image'`).get(OWNER) as Json;
  assert.ok(usage['n'] >= 1, '识图用量应记到既有 form-image 配额');
});

await check('mock 返回代码块包裹的 JSON → 正常解析；mock 返回乱码 → 200 但全 null + 降级 warning（不写库）；上游 500 → 502 recognize_failed', async () => {
  fake.mode = 'codefence';
  let b = expectStatus(await call('POST', '/api/health/recognize', { image_base64: PNG_B64, mime: 'image/jpeg' }), 200, 'recognize codefence');
  assert.deepEqual(b['fields'], { date: '2026-12-19', steps: 8532, resting_hr: 61, sleep_score: 88, sleep_minutes: 445 });

  fake.mode = 'garbage';
  b = expectStatus(await call('POST', '/api/health/recognize', { image_base64: PNG_B64 }), 200, 'recognize garbage');
  assert.deepEqual(b['fields'], { date: null, steps: null, resting_hr: null, sleep_score: null, sleep_minutes: null });
  assert.ok(b['warnings'].some((w: string) => w.includes('未能从图片中识别出健康数据')), brief(b['warnings']));
  assert.match(b['warnings'].join(' '), /手动补录或导入 CSV/);

  fake.mode = 'error';
  const rowsBeforeErr = (db.prepare('SELECT COUNT(*) AS n FROM daily_metrics').get() as Json)['n'];
  const d1BeforeErr = dbRow(D(-1));
  const r = await call('POST', '/api/health/recognize', { image_base64: PNG_B64 });
  b = expectStatus(r, 502, 'recognize upstream error');
  assert.equal(b['error'], 'recognize_failed');
  assert.match(String(b['message']), /手动补录/);
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM daily_metrics').get() as Json)['n'], rowsBeforeErr);
  assert.deepEqual(dbRow(D(-1)), d1BeforeErr, '失败/乱码均不落库（2026-12-19 == D(-1) 既有行保持不变）');

  fake.mode = 'ok';
});

await check('识图请求校验：缺图/非法 base64 400、缺字段 400 invalid_body、越权（带他人 owner_id）403', async () => {
  let b = expectStatus(await call('POST', '/api/health/recognize', {}), 400, 'missing image');
  assert.equal(b['error'], 'invalid_body');
  b = expectStatus(await call('POST', '/api/health/recognize', { image_base64: 'short' }), 400, 'short image');
  assert.equal(b['error'], 'invalid_body');
  const noImage = await call('POST', '/api/health/recognize', { image_base64: PNG_B64, mime: 'image/png', owner_id: OWNER }, MEMBER2_KEY);
  assert.equal(noImage.statusCode, 403, '成员 B 带 A 的 owner_id → 403');
  assert.equal(noImage.body?.['error'], 'forbidden');
  // 成员 B 自己的合法识图请求 → 200（配额记在 B 名下，不改 A 数据）
  const own = expectStatus(await call('POST', '/api/health/recognize', { image_base64: PNG_B64, mime: 'image/png' }, MEMBER2_KEY), 200, 'member2 recognize own');
  assert.equal(own['fields'].steps, 8532);
  assert.equal(dbRow(D(-1), MEMBER2)?.['steps'], 100, '识图不落库，B 自己的记录未变');
});

/* ========================================================================== */
/* 八、AI 摘要（buildLifeContext 健康域）                                      */
/* ========================================================================== */
section('八、AI 摘要：buildLifeContext health 域只读摘要、不补零');

await check('buildLifeContext（health/步数/睡眠）包含「近 7 天手环/健康」摘要，只统计非空值', async () => {
  const res = buildLifeContext(db, {
    ownerId: OWNER,
    memberName: '管理员',
    message: '我最近的步数和睡眠怎么样？看看健康数据',
    nowMs: Date.now(),
  });
  const text = String((res as Json).text ?? '');
  assert.ok(text.includes('健康｜'), '应选中 health 域');
  assert.ok(text.includes('近 7 天手环/健康'), `摘要缺少近 7 天手环/健康：${text.slice(0, 200)}`);
  // 近 7 天窗口：D(-6)..TODAY，有健康指标的行是 D(-5)、D(-4)、D(-3)、D(-2)、D(-1)；
  // 用 DB 实际非空值独立计算期望（缺失字段不按 0 计入均值）
  const today = H.todayYmd();
  const from = H.addDaysYmd(today, -6);
  const rows = db.prepare(
    `SELECT steps, resting_hr, sleep_score FROM daily_metrics WHERE owner_id = ? AND metric_date >= ? AND metric_date <= ? AND deleted_at IS NULL`,
  ).all(OWNER, from, today) as Json[];
  const avg = (vs: number[]): number | null => (vs.length ? Math.round(vs.reduce((a, v) => a + v, 0) / vs.length) : null);
  const aSteps = avg(rows.map((r) => r['steps']).filter((v): v is number => typeof v === 'number'));
  const aHr = avg(rows.map((r) => r['resting_hr']).filter((v): v is number => typeof v === 'number'));
  const aScore = avg(rows.map((r) => r['sleep_score']).filter((v): v is number => typeof v === 'number'));
  assert.ok(aSteps !== null && aHr !== null && aScore !== null, '窗口内应有步数/心率/睡眠评分的非空值');
  assert.ok(text.includes(`步数均值 ${aSteps} 步`), `摘要步数均值不符（期望 ${aSteps}）：${text.match(/近 7 天手环\/健康[^；。\n]*/)?.[0]}`);
  assert.ok(text.includes(`静息心率均值 ${aHr} 次/分`), `摘要静息心率均值不符（期望 ${aHr}）`);
  assert.ok(text.includes(`睡眠评分均值 ${aScore} 分`), `摘要睡眠评分均值不符（期望 ${aScore}）`);

  // 无任何健康数据行的成员（注意不是成员 2：成员 2 在上面已有一条 manual 步数记录）：
  // 摘要里不应出现「近 7 天手环/健康」，也不能出现 0 值补零
  const res2 = buildLifeContext(db, {
    ownerId: 'member-health-check-nodata',
    memberName: '访客',
    message: '我最近的步数和睡眠怎么样？看看健康数据',
    nowMs: Date.now(),
  });
  const text2 = String((res2 as Json).text ?? '');
  assert.ok(text2.includes('健康｜'), '应选中 health 域');
  assert.equal(text2.includes('近 7 天手环/健康'), false, '无健康数据时不输出补零摘要');
});

/* ========================================================================== */
/* 汇总                                                                        */
/* ========================================================================== */
console.log(`\n========== check-health：通过 ${passed} 项，失败 ${failures.length} 项 ==========`);
if (failures.length) {
  for (const f of failures) console.log(`  FAILED: ${f}`);
}
await app.close();
closeDb();
await closeLlm();
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  /* Windows 下文件偶发占用，忽略清理失败 */
}
process.exit(failures.length ? 1 : 0);
