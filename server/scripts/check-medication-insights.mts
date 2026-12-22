// v1.6 服药打卡依从性 + 余药续方提醒：纯逻辑、迁移幂等与 HTTP 全链路验证。
// 使用临时 SQLite（DB_PATH 指向系统临时目录），不触碰真实数据库。
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-med-insights-'));
process.env['DB_PATH'] = join(tmpDir, 'test.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'med-admin-key-0123456789abcdef0123456789';
process.env['LIFEOS_ADMIN_NAME'] = '测试管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
(globalThis as { fetch: unknown }).fetch = async () => {
  throw new Error('offline: fetch disabled in check');
};

const sha256 = (s: string): string => createHash('sha256').update(s).digest('hex');
type Json = Record<string, any>;

let passed = 0;
const failures: string[] = [];
let currentSection = '';
function section(title: string): void {
  currentSection = title;
  console.log(`\n== ${title} ==`);
}
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  ok  ${name}`);
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    failures.push(`[${currentSection}] ${name}: ${msg}`);
    console.error(`  FAIL ${name}\n       ${msg.split('\n').join('\n       ')}`);
  }
}

const mi = await import('../src/lib/medication-insights.js');
const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, migrateExtraColumns } = await import('../src/db/index.js');

const isoDay = '2026-12-20T00:00:00.000Z';
const baseMed = (over: Json = {}): Json => ({
  id: 'm1',
  owner_id: 'u1',
  person_name: '我',
  med_name: '测试药',
  dosage: '1 片',
  schedule_time: '08:00, 20:00',
  taken_slots_json: null,
  last_taken_date: null,
  notes: null,
  is_active: 1,
  created_at: '2026-12-01T00:00:00.000Z',
  updated_at: isoDay,
  deleted_at: null,
  stock_qty: null,
  stock_unit: null,
  dose_per_take: 1,
  refill_remind_days: 7,
  refill_remind: 1,
  ...over,
});
let logSeq = 0;
const mkLog = (medId: string, date: string, slot: string, extra: Json = {}): Json => ({
  id: `log-${++logSeq}`,
  owner_id: 'u1',
  medication_id: medId,
  slot,
  taken_date: date,
  taken_at: `${date}T${slot}:00.000Z`,
  created_at: `${date}T${slot}:00.000Z`,
  updated_at: `${date}T${slot}:00.000Z`,
  deleted_at: null,
  ...extra,
});
const completeDay = (medId: string, date: string, slots: string[]): Json[] => slots.map((s) => mkLog(medId, date, s));

// ===========================================================================
section('1. 纯逻辑：时间解析 / 日期 / 时区');
// ===========================================================================
await check('parseSchedule：逗号/中文逗号/顿号/分号/空格分隔、H:mm 归一、去重排序、非法项丢弃', () => {
  assert.deepEqual(
    mi.parseSchedule('20:00, 08:00，8:00 12:30、12:30; 09:05；7:5 24:00 09:60 abc 08:00:00 -1:00 25:00 12:3 8：05'),
    ['08:00', '08:05', '09:05', '12:30', '20:00'],
  );
  assert.deepEqual(mi.parseSchedule('  08:00   '), ['08:00']);
  assert.deepEqual(mi.parseSchedule(''), []);
  assert.deepEqual(mi.parseSchedule(null), []);
  assert.deepEqual(mi.parseSchedule(undefined), []);
  assert.deepEqual(mi.parseSchedule(123), []);
  assert.deepEqual(mi.parseSchedule({}), []);
  assert.deepEqual(mi.parseSchedule(' , 、 ;；  '), []);
  assert.deepEqual(mi.parseSchedule('00:00, 23:59'), ['00:00', '23:59']);
});

await check('normalizeSlot：仅 H:mm / HH:mm（半角或全角冒号），越界返回 null', () => {
  assert.equal(mi.normalizeSlot('8:00'), '08:00');
  assert.equal(mi.normalizeSlot('08:00'), '08:00');
  assert.equal(mi.normalizeSlot(' 7:05 '), '07:05');
  assert.equal(mi.normalizeSlot(undefined), null);
  assert.equal(mi.normalizeSlot(null), null);
  assert.equal(mi.normalizeSlot(800), null);
  assert.equal(mi.normalizeSlot({ value: '08:00' } as never), null);
  for (const bad of ['24:00', '12:60', '-1:00', '08:60', '8:5', '08:00:00', '08:00am', 'abc', '', '1e:00']) {
    assert.equal(mi.normalizeSlot(bad), null, `应拒绝 ${JSON.stringify(bad)}`);
  }
});

await check('isValidDay：严格 YYYY-MM-DD 且真实日历日期（闰年/大小月/非日期字符串）', () => {
  assert.equal(mi.isValidDay('2026-12-20'), true);
  assert.equal(mi.isValidDay('2024-02-29'), true);
  assert.equal(mi.isValidDay('2026-02-29'), false);
  assert.equal(mi.isValidDay('2026-02-30'), false);
  assert.equal(mi.isValidDay('2026-04-31'), false);
  assert.equal(mi.isValidDay('2026-13-01'), false);
  assert.equal(mi.isValidDay('2026-00-10'), false);
  assert.equal(mi.isValidDay('2026-1-1'), false);
  assert.equal(mi.isValidDay('2026-12-20T00:00:00Z'), false);
  assert.equal(mi.isValidDay(''), false);
  assert.equal(mi.isValidDay('2026-12-20 '), false);
  for (const bad of [null, undefined, 20261220, {}, ['2026-12-20']]) assert.equal(mi.isValidDay(bad), false);
});

await check('beijingClock / beijingToday：UTC+8 跨日边界（15:59:59Z→23:59，16:00:00Z→次日 00:00）', () => {
  assert.deepEqual(mi.beijingClock(new Date('2026-12-20T15:59:59.000Z')), { date: '2026-12-20', minutes: 23 * 60 + 59 });
  assert.deepEqual(mi.beijingClock(new Date('2026-12-20T16:00:00.000Z')), { date: '2026-12-21', minutes: 0 });
  assert.deepEqual(mi.beijingClock(new Date('2026-12-20T00:00:00.000Z')), { date: '2026-12-20', minutes: 480 });
  assert.equal(mi.beijingToday(new Date('2026-12-20T15:59:59.000Z')), '2026-12-20');
  assert.equal(mi.beijingToday(new Date('2026-12-20T16:00:00.000Z')), '2026-12-21');
  const fallback = mi.beijingClock(new Date('invalid'));
  assert.equal(mi.isValidDay(fallback.date), true);
  assert.ok(fallback.minutes >= 0 && fallback.minutes <= 1439);
});

await check('shiftDay / diffDays：跨月、跨年、闰年与非法输入兜底', () => {
  assert.equal(mi.shiftDay('2026-12-20', 0), '2026-12-20');
  assert.equal(mi.shiftDay('2026-12-20', -1), '2026-12-19');
  assert.equal(mi.shiftDay('2026-12-31', 1), '2027-01-01');
  assert.equal(mi.shiftDay('2024-02-28', 1), '2024-02-29');
  assert.equal(mi.shiftDay('2024-02-29', 1), '2024-03-01');
  assert.equal(mi.shiftDay('2026-03-01', -1), '2026-02-28');
  assert.equal(mi.shiftDay('bad', 1), '');
  assert.equal(mi.shiftDay('2026-12-20', Number.NaN), '');
  assert.equal(mi.diffDays('2026-12-20', '2026-12-14'), 6);
  assert.equal(mi.diffDays('2026-12-20', '2026-12-21'), -1);
  assert.equal(mi.diffDays('2026-12-20', '2026-12-20'), 0);
  assert.ok(Number.isNaN(mi.diffDays('bad', '2026-12-20')));
  assert.ok(Number.isNaN(mi.diffDays('2026-12-20', 'bad')));
});

await check('normalizeTakenAt：ISO（Z / 带时区偏移 / 无时区按北京时间）统一为 UTC；非法返回 null', () => {
  const now = new Date('2026-12-20T10:00:00.000Z');
  assert.equal(mi.normalizeTakenAt(undefined, now), '2026-12-20T10:00:00.000Z');
  assert.equal(mi.normalizeTakenAt('', now), '2026-12-20T10:00:00.000Z');
  assert.equal(mi.normalizeTakenAt('2026-12-20T08:05:00+08:00', now), '2026-12-20T00:05:00.000Z');
  assert.equal(mi.normalizeTakenAt('2026-12-20T08:05:00Z', now), '2026-12-20T08:05:00.000Z');
  assert.equal(mi.normalizeTakenAt('2026-12-20T08:05', now), '2026-12-20T00:05:00.000Z');
  assert.equal(mi.normalizeTakenAt('2026-12-20 08:05:30', now), '2026-12-20T00:05:30.000Z');
  for (const bad of ['not-a-date', '2026-12-20', '2026-13-01T10:00:00+08:00', '2026-12-20T25:00:00+08:00', 'yesterday', 12345, {}]) {
    assert.equal(mi.normalizeTakenAt(bad, now), null, `应拒绝 ${JSON.stringify(bad)}`);
  }
});

// ===========================================================================
section('2. 纯逻辑：due slots / 当日状态 / 旧数据兼容');
// ===========================================================================
await check('dueSlotsFor：仅激活、未删除、从创建日（北京时间）起有计划槽位', () => {
  const med = baseMed();
  assert.deepEqual(mi.dueSlotsFor(med, '2026-12-01'), ['08:00', '20:00']);
  assert.deepEqual(mi.dueSlotsFor(med, '2026-11-30'), []);
  assert.deepEqual(mi.dueSlotsFor(med, '2026-02-30'), []);
  assert.deepEqual(mi.dueSlotsFor(med, '2026-12-20'), ['08:00', '20:00']);
  // created_at 2026-11-30T16:30Z = 北京时间 12-01 00:30 → 12-01 起应服
  const crossing = baseMed({ created_at: '2026-11-30T16:30:00.000Z' });
  assert.deepEqual(mi.dueSlotsFor(crossing, '2026-11-30'), []);
  assert.deepEqual(mi.dueSlotsFor(crossing, '2026-12-01'), ['08:00', '20:00']);
  // created_at 2026-12-01T15:59Z = 北京时间 12-01 23:59 → 12-01 起应服
  assert.deepEqual(mi.dueSlotsFor(baseMed({ created_at: '2026-12-01T15:59:00.000Z' }), '2026-11-30'), []);
  assert.deepEqual(mi.dueSlotsFor(baseMed({ created_at: '2026-12-01T15:59:00.000Z' }), '2026-12-01'), ['08:00', '20:00']);
  assert.deepEqual(mi.dueSlotsFor(baseMed({ created_at: null }), '2020-01-01'), ['08:00', '20:00']);
  for (const inactive of [0, '0', false]) assert.deepEqual(mi.dueSlotsFor(baseMed({ is_active: inactive }), '2026-12-20'), []);
  // is_active 缺省/null 视为在服（表默认 1）
  for (const active of [undefined, null, 1, '1', true]) assert.deepEqual(mi.dueSlotsFor(baseMed({ is_active: active }), '2026-12-20'), ['08:00', '20:00']);
  assert.deepEqual(mi.dueSlotsFor(baseMed({ deleted_at: '2026-12-05T00:00:00.000Z' }), '2026-12-20'), []);
  assert.deepEqual(mi.dueSlotsFor(baseMed({ schedule_time: 'abc, 99:99' }), '2026-12-20'), []);
  assert.deepEqual(mi.dueSlotsFor(null as never, '2026-12-20'), []);
});

await check('doseSlotsForDay：已服/待服/漏服（当日按当前北京时间，历史日全漏，未来日全待）', () => {
  const med = baseMed();
  const taken = mi.effectiveTaken(med, [
    mkLog('m1', '2026-12-20', '08:00'),
    mkLog('m1', '2026-12-20', '08:00', { deleted_at: '2026-12-20T01:00:00.000Z' }),
    mkLog('m1', '2026-12-20', '09:00'),
    mkLog('other', '2026-12-20', '20:00'),
  ]);
  const at10 = mi.doseSlotsForDay(med, taken, '2026-12-20', '2026-12-20', 10 * 60, '2026-12-20');
  assert.deepEqual(at10.map((s: Json) => s.status), ['taken', 'pending']);
  assert.equal(at10[0].source, 'log');
  assert.equal(at10[1].taken_at, null);
  // 正好到点不算漏服（严格小于当前分钟才 missed）
  assert.deepEqual(mi.doseSlotsForDay(med, new Map(), '2026-12-20', '2026-12-20', 20 * 60, '2026-12-20').map((s: Json) => s.status), ['missed', 'pending']);
  assert.deepEqual(mi.doseSlotsForDay(med, new Map(), '2026-12-20', '2026-12-20', 20 * 60 + 1, '2026-12-20').map((s: Json) => s.status), ['missed', 'missed']);
  // 历史日 / 参考日之后：与当前时刻无关
  assert.deepEqual(mi.doseSlotsForDay(med, new Map(), '2026-12-19', '2026-12-20', 0, '2026-12-20').map((s: Json) => s.status), ['missed', 'missed']);
  assert.deepEqual(mi.doseSlotsForDay(med, new Map(), '2026-12-21', '2026-12-20', 1439, '2026-12-20').map((s: Json) => s.status), ['pending', 'pending']);
  // 参考 today 早于真实北京时间日期：该“今日”已整天过去 → 全漏
  assert.deepEqual(mi.doseSlotsForDay(med, new Map(), '2026-12-19', '2026-12-19', 0, '2026-12-20').map((s: Json) => s.status), ['missed', 'missed']);
  assert.deepEqual(mi.doseSlotsForDay(med, new Map(), '2026-12-21', '2026-12-21', 1439, '2026-12-20').map((s: Json) => s.status), ['pending', 'pending']);
  // 创建日之前的日期无应服槽位
  assert.deepEqual(mi.doseSlotsForDay(med, new Map(), '2026-11-30', '2026-12-20', 600, '2026-12-20'), []);
});

await check('medicationInsight.today：计数与 overall status（none/done/partial/missed/pending）', () => {
  const med = baseMed();
  const insight = (logs: Json[], nowMinutes: number, today = '2026-12-20') => mi.medicationInsight(med, logs, today, nowMinutes, '2026-12-20').today;
  const morning = insight([], 10 * 60);
  assert.deepEqual([morning.due, morning.taken, morning.pending, morning.missed, morning.status], [2, 0, 1, 1, 'missed']);
  const early = insight([], 7 * 60);
  assert.deepEqual([early.due, early.taken, early.pending, early.missed, early.status], [2, 0, 2, 0, 'pending']);
  const partial = insight([mkLog('m1', '2026-12-20', '08:00')], 10 * 60);
  assert.deepEqual([partial.taken, partial.pending, partial.missed, partial.status], [1, 1, 0, 'partial']);
  const partialLate = insight([mkLog('m1', '2026-12-20', '08:00')], 21 * 60);
  assert.deepEqual([partialLate.taken, partialLate.pending, partialLate.missed, partialLate.status], [1, 0, 1, 'partial']);
  const done = insight([mkLog('m1', '2026-12-20', '08:00'), mkLog('m1', '2026-12-20', '20:00')], 10 * 60);
  assert.deepEqual([done.taken, done.pending, done.missed, done.status], [2, 0, 0, 'done']);
  const none = mi.medicationInsight(baseMed({ is_active: 0 }), [], '2026-12-20', 600, '2026-12-20').today;
  assert.deepEqual([none.due, none.status, none.slots.length], [0, 'none', 0]);
  // 没有计划槽位但存在“计划外”日志：不计数
  const stray = insight([mkLog('m1', '2026-12-20', '09:00')], 10 * 60);
  assert.deepEqual([stray.taken, stray.due, stray.status], [0, 2, 'missed']);
});

await check('effectiveTaken：日志（去软删/他药/计划外槽位）+ 旧 taken_slots_json / last_taken_date 并集', () => {
  const med = baseMed({
    taken_slots_json: JSON.stringify({ '08:00': '2026-12-19', '20:00': '2026-12-19', '07:00': '2026-12-18', bad: '2026-12-18', '09:00': 'not-a-date' }),
    last_taken_date: '2026-12-18',
  });
  const legacy = mi.legacyTakenMap(med, ['08:00', '20:00']);
  assert.equal(legacy.get('08:00'), '2026-12-19');
  assert.equal(legacy.get('20:00'), '2026-12-19');
  assert.equal(legacy.has('07:00'), false);
  assert.equal(legacy.has('bad'), false);
  const taken = mi.effectiveTaken(med, [
    mkLog('m1', '2026-12-19', '08:00', { taken_at: '2026-12-19T00:03:00.000Z' }),
    mkLog('m1', '2026-12-19', '08:00', { deleted_at: '2026-12-19T02:00:00.000Z' }),
    mkLog('m1', '2026-12-18', '20:00', { deleted_at: '2026-12-18T13:00:00.000Z' }),
    mkLog('m1', '2026-12-18', '08:00'),
    mkLog('m2', '2026-12-17', '08:00'),
  ]);
  assert.equal(taken.size, 3);
  assert.equal(taken.get('2026-12-19|08:00').source, 'log');
  assert.equal(taken.get('2026-12-19|08:00').takenAt, '2026-12-19T00:03:00.000Z');
  assert.equal(taken.get('2026-12-19|20:00').source, 'legacy');
  assert.equal(taken.get('2026-12-19|20:00').takenAt, '2026-12-19T20:00:00+08:00');
  assert.equal(taken.get('2026-12-18|08:00').source, 'log');
  assert.equal(taken.has('2026-12-18|20:00'), false, '软删日志不得被旧字段兜底复活');
  assert.equal(taken.has('2026-12-17|08:00'), false);

  // taken_slots_json 损坏时仍可用 last_taken_date 兜底（全槽位）
  const broken = baseMed({ taken_slots_json: '{oops', last_taken_date: '2026-12-17' });
  assert.deepEqual([...mi.effectiveTaken(broken, []).keys()].sort(), ['2026-12-17|08:00', '2026-12-17|20:00']);
  // 仅在部分槽位缺失时由 last_taken_date 补齐
  const partialLegacy = baseMed({ taken_slots_json: JSON.stringify({ '08:00': '2026-12-19' }), last_taken_date: '2026-12-18' });
  assert.deepEqual([...mi.effectiveTaken(partialLegacy, []).keys()].sort(), ['2026-12-18|20:00', '2026-12-19|08:00']);
  // last_taken_date 非法 / 数组 / null 均忽略
  for (const odd of ['2026-02-30', '', 12345]) {
    assert.equal(mi.effectiveTaken(baseMed({ taken_slots_json: null, last_taken_date: odd }), []).size, 0);
  }
  assert.equal(mi.effectiveTaken(baseMed({ taken_slots_json: '["08:00"]', last_taken_date: null }), []).size, 0);
});

// ===========================================================================
section('3. 纯逻辑：7/30 天依从率 / streak');
// ===========================================================================
const ADHERENCE_SLOTS = ['08:00', '20:00'];
const ADHERENCE_DAYS = ['2026-12-14', '2026-12-15', '2026-12-16', '2026-12-17', '2026-12-18', '2026-12-19'];
const fullSix = ADHERENCE_DAYS.flatMap((d) => completeDay('m1', d, ADHERENCE_SLOTS));

await check('adherenceForRange：7 天整周期（创建日起），应服=每日槽位×天数，缺一天扣 2 次', () => {
  const med = baseMed({ created_at: '2026-12-14T00:00:00.000Z' });
  const logs = [...fullSix, mkLog('m1', '2026-12-20', '08:00')];
  const taken = mi.effectiveTaken(med, logs);
  const w7 = mi.adherenceForRange(med, taken, '2026-12-20', 7);
  assert.deepEqual(w7, { days: 7, expected: 14, taken: 13, rate: 0.9286 });
  const w30 = mi.adherenceForRange(med, taken, '2026-12-20', 30);
  assert.deepEqual(w30, { days: 30, expected: 14, taken: 13, rate: 0.9286 });
  const ins = mi.medicationInsight(med, logs, '2026-12-20', 600, '2026-12-20');
  assert.deepEqual(ins.adherence['7d'], w7);
  assert.deepEqual(ins.adherence['30d'], w30);
});

await check('adherenceForRange：创建满 30 天 → 7 天 14 次、30 天 60 次；仅取窗口内日志', () => {
  const med = baseMed({ created_at: '2026-11-01T00:00:00.000Z' });
  const logs = [
    mkLog('m1', '2026-12-20', '08:00'),
    mkLog('m1', '2026-11-01', '08:00'),
    mkLog('m1', '2026-11-20', '20:00'),
  ];
  const taken = mi.effectiveTaken(med, logs);
  assert.deepEqual(mi.adherenceForRange(med, taken, '2026-12-20', 7), { days: 7, expected: 14, taken: 1, rate: 0.0714 });
  assert.deepEqual(mi.adherenceForRange(med, taken, '2026-12-20', 30), { days: 30, expected: 60, taken: 1, rate: 0.0167 });
  // 30 天窗口起点 2026-11-21T00:00:00+08:00；11-20 的日志不在窗口内
  assert.equal(mi.adherenceForRange(med, taken, '2026-12-20', 31).taken, 2);
  assert.equal(mi.adherenceForRange(med, taken, '2026-12-20', 50).taken, 3);
});

await check('adherenceForRange：创建日按北京时间归属（16:00Z 起算次日；窗口固定 7 天 12-14..12-20）', () => {
  // created_at = 2026-12-16T16:00Z → 北京 12-17 00:00 → 窗口内只需服 12-17..12-20（4 天 = 8 次）
  const a = baseMed({ created_at: '2026-12-16T16:00:00.000Z' });
  assert.deepEqual(mi.adherenceForRange(a, new Map(), '2026-12-20', 7), { days: 7, expected: 8, taken: 0, rate: 0 });
  // created_at = 2026-12-16T15:59Z → 北京 12-16 23:59 → 窗口内含 12-16..12-20（5 天 = 10 次）
  const b = baseMed({ created_at: '2026-12-16T15:59:00.000Z' });
  assert.deepEqual(mi.adherenceForRange(b, new Map(), '2026-12-20', 7), { days: 7, expected: 10, taken: 0, rate: 0 });
  // 创建日恰为窗口首日 12-14（北京）：created_at 12-13T16:30Z → 整天 7 天 14 次
  const c = baseMed({ created_at: '2026-12-13T16:30:00.000Z' });
  assert.deepEqual(mi.adherenceForRange(c, new Map(), '2026-12-20', 7), { days: 7, expected: 14, taken: 0, rate: 0 });
  // 创建日早于窗口首日 → 同样整天 7 天 14 次
  const d = baseMed({ created_at: '2026-12-13T15:59:00.000Z' });
  assert.deepEqual(mi.adherenceForRange(d, new Map(), '2026-12-20', 7), { days: 7, expected: 14, taken: 0, rate: 0 });
});

await check('adherenceForRange：当日创建只计当天；未来/停用/删除/无计划/非法 days → expected 0, rate null', () => {
  const createdToday = baseMed({ created_at: '2026-12-20T02:00:00.000Z' });
  assert.deepEqual(mi.adherenceForRange(createdToday, new Map(), '2026-12-20', 7), { days: 7, expected: 2, taken: 0, rate: 0 });
  const future = baseMed({ created_at: '2026-12-25T00:00:00.000Z' });
  assert.deepEqual(mi.adherenceForRange(future, new Map(), '2026-12-20', 7), { days: 7, expected: 0, taken: 0, rate: null });
  const inactive = baseMed({ is_active: 0 });
  assert.deepEqual(mi.adherenceForRange(inactive, new Map(), '2026-12-20', 7), { days: 7, expected: 0, taken: 0, rate: null });
  const deleted = baseMed({ deleted_at: '2026-12-10T00:00:00.000Z' });
  assert.equal(mi.adherenceForRange(deleted, new Map(), '2026-12-20', 7).rate, null);
  const noSchedule = baseMed({ schedule_time: 'nope' });
  assert.deepEqual(mi.adherenceForRange(noSchedule, new Map(), '2026-12-20', 7), { days: 7, expected: 0, taken: 0, rate: null });
  assert.deepEqual(mi.adherenceForRange(baseMed(), new Map(), '2026-12-20', 0), { days: 0, expected: 0, taken: 0, rate: null });
  assert.deepEqual(mi.adherenceForRange(baseMed(), new Map(), '2026-12-20', -7), { days: -7, expected: 0, taken: 0, rate: null });
  assert.deepEqual(mi.adherenceForRange(baseMed(), new Map(), '2026-12-20', Number.NaN), { days: 0, expected: 0, taken: 0, rate: null });
  assert.deepEqual(mi.adherenceForRange(baseMed(), new Map(), '2026-12-20', Number.POSITIVE_INFINITY), { days: 0, expected: 0, taken: 0, rate: null });
  assert.deepEqual(mi.adherenceForRange(baseMed(), new Map(), '2026-12-20', 1.5), { days: 1, expected: 2, taken: 0, rate: 0 });
  assert.equal(mi.adherenceForRange(baseMed(), new Map(), 'bad-date', 7).rate, null);
});

await check('adherenceForRange：软删日志、重复槽、计划外槽位、他药、窗口外日志不计入分子', () => {
  const med = baseMed({ created_at: '2026-12-01T00:00:00.000Z' });
  const logs = [
    mkLog('m1', '2026-12-20', '08:00'),
    mkLog('m1', '2026-12-20', '08:00', { deleted_at: '2026-12-20T02:00:00.000Z' }),
    mkLog('m1', '2026-12-20', '09:00'),
    mkLog('m2', '2026-12-20', '20:00'),
    mkLog('m1', '2026-11-01', '08:00'),
  ];
  assert.deepEqual(mi.adherenceForRange(med, mi.effectiveTaken(med, logs), '2026-12-20', 7), { days: 7, expected: 14, taken: 1, rate: 0.0714 });
  // 仅软删日志：分子为 0
  const onlyDeleted = [mkLog('m1', '2026-12-20', '08:00', { deleted_at: '2026-12-20T02:00:00.000Z' })];
  assert.equal(mi.adherenceForRange(med, mi.effectiveTaken(med, onlyDeleted), '2026-12-20', 7).taken, 0);
});

await check('streakFor：今天未完成时从昨天起算；补齐今天则含今天；断一天清零', () => {
  const med = baseMed(); // created 2026-12-01
  // 12-17/18/19 完整，今天只打了 08:00 → 今天未完成，不计今天也不算断
  const logsA = [
    ...completeDay('m1', '2026-12-17', ADHERENCE_SLOTS),
    ...completeDay('m1', '2026-12-18', ADHERENCE_SLOTS),
    ...completeDay('m1', '2026-12-19', ADHERENCE_SLOTS),
    mkLog('m1', '2026-12-20', '08:00'),
  ];
  assert.equal(mi.streakFor(med, mi.effectiveTaken(med, logsA), '2026-12-20'), 3);
  // 补齐 20:00 → 4
  const logsB = [...logsA, mkLog('m1', '2026-12-20', '20:00')];
  assert.equal(mi.streakFor(med, mi.effectiveTaken(med, logsB), '2026-12-20'), 4);
  // 今天完全没打，但 17/18/19 完整 → 仍为 3
  assert.equal(mi.streakFor(med, mi.effectiveTaken(med, logsA.slice(0, 6)), '2026-12-20'), 3);
  // 18 断一天：19 完整 + 今天完整 → 2；今天未完成 → 1
  const logsC = [...completeDay('m1', '2026-12-17', ADHERENCE_SLOTS), ...completeDay('m1', '2026-12-19', ADHERENCE_SLOTS), ...completeDay('m1', '2026-12-20', ADHERENCE_SLOTS)];
  assert.equal(mi.streakFor(med, mi.effectiveTaken(med, logsC), '2026-12-20'), 2);
  // 今天完全未打，只有 12-19 完整（12-18 断）→ 1
  const logsD = [...completeDay('m1', '2026-12-17', ADHERENCE_SLOTS), ...completeDay('m1', '2026-12-19', ADHERENCE_SLOTS)];
  assert.equal(mi.streakFor(med, mi.effectiveTaken(med, logsD), '2026-12-20'), 1);
  // 昨天也断 → 0
  assert.equal(mi.streakFor(med, mi.effectiveTaken(med, [mkLog('m1', '2026-12-17', '08:00'), mkLog('m1', '2026-12-17', '20:00')]), '2026-12-20'), 0);
});

await check('streakFor：不早于创建日；部分打卡不算完成；停用/删除/无计划/非法日期 → 0', () => {
  const med = baseMed({ created_at: '2026-12-19T00:00:00.000Z' });
  const logs = [...completeDay('m1', '2026-12-18', ADHERENCE_SLOTS), ...completeDay('m1', '2026-12-19', ADHERENCE_SLOTS), ...completeDay('m1', '2026-12-20', ADHERENCE_SLOTS)];
  const taken = mi.effectiveTaken(med, logs);
  assert.equal(mi.streakFor(med, taken, '2026-12-20'), 2, '12-18 早于创建日不应计入');
  // 只打一个槽位不算完成
  const partial = mi.effectiveTaken(med, [...completeDay('m1', '2026-12-19', ADHERENCE_SLOTS), mkLog('m1', '2026-12-20', '08:00')]);
  assert.equal(mi.streakFor(med, partial, '2026-12-20'), 1);
  assert.equal(mi.streakFor(baseMed({ is_active: 0 }), taken, '2026-12-20'), 0);
  assert.equal(mi.streakFor(baseMed({ deleted_at: '2026-12-20T00:00:00.000Z' }), taken, '2026-12-20'), 0);
  assert.equal(mi.streakFor(baseMed({ schedule_time: '' }), taken, '2026-12-20'), 0);
  assert.equal(mi.streakFor(med, taken, 'bad-date'), 0);
});

await check('streakFor：旧字段 last_taken_date 打卡也能计入；长连续（40 天）不截断', () => {
  const legacy = baseMed({ taken_slots_json: null, last_taken_date: '2026-12-20' });
  assert.equal(mi.streakFor(legacy, mi.effectiveTaken(legacy, []), '2026-12-20'), 1);
  const med = baseMed({ created_at: '2026-11-01T00:00:00.000Z' });
  const logs: Json[] = [];
  for (let i = 0; i < 40; i++) logs.push(...completeDay('m1', mi.shiftDay('2026-12-20', -i), ADHERENCE_SLOTS));
  assert.equal(mi.streakFor(med, mi.effectiveTaken(med, logs), '2026-12-20'), 40);
});

// ===========================================================================
section('4. 纯逻辑：余药 / 续方提醒');
// ===========================================================================
await check('stockInsightFor：ok / low / empty / unknown 与 remaining_days 估算', () => {
  const s = (over: Json) => mi.stockInsightFor(baseMed(over));
  // 10 片，每日 2 次 × 1 片 = 5 天 ≤ 7 → low
  const low = s({ stock_qty: 10, stock_unit: '片' });
  assert.equal(low.status, 'low');
  assert.equal(low.stock_qty, 10);
  assert.equal(low.daily_usage, 2);
  assert.equal(low.remaining_days, 5);
  assert.equal(low.refill_remind_days, 7);
  assert.equal(low.refill_remind, true);
  assert.equal(low.alert, true);
  // 14 片 → 7 天，正好等于提醒阈值 → low（≤）
  assert.equal(s({ stock_qty: 14 }).status, 'low');
  assert.equal(s({ stock_qty: 14 }).remaining_days, 7);
  // 14.2 片 → 7.1 天 > 7 → ok
  const ok = s({ stock_qty: 14.2 });
  assert.equal(ok.status, 'ok');
  assert.equal(ok.remaining_days, 7.1);
  assert.equal(ok.alert, false);
  assert.equal(s({ stock_qty: 100 }).status, 'ok');
  // 0 / 负数 → empty
  for (const q of [0, -3]) {
    const e = s({ stock_qty: q });
    assert.equal(e.status, 'empty');
    assert.equal(e.remaining_days, 0);
    assert.equal(e.alert, true);
  }
  // 空余量但提醒关闭 → status 仍 empty，但 alert=false
  const off = s({ stock_qty: 0, refill_remind: 0 });
  assert.equal(off.status, 'empty');
  assert.equal(off.refill_remind, false);
  assert.equal(off.alert, false);
  // 未知：null / 非数值 / NaN / 未提供
  for (const q of [null, undefined, 'abc', Number.NaN, Number.POSITIVE_INFINITY, {}]) {
    assert.equal(s({ stock_qty: q }).status, 'unknown');
    assert.equal(s({ stock_qty: q }).remaining_days, null);
    assert.equal(s({ stock_qty: q }).alert, false);
  }
  assert.equal(s({}).status, 'unknown');
});

await check('stockInsightFor：dose_per_take / refill_remind_days / 单位 / 无计划 的合法化与边界', () => {
  const s = (over: Json) => mi.stockInsightFor(baseMed(over));
  // 每次 2 片，每日 2 次 → 每日 4 片；20 片 → 5 天
  const dose2 = s({ stock_qty: 20, dose_per_take: 2, stock_unit: ' 片 ' });
  assert.equal(dose2.dose_per_take, 2);
  assert.equal(dose2.daily_usage, 4);
  assert.equal(dose2.remaining_days, 5);
  assert.equal(dose2.status, 'low');
  assert.equal(dose2.stock_unit, '片');
  // 非法剂量回退 1
  for (const bad of [0, -2, null, undefined, 'x', Number.NaN, Number.POSITIVE_INFINITY]) {
    assert.equal(s({ stock_qty: 10, dose_per_take: bad }).dose_per_take, 1, `dose=${String(bad)}`);
    assert.equal(s({ stock_qty: 10, dose_per_take: bad }).daily_usage, 2);
  }
  // 提醒天数：0 关闭 low 告警；非法回退 7；>365 截断 365
  const zero = s({ stock_qty: 10, refill_remind_days: 0 });
  assert.equal(zero.refill_remind_days, 0);
  assert.equal(zero.status, 'ok');
  assert.equal(zero.alert, false);
  assert.equal(s({ stock_qty: 1, refill_remind_days: 30 }).status, 'low');
  assert.equal(s({ stock_qty: 1, refill_remind_days: 30 }).alert, true);
  assert.equal(s({ stock_qty: 10, refill_remind_days: 'abc' }).refill_remind_days, 7);
  assert.equal(s({ stock_qty: 10, refill_remind_days: -5 }).refill_remind_days, 0);
  assert.equal(s({ stock_qty: 10, refill_remind_days: 9999 }).refill_remind_days, 365);
  assert.equal(s({ stock_qty: 10, refill_remind_days: 3.9 }).refill_remind_days, 3);
  // 余量存在但无有效计划 → 无法估算剩余天数 → unknown
  const noPlan = s({ schedule_time: '', stock_qty: 10 });
  assert.equal(noPlan.status, 'unknown');
  assert.equal(noPlan.remaining_days, null);
  assert.equal(noPlan.daily_usage, null);
  // 余量为 0 且无计划 → 仍 empty（≤0 优先）
  assert.equal(s({ schedule_time: '', stock_qty: 0 }).status, 'empty');
  // 余量 1 但每日用量 2 → 0.5 天 low
  const half = s({ stock_qty: 1 });
  assert.equal(half.remaining_days, 0.5);
  assert.equal(half.status, 'low');
  // 单位缺省 / 过长截断 / 非字符串
  assert.equal(s({ stock_unit: null }).stock_unit, '');
  assert.equal(s({ stock_qty: 10, stock_unit: 42 }).stock_unit, '');
  assert.equal(s({ stock_unit: ' 很'.repeat(60) }).stock_unit.length, 24);
});

await check('parseAddQty / nextStockQty：默认 1、正数、上限、浮点归一与非法输入兜底', () => {
  for (const empty of [undefined, null]) {
    assert.deepEqual(mi.parseAddQty(empty), { ok: true, addQty: 1 });
  }
  assert.deepEqual(mi.parseAddQty(5), { ok: true, addQty: 5 });
  assert.deepEqual(mi.parseAddQty(0.1), { ok: true, addQty: 0.1 });
  assert.deepEqual(mi.parseAddQty(12.3456), { ok: true, addQty: 12.346 });
  assert.deepEqual(mi.parseAddQty(10000), { ok: true, addQty: 10000 });
  assert.deepEqual(mi.parseAddQty(10001), { ok: false, code: 'add_qty_too_large' });
  assert.deepEqual(mi.parseAddQty(0.0004), { ok: false, code: 'invalid_add_qty' });
  for (const bad of [0, -1, '5', true, Number.NaN, Number.POSITIVE_INFINITY, {}, []]) {
    assert.deepEqual(mi.parseAddQty(bad), { ok: false, code: 'invalid_add_qty' }, `add=${JSON.stringify(bad)}`);
  }
  assert.deepEqual(mi.nextStockQty(null, 0.1), { ok: true, stockQty: 0.1 });
  assert.deepEqual(mi.nextStockQty(undefined, 0.2), { ok: true, stockQty: 0.2 });
  assert.deepEqual(mi.nextStockQty(0.1, 0.2), { ok: true, stockQty: 0.3 });
  assert.deepEqual(mi.nextStockQty(99999.5, 0.5), { ok: true, stockQty: 100000 });
  assert.deepEqual(mi.nextStockQty(99999.5, 1), { ok: false, code: 'stock_limit' });
  assert.deepEqual(mi.nextStockQty(-5, 2), { ok: true, stockQty: 2 });
  assert.deepEqual(mi.nextStockQty('abc', 2), { ok: true, stockQty: 2 });
  assert.deepEqual(mi.nextStockQty(Number.NaN, 2), { ok: true, stockQty: 2 });
});

// ===========================================================================
section('5. 纯逻辑：汇总 buildMedicationInsights');
// ===========================================================================
await check('buildMedicationInsights：过滤停用/已删除、保留顺序、summary 聚合与空列表兜底', () => {
  const meds = [
    baseMed({ id: 'a', created_at: '2026-12-04T00:00:00.000Z', stock_qty: 14 }), // low
    baseMed({ id: 'b', med_name: '已停', is_active: 0 }),
    baseMed({ id: 'c', med_name: '已删', deleted_at: '2026-12-01T00:00:00.000Z' }),
    baseMed({ id: 'd', schedule_time: '09:00', created_at: '2026-12-04T00:00:00.000Z', stock_qty: null }),
    baseMed({ id: 'e', schedule_time: '07:00', created_at: '2026-12-04T00:00:00.000Z', stock_qty: 100, refill_remind: 0 }),
  ];
  const logs = [
    ...completeDay('a', '2026-12-19', ADHERENCE_SLOTS),
    mkLog('a', '2026-12-20', '08:00'),
    mkLog('a', '2026-12-20', '20:00'),
    mkLog('d', '2026-12-20', '09:00'),
    mkLog('e', '2026-12-20', '07:00'),
  ];
  const out = mi.buildMedicationInsights(meds, logs, '2026-12-20', 10 * 60, '2026-12-20');
  assert.equal(out.today, '2026-12-20');
  assert.equal(out.timezone, 'Asia/Shanghai');
  assert.deepEqual(out.medications.map((m: Json) => m.id), ['a', 'd', 'e']);
  assert.deepEqual(out.summary, {
    medications: 3,
    due_today: 4,
    taken_today: 4,
    pending_today: 0,
    missed_today: 0,
    completed_today: 3,
    completion_rate: 1,
    adherence_7d: { expected: 28, taken: 6, rate: 0.2143 },
    adherence_30d: { expected: 68, taken: 6, rate: 0.0882 },
    needs_refill: 1,
    low: 1,
    empty: 0,
    unknown: 1,
    ok: 1,
    streak_max: 2,
    all_done_today: true,
  });
  // a：今天完成 + 昨天完成 → streak 2；d、e：今天均完成 → 各 1
  assert.deepEqual(out.medications.map((m: Json) => m.streak), [2, 1, 1]);
  // a 的 7 天窗口 12-14..12-20 共 14 次应服，已服 12-19 两次 + 12-20 两次 = 4 → 0.2857
  assert.deepEqual(out.medications[0].adherence['7d'], { days: 7, expected: 14, taken: 4, rate: 0.2857 });
  // e 的 refill_remind=0 → 即使 stock 少也不计 needs_refill；这里 stock 充足
  const empty = mi.buildMedicationInsights([], [], '2026-12-20', 0, '2026-12-20');
  assert.deepEqual(empty.medications, []);
  assert.equal(empty.summary.completion_rate, null);
  assert.equal(empty.summary.adherence_7d.rate, null);
  assert.equal(empty.summary.adherence_30d.rate, null);
  assert.equal(empty.summary.streak_max, 0);
  assert.equal(empty.summary.all_done_today, false);
  // 合法输入兜底：null/非数组不崩溃
  const junk = mi.buildMedicationInsights(null as never, null as never, 'bad', 0, 'bad');
  assert.deepEqual(junk.medications, []);
  // 非法 today 回退为北京时间的今天（而不是抛错或回显非法值）
  assert.equal(junk.today, mi.beijingToday());
  assert.equal(junk.timezone, 'Asia/Shanghai');
  // 单条函数对 null 药物也安全兜底
  assert.equal(mi.stockInsightFor(null as never).status, 'unknown');
  assert.equal(mi.streakFor(null as never, new Map(), '2026-12-20'), 0);
  assert.equal(mi.adherenceForRange(null as never, new Map(), '2026-12-20', 7).rate, null);
  assert.equal(mi.effectiveTaken(null as never, []).size, 0);
  const nullInsight = mi.medicationInsight(null as never, [], '2026-12-20', 600, '2026-12-20');
  assert.deepEqual([nullInsight.today.status, nullInsight.today.due, nullInsight.stock.status, nullInsight.schedule], ['none', 0, 'unknown', []]);
});

// ===========================================================================
section('6. 数据库迁移：旧库幂等补列 + medication_logs 表/索引');
// ===========================================================================
await check('migrateExtraColumns：旧 medications（14 列）补 5 列，默认值/旧数据保留，重复执行幂等', async () => {
  const BetterSqlite3 = (await import('better-sqlite3')).default;
  const mem = new BetterSqlite3(':memory:');
  mem.pragma('foreign_keys = OFF');
  mem.exec(`
    CREATE TABLE todos (id TEXT PRIMARY KEY);
    CREATE TABLE daily_briefings (id TEXT PRIMARY KEY);
    CREATE TABLE medications (
      id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, person_name TEXT, med_name TEXT, dosage TEXT, schedule_time TEXT,
      taken_slots_json TEXT, last_taken_date TEXT, notes TEXT, is_active INTEGER DEFAULT 1,
      created_at TEXT, updated_at TEXT, deleted_at TEXT, change_seq INTEGER DEFAULT 0
    );
    INSERT INTO medications (id, owner_id, person_name, med_name, dosage, schedule_time, taken_slots_json, last_taken_date, notes, is_active, created_at, updated_at)
    VALUES ('old-med', 'm-old', '爷爷', '旧药', '1 片', '08:00, 20:00', '{"08:00":"2026-01-02"}', '', '饭后', 1, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');
  `);
  const colNames = (t: string): string[] => (mem.prepare(`PRAGMA table_info(${t})`).all() as Array<{ name: string }>).map((c) => c.name);
  assert.deepEqual(colNames('medications').sort(), ['change_seq', 'created_at', 'deleted_at', 'dosage', 'id', 'is_active', 'last_taken_date', 'med_name', 'notes', 'owner_id', 'person_name', 'schedule_time', 'taken_slots_json', 'updated_at']);
  migrateExtraColumns(mem as never);
  for (const c of ['stock_qty', 'stock_unit', 'dose_per_take', 'refill_remind_days', 'refill_remind']) {
    assert.ok(colNames('medications').includes(c), `缺列 ${c}`);
  }
  const row = mem.prepare(`SELECT * FROM medications WHERE id = ?`).get('old-med') as Json;
  assert.equal(row.person_name, '爷爷');
  assert.equal(row.med_name, '旧药');
  assert.equal(row.dosage, '1 片');
  assert.equal(row.schedule_time, '08:00, 20:00');
  assert.equal(row.taken_slots_json, '{"08:00":"2026-01-02"}');
  assert.equal(row.notes, '饭后');
  assert.equal(row.is_active, 1);
  assert.equal(row.created_at, '2026-01-01T00:00:00.000Z');
  assert.equal(row.updated_at, '2026-01-01T00:00:00.000Z');
  assert.equal(row.stock_qty, null);
  assert.equal(row.stock_unit, null);
  assert.equal(row.dose_per_take, 1);
  assert.equal(row.refill_remind_days, 7);
  assert.equal(row.refill_remind, 1);
  assert.deepEqual(colNames('medication_logs').sort(), ['created_at', 'deleted_at', 'id', 'medication_id', 'owner_id', 'slot', 'taken_at', 'taken_date', 'updated_at']);
  const idx = (mem.prepare(`PRAGMA index_list(medication_logs)`).all() as Array<{ name: string; unique: number }>);
  const uniqueIdx = idx.find((i) => i.name === 'idx_medication_logs_unique');
  assert.ok(uniqueIdx, '缺唯一索引 idx_medication_logs_unique');
  assert.equal(uniqueIdx!.unique, 1);
  assert.ok(idx.find((i) => i.name === 'idx_medication_logs_owner_date'), '缺普通索引 idx_medication_logs_owner_date');
  const insert = (id: string) =>
    mem.prepare(`INSERT INTO medication_logs (id, owner_id, medication_id, slot, taken_date, taken_at, created_at, updated_at) VALUES (?, 'm-old', 'old-med', '08:00', '2026-01-02', '2026-01-02T00:00:00.000Z', '2026-01-02T00:00:00.000Z', '2026-01-02T00:00:00.000Z')`).run(id);
  insert('log-1');
  assert.throws(() => insert('log-2'), /UNIQUE constraint failed/);
  // 重复执行不报错、不重复加列、不丢数据
  migrateExtraColumns(mem as never);
  const dupCols = colNames('medications').filter((c) => c === 'stock_qty');
  assert.equal(dupCols.length, 1);
  assert.equal((mem.prepare(`SELECT COUNT(*) AS n FROM medications`).get() as Json).n, 1);
  assert.equal((mem.prepare(`SELECT COUNT(*) AS n FROM medication_logs`).get() as Json).n, 1);
  // 模拟“半旧库”：缺表且缺其中一列，再次启动可自愈
  mem.exec(`DROP TABLE medication_logs; ALTER TABLE medications DROP COLUMN stock_unit;`);
  migrateExtraColumns(mem as never);
  assert.ok(colNames('medications').includes('stock_unit'));
  assert.ok(colNames('medication_logs').includes('taken_date'));
  assert.equal((mem.prepare(`SELECT notes FROM medications WHERE id = 'old-med'`).get() as Json).notes, '饭后');
  mem.close();
});

// ===========================================================================
section('7. 启动真实应用（临时库）：schema / resources 新列');
// ===========================================================================
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const adminRow = db.prepare(`SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1`).get() as Json;
assert.ok(adminRow?.id, '管理员账号应已创建');
const ADMIN: Record<string, string> = { 'x-api-key': process.env['LIFEOS_ADMIN_KEY'] as string };
const SECOND_KEY = 'second-member-key-for-med-insights-check-0123456789abcdef';
const THIRD_KEY = 'third-member-key-for-med-insights-check-0123456789abcdef01';
const SECOND: Record<string, string> = { 'x-api-key': SECOND_KEY };
const THIRD: Record<string, string> = { 'x-api-key': THIRD_KEY };
const SECOND_ID = 'm-second';
const THIRD_ID = 'm-third';
const insertMember = db.prepare(`INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, ?, ?)`);
insertMember.run(SECOND_ID, '第二位成员', sha256(SECOND_KEY), '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');
insertMember.run(THIRD_ID, '第三位成员', sha256(THIRD_KEY), '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');
const ADMIN_ID = adminRow.id as string;

async function api(method: string, url: string, payload?: Json, headers: Record<string, string> = ADMIN): Promise<{ status: number; body: Json }> {
  const res = await app.inject({ method: method as never, url, headers, ...(payload === undefined ? {} : { payload }) });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}
const getRow = (id: string): Json => db.prepare(`SELECT * FROM medications WHERE id = ?`).get(id) as Json;
const logRows = (medId: string): Json[] => db.prepare(`SELECT * FROM medication_logs WHERE medication_id = ? ORDER BY slot ASC, taken_date ASC`).all(medId) as Json[];
const activeLogCount = (medId: string): number => (db.prepare(`SELECT COUNT(*) AS n FROM medication_logs WHERE medication_id = ? AND deleted_at IS NULL`).get(medId) as Json).n;
const setCreatedAt = (id: string, iso: string): void => {
  db.prepare(`UPDATE medications SET created_at = ? WHERE id = ?`).run(iso, id);
};
const midnightUtc = (day: string): string => `${day}T00:00:00.000Z`;

async function putMed(payload: Json, headers: Record<string, string> = ADMIN): Promise<Json> {
  const res = await api('PUT', '/api/medications', payload, headers);
  assert.ok(res.status === 200 || res.status === 201, `PUT /api/medications 期望 200/201，实际 ${res.status} ${JSON.stringify(res.body).slice(0, 300)}`);
  return res.body;
}
const insights = async (today: string | null, headers: Record<string, string> = ADMIN) =>
  api('GET', `/api/medication-insights${today === null ? '' : `?today=${encodeURIComponent(today)}`}`, undefined, headers);
const take = async (id: string, payload: Json, headers: Record<string, string> = ADMIN) => api('POST', `/api/medications/${id}/take`, payload, headers);
const revoke = async (id: string, query: string, headers: Record<string, string> = ADMIN) => api('DELETE', `/api/medications/${id}/take${query}`, undefined, headers);
const refill = async (id: string, payload?: Json, headers: Record<string, string> = ADMIN) => api('POST', `/api/medications/${id}/refill`, payload, headers);

await check('schema.sql 新建库：medications 含 5 个新列（可空 / 默认值）与唯一索引', () => {
  const info = db.prepare(`PRAGMA table_info(medications)`).all() as Array<{ name: string; type: string; notnull: number; dflt_value: string | null }>;
  const byName = Object.fromEntries(info.map((c) => [c.name, c]));
  for (const [name, type, dflt] of [
    ['stock_qty', 'REAL', null],
    ['stock_unit', 'TEXT', null],
    ['dose_per_take', 'REAL', '1'],
    ['refill_remind_days', 'INTEGER', '7'],
    ['refill_remind', 'INTEGER', '1'],
  ] as Array<[string, string, string | null]>) {
    assert.ok(byName[name], `缺列 ${name}`);
    assert.equal(byName[name]!.type, type, `${name} 类型`);
    assert.equal(byName[name]!.notnull, 0, `${name} 应可空`);
    assert.equal(byName[name]!.dflt_value, dflt, `${name} 默认值`);
  }
  const idx = db.prepare(`PRAGMA index_list(medication_logs)`).all() as Array<{ name: string; unique: number }>;
  assert.equal(idx.find((i) => i.name === 'idx_medication_logs_unique')?.unique, 1);
  assert.ok(idx.find((i) => i.name === 'idx_medication_logs_owner_date'));
});

await check('资源 PUT 接受新列并写库；旧列不变；资源可见性保持 owner_write_family_read', async () => {
  const res = await api('PUT', '/api/medications', {
    id: 'm-a1', person_name: '爸爸', med_name: '降压药', dosage: '5mg/片', schedule_time: '08:00, 20:00',
    notes: '晨起服用', stock_qty: 10, stock_unit: '片', dose_per_take: 1, refill_remind_days: 7, refill_remind: 1, is_active: 1,
  }, ADMIN);
  assert.equal(res.status, 201, JSON.stringify(res.body).slice(0, 300));
  const row = getRow('m-a1');
  assert.equal(row.owner_id, ADMIN_ID);
  assert.equal(row.stock_qty, 10);
  assert.equal(row.stock_unit, '片');
  assert.equal(row.dose_per_take, 1);
  assert.equal(row.refill_remind_days, 7);
  assert.equal(row.refill_remind, 1);
  assert.equal(row.notes, '晨起服用');
  // 只传旧列也能创建（新列走默认值），验证旧客户端/旧数据兼容
  const legacyRes = await api('PUT', '/api/medications', { id: 'm-defaults', person_name: '我', med_name: '默认值药', schedule_time: '08:00' }, ADMIN);
  assert.equal(legacyRes.status, 201, JSON.stringify(legacyRes.body).slice(0, 300));
  const def = getRow('m-defaults');
  assert.equal(def.stock_qty, null);
  assert.equal(def.stock_unit, null);
  assert.equal(def.dose_per_take, 1);
  assert.equal(def.refill_remind_days, 7);
  assert.equal(def.refill_remind, 1);
  // 删除该临时药，避免干扰后续 insights 断言
  db.prepare(`DELETE FROM medications WHERE id = 'm-defaults'`).run();
  // 资源层可见性：同家庭成员的 SECOND 仍可读（保持现状），但 insights 只返回本人
  const otherRead = await api('GET', '/api/medications/m-a1', undefined, SECOND);
  assert.equal(otherRead.status, 200);
  assert.equal(otherRead.body.row.id, 'm-a1');
});

// ---- 种子数据 ----
await putMed({ id: 'm-a1', person_name: '爸爸', med_name: '降压药', dosage: '5mg/片', schedule_time: '08:00, 20:00', notes: '晨起服用', stock_qty: 10, stock_unit: '片', dose_per_take: 1, refill_remind_days: 7, refill_remind: 1, is_active: 1 });
await putMed({ id: 'm-b1', person_name: '妈妈', med_name: '钙片', dosage: '1 片', schedule_time: '09:00' }, SECOND);
await putMed({ id: 'm-legacy', person_name: '爷爷', med_name: '旧版药A', schedule_time: '08:00, 20:00', taken_slots_json: JSON.stringify({ '08:00': '2026-12-09' }), last_taken_date: '' }, ADMIN);
await putMed({ id: 'm-legacy2', person_name: '奶奶', med_name: '旧版药B', schedule_time: '08:00, 20:00', taken_slots_json: JSON.stringify({ '08:00': '2026-12-08' }), last_taken_date: '' }, ADMIN);
await putMed({ id: 'm-inactive', person_name: '爷爷', med_name: '已停用药', schedule_time: '08:00', is_active: 0 }, ADMIN);
await putMed({ id: 'm-nostock', person_name: '我', med_name: '维生素D', schedule_time: '12:00' }, ADMIN);
await putMed({ id: 'm-t1', person_name: '我', med_name: '阿托伐他汀', dosage: '20mg', schedule_time: '08:00, 20:00', stock_qty: 10, stock_unit: '片', dose_per_take: 1, refill_remind_days: 7, refill_remind: 1 }, THIRD);
await putMed({ id: 'm-t2', person_name: '妈妈', med_name: '阿司匹林', dosage: '100mg', schedule_time: '09:00', stock_qty: 2, stock_unit: '片', dose_per_take: 1, refill_remind_days: 7, refill_remind: 1 }, THIRD);
await putMed({ id: 'm-t3', person_name: '爸爸', med_name: '二甲双胍', dosage: '0.5g', schedule_time: '12:30', stock_qty: 0, stock_unit: '片', dose_per_take: 1, refill_remind_days: 7, refill_remind: 1 }, THIRD);
await putMed({ id: 'm-t4', person_name: '爷爷', med_name: '氨氯地平', schedule_time: '21:00', stock_unit: '片', dose_per_take: 1, refill_remind_days: 7, refill_remind: 1 }, THIRD);
await putMed({ id: 'm-t5', person_name: '奶奶', med_name: '维生素B', schedule_time: '07:00', stock_qty: 100, stock_unit: '粒', dose_per_take: 1, refill_remind_days: 7, refill_remind: 1 }, THIRD);
await putMed({ id: 'm-t6', person_name: '奶奶', med_name: '停用药', schedule_time: '07:00', is_active: 0 }, THIRD);
await putMed({ id: 'm-t7', person_name: '奶奶', med_name: '已删药', schedule_time: '07:00' }, THIRD);
await api('DELETE', '/api/medications/m-t7', undefined, THIRD);

for (const id of ['m-a1', 'm-b1', 'm-legacy', 'm-legacy2', 'm-inactive', 'm-nostock', 'm-t1', 'm-t2', 'm-t3', 'm-t4', 'm-t5', 'm-t6']) {
  setCreatedAt(id, id === 'm-t1' ? '2026-12-04T00:00:00.000Z' : id === 'm-t2' || id === 'm-t3' || id === 'm-t4' || id === 'm-t5' ? '2026-12-01T00:00:00.000Z' : '2026-12-01T00:00:00.000Z');
}
assert.equal(getRow('m-t7').deleted_at !== null, true, 'm-t7 应已软删');

// THIRD 的历史打卡：m-t1 12-04..12-09 两槽全打 + 12-10 早槽；m-t2 12-09、12-10 各一次；m-t5 12-10 一次
const thirdLogs: Array<[string, string, string]> = [];
for (const d of ['2026-12-04', '2026-12-05', '2026-12-06', '2026-12-07', '2026-12-08', '2026-12-09']) {
  thirdLogs.push(['m-t1', d, '08:00'], ['m-t1', d, '20:00']);
}
thirdLogs.push(['m-t1', '2026-12-10', '08:00'], ['m-t2', '2026-12-09', '09:00'], ['m-t2', '2026-12-10', '09:00'], ['m-t5', '2026-12-10', '07:00']);
const insertLogStmt = db.prepare(`INSERT INTO medication_logs (id, owner_id, medication_id, slot, taken_date, taken_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`);
thirdLogs.forEach(([medId, day, slot], i) => {
  const at = `${day}T${slot}:00.000Z`;
  insertLogStmt.run(`seed-third-${i}`, THIRD_ID, medId, slot, day, at, at, at);
});

// ===========================================================================
section('8. HTTP：GET /api/medication-insights（鉴权 / today 校验 / 隔离）');
// ===========================================================================
const realNow = mi.beijingClock(new Date());

await check('未带 API Key：GET insights / POST take / DELETE take / POST refill 全部 401', async () => {
  const NOAUTH = {} as Record<string, string>;
  assert.equal((await api('GET', '/api/medication-insights', undefined, NOAUTH)).status, 401);
  assert.equal((await take('m-a1', { date: '2026-12-10', slot: '08:00' }, NOAUTH)).status, 401);
  assert.equal((await revoke('m-a1', '?date=2026-12-10&slot=08:00', NOAUTH)).status, 401);
  assert.equal((await refill('m-a1', { add_qty: 1 }, NOAUTH)).status, 401);
});

await check('today 严格校验：非法日历日/非严格格式/空串/重复参数 → 400 invalid_query', async () => {
  for (const bad of ['2026-02-30', '2026-02-29', '2026-13-01', '2026-12-20T00:00:00Z', '2026-1-1', '2026/12/20', ' 2026-12-20', '', 'abcd']) {
    const res = await insights(bad);
    assert.equal(res.status, 400, `today=${JSON.stringify(bad)} → ${res.status}`);
    assert.equal(res.body.error, 'invalid_query');
  }
  const dup = await api('GET', '/api/medication-insights?today=2026-12-20&today=2026-12-21');
  assert.equal(dup.status, 400);
  assert.equal(dup.body.error, 'invalid_query');
});

await check('默认 today=北京时间今天，返回本人激活药物、新列与统计字段齐全', async () => {
  const res = await insights(null);
  assert.equal(res.status, 200, JSON.stringify(res.body).slice(0, 300));
  assert.equal(res.body.today, realNow.date);
  assert.equal(res.body.timezone, 'Asia/Shanghai');
  assert.equal(res.body.actual_today, realNow.date);
  const meds = res.body.medications as Json[];
  assert.deepEqual(meds.map((m) => m.id), ['m-a1', 'm-legacy', 'm-legacy2', 'm-nostock'], '只返回管理员本人激活药物（不含 SECOND/THIRD、停用、已删）');
  const a1 = meds.find((m) => m.id === 'm-a1')!;
  assert.deepEqual(a1.schedule, ['08:00', '20:00']);
  assert.equal(a1.stock_unit, '片');
  assert.equal(a1.dose_per_take, 1);
  assert.equal(a1.refill_remind_days, 7);
  assert.equal(a1.refill_remind, 1);
  assert.equal(a1.stock.status, 'low');
  assert.equal(a1.stock.remaining_days, 5);
  assert.equal(a1.stock.alert, true);
  assert.deepEqual(['7d', '30d'].map((k) => Object.keys(a1.adherence[k]).sort().join(',')), ['days,expected,rate,taken', 'days,expected,rate,taken']);
  assert.equal(a1.today.date, realNow.date);
  assert.equal(a1.today.due, 2);
  assert.equal(a1.today.slots.length, 2);
  for (const m of meds) {
    assert.ok(Array.isArray(m.today.slots));
    assert.equal(typeof m.streak, 'number');
    assert.equal(typeof m.stock.status, 'string');
  }
  const summary = res.body.summary;
  assert.equal(summary.medications, 4);
  assert.equal(summary.due_today, 7);
  assert.equal(summary.taken_today, 0);
  assert.equal(summary.low + summary.empty + summary.unknown + summary.ok, 4);
  assert.equal(summary.low, 1);
  assert.equal(summary.unknown, 3);
  assert.equal(summary.empty, 0);
  assert.equal(summary.ok, 0);
  assert.equal(summary.needs_refill, 1);
  assert.equal(summary.all_done_today, false);
  const nostock = meds.find((m) => m.id === 'm-nostock')!;
  assert.equal(nostock.stock.status, 'unknown');
  assert.equal(nostock.stock.alert, false);
  // 响应中不得出现其他成员药物
  assert.equal(JSON.stringify(res.body).includes('m-b1'), false);
  assert.equal(JSON.stringify(res.body).includes('m-t1'), false);
});

await check('成员隔离：SECOND 只看到 m-b1；THIRD 只看到自己的 5 条激活药物', async () => {
  const res2 = await insights('2026-12-10', SECOND);
  assert.equal(res2.status, 200);
  const ids2 = (res2.body.medications as Json[]).map((m) => m.id);
  assert.deepEqual(ids2, ['m-b1']);
  assert.equal(res2.body.medications[0].stock.status, 'unknown');
  assert.equal(res2.body.medications[0].stock.alert, false);
  assert.equal(res2.body.summary.medications, 1);
  assert.equal(res2.body.summary.due_today, 1);
  assert.equal(res2.body.summary.missed_today, 1);
  assert.equal(res2.body.summary.unknown, 1);
  assert.equal(res2.body.summary.needs_refill, 0);

  const res3 = await insights('2026-12-10', THIRD);
  assert.equal(res3.status, 200);
  // 排序口径：created_at ASC, id ASC（m-t1 创建于 12-04，其余 12-01）
  assert.deepEqual((res3.body.medications as Json[]).map((m) => m.id), ['m-t2', 'm-t3', 'm-t4', 'm-t5', 'm-t1']);
  assert.equal(JSON.stringify(res3.body).includes('m-a1'), false);
  assert.equal(JSON.stringify(res3.body).includes('m-b1'), false);
});

await check('THIRD 固定 today=2026-12-10：每条药 today/7天/30天/streak/续药与 summary 精确值', async () => {
  const res = await insights('2026-12-10', THIRD);
  assert.equal(res.status, 200);
  const byId = Object.fromEntries((res.body.medications as Json[]).map((m) => [m.id, m]));

  const t1 = byId['m-t1'];
  assert.deepEqual(t1.today.slots.map((s: Json) => [s.slot, s.status]), [['08:00', 'taken'], ['20:00', 'missed']]);
  assert.equal(t1.today.slots[0].taken_at, '2026-12-10T08:00:00.000Z');
  assert.equal(t1.today.slots[0].source, 'log');
  assert.deepEqual([t1.today.due, t1.today.taken, t1.today.pending, t1.today.missed, t1.today.status], [2, 1, 0, 1, 'partial']);
  assert.deepEqual(t1.adherence['7d'], { days: 7, expected: 14, taken: 13, rate: 0.9286 });
  assert.deepEqual(t1.adherence['30d'], { days: 30, expected: 14, taken: 13, rate: 0.9286 });
  assert.equal(t1.streak, 6);
  assert.equal(t1.stock.status, 'low');
  assert.equal(t1.stock.remaining_days, 5);
  assert.equal(t1.stock.alert, true);

  const t2 = byId['m-t2'];
  assert.deepEqual([t2.today.due, t2.today.taken, t2.today.missed, t2.today.pending, t2.today.status], [1, 1, 0, 0, 'done']);
  assert.deepEqual(t2.adherence['7d'], { days: 7, expected: 7, taken: 2, rate: 0.2857 });
  assert.deepEqual(t2.adherence['30d'], { days: 30, expected: 10, taken: 2, rate: 0.2 });
  assert.equal(t2.streak, 2);
  assert.equal(t2.stock.status, 'low');
  assert.equal(t2.stock.remaining_days, 2);
  assert.equal(t2.stock.alert, true);

  const t3 = byId['m-t3'];
  assert.deepEqual([t3.today.due, t3.today.taken, t3.today.missed, t3.today.pending, t3.today.status], [1, 0, 1, 0, 'missed']);
  assert.deepEqual(t3.adherence['7d'], { days: 7, expected: 7, taken: 0, rate: 0 });
  assert.deepEqual(t3.adherence['30d'], { days: 30, expected: 10, taken: 0, rate: 0 });
  assert.equal(t3.streak, 0);
  assert.equal(t3.stock.status, 'empty');
  assert.equal(t3.stock.remaining_days, 0);
  assert.equal(t3.stock.alert, true);

  const t4 = byId['m-t4'];
  assert.deepEqual([t4.today.due, t4.today.status], [1, 'missed']);
  assert.deepEqual(t4.adherence['7d'], { days: 7, expected: 7, taken: 0, rate: 0 });
  assert.deepEqual(t4.adherence['30d'], { days: 30, expected: 10, taken: 0, rate: 0 });
  assert.equal(t4.streak, 0);
  assert.equal(t4.stock.status, 'unknown');
  assert.equal(t4.stock.stock_qty, null);
  assert.equal(t4.stock.remaining_days, null);
  assert.equal(t4.stock.alert, false);

  const t5 = byId['m-t5'];
  assert.deepEqual([t5.today.due, t5.today.taken, t5.today.status], [1, 1, 'done']);
  assert.deepEqual(t5.adherence['7d'], { days: 7, expected: 7, taken: 1, rate: 0.1429 });
  assert.deepEqual(t5.adherence['30d'], { days: 30, expected: 10, taken: 1, rate: 0.1 });
  assert.equal(t5.streak, 1);
  assert.equal(t5.stock.status, 'ok');
  assert.equal(t5.stock.remaining_days, 100);
  assert.equal(t5.stock.alert, false);

  assert.deepEqual(res.body.summary, {
    medications: 5,
    due_today: 6,
    taken_today: 3,
    pending_today: 0,
    missed_today: 3,
    completed_today: 2,
    completion_rate: 0.5,
    adherence_7d: { expected: 42, taken: 16, rate: 0.381 },
    adherence_30d: { expected: 54, taken: 16, rate: 0.2963 },
    needs_refill: 3,
    low: 2,
    empty: 1,
    unknown: 1,
    ok: 1,
    streak_max: 6,
    all_done_today: false,
  });
});

await check('未来参考日 today=2099-01-01：全部槽位待服、不误报漏服，今日完成度 0', async () => {
  const res = await insights('2099-01-01', ADMIN);
  assert.equal(res.status, 200);
  for (const m of res.body.medications as Json[]) {
    assert.equal(m.today.date, '2099-01-01');
    assert.equal(m.today.missed, 0);
    assert.equal(m.today.taken, 0);
    assert.equal(m.today.pending, m.today.due);
    assert.equal(m.today.status, m.today.due > 0 ? 'pending' : 'none');
  }
  assert.equal(res.body.summary.taken_today, 0);
  assert.equal(res.body.summary.missed_today, 0);
  assert.equal(res.body.summary.completion_rate, 0);
  assert.equal(res.body.summary.due_today, 7);
});

// ===========================================================================
section('9. HTTP：POST take 校验 / 幂等 / 旧字段镜像 / 旧数据兼容 / 跨日');
// ===========================================================================
await check('take 参数校验：缺字段/非法日期/非法 slot/非法 at/非对象 body → 400，且不落库', async () => {
  const badPayloads: Array<[string, Json | undefined]> = [
    ['空 body', {}],
    ['缺 slot', { date: '2026-12-10' }],
    ['缺 date', { slot: '08:00' }],
    ['坏日期', { date: '2026-02-30', slot: '08:00' }],
    ['日期带时间', { date: '2026-12-10T00:00:00Z', slot: '08:00' }],
    ['坏 slot', { date: '2026-12-10', slot: '8:0' }],
    ['slot 越界', { date: '2026-12-10', slot: '25:00' }],
    ['slot 数字', { date: '2026-12-10', slot: 800 }],
    ['date 数字', { date: 20261210, slot: '08:00' }],
    ['坏 at', { date: '2026-12-10', slot: '08:00', at: 'yesterday' }],
    ['at 纯日期', { date: '2026-12-10', slot: '08:00', at: '2026-12-10' }],
    ['at 数字', { date: '2026-12-10', slot: '08:00', at: 1700000000000 }],
  ];
  for (const [label, payload] of badPayloads) {
    const res = await take('m-a1', payload as Json);
    assert.equal(res.status, 400, `${label} → ${res.status} ${JSON.stringify(res.body).slice(0, 160)}`);
    assert.equal(res.body.error, 'invalid_body', label);
  }
  assert.equal((await take('m-a1', undefined as never)).status, 400);
  assert.equal((await take('m-a1', [] as never)).status, 400);
  assert.equal(activeLogCount('m-a1'), 0);
  assert.equal(logRows('m-a1').length, 0);
});

await check('take：slot 不在服药计划 → 400 slot_not_scheduled；停用 → 409；不存在 → 404', async () => {
  const res = await take('m-a1', { date: '2026-12-10', slot: '09:00' });
  assert.equal(res.status, 400);
  assert.equal(res.body.error, 'slot_not_scheduled');
  const inactive = await take('m-inactive', { date: '2026-12-10', slot: '08:00' });
  assert.equal(inactive.status, 409);
  assert.equal(inactive.body.error, 'medication_inactive');
  const unknown = await take('m-no-such', { date: '2026-12-10', slot: '08:00' });
  assert.equal(unknown.status, 404);
  assert.equal(unknown.body.error, 'not_found');
  assert.equal(activeLogCount('m-a1'), 0);
});

await check('越权：SECOND 对 ADMIN 的 m-a1 打卡/撤销/续方一律 403 forbidden；管理员数据不变', async () => {
  const t = await take('m-a1', { date: '2026-12-10', slot: '08:00' }, SECOND);
  assert.equal(t.status, 403);
  assert.equal(t.body.error, 'forbidden');
  const d = await revoke('m-a1', '?date=2026-12-10&slot=08:00', SECOND);
  assert.equal(d.status, 403);
  assert.equal(d.body.error, 'forbidden');
  const r = await refill('m-a1', { add_qty: 10 }, SECOND);
  assert.equal(r.status, 403);
  assert.equal(r.body.error, 'forbidden');
  // THIRD 对 SECOND 的药同样 403
  const t2 = await take('m-b1', { date: '2026-12-10', slot: '09:00' }, THIRD);
  assert.equal(t2.status, 403);
  assert.equal(activeLogCount('m-a1'), 0);
  assert.equal(getRow('m-a1').stock_qty, 10);
  assert.equal(logRows('m-b1').length, 0);
});

await check('take 首次成功：at 带 +08:00 归一为 UTC，writing log + 旧字段镜像，重复打卡幂等', async () => {
  const first = await take('m-a1', { date: '2026-12-10', slot: '08:00', at: '2026-12-10T08:05:00+08:00' });
  assert.equal(first.status, 200, JSON.stringify(first.body).slice(0, 300));
  assert.equal(first.body.ok, true);
  assert.equal(first.body.duplicate, false);
  const log = first.body.log;
  assert.equal(log.medication_id, 'm-a1');
  assert.equal(log.owner_id, ADMIN_ID);
  assert.equal(log.slot, '08:00');
  assert.equal(log.taken_date, '2026-12-10');
  assert.equal(log.taken_at, '2026-12-10T00:05:00.000Z');
  assert.ok(typeof log.id === 'string' && log.id.length > 0);
  assert.equal(logRows('m-a1').length, 1);
  assert.equal(activeLogCount('m-a1'), 1);
  assert.equal(logRows('m-a1')[0]!.deleted_at, null);
  // 旧字段镜像：供旧版家庭页/离线兼容读取
  const row = getRow('m-a1');
  assert.deepEqual(JSON.parse(row.taken_slots_json), { '08:00': '2026-12-10', '20:00': '' });
  assert.equal(row.last_taken_date, '');
  // 重复打卡（省略 at；slot 写成单数字 8:00 归一后仍命中）→ 返回同一条、不覆盖 taken_at、不重复计数
  const dup = await take('m-a1', { date: '2026-12-10', slot: '8:00' });
  assert.equal(dup.status, 200);
  assert.equal(dup.body.duplicate, true);
  assert.equal(dup.body.log.id, log.id);
  assert.equal(dup.body.log.taken_at, '2026-12-10T00:05:00.000Z');
  assert.equal(dup.body.log.created_at, log.created_at);
  assert.equal(logRows('m-a1').length, 1);
  assert.equal(activeLogCount('m-a1'), 1);
  // 省略 at 的新槽位：taken_at 为 ISO UTC
  const second = await take('m-a1', { date: '2026-12-10', slot: '20:00' });
  assert.equal(second.status, 200);
  assert.equal(second.body.duplicate, false);
  assert.equal(second.body.log.slot, '20:00');
  assert.equal(second.body.log.taken_at, `${new Date(second.body.log.taken_at).toISOString()}`);
  assert.equal(logRows('m-a1').length, 2);
  const row2 = getRow('m-a1');
  assert.deepEqual(JSON.parse(row2.taken_slots_json), { '08:00': '2026-12-10', '20:00': '2026-12-10' });
  assert.equal(row2.last_taken_date, '2026-12-10');
});

await check('take 后 insights（today=2026-12-10）：只打早槽 partial/streak 0，双槽 done/streak 1（独立断言见下）', async () => {
  // 此时双槽均已打（上一检查已补 20:00）：done、streak 1、7 天 2/14
  const res = await insights('2026-12-10', ADMIN);
  const a1 = (res.body.medications as Json[]).find((m) => m.id === 'm-a1')!;
  assert.equal(a1.today.status, 'done');
  assert.deepEqual([a1.today.due, a1.today.taken, a1.today.pending, a1.today.missed], [2, 2, 0, 0]);
  assert.deepEqual(a1.adherence['7d'], { days: 7, expected: 14, taken: 2, rate: 0.1429 });
  // 30 天窗口 11-11..12-10，创建日 12-01 → 10 天 × 2 槽 = 20 次应服
  assert.deepEqual(a1.adherence['30d'], { days: 30, expected: 20, taken: 2, rate: 0.1 });
  assert.equal(a1.streak, 1);
  // 昨天 12-09 无打卡 → streak 仅今天 1 天
  const yesterday = await insights('2026-12-09', ADMIN);
  const a1y = (yesterday.body.medications as Json[]).find((m) => m.id === 'm-a1')!;
  assert.equal(a1y.today.status, 'missed');
  assert.equal(a1y.streak, 0);
});

await check('take 中间态：撤销 20:00 后仅剩早槽 → partial / streak 0 / 7 天 1 次', async () => {
  const del = await revoke('m-a1', '?date=2026-12-10&slot=20:00');
  assert.equal(del.status, 200);
  assert.equal(del.body.removed, true);
  const res = await insights('2026-12-10', ADMIN);
  const a1 = (res.body.medications as Json[]).find((m) => m.id === 'm-a1')!;
  assert.deepEqual(a1.today.slots.map((s: Json) => s.status), ['taken', 'missed']);
  assert.deepEqual([a1.today.taken, a1.today.missed, a1.today.pending, a1.today.status], [1, 1, 0, 'partial']);
  assert.deepEqual(a1.adherence['7d'], { days: 7, expected: 14, taken: 1, rate: 0.0714 });
  assert.equal(a1.streak, 0);
  const row = getRow('m-a1');
  assert.deepEqual(JSON.parse(row.taken_slots_json), { '08:00': '2026-12-10', '20:00': '' });
  assert.equal(row.last_taken_date, '');
  // 软删：行仍在但 deleted_at 非空
  const rows = logRows('m-a1');
  assert.equal(rows.length, 2);
  const late = rows.find((r) => r.slot === '20:00')!;
  assert.ok(late.deleted_at, '撤销应写 deleted_at（软删）');
  assert.equal(activeLogCount('m-a1'), 1);
});

await check('撤销后重新打卡：复用同一行（复活），不新增行、不重复计数', async () => {
  const lateBefore = logRows('m-a1').find((r) => r.slot === '20:00')!;
  const again = await take('m-a1', { date: '2026-12-10', slot: '20:00', at: '2026-12-10T20:30:00+08:00' });
  assert.equal(again.status, 200);
  assert.equal(again.body.duplicate, false);
  assert.equal(again.body.log.id, lateBefore.id);
  assert.equal(again.body.log.taken_at, '2026-12-10T12:30:00.000Z');
  const rows = logRows('m-a1');
  assert.equal(rows.length, 2);
  assert.equal(activeLogCount('m-a1'), 2);
  assert.equal(rows.find((r) => r.slot === '20:00')!.deleted_at, null);
  const row = getRow('m-a1');
  assert.equal(row.last_taken_date, '2026-12-10');
  assert.deepEqual(JSON.parse(row.taken_slots_json), { '08:00': '2026-12-10', '20:00': '2026-12-10' });
  // 与数据库唯一约束一致：直接插入同键会失败
  assert.throws(
    () => db.prepare(`INSERT INTO medication_logs (id, owner_id, medication_id, slot, taken_date, taken_at, created_at, updated_at) VALUES ('dup-key', ?, 'm-a1', '08:00', '2026-12-10', 'x', 'x', 'x')`).run(ADMIN_ID),
    /UNIQUE constraint failed/,
  );
});

await check('take 非 today 日期（昨天/明天）均允许并独立计数', async () => {
  const y = await take('m-a1', { date: '2026-12-09', slot: '08:00' });
  assert.equal(y.status, 200);
  assert.equal(y.body.duplicate, false);
  assert.equal(y.body.log.taken_date, '2026-12-09');
  const tm = await take('m-a1', { date: '2026-12-11', slot: '08:00' });
  assert.equal(tm.status, 200);
  assert.equal(tm.body.duplicate, false);
  assert.equal(tm.body.log.taken_date, '2026-12-11');
  const res = await insights('2026-12-10', ADMIN);
  const a1 = (res.body.medications as Json[]).find((m) => m.id === 'm-a1')!;
  // today=12-10：今天 done；昨天 12-09 只有 08:00 → 现在连续天数 = 今天(完成) + 昨天(未完成) → 1
  assert.equal(a1.today.status, 'done');
  assert.equal(a1.streak, 1);
  // 7 天窗口 12-04..12-10 只计窗口内：12-09 一次 + 12-10 两次 = 3（12-11 未来日志不计）
  assert.deepEqual(a1.adherence['7d'], { days: 7, expected: 14, taken: 3, rate: 0.2143 });
  // 清理 12-11 的未来打卡，避免干扰后续 30 天口径断言
  const del = await revoke('m-a1', '?date=2026-12-11&slot=08:00');
  assert.equal(del.body.removed, true);
  // 12-09 还缺 20:00；补齐后 today=12-10 的 streak → 2
  const y2 = await take('m-a1', { date: '2026-12-09', slot: '20:00' });
  assert.equal(y2.status, 200);
  const res2 = await insights('2026-12-10', ADMIN);
  const a1b = (res2.body.medications as Json[]).find((m) => m.id === 'm-a1')!;
  assert.equal(a1b.streak, 2);
  assert.deepEqual(a1b.adherence['7d'], { days: 7, expected: 14, taken: 4, rate: 0.2857 });
  assert.equal(a1b.adherence['30d'].taken, 4);
  // 旧字段镜像只保留每槽最新日期（12-10 晚于 12-09）→ 仍为 12-10
  assert.equal(getRow('m-a1').last_taken_date, '2026-12-10');
  // 清除 12-09 的两条打卡，恢复后续测试基线（12-10 双槽 + streak 1）
  assert.equal((await revoke('m-a1', '?date=2026-12-09&slot=08:00')).body.removed, true);
  assert.equal((await revoke('m-a1', '?date=2026-12-09&slot=20:00')).body.removed, true);
});

// ---- 旧数据兼容：taken_slots_json / last_taken_date ----
await check('旧数据兼容：无日志的旧药物按 taken_slots_json/last_taken_date 读取为已服并计入依从率', async () => {
  const res = await insights('2026-12-09', ADMIN);
  const legacy = (res.body.medications as Json[]).find((m) => m.id === 'm-legacy')!;
  assert.deepEqual(legacy.today.slots.map((s: Json) => [s.slot, s.status, s.source]), [['08:00', 'taken', 'legacy'], ['20:00', 'missed', null]]);
  assert.deepEqual([legacy.today.due, legacy.today.taken, legacy.today.missed, legacy.today.status], [2, 1, 1, 'partial']);
  assert.equal(legacy.today.slots[0].taken_at, '2026-12-09T08:00:00+08:00');
  // 7 天窗口 12-03..12-09：创建 12-01 → 14 次应服，旧字段 1 次已服
  assert.deepEqual(legacy.adherence['7d'], { days: 7, expected: 14, taken: 1, rate: 0.0714 });
  assert.equal(legacy.streak, 0);
  // 12-08：legacy 08:00 不是 12-08，legacy2 的 12-08 早槽通过 last_taken_date='' + taken_slots_json 兼容；12-08 对 legacy 为全漏
  const res8 = await insights('2026-12-08', ADMIN);
  const legacy8 = (res8.body.medications as Json[]).find((m) => m.id === 'm-legacy')!;
  assert.deepEqual([legacy8.today.taken, legacy8.today.status], [0, 'missed']);
  const legacy28 = (res8.body.medications as Json[]).find((m) => m.id === 'm-legacy2')!;
  assert.deepEqual(legacy28.today.slots.map((s: Json) => [s.slot, s.status, s.source]), [['08:00', 'taken', 'legacy'], ['20:00', 'missed', null]]);
  assert.deepEqual(legacy28.adherence['7d'], { days: 7, expected: 14, taken: 1, rate: 0.0714 });
  // 12-10：旧字段日期不在今天 → 两个旧药今天都全漏
  const res10 = await insights('2026-12-10', ADMIN);
  for (const id of ['m-legacy', 'm-legacy2']) {
    const m = (res10.body.medications as Json[]).find((x) => x.id === id)!;
    assert.equal(m.today.taken, 0);
    assert.equal(m.today.status, 'missed');
  }
  // 旧药未被写入日志表
  assert.equal(logRows('m-legacy').length, 0);
  assert.equal(logRows('m-legacy2').length, 0);
});

await check('旧数据兼容：last_taken_date 兜底（无 taken_slots_json 的旧记录）', async () => {
  await putMed({ id: 'm-legacy3', person_name: '外公', med_name: '旧版药C', schedule_time: '08:00, 20:00', taken_slots_json: '', last_taken_date: '2026-12-07' }, ADMIN);
  setCreatedAt('m-legacy3', '2026-12-01T00:00:00.000Z');
  const res = await insights('2026-12-07', ADMIN);
  const m = (res.body.medications as Json[]).find((x) => x.id === 'm-legacy3')!;
  assert.deepEqual(m.today.slots.map((s: Json) => [s.slot, s.status, s.source]), [['08:00', 'taken', 'legacy'], ['20:00', 'taken', 'legacy']]);
  assert.equal(m.today.status, 'done');
  assert.equal(m.streak, 1);
  assert.deepEqual(m.adherence['7d'], { days: 7, expected: 14, taken: 2, rate: 0.1429 });
  assert.equal(logRows('m-legacy3').length, 0);
  // 清理，避免影响后续 summary 数字
  db.prepare(`DELETE FROM medications WHERE id = 'm-legacy3'`).run();
});

await check('旧数据兼容：对旧药新增一次打卡 → 旧标记先物化进日志表，再镜像回旧字段', async () => {
  const res = await take('m-legacy2', { date: '2026-12-08', slot: '20:00' });
  assert.equal(res.status, 200, JSON.stringify(res.body).slice(0, 300));
  assert.equal(res.body.duplicate, false);
  const rows = logRows('m-legacy2');
  assert.equal(rows.length, 2);
  assert.deepEqual(rows.map((r) => `${r.slot}@${r.taken_date}:${r.deleted_at === null ? 'active' : 'deleted'}`), ['08:00@2026-12-08:active', '20:00@2026-12-08:active']);
  assert.equal(activeLogCount('m-legacy2'), 2);
  const row = getRow('m-legacy2');
  assert.deepEqual(JSON.parse(row.taken_slots_json), { '08:00': '2026-12-08', '20:00': '2026-12-08' });
  assert.equal(row.last_taken_date, '2026-12-08');
  const ins = await insights('2026-12-08', ADMIN);
  const m = (ins.body.medications as Json[]).find((x) => x.id === 'm-legacy2')!;
  assert.equal(m.today.status, 'done');
  assert.equal(m.today.taken, 2);
  assert.equal(m.today.slots[0].source, 'log');
  assert.equal(m.streak, 1);
});

// ===========================================================================
section('10. HTTP：DELETE 撤销校验与幂等 / 旧字段清理');
// ===========================================================================
await check('撤销参数校验：缺 date/slot、坏日期、坏 slot → 400 invalid_query；计划外 slot → 400 slot_not_scheduled', async () => {
  for (const [label, q] of [
    ['缺参', ''],
    ['缺 slot', '?date=2026-12-10'],
    ['缺 date', '?slot=08:00'],
    ['坏日期', '?date=2026-02-30&slot=08:00'],
    ['日期含时间', '?date=2026-12-10T00:00:00Z&slot=08:00'],
    ['坏 slot', '?date=2026-12-10&slot=8:0'],
    ['slot 越界', '?date=2026-12-10&slot=24:00'],
    ['重复参数', '?date=2026-12-10&date=2026-12-11&slot=08:00'],
  ] as Array<[string, string]>) {
    const res = await revoke('m-a1', q);
    assert.equal(res.status, 400, `${label} → ${res.status}`);
    assert.equal(res.body.error, 'invalid_query', label);
  }
  const notScheduled = await revoke('m-a1', '?date=2026-12-10&slot=09:00');
  assert.equal(notScheduled.status, 400);
  assert.equal(notScheduled.body.error, 'slot_not_scheduled');
  const unknown = await revoke('m-no-such', '?date=2026-12-10&slot=08:00');
  assert.equal(unknown.status, 404);
  assert.equal(activeLogCount('m-a1'), 2);
});

await check('撤销旧药 12-09 早槽：物化后软删、旧字段清空、重复撤销幂等 removed=false', async () => {
  const before = activeLogCount('m-legacy');
  assert.equal(before, 0);
  const del = await revoke('m-legacy', '?date=2026-12-09&slot=08:00');
  assert.equal(del.status, 200, JSON.stringify(del.body).slice(0, 200));
  assert.equal(del.body.ok, true);
  assert.equal(del.body.removed, true);
  assert.equal(activeLogCount('m-legacy'), 0);
  const rows = logRows('m-legacy');
  assert.equal(rows.length, 1);
  assert.ok(rows[0]!.deleted_at, '被撤销的旧打卡应保留软删日志行');
  const row = getRow('m-legacy');
  assert.deepEqual(JSON.parse(row.taken_slots_json), { '08:00': '', '20:00': '' });
  assert.equal(row.last_taken_date, '');
  // insights 不再把已撤销的旧标记算作已服
  const ins = await insights('2026-12-09', ADMIN);
  const m = (ins.body.medications as Json[]).find((x) => x.id === 'm-legacy')!;
  assert.equal(m.today.taken, 0);
  assert.equal(m.today.status, 'missed');
  assert.deepEqual(m.adherence['7d'], { days: 7, expected: 14, taken: 0, rate: 0 });
  const again = await revoke('m-legacy', '?date=2026-12-09&slot=08:00');
  assert.equal(again.status, 200);
  assert.equal(again.body.removed, false);
  assert.equal(logRows('m-legacy').length, 1);
});

await check('撤销 m-a1 12-10 晚槽 → 旧字段/ streak 回退；重复撤销幂等；撤销不存在的日期幂等', async () => {
  const del = await revoke('m-a1', '?date=2026-12-10&slot=20:00');
  assert.equal(del.status, 200);
  assert.equal(del.body.removed, true);
  const row = getRow('m-a1');
  assert.deepEqual(JSON.parse(row.taken_slots_json), { '08:00': '2026-12-10', '20:00': '' });
  assert.equal(row.last_taken_date, '');
  const ins = await insights('2026-12-10', ADMIN);
  const a1 = (ins.body.medications as Json[]).find((x) => x.id === 'm-a1')!;
  assert.equal(a1.today.status, 'partial');
  assert.equal(a1.today.taken, 1);
  assert.equal(a1.streak, 0);
  assert.equal((await revoke('m-a1', '?date=2026-12-10&slot=20:00')).body.removed, false);
  assert.equal((await revoke('m-a1', '?date=2026-12-01&slot=08:00')).body.removed, false);
  assert.equal(logRows('m-a1').filter((r) => r.deleted_at === null).length, 1);
  // 重新补上 20:00，恢复 done 基线（供续方测试后校验）
  const again = await take('m-a1', { date: '2026-12-10', slot: '20:00' });
  assert.equal(again.body.duplicate, false);
  assert.equal(getRow('m-a1').last_taken_date, '2026-12-10');
  assert.equal(activeLogCount('m-a1'), 2);
});

// ===========================================================================
section('11. HTTP：POST refill 续方（正数/上限/默认/浮点/状态联动）');
// ===========================================================================
await check('refill m-a1：+5 → 15（约 7.5 天，ok）；省略 body / {} / add_qty:null → 各 +1 默认', async () => {
  const r1 = await refill('m-a1', { add_qty: 5 });
  assert.equal(r1.status, 200, JSON.stringify(r1.body).slice(0, 300));
  assert.equal(r1.body.ok, true);
  assert.equal(r1.body.added, 5);
  assert.equal(r1.body.stock_qty, 15);
  assert.equal(getRow('m-a1').stock_qty, 15);
  assert.equal(r1.body.stock.status, 'ok');
  assert.equal(r1.body.stock.remaining_days, 7.5);
  assert.equal(r1.body.stock.alert, false);
  assert.equal(r1.body.stock.daily_usage, 2);

  const r2 = await refill('m-a1', {});
  assert.equal(r2.status, 200);
  assert.equal(r2.body.added, 1);
  assert.equal(r2.body.stock_qty, 16);
  const r3 = await refill('m-a1');
  assert.equal(r3.status, 200, JSON.stringify(r3.body).slice(0, 200));
  assert.equal(r3.body.added, 1);
  assert.equal(r3.body.stock_qty, 17);
  const r4 = await refill('m-a1', { add_qty: null });
  assert.equal(r4.status, 200);
  assert.equal(r4.body.added, 1);
  assert.equal(r4.body.stock_qty, 18);
  assert.equal(getRow('m-a1').stock_qty, 18);
  assert.equal(r4.body.stock.status, 'ok');
  assert.equal(r4.body.stock.remaining_days, 9);
  // insights 与写回一致
  const ins = await insights('2026-12-10', ADMIN);
  const a1 = (ins.body.medications as Json[]).find((x) => x.id === 'm-a1')!;
  assert.equal(a1.stock_qty, 18);
  assert.equal(a1.stock.status, 'ok');
  assert.equal(a1.stock.alert, false);
});

await check('refill 非法输入：0 / 负数 / 字符串 / 布尔 / 数组 / 对象 / 过小 / 超过单次上限 → 400，库存不变', async () => {
  const cases: Array<[unknown, string]> = [
    [0, 'invalid_add_qty'],
    [-2, 'invalid_add_qty'],
    ['5', 'invalid_add_qty'],
    [true, 'invalid_add_qty'],
    [[5], 'invalid_add_qty'],
    [{ n: 5 }, 'invalid_add_qty'],
    [0.0004, 'invalid_add_qty'],
    [10001, 'add_qty_too_large'],
    [1e300, 'add_qty_too_large'],
  ];
  for (const [add, error] of cases) {
    const res = await refill('m-a1', { add_qty: add });
    assert.equal(res.status, 400, `add_qty=${JSON.stringify(add)} → ${res.status}`);
    assert.equal(res.body.error, error, `add_qty=${JSON.stringify(add)}`);
  }
  const badBody = await refill('m-a1', [5] as never);
  assert.equal(badBody.status, 400);
  assert.equal(getRow('m-a1').stock_qty, 18);
});

await check('refill 无库存记录（stock_qty NULL）：按 0 起算，浮点四舍五入到 3 位', async () => {
  const r0 = getRow('m-nostock');
  assert.equal(r0.stock_qty, null);
  const r1 = await refill('m-nostock', { add_qty: 0.1 });
  assert.equal(r1.status, 200, JSON.stringify(r1.body).slice(0, 200));
  assert.equal(r1.body.stock_qty, 0.1);
  assert.equal(getRow('m-nostock').stock_qty, 0.1);
  const r2 = await refill('m-nostock', { add_qty: 0.2 });
  assert.equal(r2.body.stock_qty, 0.3, '0.1+0.2 应归一为 0.3');
  assert.equal(r2.body.stock.status, 'low');
  assert.equal(r2.body.stock.remaining_days, 0.3);
  assert.equal(r2.body.stock.alert, true);
  const r3 = await refill('m-nostock', { add_qty: 12.3456 });
  assert.equal(r3.status, 200);
  assert.equal(r3.body.added, 12.346);
  assert.equal(r3.body.stock_qty, 12.646);
  assert.equal(getRow('m-nostock').stock_qty, 12.646);
  // 默认单位：新列初始值
  assert.equal(getRow('m-nostock').dose_per_take, 1);
  assert.equal(getRow('m-nostock').refill_remind_days, 7);
});

await check('refill 库存上限：99999.5 + 1 → 400 stock_limit；+0.5 → 100000 成功；越权 403 / 不存在 404', async () => {
  db.prepare(`UPDATE medications SET stock_qty = ? WHERE id = 'm-nostock'`).run(99999.5);
  const over = await refill('m-nostock', { add_qty: 1 });
  assert.equal(over.status, 400);
  assert.equal(over.body.error, 'stock_limit');
  assert.equal(getRow('m-nostock').stock_qty, 99999.5);
  const ok = await refill('m-nostock', { add_qty: 0.5 });
  assert.equal(ok.status, 200, JSON.stringify(ok.body).slice(0, 200));
  assert.equal(ok.body.stock_qty, 100000);
  assert.equal(getRow('m-nostock').stock_qty, 100000);
  assert.equal(ok.body.stock.status, 'ok');
  assert.equal(ok.body.stock.remaining_days, 100000);
  const forbidden = await refill('m-a1', { add_qty: 1 }, SECOND);
  assert.equal(forbidden.status, 403);
  const unknown = await refill('m-no-such', { add_qty: 1 });
  assert.equal(unknown.status, 404);
  assert.equal(getRow('m-a1').stock_qty, 18);
});

await check('refill 对停用药物允许补余量（不改变 is_active / 不新增日志）', async () => {
  const res = await refill('m-inactive', { add_qty: 3.5 });
  assert.equal(res.status, 200);
  assert.equal(res.body.stock_qty, 3.5);
  assert.equal(getRow('m-inactive').is_active, 0);
  assert.equal(logRows('m-inactive').length, 0);
});

// ===========================================================================
section('12. 收尾：真实路由注册 / 资源 API 不受影响');
// ===========================================================================
await check('通用资源 API 仍可读写 medications（新列可见），insights 路由不吞掉 /api/medications/:id', async () => {
  const list = await api('GET', '/api/medications?limit=200', undefined, ADMIN);
  assert.equal(list.status, 200);
  const rows = list.body.rows as Json[];
  const a1 = rows.find((r) => r.id === 'm-a1')!;
  assert.equal(a1.stock_qty, 18);
  assert.equal(a1.stock_unit, '片');
  const one = await api('GET', '/api/medications/m-a1', undefined, ADMIN);
  assert.equal(one.status, 200);
  assert.equal(one.body.row.med_name, '降压药');
  // 通用资源 PUT 局部更新新列（旧客户端补发）不会破坏既有数据
  const put = await api('PUT', '/api/medications', { id: 'm-a1', stock_unit: '盒', refill_remind_days: 14 }, ADMIN);
  assert.ok(put.status === 200 || put.status === 201, `status=${put.status}`);
  const updated = getRow('m-a1');
  assert.equal(updated.stock_unit, '盒');
  assert.equal(updated.refill_remind_days, 14);
  assert.equal(updated.med_name, '降压药', '局部更新不得清空旧列');
  assert.equal(updated.stock_qty, 18);
  // 本任务不注册 medication_logs 通用资源（专用路由写入，避免绕过幂等/校验）
  const logsApi = await api('GET', '/api/medication-logs', undefined, ADMIN);
  assert.equal(logsApi.status, 404);
});

await check('最终一致性抽查：m-a1 today=2026-12-10 done/streak 1；ADMIN summary 数字与实际药物一致', async () => {
  const res = await insights('2026-12-10', ADMIN);
  assert.equal(res.status, 200);
  const meds = res.body.medications as Json[];
  assert.deepEqual(meds.map((m) => m.id), ['m-a1', 'm-legacy', 'm-legacy2', 'm-nostock']);
  const a1 = meds.find((m) => m.id === 'm-a1')!;
  assert.equal(a1.today.status, 'done');
  assert.equal(a1.streak, 1);
  assert.deepEqual(a1.today.slots.map((s: Json) => s.status), ['taken', 'taken']);
  const legacy = meds.find((m) => m.id === 'm-legacy')!;
  assert.deepEqual([legacy.today.taken, legacy.today.status], [0, 'missed']);
  const legacy2 = meds.find((m) => m.id === 'm-legacy2')!;
  assert.deepEqual([legacy2.today.taken, legacy2.today.status], [0, 'missed']);
  const nostock = meds.find((m) => m.id === 'm-nostock')!;
  assert.equal(nostock.stock.status, 'ok');
  assert.equal(nostock.stock.remaining_days, 100000);
  // 停用药不出现在 insights 列表
  assert.equal(meds.some((m) => m.id === 'm-inactive'), false);
  const s = res.body.summary;
  assert.equal(s.medications, meds.length);
  assert.equal(s.due_today, meds.reduce((n, m) => n + m.today.due, 0));
  assert.equal(s.taken_today, meds.reduce((n, m) => n + m.today.taken, 0));
  assert.equal(s.missed_today, meds.reduce((n, m) => n + m.today.missed, 0));
  assert.equal(s.pending_today, meds.reduce((n, m) => n + m.today.pending, 0));
  assert.equal(s.completed_today, 1);
  assert.equal(s.due_today, 7);
  assert.equal(s.taken_today, 2);
  assert.equal(s.missed_today, 5);
  assert.equal(s.pending_today, 0);
  assert.equal(s.completion_rate, 0.2857);
  assert.equal(s.needs_refill, 1);
  assert.equal(s.low, 1);
  assert.equal(s.empty, 0);
  assert.equal(s.unknown, 2);
  assert.equal(s.ok, 1);
  assert.equal(s.streak_max, 1);
  assert.equal(s.all_done_today, false);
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
