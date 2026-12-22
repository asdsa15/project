/**
 * 农历 / 节气 / 农历纪念日（客户端-服务端一致 + 服务端全链路）测试。
 * 运行：cd server && npx tsx --test test/anniversaries-lunar.test.ts
 *
 * 覆盖：
 *  - server/src/lib/lunar.ts 与 Dart 端一致的已知日期、闰月、除夕、nextLunarOccurrence、24 节气、法定节日（2028+）；
 *  - anniversaries.ts computeAnniversary 农历：下一次公历日期、跨年、闰月回退、小月三十回退、提醒窗口、整年里程碑；
 *  - 旧库 CHECK(calendar_type IN ('solar')) 自动迁移为允许 lunar 且保留数据；
 *  - HTTP 全链路（临时库 + app.inject）：农历创建/读取/upcoming/reminders/更新/非法农历日期 400/闰月/分享卡。
 */
import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import Database from 'better-sqlite3';
import * as lunar from '../src/lib/lunar.js';
import * as ann from '../src/lib/anniversaries.js';

const TMP_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-anniv-lunar-'));
const ADMIN_KEY = 'lunar_admin_key_0123456789abcdef0123456789abcdef';
process.env['DB_PATH'] = join(TMP_ROOT, 'lunar.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = ADMIN_KEY;
process.env['LIFEOS_ADMIN_NAME'] = '农历测试管理员';
process.env['RATE_LIMIT_PER_MIN'] = '1000000';
process.env['LIFEOS_SECRET_KEY'] = '';
globalThis.fetch = (async () => {
  throw new Error('offline: fetch disabled in test');
}) as unknown as typeof fetch;

type Json = Record<string, any>;

// ===========================================================================
// 1. 农历/节气纯函数（与 Dart 端同一组样例）
// ===========================================================================

test(' lunar lib: solarToLunar / lunarToSolar 已知日期与闰月', () => {
  const cases: Array<[string, number, number, number, boolean]> = [
    ['2024-02-10', 2024, 1, 1, false],
    ['2025-01-29', 2025, 1, 1, false],
    ['2026-02-17', 2026, 1, 1, false],
    ['2027-02-06', 2027, 1, 1, false],
    ['2028-01-26', 2028, 1, 1, false],
    ['2030-02-03', 2030, 1, 1, false],
    ['2035-02-08', 2035, 1, 1, false],
    ['2026-09-25', 2026, 8, 15, false],
    ['2025-07-25', 2025, 6, 1, true],
    ['2025-06-25', 2025, 6, 1, false],
    ['2028-06-23', 2028, 5, 1, true],
    ['2024-02-09', 2023, 12, 30, false],
    ['2026-02-16', 2025, 12, 29, false],
    ['2027-01-15', 2026, 12, 8, false],
    ['1900-01-31', 1900, 1, 1, false],
    ['2100-12-31', 2100, 12, 1, false],
  ];
  for (const [date, y, m, d, leap] of cases) {
    const l = lunar.solarToLunar(date);
    assert.ok(l, date);
    assert.equal(l.lunarYear, y, `${date} year`);
    assert.equal(l.lunarMonth, m, `${date} month`);
    assert.equal(l.lunarDay, d, `${date} day`);
    assert.equal(l.isLeap, leap, `${date} leap`);
    assert.equal(lunar.lunarToSolar(y, m, d, leap), date, `${date} roundtrip`);
  }
  const mid = lunar.solarToLunar('2026-09-25')!;
  assert.equal(mid.label, '农历八月十五');
  assert.equal(mid.yearlyLabel, '2026 丙午年');
  assert.equal(mid.yearGanZhi, '丙午');
  assert.equal(mid.zodiac, '马');
  assert.equal(mid.festival, '中秋节');
  assert.equal(lunar.solarToLunar('2027-01-15')!.label, '农历腊月初八');
  assert.equal(lunar.solarToLunar('2026-02-16')!.festival, '除夕');
  assert.equal(lunar.solarToLunar('2024-02-09')!.festival, '除夕');
  assert.equal(lunar.solarToLunar('2025-07-25')!.monthName, '闰六月');
  assert.equal(lunar.solarToLunar('2025-07-25')!.festival, null);
  assert.equal(lunar.lunarToLabel('2027-01-15'), '农历腊月初八');
  assert.equal(lunar.lunarToLabel('2027-01-15', true), '农历腊月初八 · 2026 丙午年');

  assert.equal(lunar.lunarLeapMonth(2025), 6);
  assert.equal(lunar.lunarLeapMonth(2026), 0);
  assert.equal(lunar.lunarLeapMonth(2028), 5);
  assert.equal(lunar.lunarLeapMonth(2031), 3);
  assert.equal(lunar.lunarMonthDays(2025, 6), 30);
  assert.equal(lunar.lunarMonthDays(2025, 6, true), 29);
  assert.equal(lunar.lunarMonthDays(2028, 5, true), 29);
  assert.equal(lunar.lunarMonthDays(2026, 2), 29);

  // 非法/越界
  assert.equal(lunar.lunarToSolar(2026, 2, 30), null);
  assert.equal(lunar.lunarToSolar(2026, 12, 30), null);
  assert.equal(lunar.lunarToSolar(2026, 6, 1, true), null);
  assert.equal(lunar.lunarToSolar(2025, 13, 1), null);
  assert.equal(lunar.lunarToSolar(1899, 1, 1), null);
  assert.equal(lunar.lunarToSolar(2101, 1, 1), null);
  assert.equal(lunar.solarToLunar('1900-01-30'), null);
  assert.equal(lunar.solarToLunar('2101-01-01'), null);
  assert.equal(lunar.solarToLunar('2026-02-30'), null);

  // 节日：闰月不算节日；除夕按当年腊月天数
  assert.equal(lunar.lunarFestivalOf(5, 5), '端午节');
  assert.equal(lunar.lunarFestivalOf(5, 5, true), null);
  assert.equal(lunar.lunarFestivalOf(12, 30, false, 2023), '除夕');
  assert.equal(lunar.lunarFestivalOf(12, 30, false, 2025), null);
  assert.equal(lunar.lunarFestivalOf(12, 29, false, 2025), '除夕');
});

test('lunar lib: nextLunarOccurrence 闰月/平月/小月三十/跨年', () => {
  assert.equal(lunar.nextLunarOccurrence(8, 15, false, '2026-12-20'), '2027-09-15');
  assert.equal(lunar.nextLunarOccurrence(8, 15, false, '2026-09-25'), '2026-09-25');
  assert.equal(lunar.nextLunarOccurrence(8, 15, false, '2026-09-26'), '2027-09-15');
  assert.equal(lunar.nextLunarOccurrence(1, 1, false, '2026-12-20'), '2027-02-06');
  assert.equal(lunar.nextLunarOccurrence(5, 5, false, '2026-12-20'), '2027-06-09');
  assert.equal(lunar.nextLunarOccurrence(12, 8, false, '2026-12-20'), '2027-01-15');
  assert.equal(lunar.nextLunarOccurrence(12, 23, false, '2026-12-20'), '2027-01-30');

  // 闰月优先 / 无闰月回退平月
  const leapHit = lunar.nextLunarOccurrenceInfo(6, 1, true, '2025-06-01')!;
  assert.equal(leapHit.date, '2025-07-25');
  assert.equal(leapHit.isLeap, true);
  assert.equal(leapHit.lunarYear, 2025);
  const fallback = lunar.nextLunarOccurrenceInfo(6, 1, true, '2025-08-01')!;
  assert.equal(fallback.date, '2026-07-14');
  assert.equal(fallback.isLeap, false);
  assert.equal(lunar.nextLunarOccurrenceInfo(6, 1, true, '2026-12-20')!.date, '2027-07-04');
  // 平月不漂到闰月
  assert.equal(lunar.nextLunarOccurrence(6, 1, false, '2025-07-26'), '2026-07-14');
  assert.equal(lunar.nextLunarOccurrence(6, 1, false, '2025-05-01'), '2025-06-25');
  const leap2028 = lunar.nextLunarOccurrenceInfo(5, 1, true, '2028-01-01')!;
  assert.equal(leap2028.date, '2028-06-23');
  assert.equal(leap2028.isLeap, true);
  const fb2029 = lunar.nextLunarOccurrenceInfo(5, 1, true, '2028-06-24')!;
  assert.equal(fb2029.date, '2029-06-12');
  assert.equal(fb2029.isLeap, false);

  // 小月三十回退并标记 adjusted
  const exact = lunar.nextLunarOccurrenceInfo(12, 30, false, '2024-01-01')!;
  assert.equal(exact.date, '2024-02-09');
  assert.equal(exact.adjusted, false);
  assert.equal(exact.day, 30);
  const fb1 = lunar.nextLunarOccurrenceInfo(12, 30, false, '2026-01-01')!;
  assert.equal(fb1.date, '2026-02-16');
  assert.equal(fb1.adjusted, true);
  assert.equal(fb1.day, 29);
  const fb2 = lunar.nextLunarOccurrenceInfo(12, 30, false, '2026-12-20')!;
  assert.equal(fb2.date, '2027-02-05');
  assert.equal(fb2.adjusted, true);
  assert.equal(fb2.day, 29);
  const d29 = lunar.nextLunarOccurrenceInfo(12, 29, false, '2026-12-20')!;
  assert.equal(d29.date, '2027-02-05');
  assert.equal(d29.adjusted, false);

  assert.equal(lunar.nextLunarOccurrence(0, 1), null);
  assert.equal(lunar.nextLunarOccurrence(13, 1), null);
  assert.equal(lunar.nextLunarOccurrence(1, 31), null);
});

test('lunar lib: 24 节气与法定节日（与 Dart 端一致）', () => {
  assert.equal(lunar.solarTermDate(2024, 2), '2024-02-04'); // 立春
  assert.equal(lunar.solarTermDate(2024, 6), '2024-04-04'); // 清明
  assert.equal(lunar.solarTermDate(2024, 15), '2024-08-22'); // 处暑
  assert.equal(lunar.solarTermDate(2024, 23), '2024-12-21'); // 冬至
  assert.equal(lunar.solarTermDate(2025, 2), '2025-02-03');
  assert.equal(lunar.solarTermDate(2026, 2), '2026-02-04');
  assert.equal(lunar.solarTermDate(2026, 6), '2026-04-05');
  assert.equal(lunar.solarTermDate(2026, 11), '2026-06-21');
  assert.equal(lunar.solarTermDate(2026, 23), '2026-12-22');
  assert.equal(lunar.solarTermDate(2027, 0), '2027-01-05');
  assert.equal(lunar.solarTermDate(2027, 2), '2027-02-04');
  assert.equal(lunar.solarTermDate(2027, 6), '2027-04-05');
  assert.equal(lunar.solarTermDate(2027, 11), '2027-06-21');
  assert.equal(lunar.solarTermDate(2028, 2), '2028-02-04');
  assert.equal(lunar.solarTermDate(2028, 6), '2028-04-04');
  assert.equal(lunar.solarTermDate(2028, 23), '2028-12-21');
  assert.equal(lunar.solarTermDate(2035, 2), '2035-02-04');
  assert.equal(lunar.solarTermDate(2035, 6), '2035-04-05');
  assert.equal(lunar.solarTermDate(2035, 23), '2035-12-22');
  assert.equal(lunar.solarTermDate(1899, 0), null);
  assert.equal(lunar.solarTermDate(2101, 0), null);
  assert.equal(lunar.solarTermDate(2026, 24), null);
  assert.equal(lunar.solarTermsOfYear(2026).length, 24);
  assert.equal(lunar.solarTermOn('2026-12-22'), '冬至');
  assert.equal(lunar.solarTermOn('2026-12-21'), null);

  assert.equal(lunar.cnHolidayOf('2026-01-01'), '元旦');
  assert.equal(lunar.cnHolidayOf('2026-02-16'), '除夕');
  assert.equal(lunar.cnHolidayOf('2026-02-17'), '春节');
  assert.equal(lunar.cnHolidayOf('2026-04-05'), '清明节');
  assert.equal(lunar.cnHolidayOf('2026-05-01'), '劳动节');
  assert.equal(lunar.cnHolidayOf('2026-06-19'), '端午节');
  assert.equal(lunar.cnHolidayOf('2026-09-25'), '中秋节');
  assert.equal(lunar.cnHolidayOf('2026-10-01'), '国庆节');
  assert.equal(lunar.cnHolidayOf('2026-10-04'), null);
  // 2027 年 6 月后仍有效
  assert.equal(lunar.cnHolidayOf('2027-02-06'), '春节');
  assert.equal(lunar.cnHolidayOf('2027-09-15'), '中秋节');
  assert.equal(lunar.cnHolidayOf('2028-01-26'), '春节');
  assert.equal(lunar.cnHolidayOf('2028-04-04'), '清明节');
  assert.equal(lunar.cnHolidayOf('2028-10-03'), '中秋节');
  assert.equal(lunar.cnHolidayOf('2030-02-03'), '春节');
  assert.equal(lunar.cnHolidayOf('2035-02-08'), '春节');
  assert.equal(lunar.cnHolidayOf('2035-09-16'), '中秋节');
  assert.ok(lunar.cnHolidaySetForYear(2028).has('2028-01-26'));
  assert.ok(lunar.cnHolidaySetForYear(2035).has('2035-02-08'));
});

// ===========================================================================
// 2. 旧库迁移：CHECK(calendar_type IN ('solar')) → 允许 lunar 且保留数据
// ===========================================================================

test('ensureAnniversaryTables 自动迁移旧库 calendar_type 约束并保留数据', () => {
  const dbPath = join(TMP_ROOT, 'legacy.db');
  const db = new Database(dbPath);
  db.exec(`
    CREATE TABLE anniversaries (
      id            TEXT PRIMARY KEY,
      owner_id      TEXT NOT NULL,
      title         TEXT NOT NULL,
      kind          TEXT NOT NULL CHECK (kind IN ('anniversary','countdown','birthday')),
      target_date   TEXT NOT NULL,
      repeat_rule   TEXT NOT NULL DEFAULT 'none' CHECK (repeat_rule IN ('none','yearly','monthly','weekly')),
      calendar_type TEXT NOT NULL DEFAULT 'solar' CHECK (calendar_type IN ('solar')),
      remind_days   TEXT NOT NULL DEFAULT '[1,3,7]',
      milestones    TEXT NOT NULL DEFAULT '[100,365,1000]',
      note          TEXT NOT NULL DEFAULT '',
      created_at    TEXT NOT NULL,
      updated_at    TEXT NOT NULL,
      deleted_at    TEXT
    );
    CREATE INDEX idx_anniversaries_owner ON anniversaries(owner_id, target_date);
    INSERT INTO anniversaries (id, owner_id, title, kind, target_date, repeat_rule, calendar_type, remind_days, milestones, note, created_at, updated_at)
    VALUES ('old-1', 'm1', '旧公历纪念日', 'anniversary', '2020-05-01', 'yearly', 'solar', '[1,3,7]', '[100,365,1000]', '旧备注', '2025-01-01T00:00:00.000Z', '2025-01-01T00:00:00.000Z');
  `);
  ann.ensureAnniversaryTables(db);
  const tableSql = (db.prepare(`SELECT sql FROM sqlite_master WHERE type='table' AND name='anniversaries'`).get() as { sql: string }).sql;
  assert.ok(tableSql.includes("'lunar'"), '迁移后约束应允许 lunar');
  assert.ok(!tableSql.includes("CHECK (calendar_type IN ('solar'))"), '旧约束应已移除');
  const old = db.prepare(`SELECT * FROM anniversaries WHERE id='old-1'`).get() as Json;
  assert.equal(old.title, '旧公历纪念日');
  assert.equal(old.note, '旧备注');
  assert.equal(old.calendar_type, 'solar');
  // 新记录可写入 lunar
  db.prepare(`
    INSERT INTO anniversaries (id, owner_id, title, kind, target_date, repeat_rule, calendar_type, remind_days, milestones, note, created_at, updated_at)
    VALUES ('new-1', 'm1', '农历生日', 'birthday', '2026-09-25', 'yearly', 'lunar', '[1,3,7]', '[]', '', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
  `).run();
  const idx = db.prepare(`SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='anniversaries'`).all() as Json[];
  assert.ok(idx.some((i) => i.name === 'idx_anniversaries_owner'), '索引应重建');
  // 幂等：再次调用不破坏数据
  ann.ensureAnniversaryTables(db);
  assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM anniversaries`).get() as Json).n, 2);
  db.close();
});

// ===========================================================================
// 3. 纯函数 computeAnniversary / buildReminders（农历）
// ===========================================================================

function lunarRec(over: Json = {}): any {
  return {
    id: 'L1',
    title: '农历生日',
    kind: 'birthday',
    target_date: '2026-09-25',
    repeat_rule: 'yearly',
    calendar_type: 'lunar',
    remind_days: [1, 3, 7],
    milestones: [],
    note: '',
    ...over,
  };
}

test('computeAnniversary 农历：中秋生日 2026-09-25 → 下一次 2027-09-15 / 2028-10-03，方向与整年数', () => {
  const before = ann.computeAnniversary(lunarRec(), '2026-09-20');
  assert.equal(before.direction, 'future');
  assert.equal(before.next_occurrence, '2026-09-25');
  assert.equal(before.days_remaining, 5);
  assert.equal(before.years_count, 0);
  assert.equal(before.next_anniversary_number, 1);

  const today = ann.computeAnniversary(lunarRec(), '2026-09-25');
  assert.equal(today.direction, 'today');
  assert.equal(today.next_occurrence, '2026-09-25');
  assert.equal(today.days_remaining, 0);
  assert.equal(today.is_today, true);
  assert.equal(today.years_count, 0);
  assert.equal(today.next_anniversary_number, 1);
  assert.deepEqual(today.next_milestone, { type: 'years', value: 1, date: '2027-09-15', days_remaining: ann.diffDays('2026-09-25', '2027-09-15'), label: '1 周岁' });

  const after = ann.computeAnniversary(lunarRec(), '2026-12-20');
  assert.equal(after.direction, 'past');
  assert.equal(after.next_occurrence, '2027-09-15');
  assert.equal(after.days_remaining, ann.diffDays('2026-12-20', '2027-09-15'));
  assert.equal(after.years_count, 0);
  assert.equal(after.next_anniversary_number, 1);
  assert.equal(after.next_milestone?.date, '2027-09-15');

  const nextYear = ann.computeAnniversary(lunarRec(), '2027-09-15');
  assert.equal(nextYear.direction, 'today');
  assert.equal(nextYear.years_count, 1);
  assert.equal(nextYear.next_anniversary_number, 2);
  assert.equal(nextYear.next_milestone?.value, 2);
  assert.equal(nextYear.next_milestone?.date, '2028-10-03');

  const nextYearAfter = ann.computeAnniversary(lunarRec(), '2027-09-16');
  assert.equal(nextYearAfter.direction, 'past');
  assert.equal(nextYearAfter.next_occurrence, '2028-10-03');
  assert.equal(nextYearAfter.years_count, 1);
  assert.equal(nextYearAfter.next_anniversary_number, 2);
});

test('computeAnniversary 农历：闰月生日（2025 闰六月初一）当年优先闰月、次年回退平月；平月不漂到闰月', () => {
  const leapRec = lunarRec({ id: 'L2', title: '闰六月生日', target_date: '2025-07-25' });
  const before = ann.computeAnniversary(leapRec, '2025-06-01');
  assert.equal(before.direction, 'future');
  assert.equal(before.next_occurrence, '2025-07-25');
  assert.equal(before.days_remaining, ann.diffDays('2025-06-01', '2025-07-25'));

  const onDay = ann.computeAnniversary(leapRec, '2025-07-25');
  assert.equal(onDay.direction, 'today');
  assert.equal(onDay.next_occurrence, '2025-07-25');
  assert.equal(onDay.days_remaining, 0);

  const fallback = ann.computeAnniversary(leapRec, '2025-08-01');
  assert.equal(fallback.direction, 'past');
  assert.equal(fallback.next_occurrence, '2026-07-14'); // 2026 无闰六月 → 平六月初一
  assert.equal(fallback.years_count, 0);
  assert.equal(fallback.next_anniversary_number, 1);
  assert.equal(fallback.next_milestone?.date, '2026-07-14');

  const fallbackToday = ann.computeAnniversary(leapRec, '2026-07-14');
  assert.equal(fallbackToday.direction, 'today');
  assert.equal(fallbackToday.years_count, 1);
  assert.equal(fallbackToday.next_anniversary_number, 2);
  assert.equal(fallbackToday.next_milestone?.date, '2027-07-04');

  const regular = lunarRec({ id: 'L3', title: '平六月生日', target_date: '2025-06-25' });
  const afterRegular = ann.computeAnniversary(regular, '2025-07-26');
  assert.equal(afterRegular.next_occurrence, '2026-07-14'); // 不会漂到 2025 闰六月
  assert.equal(afterRegular.direction, 'past');
});

test('computeAnniversary 农历：腊月三十遇小月回退廿九；跨年腊月', () => {
  // 2023 腊月三十 → 2024-02-09
  const eve = lunarRec({ id: 'L4', title: '腊月三十生日', target_date: '2024-02-09' });
  const next1 = ann.computeAnniversary(eve, '2026-01-01');
  assert.equal(next1.direction, 'past');
  assert.equal(next1.next_occurrence, '2026-02-16'); // 2025 腊月只有 29 天
  assert.equal(next1.years_count, 1); // 2023 → 2026 已满 2024、2025 两个？
  assert.equal(next1.next_anniversary_number, next1.years_count + 1);

  // 2024-02-09 是锚点：today 2024-02-09 → today
  const onEve = ann.computeAnniversary(eve, '2024-02-09');
  assert.equal(onEve.direction, 'today');
  assert.equal(onEve.days_remaining, 0);

  // 跨年腊八：target 2027-01-15 (农历 2026 腊月初八)
  const laba = lunarRec({ id: 'L5', title: '腊八', target_date: '2027-01-15' });
  const labaBefore = ann.computeAnniversary(laba, '2026-12-20');
  assert.equal(labaBefore.direction, 'future');
  assert.equal(labaBefore.days_remaining, 26);
  const labaAfter = ann.computeAnniversary(laba, '2027-01-16');
  assert.equal(labaAfter.direction, 'past');
  assert.equal(labaAfter.next_occurrence, '2028-01-04'); // 2027 腊月初八
});

test('buildReminders 农历：提前 1/3/7 天与当天基于下一次实际公历日期', () => {
  const rec = lunarRec({ id: 'R1', title: '农历中秋生日', milestones: [], remind_days: [1, 3, 7] });
  const key = (today: string): string[] =>
    ann
      .buildReminders([rec], today)
      .filter((r) => r.reminder_type === 'occasion')
      .map((r) => r.dedup_key);
  assert.deepEqual(key('2027-09-08'), ['R1:2027-09-15:7']);
  assert.deepEqual(key('2027-09-12'), ['R1:2027-09-15:3']);
  assert.deepEqual(key('2027-09-14'), ['R1:2027-09-15:1']);
  assert.deepEqual(key('2027-09-15'), ['R1:2027-09-15:0']);
  assert.deepEqual(key('2027-09-10'), []); // 提前 5 天不提醒
  assert.deepEqual(key('2026-09-18'), ['R1:2026-09-25:7']);
  const hit = ann.buildReminders([rec], '2027-09-15').find((r) => r.reminder_type === 'occasion')!;
  assert.equal(hit.occurrence_date, '2027-09-15');
  assert.equal(hit.days_before, 0);
  assert.equal(hit.label, '今天');
  assert.ok(hit.message.includes('农历中秋生日'));
});

test('validateCreateInput / validateUpdateInput 农历校验与换算', () => {
  const ok = ann.validateCreateInput({
    title: '农历中秋',
    kind: 'birthday',
    calendar_type: 'lunar',
    lunar_year: 2026,
    lunar_month: 8,
    lunar_day: 15,
  });
  assert.equal(ok.target_date, '2026-09-25');
  assert.equal(ok.calendar_type, 'lunar');
  assert.equal(ok.repeat_rule, 'yearly');
  const leap = ann.validateCreateInput({
    title: '闰六月',
    kind: 'birthday',
    calendar_type: 'lunar',
    lunar_year: 2025,
    lunar_month: 6,
    lunar_day: 1,
    lunar_leap: true,
  });
  assert.equal(leap.target_date, '2025-07-25');
  const direct = ann.validateCreateInput({ title: '农历直接 target', kind: 'anniversary', target_date: '2026-09-25', calendar_type: 'lunar' });
  assert.equal(direct.target_date, '2026-09-25');
  const bad = (fn: () => unknown): string => {
    try {
      fn();
    } catch (e) {
      return (e as ann.AnniversaryValidationError).code;
    }
    return 'NO_ERROR';
  };
  assert.equal(
    bad(() => ann.validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 2, lunar_day: 30 })),
    'invalid_lunar_date',
  );
  assert.equal(
    bad(() => ann.validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 6, lunar_day: 1, lunar_leap: true })),
    'invalid_lunar_date',
  );
  assert.equal(
    bad(() => ann.validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', target_date: '2026-09-25', repeat_rule: 'weekly' })),
    'invalid_repeat_rule',
  );
  assert.equal(
    bad(() => ann.validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_month: 2, lunar_day: 30, lunar_year: 2026 })),
    'invalid_lunar_date',
  );
  // update: existing 农历 → 缺省沿用原锚点农历年校验
  const existing = { target_date: '2026-09-25', calendar_type: 'lunar' as const };
  assert.equal(
    bad(() => ann.validateUpdateInput({ lunar_month: 12, lunar_day: 30 }, { existing })),
    'invalid_lunar_date',
  );
  const upd = ann.validateUpdateInput({ lunar_month: 1, lunar_day: 1 }, { existing });
  assert.equal(upd.target_date, '2026-02-17');
});

// ===========================================================================
// 4. HTTP 全链路（临时库 + app.inject）
// ===========================================================================

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const ADMIN = { 'x-api-key': ADMIN_KEY };

async function api(method: string, url: string, payload?: Json): Promise<{ status: number; body: Json }> {
  const res = await app.inject({ method, url, headers: ADMIN, ...(payload !== undefined ? { payload: payload as never } : {}) } as never);
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}

test('HTTP 农历创建/读取/upcoming/闰月/非法日期 400', async () => {
  const r1 = await api('POST', '/api/anniversaries', {
    title: '农历中秋生日',
    kind: 'birthday',
    calendar_type: 'lunar',
    lunar_year: 2026,
    lunar_month: 8,
    lunar_day: 15,
    repeat_rule: 'yearly',
    milestones: [],
    remind_days: [1, 3, 7],
  });
  assert.equal(r1.status, 201, JSON.stringify(r1.body));
  const mid = r1.body.item;
  assert.equal(mid.calendar_type, 'lunar');
  assert.equal(mid.target_date, '2026-09-25');
  assert.equal(mid.repeat_rule, 'yearly');
  const row = db.prepare(`SELECT calendar_type, target_date FROM anniversaries WHERE id = ?`).get(mid.id) as Json;
  assert.equal(row.calendar_type, 'lunar');
  assert.equal(row.target_date, '2026-09-25');

  // 读取保留 calendar_type
  const one = await api('GET', `/api/anniversaries/${mid.id}`);
  assert.equal(one.status, 200);
  assert.equal(one.body.item.calendar_type, 'lunar');
  assert.equal(one.body.item.target_date, '2026-09-25');
  const list = await api('GET', '/api/anniversaries');
  const inList = (list.body.items as Json[]).find((i) => i.id === mid.id);
  assert.equal(inList?.calendar_type, 'lunar');

  // 闰月生日：2025 闰六月初一
  const r2 = await api('POST', '/api/anniversaries', {
    title: '闰六月生日',
    kind: 'birthday',
    calendar_type: 'lunar',
    lunar_year: 2025,
    lunar_month: 6,
    lunar_day: 1,
    lunar_leap: true,
    repeat_rule: 'yearly',
    milestones: [],
  });
  assert.equal(r2.status, 201, JSON.stringify(r2.body));
  const leap = r2.body.item;
  assert.equal(leap.target_date, '2025-07-25');
  assert.equal(leap.calendar_type, 'lunar');

  // 非法农历日期 400（可读错误），不落库
  const countBefore = (db.prepare(`SELECT COUNT(*) AS n FROM anniversaries`).get() as Json).n;
  const bad1 = await api('POST', '/api/anniversaries', {
    title: '非法农历',
    kind: 'birthday',
    calendar_type: 'lunar',
    lunar_year: 2026,
    lunar_month: 2,
    lunar_day: 30,
  });
  assert.equal(bad1.status, 400);
  assert.equal(bad1.body.error, 'invalid_lunar_date');
  assert.ok(String(bad1.body.message).includes('二月'));
  assert.ok(String(bad1.body.message).includes('29'));
  const bad2 = await api('POST', '/api/anniversaries', {
    title: '非法闰月',
    kind: 'birthday',
    calendar_type: 'lunar',
    lunar_year: 2026,
    lunar_month: 6,
    lunar_day: 1,
    lunar_leap: true,
  });
  assert.equal(bad2.status, 400);
  assert.equal(bad2.body.error, 'invalid_lunar_date');
  assert.ok(String(bad2.body.message).includes('闰'));
  const bad3 = await api('POST', '/api/anniversaries', {
    title: '农历按月',
    kind: 'birthday',
    calendar_type: 'lunar',
    target_date: '2026-09-25',
    repeat_rule: 'monthly',
  });
  assert.equal(bad3.status, 400);
  assert.equal(bad3.body.error, 'invalid_repeat_rule');
  const countAfter = (db.prepare(`SELECT COUNT(*) AS n FROM anniversaries`).get() as Json).n;
  assert.equal(countAfter, countBefore);

  // upcoming：下一次公历日期、方向、整年里程碑
  const up = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20&days=36500');
  assert.equal(up.status, 200);
  const u1 = (up.body.items as Json[]).find((i) => i.id === mid.id)!;
  assert.equal(u1.calendar_type, 'lunar');
  assert.equal(u1.direction, 'past');
  assert.equal(u1.next_occurrence, '2027-09-15');
  assert.equal(u1.days_remaining, ann.diffDays('2026-12-20', '2027-09-15'));
  assert.equal(u1.years_count, 0);
  assert.equal(u1.next_anniversary_number, 1);
  assert.deepEqual(u1.next_milestone, {
    type: 'years',
    value: 1,
    date: '2027-09-15',
    days_remaining: ann.diffDays('2026-12-20', '2027-09-15'),
    label: '1 周岁',
  });
  const u2 = (up.body.items as Json[]).find((i) => i.id === leap.id)!;
  // 2026 无闰六月 → 2026-07-14 已过，下一次为 2027 平六月初一 2027-07-04
  assert.equal(u2.next_occurrence, '2027-07-04');
  assert.equal(u2.next_occurrence, lunar.nextLunarOccurrence(6, 1, true, '2026-12-20'));
  assert.equal(u2.direction, 'past');
  assert.equal(u2.years_count, 1); // 锚点农历 2025 → 今天农历 2026，已满 1 年
  assert.equal(u2.next_anniversary_number, 2);
  assert.equal(u2.next_milestone?.date, '2027-07-04');

  // 当天命中
  const upDay = await api('GET', `/api/anniversaries/upcoming?today=2026-09-25&days=36500`);
  const u1Day = (upDay.body.items as Json[]).find((i) => i.id === mid.id)!;
  assert.equal(u1Day.direction, 'today');
  assert.equal(u1Day.next_occurrence, '2026-09-25');
  assert.equal(u1Day.days_remaining, 0);
  assert.equal(u1Day.is_today, true);

  // 闰月生日：2025-08-01 之后下一次回退平六月初一 2026-07-14
  const upLeap = await api('GET', `/api/anniversaries/upcoming?today=2025-08-01&days=36500`);
  const u2b = (upLeap.body.items as Json[]).find((i) => i.id === leap.id)!;
  assert.equal(u2b.next_occurrence, '2026-07-14');
  assert.equal(u2b.direction, 'past');
  assert.equal(u2b.years_count, 0);
});

test('HTTP 农历提醒窗口（提前 1/3/7 天 + 当天）与分享卡片', async () => {
  const list = await api('GET', '/api/anniversaries');
  const mid = (list.body.items as Json[]).find((i) => i.title === '农历中秋生日')!;
  assert.ok(mid, '缺少农历中秋生日记录');

  const at = async (today: string): Promise<Json[]> => {
    const r = await api('GET', `/api/anniversaries/reminders?today=${today}`);
    assert.equal(r.status, 200);
    return (r.body.items as Json[]).filter((x) => x.anniversary_id === mid.id && x.reminder_type === 'occasion');
  };
  assert.deepEqual((await at('2027-09-08')).map((x) => x.dedup_key), [`${mid.id}:2027-09-15:7`]);
  assert.deepEqual((await at('2027-09-12')).map((x) => x.dedup_key), [`${mid.id}:2027-09-15:3`]);
  assert.deepEqual((await at('2027-09-14')).map((x) => x.dedup_key), [`${mid.id}:2027-09-15:1`]);
  assert.deepEqual((await at('2027-09-15')).map((x) => x.dedup_key), [`${mid.id}:2027-09-15:0`]);
  assert.deepEqual(await at('2027-09-10'), []);
  assert.deepEqual((await at('2026-09-18')).map((x) => x.dedup_key), [`${mid.id}:2026-09-25:7`]);

  const share = await api('POST', `/api/anniversaries/${mid.id}/share-card`, { today: '2026-12-20' });
  assert.equal(share.status, 200, JSON.stringify(share.body));
  assert.ok(String(share.body.text).includes('农历日期：农历八月十五'));
  assert.ok(String(share.body.text).includes('2027-09-15'));
});

test('HTTP 农历更新：保留 calendar_type；农历字段重算；非法农历日期 400', async () => {
  const list = await api('GET', '/api/anniversaries');
  const mid = (list.body.items as Json[]).find((i) => i.title === '农历中秋生日')!;

  const noteOnly = await api('PUT', `/api/anniversaries/${mid.id}`, { note: '只改备注' });
  assert.equal(noteOnly.status, 200, JSON.stringify(noteOnly.body));
  assert.equal(noteOnly.body.item.calendar_type, 'lunar');
  assert.equal(noteOnly.body.item.target_date, '2026-09-25');
  assert.equal(noteOnly.body.item.note, '只改备注');

  // 用农历字段改成 正月初一（沿用已有锚点农历年 2026 → 2026-02-17）
  const changed = await api('PUT', `/api/anniversaries/${mid.id}`, { lunar_month: 1, lunar_day: 1 });
  assert.equal(changed.status, 200, JSON.stringify(changed.body));
  assert.equal(changed.body.item.calendar_type, 'lunar');
  assert.equal(changed.body.item.target_date, '2026-02-17');

  // 非法：2026 腊月没有三十（29 天）
  const bad = await api('PUT', `/api/anniversaries/${mid.id}`, { lunar_month: 12, lunar_day: 30 });
  assert.equal(bad.status, 400);
  assert.equal(bad.body.error, 'invalid_lunar_date');
  assert.ok(String(bad.body.message).includes('腊月'));
  const unchanged = await api('GET', `/api/anniversaries/${mid.id}`);
  assert.equal(unchanged.body.item.target_date, '2026-02-17');

  // 非法：该年无闰六月
  const badLeap = await api('PUT', `/api/anniversaries/${mid.id}`, { lunar_year: 2026, lunar_month: 6, lunar_day: 1, lunar_leap: true });
  assert.equal(badLeap.status, 400);
  assert.equal(badLeap.body.error, 'invalid_lunar_date');

  // 删除后可重新创建；软删仍生效
  const del = await api('DELETE', `/api/anniversaries/${mid.id}`);
  assert.equal(del.status, 200);
  const gone = await api('GET', `/api/anniversaries/${mid.id}`);
  assert.equal(gone.status, 404);
});

// 收尾：关闭 app/db 后清理临时目录
after(async () => {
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
    rmSync(TMP_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});
