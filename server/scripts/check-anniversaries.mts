// v1.6 纪念日 / 倒数日 + 周年规则：纯函数边界、严格校验、提醒去重、CRUD 与 owner 隔离全链路验证。
// 使用系统临时目录里的临时 SQLite（DB_PATH 在 import 应用前指向它），绝不触碰真实数据库 / .env / 真实用户数据。
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import * as ann from '../src/lib/anniversaries.js';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-anniversaries-'));
process.env['DB_PATH'] = join(tmpDir, 'test.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'anniv-admin-key-0123456789abcdef0123456789';
process.env['LIFEOS_ADMIN_NAME'] = '纪念日测试管理员';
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
function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  return (async () => {
    try {
      await fn();
      passed++;
      console.log(`  ok  ${name}`);
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      failures.push(`[${currentSection}] ${name}: ${msg}`);
      console.error(`  FAIL ${name}\n       ${msg.split('\n').join('\n       ')}`);
    }
  })();
}

// 记录工厂：只填纯函数必需的字段
function rec(over: Json = {}): any {
  return {
    id: 'r1',
    title: '测试纪念日',
    kind: 'anniversary',
    target_date: '2020-05-01',
    repeat_rule: 'yearly',
    calendar_type: 'solar',
    remind_days: [1, 3, 7],
    milestones: [100, 365, 1000],
    note: '',
    ...over,
  };
}
function expectValidation(fn: () => unknown, code: string, label: string): void {
  let err: unknown;
  try {
    fn();
  } catch (e) {
    err = e;
  }
  assert.ok(err instanceof ann.AnniversaryValidationError, `${label}: 应抛 AnniversaryValidationError，实际 ${String(err)}`);
  assert.equal((err as ann.AnniversaryValidationError).code, code, `${label}: code`);
}

const { daysInMonth, isLeapYear, isValidDateString, addDays, diffDays, nextOccurrence, completedYears, computeAnniversary, buildReminders, buildShareCard, sortUpcoming, withinUpcomingWindow, parseDateParts, validateCreateInput, validateUpdateInput, beijingToday } = ann;

// ===========================================================================
section('1. 日历日期纯运算（不经过 UTC 时间戳 / 本地时区）');
// ===========================================================================
await check('isLeapYear / daysInMonth：百年/四百年规则', () => {
  assert.equal(isLeapYear(2024), true);
  assert.equal(isLeapYear(2025), false);
  assert.equal(isLeapYear(2100), false);
  assert.equal(isLeapYear(2400), true);
  assert.equal(isLeapYear(2000), true);
  assert.equal(daysInMonth(2024, 2), 29);
  assert.equal(daysInMonth(2025, 2), 28);
  assert.equal(daysInMonth(2026, 4), 30);
  assert.equal(daysInMonth(2026, 12), 31);
});

await check('isValidDateString：严格 YYYY-MM-DD，拒绝不存在的日期与宽松格式', () => {
  for (const ok of ['2024-02-29', '2025-02-28', '2026-12-20', '2026-04-30', '2026-01-31', '2000-02-29', '2100-02-28']) {
    assert.equal(isValidDateString(ok), true, ok);
  }
  for (const bad of ['2025-02-29', '2026-02-30', '2026-04-31', '2026-13-01', '2026-00-10', '2026-01-00', '2026-1-1', '2026-01-1', '26-01-01', '2026/01/01', '2026-01-01T00:00:00Z', ' 2026-01-01', '', 'abcd-ef-gh', null, undefined, 20260101, {}]) {
    assert.equal(isValidDateString(bad), false, String(bad));
  }
  assert.equal(parseDateParts('2026-02-29'), null);
  assert.equal(parseDateParts('0000-01-01'), null);
});

await check('addDays / diffDays：跨月、跨年、闰年 2 月 29 日、负方向', () => {
  assert.equal(addDays('2024-02-28', 1), '2024-02-29');
  assert.equal(addDays('2024-02-29', 1), '2024-03-01');
  assert.equal(addDays('2025-02-28', 1), '2025-03-01');
  assert.equal(addDays('2025-12-31', 1), '2026-01-01');
  assert.equal(addDays('2026-01-01', -1), '2025-12-31');
  assert.equal(addDays('2026-03-01', -1), '2026-02-28');
  assert.equal(addDays('2024-03-01', -1), '2024-02-29');
  assert.equal(addDays('2026-04-30', 1), '2026-05-01');
  assert.equal(addDays('2024-02-28', 365), '2025-02-27');
  assert.equal(addDays('2025-01-01', 365), '2026-01-01');
  assert.equal(addDays('2024-01-01', 366), '2025-01-01');
  assert.equal(addDays('2026-01-01', 0), '2026-01-01');
  assert.equal(diffDays('2025-01-01', '2026-01-01'), 365);
  assert.equal(diffDays('2024-01-01', '2025-01-01'), 366);
  assert.equal(diffDays('2026-01-01', '2025-12-31'), -1);
  assert.equal(diffDays('2026-12-20', '2026-12-20'), 0);
  assert.equal(diffDays('2024-02-28', '2024-03-01'), 2);
  assert.equal(diffDays('2025-02-28', '2025-03-01'), 1);
  assert.equal(diffDays('2020-02-29', '2024-02-29'), 1461);
  for (let i = 0; i < 40; i++) {
    const base = '2026-01-15';
    const d = addDays(base, i * 17 - 300);
    assert.equal(diffDays(base, d), i * 17 - 300, `addDays/diffDays 互逆 #${i}`);
  }
});

await check('beijingToday：UTC 15:59:59 → 当日，16:00:00 → 次日（固定 UTC+8）', () => {
  assert.equal(beijingToday(new Date('2026-12-20T15:59:59.000Z')), '2026-12-20');
  assert.equal(beijingToday(new Date('2026-12-20T16:00:00.000Z')), '2026-12-21');
  assert.equal(beijingToday(new Date('2026-12-31T16:00:00.000Z')), '2027-01-01');
  assert.equal(beijingToday(new Date('2026-12-20T00:00:00.000Z')), '2026-12-20');
});

// ===========================================================================
section('2. nextOccurrence：周年 / 月度 / 周 / 不重复，短月取最后一天');
// ===========================================================================
await check('yearly 2/29：平年 2/28、闰年 2/29；今天=2/28 命中当天；2100 非闰年', () => {
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2024-02-28'), '2024-02-29');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2024-02-29'), '2024-02-29');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2024-03-01'), '2025-02-28');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2025-02-27'), '2025-02-28');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2025-02-28'), '2025-02-28');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2025-03-01'), '2026-02-28');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2028-01-01'), '2028-02-29');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2028-02-29'), '2028-02-29');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2028-03-01'), '2029-02-28');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2099-03-01'), '2100-02-28');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2100-03-01'), '2101-02-28');
  assert.equal(nextOccurrence('2020-02-29', 'yearly', '2024-02-01'), '2024-02-29');
});

await check('yearly 12/31 正常；锚点之前不产生过去发生日', () => {
  assert.equal(nextOccurrence('2020-12-31', 'yearly', '2024-12-31'), '2024-12-31');
  assert.equal(nextOccurrence('2020-12-31', 'yearly', '2025-01-01'), '2025-12-31');
  assert.equal(nextOccurrence('2020-12-31', 'yearly', '2026-12-30'), '2026-12-31');
  assert.equal(nextOccurrence('2020-12-31', 'yearly', '2026-12-31'), '2026-12-31');
  assert.equal(nextOccurrence('2026-12-31', 'yearly', '2026-12-20'), '2026-12-31');
  assert.equal(nextOccurrence('2026-12-31', 'yearly', '2026-06-01'), '2026-12-31');
});

await check('monthly 1/31：2 月取 2/28（平年）/2/29（闰年）、4 月取 4/30、12 月跨年', () => {
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-01-31'), '2025-01-31');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-02-01'), '2025-02-28');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-02-27'), '2025-02-28');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-02-28'), '2025-02-28');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-03-01'), '2025-03-31');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-03-31'), '2025-03-31');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-04-01'), '2025-04-30');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-04-30'), '2025-04-30');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-05-01'), '2025-05-31');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2028-02-01'), '2028-02-29');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2028-02-29'), '2028-02-29');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2028-03-01'), '2028-03-31');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2025-12-31'), '2025-12-31');
  assert.equal(nextOccurrence('2025-01-31', 'monthly', '2026-01-01'), '2026-01-31');
  assert.equal(nextOccurrence('2024-01-31', 'monthly', '2024-02-29'), '2024-02-29');
  assert.equal(nextOccurrence('2024-01-31', 'monthly', '2024-03-01'), '2024-03-31');
  // 锚点之前：首次发生日就是 target 本身
  assert.equal(nextOccurrence('2025-03-15', 'monthly', '2025-02-01'), '2025-03-15');
  assert.equal(nextOccurrence('2025-03-31', 'monthly', '2025-02-28'), '2025-03-31');
});

await check('weekly：以 target 为锚点每 7 天；跨年/闰月；锚点前返回 target', () => {
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2024-12-31'), '2025-01-01');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-01-01'), '2025-01-01');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-01-02'), '2025-01-08');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-01-07'), '2025-01-08');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-01-08'), '2025-01-08');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-01-09'), '2025-01-15');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-12-31'), '2025-12-31');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2026-01-01'), '2026-01-07');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2027-01-01'), '2027-01-06');
  assert.equal(nextOccurrence('2024-02-22', 'weekly', '2024-02-29'), '2024-02-29');
  assert.equal(nextOccurrence('2024-02-22', 'weekly', '2024-03-01'), '2024-03-07');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-02-26'), '2025-02-26');
  assert.equal(nextOccurrence('2025-01-01', 'weekly', '2025-02-27'), '2025-03-05');
});

await check('none：target >= today 返回 target，否则 null', () => {
  assert.equal(nextOccurrence('2026-12-20', 'none', '2026-12-20'), '2026-12-20');
  assert.equal(nextOccurrence('2026-12-21', 'none', '2026-12-20'), '2026-12-21');
  assert.equal(nextOccurrence('2026-12-19', 'none', '2026-12-20'), null);
});

await check('completedYears：2/29 平年按 2/28 计满、12/31 年末、锚点前为 0', () => {
  assert.equal(completedYears('2000-12-20', '2026-12-20'), 26);
  assert.equal(completedYears('2000-12-20', '2026-12-19'), 25);
  assert.equal(completedYears('2000-12-20', '2026-12-21'), 26);
  assert.equal(completedYears('2020-02-29', '2024-02-28'), 3);
  assert.equal(completedYears('2020-02-29', '2024-02-29'), 4);
  assert.equal(completedYears('2020-02-29', '2025-02-27'), 4);
  assert.equal(completedYears('2020-02-29', '2025-02-28'), 5);
  assert.equal(completedYears('2020-02-29', '2025-03-01'), 5);
  assert.equal(completedYears('2020-02-29', '2028-02-28'), 7);
  assert.equal(completedYears('2020-02-29', '2028-02-29'), 8);
  assert.equal(completedYears('2026-12-31', '2026-12-30'), 0);
  assert.equal(completedYears('2026-12-31', '2026-12-31'), 0);
  assert.equal(completedYears('2026-12-31', '2027-12-31'), 1);
  assert.equal(completedYears('2025-05-01', '2024-05-01'), 0);
});

// ===========================================================================
section('3. computeAnniversary：正数/倒数/今天/已过/里程碑');
// ===========================================================================
await check('周年（yearly）：正数天数+周年数；周年当天 days_remaining=0 且不跳年；次日起倒数下一年', () => {
  const before = computeAnniversary(rec({ target_date: '2020-05-01' }), '2024-04-30');
  assert.equal(before.direction, 'past');
  assert.equal(before.next_occurrence, '2024-05-01');
  assert.equal(before.days_remaining, 1);
  assert.equal(before.years_count, 3);
  assert.equal(before.next_anniversary_number, 4);
  assert.equal(before.elapsed_days, diffDays('2020-05-01', '2024-04-30'));
  assert.equal(before.days_passed, 0);
  assert.equal(before.is_today, false);

  const today = computeAnniversary(rec({ target_date: '2020-05-01' }), '2024-05-01');
  assert.equal(today.direction, 'today');
  assert.equal(today.next_occurrence, '2024-05-01');
  assert.equal(today.days_remaining, 0);
  assert.equal(today.is_today, true);
  assert.equal(today.years_count, 4);
  assert.equal(today.next_anniversary_number, 5);
  assert.equal(today.elapsed_days, diffDays('2020-05-01', '2024-05-01'));

  const after = computeAnniversary(rec({ target_date: '2020-05-01' }), '2024-05-02');
  assert.equal(after.direction, 'past');
  assert.equal(after.next_occurrence, '2025-05-01');
  assert.equal(after.days_remaining, diffDays('2024-05-02', '2025-05-01'));
  assert.equal(after.years_count, 4);
  assert.equal(after.next_anniversary_number, 5);
  assert.equal(after.is_today, false);
});

await check('生日 2/29：2024-02-28 倒数 1 天（3 岁）/ 2024-02-29 当天（4 岁）/ 2025-02-28 当天（5 岁）/ 2025-03-01 倒数 2026-02-28', () => {
  const birthday = (today: string): ann.ComputedAnniversary => computeAnniversary(rec({ kind: 'birthday', target_date: '2020-02-29', milestones: [] }), today);
  const d1 = birthday('2024-02-28');
  assert.equal(d1.direction, 'past');
  assert.equal(d1.years_count, 3);
  assert.equal(d1.next_occurrence, '2024-02-29');
  assert.equal(d1.days_remaining, 1);
  const d2 = birthday('2024-02-29');
  assert.equal(d2.direction, 'today');
  assert.equal(d2.years_count, 4);
  assert.equal(d2.next_occurrence, '2024-02-29');
  assert.equal(d2.days_remaining, 0);
  assert.equal(d2.elapsed_days, diffDays('2020-02-29', '2024-02-29'));
  const d3 = birthday('2025-02-27');
  assert.equal(d3.direction, 'past');
  assert.equal(d3.years_count, 4);
  assert.equal(d3.next_occurrence, '2025-02-28');
  assert.equal(d3.days_remaining, 1);
  const d4 = birthday('2025-02-28');
  assert.equal(d4.direction, 'today');
  assert.equal(d4.years_count, 5);
  assert.equal(d4.next_occurrence, '2025-02-28');
  assert.equal(d4.days_remaining, 0);
  assert.equal(d4.is_today, true);
  const d5 = birthday('2025-03-01');
  assert.equal(d5.direction, 'past');
  assert.equal(d5.years_count, 5);
  assert.equal(d5.next_occurrence, '2026-02-28');
  assert.equal(d5.days_remaining, diffDays('2025-03-01', '2026-02-28'));
  const d6 = birthday('2028-02-29');
  assert.equal(d6.direction, 'today');
  assert.equal(d6.years_count, 8);
  assert.equal(d6.next_occurrence, '2028-02-29');
  assert.equal(d6.days_remaining, 0);
});

await check('倒数日固定目标（repeat none）：未来/今天/已过（负数 remaining、days_passed、不滚动）', () => {
  const future = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'none' }), '2026-09-24');
  assert.equal(future.direction, 'future');
  assert.equal(future.next_occurrence, '2026-10-01');
  assert.equal(future.days_remaining, 7);
  assert.equal(future.days_passed, 0);
  assert.equal(future.elapsed_days, 0);
  assert.equal(future.is_today, false);
  const today = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'none' }), '2026-10-01');
  assert.equal(today.direction, 'today');
  assert.equal(today.next_occurrence, '2026-10-01');
  assert.equal(today.days_remaining, 0);
  assert.equal(today.is_today, true);
  assert.equal(today.elapsed_days, 0);
  const past = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'none' }), '2026-10-02');
  assert.equal(past.direction, 'past');
  assert.equal(past.next_occurrence, '2026-10-01');
  assert.equal(past.days_remaining, -1);
  assert.equal(past.days_passed, 1);
  assert.equal(past.elapsed_days, 1);
  assert.equal(past.is_today, false);
  const later = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'none', milestones: [100, 365] }), '2027-01-01');
  assert.equal(later.direction, 'past');
  assert.equal(later.next_occurrence, '2026-10-01');
  assert.equal(later.days_remaining, -92);
  assert.equal(later.days_passed, 92);
  assert.equal(later.next_milestone, null);
});

await check('倒数日带重复：滚动到下一次且不出现 past；weekly / monthly / yearly 跨年', () => {
  const cy = computeAnniversary(rec({ kind: 'countdown', target_date: '2020-01-01', repeat_rule: 'yearly', milestones: [] }), '2025-06-01');
  assert.equal(cy.direction, 'future');
  assert.equal(cy.next_occurrence, '2026-01-01');
  assert.equal(cy.days_remaining, diffDays('2025-06-01', '2026-01-01'));
  assert.equal(cy.days_passed, diffDays('2020-01-01', '2025-06-01'));
  assert.equal(cy.elapsed_days, diffDays('2020-01-01', '2025-06-01'));
  assert.equal(cy.next_anniversary_number, null);
  const cw = computeAnniversary(rec({ kind: 'countdown', target_date: '2025-01-01', repeat_rule: 'weekly', milestones: [] }), '2025-01-03');
  assert.equal(cw.direction, 'future');
  assert.equal(cw.next_occurrence, '2025-01-08');
  assert.equal(cw.days_remaining, 5);
  const cm = computeAnniversary(rec({ kind: 'countdown', target_date: '2025-01-31', repeat_rule: 'monthly', milestones: [] }), '2025-02-01');
  assert.equal(cm.next_occurrence, '2025-02-28');
  assert.equal(cm.days_remaining, 27);
  const cmToday = computeAnniversary(rec({ kind: 'countdown', target_date: '2025-01-31', repeat_rule: 'monthly', milestones: [] }), '2025-04-30');
  assert.equal(cmToday.direction, 'today');
  assert.equal(cmToday.next_occurrence, '2025-04-30');
  assert.equal(cmToday.days_remaining, 0);
  assert.equal(cmToday.next_milestone, null);
});

await check('周年 monthly 1/31：2/28 当天、3 月 31 日、跨年 1 月；weekly 跨年', () => {
  const feb = computeAnniversary(rec({ target_date: '2025-01-31', repeat_rule: 'monthly', milestones: [] }), '2025-02-28');
  assert.equal(feb.direction, 'today');
  assert.equal(feb.next_occurrence, '2025-02-28');
  assert.equal(feb.days_remaining, 0);
  assert.equal(feb.elapsed_days, 28);
  const mar = computeAnniversary(rec({ target_date: '2025-01-31', repeat_rule: 'monthly', milestones: [] }), '2025-03-01');
  assert.equal(mar.next_occurrence, '2025-03-31');
  assert.equal(mar.days_remaining, 30);
  assert.equal(mar.elapsed_days, 29);
  const leapFeb = computeAnniversary(rec({ target_date: '2025-01-31', repeat_rule: 'monthly', milestones: [] }), '2028-02-29');
  assert.equal(leapFeb.direction, 'today');
  assert.equal(leapFeb.next_occurrence, '2028-02-29');
  assert.equal(leapFeb.days_remaining, 0);
  const crossYear = computeAnniversary(rec({ target_date: '2025-01-31', repeat_rule: 'monthly', milestones: [] }), '2026-01-01');
  assert.equal(crossYear.next_occurrence, '2026-01-31');
  assert.equal(crossYear.days_remaining, 30);
  const weekly = computeAnniversary(rec({ target_date: '2025-01-01', repeat_rule: 'weekly', milestones: [] }), '2025-12-31');
  assert.equal(weekly.direction, 'today');
  assert.equal(weekly.next_occurrence, '2025-12-31');
  assert.equal(weekly.days_remaining, 0);
  assert.equal(weekly.elapsed_days, diffDays('2025-01-01', '2025-12-31'));
  const nextYear = computeAnniversary(rec({ target_date: '2025-01-01', repeat_rule: 'weekly', milestones: [] }), '2026-01-01');
  assert.equal(nextYear.next_occurrence, '2026-01-07');
  assert.equal(nextYear.days_remaining, 6);
});

await check('尚未开始的周年/生日：future（倒数第一次），milestones 从 target 起算', () => {
  const f = computeAnniversary(rec({ target_date: '2026-12-31', repeat_rule: 'yearly', milestones: [100, 365, 1000] }), '2026-12-20');
  assert.equal(f.direction, 'future');
  assert.equal(f.next_occurrence, '2026-12-31');
  assert.equal(f.days_remaining, 11);
  assert.equal(f.elapsed_days, 0);
  assert.equal(f.days_passed, 0);
  assert.equal(f.years_count, 0);
  assert.equal(f.next_anniversary_number, 1);
  assert.equal(f.is_today, false);
  assert.deepEqual(f.next_milestone, { type: 'days', value: 100, date: '2027-04-10', days_remaining: diffDays('2026-12-20', '2027-04-10'), label: '100 天' });
  const sameDay = computeAnniversary(rec({ target_date: '2026-12-20', repeat_rule: 'yearly', milestones: [] }), '2026-12-20');
  assert.equal(sameDay.direction, 'today');
  assert.equal(sameDay.next_occurrence, '2026-12-20');
  assert.equal(sameDay.days_remaining, 0);
  assert.equal(sameDay.elapsed_days, 0);
  assert.equal(sameDay.years_count, 0);
  assert.equal(sameDay.is_today, true);
});

await check('repeat none 的周年：今天命中当天，之后不再滚动（next_occurrence=null）', () => {
  const today = computeAnniversary(rec({ target_date: '2026-12-20', repeat_rule: 'none', milestones: [] }), '2026-12-20');
  assert.equal(today.direction, 'today');
  assert.equal(today.next_occurrence, '2026-12-20');
  assert.equal(today.days_remaining, 0);
  assert.equal(today.is_today, true);
  const after = computeAnniversary(rec({ target_date: '2026-12-20', repeat_rule: 'none', milestones: [] }), '2026-12-21');
  assert.equal(after.direction, 'past');
  assert.equal(after.next_occurrence, null);
  assert.equal(after.days_remaining, null);
  assert.equal(after.next_anniversary_number, null);
  assert.equal(after.elapsed_days, 1);
  assert.equal(after.is_today, false);
});

await check('next_milestone：100 天当天、365 天与 1 周年同日优先整年、整年递进、生日用周岁、空里程碑', () => {
  const day100 = computeAnniversary(rec({ target_date: '2023-01-01', milestones: [100, 365, 1000] }), '2023-04-11');
  assert.equal(day100.next_milestone?.type, 'days');
  assert.equal(day100.next_milestone?.value, 100);
  assert.equal(day100.next_milestone?.date, '2023-04-11');
  assert.equal(day100.next_milestone?.days_remaining, 0);
  assert.equal(day100.next_milestone?.label, '100 天');

  const before365 = computeAnniversary(rec({ target_date: '2023-01-01', milestones: [100, 365, 1000] }), '2023-12-31');
  assert.deepEqual(before365.next_milestone, { type: 'years', value: 1, date: '2024-01-01', days_remaining: 1, label: '1 周年' });

  const after365 = computeAnniversary(rec({ target_date: '2023-01-01', milestones: [100, 365, 1000] }), '2024-01-02');
  assert.equal(after365.next_milestone?.type, 'years');
  assert.equal(after365.next_milestone?.value, 2);
  assert.equal(after365.next_milestone?.date, '2025-01-01');
  assert.equal(after365.next_milestone?.label, '2 周年');

  const noDayMilestones = computeAnniversary(rec({ target_date: '2023-01-01', milestones: [] }), '2024-01-02');
  assert.equal(noDayMilestones.next_milestone?.type, 'years');
  assert.equal(noDayMilestones.next_milestone?.value, 2);

  const birthday = computeAnniversary(rec({ kind: 'birthday', target_date: '2020-02-29', milestones: [] }), '2025-03-01');
  assert.equal(birthday.next_milestone?.type, 'years');
  assert.equal(birthday.next_milestone?.value, 6);
  assert.equal(birthday.next_milestone?.date, '2026-02-28');
  assert.equal(birthday.next_milestone?.label, '6 周岁');

  const noneLeft = computeAnniversary(rec({ target_date: '2023-01-01', repeat_rule: 'none', milestones: [100, 365] }), '2025-01-01');
  assert.equal(noneLeft.next_milestone, null);
});

await check('倒数日里程碑：倒数第 N 天（target - N），命中当天/之前，过期或重复倒数不返回', () => {
  const hit = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'none', milestones: [100, 365] }), '2026-06-23');
  assert.deepEqual(hit.next_milestone, { type: 'days_before', value: 100, date: '2026-06-23', days_remaining: 0, label: '倒数 100 天' });
  const before = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'none', milestones: [100] }), '2026-06-20');
  assert.equal(before.next_milestone?.type, 'days_before');
  assert.equal(before.next_milestone?.date, '2026-06-23');
  assert.equal(before.next_milestone?.days_remaining, 3);
  const passed = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'none', milestones: [100] }), '2026-06-24');
  assert.equal(passed.next_milestone, null);
  const repeating = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-10-01', repeat_rule: 'yearly', milestones: [100] }), '2026-06-20');
  assert.equal(repeating.next_milestone, null);
});

await check('sortUpcoming：今天 → 未来（剩余天数升序）→ 正数/已过；past 中仍可倒数的周年在前', () => {
  const t = '2026-12-20';
  const mk = (id: string, over: Json): ann.ComputedAnniversary => computeAnniversary(rec({ id, title: id, ...over }), t);
  const items = [
    mk('past-none', { target_date: '2020-01-01', repeat_rule: 'none', milestones: [] }),
    mk('future-10', { kind: 'countdown', target_date: '2026-12-30', repeat_rule: 'none', milestones: [] }),
    mk('past-anniv-far', { target_date: '2020-12-19', repeat_rule: 'yearly', milestones: [] }),
    mk('today', { target_date: '2020-12-20', repeat_rule: 'yearly', milestones: [] }),
    mk('future-1', { kind: 'countdown', target_date: '2026-12-21', repeat_rule: 'none', milestones: [] }),
    mk('past-overdue', { kind: 'countdown', target_date: '2026-12-10', repeat_rule: 'none', milestones: [] }),
    mk('past-anniv-near', { target_date: '2020-12-25', repeat_rule: 'yearly', milestones: [] }),
  ];
  const sorted = sortUpcoming(items).map((x) => x.id);
  // past 桶：仍有下一次 occurrence 的（days_remaining>=0）按剩余天数升序在前；其余按已过天数降序（资历最久在前）
  assert.deepEqual(sorted, ['today', 'future-1', 'future-10', 'past-anniv-near', 'past-anniv-far', 'past-none', 'past-overdue']);
});

await check('withinUpcomingWindow：正数已开始始终保留；其余按 days 窗口（今天/未来 <= days）；已过固定倒数排除', () => {
  const today = '2026-12-20';
  const pastAnniv = computeAnniversary(rec({ target_date: '2020-12-19', milestones: [] }), today);
  const farAnniv = computeAnniversary(rec({ target_date: '2020-12-19', milestones: [] }), today);
  const future31 = computeAnniversary(rec({ kind: 'countdown', target_date: '2027-01-20', repeat_rule: 'none', milestones: [] }), today);
  const future30 = computeAnniversary(rec({ kind: 'countdown', target_date: '2027-01-19', repeat_rule: 'none', milestones: [] }), today);
  const todayItem = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-12-20', repeat_rule: 'none', milestones: [] }), today);
  const overdue = computeAnniversary(rec({ kind: 'countdown', target_date: '2026-12-19', repeat_rule: 'none', milestones: [] }), today);
  assert.equal(pastAnniv.direction, 'past');
  assert.equal(withinUpcomingWindow(pastAnniv, 30), true);
  assert.equal(withinUpcomingWindow(pastAnniv, 1), true);
  assert.equal(withinUpcomingWindow(farAnniv, 30), true);
  assert.equal(withinUpcomingWindow(future31, 30), false);
  assert.equal(withinUpcomingWindow(future31, 31), true);
  assert.equal(future30.days_remaining, 30);
  assert.equal(withinUpcomingWindow(future30, 30), true);
  assert.equal(todayItem.direction, 'today');
  assert.equal(withinUpcomingWindow(todayItem, 30), true);
  assert.equal(overdue.direction, 'past');
  assert.equal(withinUpcomingWindow(overdue, 30), false);
  // 窗口之外的未来周年，在已开始后属于正数，始终保留
  assert.equal(withinUpcomingWindow(farAnniv, 0), true);
});

// ===========================================================================
section('4. 严格输入校验（标题/日期/枚举/remind_days/milestones/note/lunar）');
// ===========================================================================
await check('默认值：周年/生日 repeat=yearly，倒数日 repeat=none；calendar=solar；remind=[1,3,7]；milestones=[100,365,1000]', () => {
  const a = validateCreateInput({ title: ' 婚礼 ', kind: 'anniversary', target_date: '2020-05-01' });
  assert.equal(a.title, '婚礼');
  assert.equal(a.repeat_rule, 'yearly');
  assert.equal(a.calendar_type, 'solar');
  assert.deepEqual(a.remind_days, [1, 3, 7]);
  assert.deepEqual(a.milestones, [100, 365, 1000]);
  assert.equal(a.note, '');
  const b = validateCreateInput({ title: '生日', kind: 'birthday', target_date: '2000-02-29' });
  assert.equal(b.repeat_rule, 'yearly');
  const c = validateCreateInput({ title: '考试', kind: 'countdown', target_date: '2027-01-10' });
  assert.equal(c.repeat_rule, 'none');
  const d = validateCreateInput({ title: '排序', kind: 'countdown', target_date: '2027-01-10', repeat_rule: 'monthly', remind_days: [7, 1, 3], milestones: [1000, 100, 365], note: ' 备注 ' });
  assert.equal(d.repeat_rule, 'monthly');
  assert.deepEqual(d.remind_days, [1, 3, 7]);
  assert.deepEqual(d.milestones, [100, 365, 1000]);
  assert.equal(d.note, '备注');
  const e = validateCreateInput({ title: '空数组', kind: 'anniversary', target_date: '2026-12-20', remind_days: [], milestones: [] });
  assert.deepEqual(e.remind_days, []);
  assert.deepEqual(e.milestones, []);
});

await check('kind / repeat_rule：非法值与缺失一律拒绝', () => {
  expectValidation(() => validateCreateInput({ title: 'x', target_date: '2026-12-20' }), 'invalid_kind', '缺 kind');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'holiday', target_date: '2026-12-20' }), 'invalid_kind', '未知 kind');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 1, target_date: '2026-12-20' }), 'invalid_kind', 'kind 非字符串');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', repeat_rule: 'daily' }), 'invalid_repeat_rule', '未知 repeat_rule');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', repeat_rule: 1 }), 'invalid_repeat_rule', 'repeat_rule 非字符串');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', repeat_rule: 'yearly ' }), 'invalid_repeat_rule', 'repeat_rule 带空格');
});

await check('calendar_type 合法值与非法值（正式支持 solar + lunar；农历字段换算与非法农历日期）', () => {
  assert.equal(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', calendar_type: 'solar' }).calendar_type, 'solar');
  assert.equal(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-09-25', calendar_type: 'lunar' }).calendar_type, 'lunar');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', calendar_type: 'gregorian' }), 'invalid_calendar_type', 'gregorian');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', calendar_type: 'chinese' }), 'invalid_calendar_type', 'chinese');
  // 农历字段：服务端换算为公历锚点 target_date
  const lunar = validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 8, lunar_day: 15 });
  assert.equal(lunar.target_date, '2026-09-25');
  assert.equal(lunar.calendar_type, 'lunar');
  assert.equal(lunar.repeat_rule, 'yearly');
  const leap = validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2025, lunar_month: 6, lunar_day: 1, lunar_leap: true });
  assert.equal(leap.target_date, '2025-07-25');
  // 非法农历日期：二月三十 / 该年无闰月 / 农历字段配 solar / 农历只支持 yearly|none
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 2, lunar_day: 30 }), 'invalid_lunar_date', '农历二月三十');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 6, lunar_day: 1, lunar_leap: true }), 'invalid_lunar_date', '2026 无闰六月');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 13, lunar_day: 1 }), 'invalid_lunar_date', '月份 13');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'solar', target_date: '2026-09-25', lunar_month: 8, lunar_day: 15 }), 'invalid_lunar_date', 'solar + 农历字段');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'birthday', calendar_type: 'lunar', target_date: '2026-09-25', repeat_rule: 'monthly' }), 'invalid_repeat_rule', '农历 monthly');
  assert.deepEqual(validateUpdateInput({ calendar_type: 'lunar' }), { calendar_type: 'lunar' });
  expectValidation(() => validateUpdateInput({ calendar_type: 'gregorian' }), 'invalid_calendar_type', 'update gregorian');
});

await check('标题：非字符串/空/纯空白/超 50 字/控制字符拒绝；恰好 50 字通过', () => {
  expectValidation(() => validateCreateInput({ kind: 'anniversary', target_date: '2026-12-20' }), 'invalid_title', '缺标题');
  expectValidation(() => validateCreateInput({ title: '   ', kind: 'anniversary', target_date: '2026-12-20' }), 'invalid_title', '空白标题');
  expectValidation(() => validateCreateInput({ title: 123, kind: 'anniversary', target_date: '2026-12-20' }), 'invalid_title', '数字标题');
  expectValidation(() => validateCreateInput({ title: 'a'.repeat(51), kind: 'anniversary', target_date: '2026-12-20' }), 'invalid_title', '51 字符');
  expectValidation(() => validateCreateInput({ title: '纪'.repeat(51), kind: 'anniversary', target_date: '2026-12-20' }), 'invalid_title', '51 汉字');
  expectValidation(() => validateCreateInput({ title: '第一行\n第二行', kind: 'anniversary', target_date: '2026-12-20' }), 'invalid_title', '换行');
  assert.equal(validateCreateInput({ title: 'a'.repeat(50), kind: 'anniversary', target_date: '2026-12-20' }).title.length, 50);
  assert.equal(validateCreateInput({ title: ` ${'纪'.repeat(50)} `, kind: 'anniversary', target_date: '2026-12-20' }).title.length, 50);
});

await check('target_date：不存在的日期、非法格式、超年份范围、非字符串一律拒绝', () => {
  for (const bad of ['2025-02-29', '2026-04-31', '2026-13-01', '2026-00-10', '2026-1-1', '2026/12/20', '2026-12-20T00:00:00Z', '', 'abc', 20261220, null, {}]) {
    expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: bad }), 'invalid_target_date', `target_date=${String(bad)}`);
  }
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary' }), 'invalid_target_date', '缺 target_date');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '1899-12-31' }), 'invalid_target_date', '1899');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2201-01-01' }), 'invalid_target_date', '2201');
  assert.equal(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '1900-01-01' }).target_date, '1900-01-01');
  assert.equal(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2200-12-31' }).target_date, '2200-12-31');
  assert.equal(validateCreateInput({ title: 'x', kind: 'birthday', target_date: '2024-02-29' }).target_date, '2024-02-29');
});

await check('remind_days：只允许 1/3/7 的整数数组；重复/越界/非数组/字符串数字拒绝', () => {
  for (const bad of [0, 2, 4, 8, -1, 1.5, '1', null, '1,3', {}, [1, 2], [1, 1], [3, 3], [7, 7], [1, 3, 7, 1]]) {
    expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: bad }), 'invalid_remind_days', `remind_days=${JSON.stringify(bad)}`);
  }
  assert.deepEqual(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: [7, 3] }).remind_days, [3, 7]);
  assert.deepEqual(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: [1] }).remind_days, [1]);
  assert.deepEqual(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: [] }).remind_days, []);
});

await check('milestones：1–36500 整数、不重复、最多 20 项；空数组合法', () => {
  for (const bad of [0, -1, 36501, 1.5, '100', null, [0], [-5], [36501], [1.5], ['100'], [100, 100], [365, 365]]) {
    expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', milestones: bad }), 'invalid_milestones', `milestones=${JSON.stringify(bad)}`);
  }
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', milestones: Array.from({ length: 21 }, (_, i) => i + 1) }), 'invalid_milestones', '21 项');
  assert.equal(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', milestones: Array.from({ length: 20 }, (_, i) => i + 1) }).milestones.length, 20);
  assert.deepEqual(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', milestones: [365, 1, 100, 36500] }).milestones, [1, 100, 365, 36500]);
});

await check('note：<=500 字、类型校验；未知字段 / 非对象请求体 / 空更新拒绝', () => {
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', note: 1 }), 'invalid_note', 'note 数字');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', note: 'a'.repeat(501) }), 'invalid_note', 'note 501');
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', note: 'a\u0000b' }), 'invalid_note', 'note NUL');
  assert.equal(validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', note: 'a'.repeat(500) }).note.length, 500);
  expectValidation(() => validateCreateInput({ title: 'x', kind: 'anniversary', target_date: '2026-12-20', extra: 1 }), 'unknown_field', '未知字段');
  expectValidation(() => validateCreateInput(null), 'invalid_body', 'null');
  expectValidation(() => validateCreateInput([]), 'invalid_body', '数组');
  expectValidation(() => validateCreateInput('str'), 'invalid_body', '字符串');
  expectValidation(() => validateUpdateInput({}), 'empty_update', '空更新');
  expectValidation(() => validateUpdateInput({ foo: 1 }), 'unknown_field', 'update 未知字段');
  assert.deepEqual(validateUpdateInput({ title: ' 新标题 ', remind_days: [7, 1] }), { title: '新标题', remind_days: [1, 7] });
  assert.deepEqual(validateUpdateInput({ note: '  ' }), { note: '' });
  assert.deepEqual(validateUpdateInput({ milestones: [] }), { milestones: [] });
  // 旧字段读取容错
  assert.deepEqual(ann.parseRemindDaysStored('[7,3,1,1,2,"x"]'), [1, 3, 7]);
  assert.deepEqual(ann.parseRemindDaysStored('broken'), [1, 3, 7]);
  assert.deepEqual(ann.parseMilestonesStored('[365,100,100,0,-1]'), [100, 365]);
  assert.deepEqual(ann.parseMilestonesStored('not-json'), [100, 365, 1000]);
  assert.deepEqual(ann.parseMilestonesStored('[]'), []);
});

// ===========================================================================
section('5. 提醒计算（当天 + 提前 1/3/7 天命中 + 里程碑 + dedup_key）');
// ===========================================================================
await check('提前 1/3/7 天与当天命中；2/4/6 天不命中；remind_days 子集只取所选；当天即使 remind_days=[] 也提醒', () => {
  const today = '2026-12-20';
  const base = { kind: 'anniversary' as const, target_date: '2026-12-27', repeat_rule: 'none' as const, milestones: [] as number[] };
  const hit7 = buildReminders([rec({ ...base, id: 'e7' })], '2026-12-20');
  assert.equal(hit7.length, 1);
  assert.equal(hit7[0]?.dedup_key, 'e7:2026-12-27:7');
  assert.equal(hit7[0]?.days_before, 7);
  assert.equal(hit7[0]?.reminder_type, 'occasion');
  assert.equal(hit7[0]?.kind, 'anniversary');
  for (const [d, expected] of [['2026-12-21', 6], ['2026-12-22', 5], ['2026-12-23', 4], ['2026-12-24', 3], ['2026-12-25', 2], ['2026-12-26', 1], ['2026-12-27', 0], ['2026-12-28', -1]] as const) {
    const r = buildReminders([rec({ ...base, id: 'e7' })], d);
    if (expected === 3 || expected === 1 || expected === 0) {
      assert.equal(r.length, 1, `${d} 应命中`);
      assert.equal(r[0]?.dedup_key, `e7:2026-12-27:${expected}`, `${d} dedup_key`);
      assert.equal(r[0]?.days_before, expected);
    } else {
      assert.equal(r.length, 0, `${d} 不应命中`);
    }
  }
  // remind_days 只选了 [1]：7 天前不提醒
  assert.equal(buildReminders([rec({ ...base, id: 'e7', remind_days: [1] })], '2026-12-20').length, 0);
  assert.equal(buildReminders([rec({ ...base, id: 'e7', remind_days: [1] })], '2026-12-26').length, 1);
  // remind_days=[]：仅当天提醒
  assert.equal(buildReminders([rec({ ...base, id: 'e7', remind_days: [] })], '2026-12-20').length, 0);
  const sameDay = buildReminders([rec({ ...base, id: 'e7', remind_days: [] })], '2026-12-27');
  assert.equal(sameDay.length, 1);
  assert.equal(sameDay[0]?.dedup_key, 'e7:2026-12-27:0');
  assert.equal(sameDay[0]?.label, '今天');
});

await check('已过固定倒数日 / 已开始正数周年不再触发「到期」提醒；重复周年每年新 occurrence 新 dedup_key', () => {
  const overdue = buildReminders([rec({ kind: 'countdown', id: 'c1', target_date: '2026-12-15', repeat_rule: 'none', milestones: [] })], '2026-12-20');
  assert.equal(overdue.length, 0);
  const pastAnniv = buildReminders([rec({ id: 'a1', target_date: '2020-12-19', milestones: [] })], '2026-12-20');
  assert.equal(pastAnniv.length, 0);
  const yearly = buildReminders([rec({ id: 'a1', target_date: '2020-12-27', milestones: [] })], '2026-12-20');
  const yearlyOccasion = yearly.filter((r) => r.reminder_type === 'occasion');
  assert.equal(yearlyOccasion.length, 1);
  assert.equal(yearlyOccasion[0]?.dedup_key, 'a1:2026-12-27:7');
  // 重复周年本身也是「第 N 个周年」里程碑（next_milestone=第 6 个周年，与到期提醒独立 key）
  const yearlyMilestone = yearly.filter((r) => r.reminder_type === 'milestone');
  assert.equal(yearlyMilestone.length, 1);
  assert.equal(yearlyMilestone[0]?.dedup_key, 'a1:milestone:years:6:2026-12-27:7');
  assert.equal(yearlyMilestone[0]?.label, '提前 7 天 · 6 周年');
  const nextYear = buildReminders([rec({ id: 'a1', target_date: '2020-12-21', milestones: [] })], '2027-12-20');
  const nextYearOccasion = nextYear.filter((r) => r.reminder_type === 'occasion');
  assert.equal(nextYearOccasion.length, 1);
  assert.equal(nextYearOccasion[0]?.dedup_key, 'a1:2027-12-21:1');
  const nextYearMilestone = nextYear.filter((r) => r.reminder_type === 'milestone');
  assert.equal(nextYearMilestone.length, 1);
  assert.equal(nextYearMilestone[0]?.dedup_key, 'a1:milestone:years:7:2027-12-21:1');
  // 提前 3 天的去重 key 与提前 7 天不同
  const day7 = buildReminders([rec({ id: 'a1', target_date: '2020-12-27', milestones: [] })], '2026-12-20').find((r) => r.reminder_type === 'occasion')?.dedup_key;
  const day3 = buildReminders([rec({ id: 'a1', target_date: '2020-12-27', milestones: [] })], '2026-12-24').find((r) => r.reminder_type === 'occasion')?.dedup_key;
  assert.notEqual(day7, day3);
  assert.equal(day7, 'a1:2026-12-27:7');
  assert.equal(day3, 'a1:2026-12-27:3');
});

await check('里程碑提醒：当天/提前 1/3/7 天命中，带独立 dedup_key；remind_days 子集生效', () => {
  const base = { id: 'm1', kind: 'anniversary' as const, target_date: '2026-09-18', repeat_rule: 'none' as const, milestones: [100] };
  const at7 = buildReminders([rec(base)], '2026-12-20');
  assert.equal(at7.length, 1);
  assert.equal(at7[0]?.reminder_type, 'milestone');
  assert.equal(at7[0]?.dedup_key, 'm1:milestone:days:100:2026-12-27:7');
  assert.equal(at7[0]?.occurrence_date, '2026-12-27');
  assert.equal(at7[0]?.days_before, 7);
  assert.ok(at7[0]?.message.includes('100 天'));
  const at0 = buildReminders([rec(base)], '2026-12-27');
  assert.equal(at0.length, 1);
  assert.equal(at0[0]?.dedup_key, 'm1:milestone:days:100:2026-12-27:0');
  const at2 = buildReminders([rec(base)], '2026-12-25');
  assert.equal(at2.length, 0);
  const subset = buildReminders([rec({ ...base, remind_days: [3] })], '2026-12-20');
  assert.equal(subset.length, 0);
  assert.equal(buildReminders([rec({ ...base, remind_days: [3] })], '2026-12-24').length, 1);
});

await check('buildShareCard：纯文本卡片包含标题、大数字、下一次周年、里程碑与备注', () => {
  const r = buildShareCard(rec({ id: 'a1', title: '我们的婚礼', target_date: '2016-12-20', note: '永远在一起' }), '2026-12-20');
  assert.equal(r.generated_for, '2026-12-20');
  assert.equal(r.card.title, '我们的婚礼');
  assert.equal(r.card.kind_label, '纪念日');
  assert.equal(r.card.direction, 'today');
  assert.equal(r.card.headline, '已相伴');
  assert.equal(r.card.big_number, diffDays('2016-12-20', '2026-12-20'));
  assert.equal(r.card.big_number_label, '天');
  assert.equal(r.card.date_label, '自 2016-12-20');
  assert.ok(r.card.next_label?.includes('今天正是10 周年'), `next_label=${r.card.next_label}`);
  assert.ok(r.card.milestone_label?.includes('11 周年'), `milestone=${r.card.milestone_label}`);
  assert.equal(r.card.note, '永远在一起');
  assert.ok(r.text.includes('「我们的婚礼」'));
  assert.ok(r.text.includes('已相伴 3652 天'));
  assert.ok(r.text.includes('永远在一起'));
  assert.ok(r.text.includes('—— LifeOS 纪念日'));

  const c = buildShareCard(rec({ id: 'c1', title: '期末考试', kind: 'countdown', target_date: '2027-01-10', repeat_rule: 'none', milestones: [] }), '2026-12-20');
  assert.equal(c.card.headline, '还有');
  assert.equal(c.card.big_number, 21);
  assert.ok(c.text.includes('还有 21 天'));
  const cPast = buildShareCard(rec({ id: 'c2', title: '已过倒数', kind: 'countdown', target_date: '2026-12-15', repeat_rule: 'none', milestones: [] }), '2026-12-20');
  assert.equal(cPast.card.headline, '已过');
  assert.equal(cPast.card.big_number, 5);
  assert.ok(cPast.text.includes('已过 5 天'));
  const b = buildShareCard(rec({ id: 'b1', title: '生日', kind: 'birthday', target_date: '2000-12-20', milestones: [] }), '2026-12-20');
  assert.equal(b.card.kind_label, '生日');
  assert.equal(b.card.headline, '已走过');
  assert.ok(b.text.includes('今天正是26 周岁'));
});

// ===========================================================================
section('6. HTTP 全链路（临时库 + app.inject）：CRUD / 隔离 / 提醒去重 / 分享卡');
// ===========================================================================
const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');

let app: Awaited<ReturnType<typeof buildApp>> | null = null;
let db: any = null;
let ADMIN: Record<string, string> = {};
let SECOND: Record<string, string> = {};
let ADMIN_ID = '';
const SECOND_ID = 'm-anniv-second';
const SECOND_KEY = 'second-member-key-for-anniv-check-0123456789abcdef';

async function api(method: string, url: string, payload?: Json | string, headers: Record<string, string> = ADMIN): Promise<{ status: number; body: Json }> {
  if (!app) throw new Error('app not ready');
  const opts: Json = { method, url, headers };
  if (payload !== undefined) {
    if (typeof payload === 'string') {
      opts.payload = payload;
      opts.headers = { ...headers, 'content-type': 'application/json' };
    } else {
      opts.payload = payload;
    }
  }
  const res = await app.inject(opts as never);
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}

const created: Record<string, Json> = {};
async function createOk(key: string, payload: Json): Promise<Json> {
  const r = await api('POST', '/api/anniversaries', payload, ADMIN);
  if (r.status !== 201) throw new Error(`创建 ${key} 失败：${r.status} ${JSON.stringify(r.body)}`);
  created[key] = r.body.item;
  return r.body.item;
}

try {
  bootstrapAdmin();
  app = await buildApp();
  db = getDb();
  const adminRow = db.prepare(`SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1`).get() as Json;
  assert.ok(adminRow?.id, 'bootstrapAdmin 应创建管理员');
  ADMIN_ID = adminRow.id as string;
  ADMIN = { 'x-api-key': process.env['LIFEOS_ADMIN_KEY'] as string };
  SECOND = { 'x-api-key': SECOND_KEY };
  db.prepare(`INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, ?, ?)`).run(
    SECOND_ID, '第二位成员', sha256(SECOND_KEY), '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z',
  );

  await check('ensureAnniversaryTables 幂等；表/列/索引存在且 anniversaries 未进入同步表', () => {
    ann.ensureAnniversaryTables(db);
    ann.ensureAnniversaryTables(db);
    const cols = (db.prepare(`PRAGMA table_info(anniversaries)`).all() as Json[]).map((c) => c.name);
    for (const c of ['id', 'owner_id', 'title', 'kind', 'target_date', 'repeat_rule', 'calendar_type', 'remind_days', 'milestones', 'note', 'created_at', 'updated_at', 'deleted_at']) {
      assert.ok(cols.includes(c), `缺列 ${c}`);
    }
    const logCols = (db.prepare(`PRAGMA table_info(anniversary_reminder_log)`).all() as Json[]).map((c) => c.name);
    for (const c of ['owner_id', 'dedup_key', 'anniversary_id', 'reminder_type', 'occurrence_date', 'days_before', 'logged_at']) {
      assert.ok(logCols.includes(c), `提醒日志缺列 ${c}`);
    }
    const idx = db.prepare(`SELECT name FROM sqlite_master WHERE type='index' AND tbl_name IN ('anniversaries','anniversary_reminder_log')`).all() as Json[];
    assert.ok(idx.some((i) => i.name === 'idx_anniversaries_owner'));
    const trg = db.prepare(`SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='anniversaries'`).all() as Json[];
    assert.equal(trg.length, 0, 'anniversaries 不应进入 change_seq 触发器同步体系');
  });

  await check('未带 API Key：列表/创建/upcoming/reminders/ack 全部 401', async () => {
    for (const [m, u, p] of [['GET', '/api/anniversaries', undefined], ['POST', '/api/anniversaries', { title: 'x', kind: 'anniversary', target_date: '2026-12-20' }], ['GET', '/api/anniversaries/upcoming?today=2026-12-20', undefined], ['GET', '/api/anniversaries/reminders?today=2026-12-20', undefined], ['POST', '/api/anniversaries/reminders/ack', { dedup_key: 'x' }]] as Array<[string, string, Json | undefined]>) {
      const r = await api(m, u, p, {});
      assert.equal(r.status, 401, `${m} ${u}`);
    }
  });

  await check('创建（201）：默认值落库；显式值规范化；remind_days/milestones 以 JSON 存储；owner_id=本人', async () => {
    const a1 = await api('POST', '/api/anniversaries', {
      title: ' 结婚纪念日 ', kind: 'anniversary', target_date: '2016-12-20',
      repeat_rule: 'yearly', remind_days: [7, 1, 3], milestones: [100, 365, 1000], note: ' 十年 ', owner_id: ADMIN_ID,
    });
    assert.equal(a1.status, 201);
    const item = a1.body.item;
    created['A1'] = item;
    assert.ok(typeof item.id === 'string' && item.id.length >= 8);
    assert.equal(item.owner_id, ADMIN_ID);
    assert.equal(item.title, '结婚纪念日');
    assert.equal(item.kind, 'anniversary');
    assert.equal(item.target_date, '2016-12-20');
    assert.equal(item.repeat_rule, 'yearly');
    assert.equal(item.calendar_type, 'solar');
    assert.deepEqual(item.remind_days, [1, 3, 7]);
    assert.deepEqual(item.milestones, [100, 365, 1000]);
    assert.equal(item.note, '十年');
    assert.ok(item.created_at && item.updated_at);
    const row = db.prepare(`SELECT * FROM anniversaries WHERE id = ?`).get(item.id) as Json;
    assert.equal(row.owner_id, ADMIN_ID);
    assert.equal(row.remind_days, '[1,3,7]');
    assert.equal(row.milestones, '[100,365,1000]');
    assert.equal(row.calendar_type, 'solar');
    assert.equal(row.deleted_at, null);

    const a2 = await api('POST', '/api/anniversaries', { title: '项目上线倒数', kind: 'countdown', target_date: '2026-12-15' });
    assert.equal(a2.status, 201);
    created['A2'] = a2.body.item;
    assert.equal(a2.body.item.repeat_rule, 'none');
    assert.equal(a2.body.item.kind, 'countdown');
    assert.deepEqual(a2.body.item.remind_days, [1, 3, 7]);
    assert.deepEqual(a2.body.item.milestones, [100, 365, 1000]);
    assert.equal(a2.body.item.note, '');
  });

  await check('创建非法输入：400 + 明确 error code（缺标题/非法日期/非法枚举/农历/提醒值/里程碑/未知字段/超长标题/非对象）', async () => {
    const cases: Array<[Json, string]> = [
      [{ kind: 'anniversary', target_date: '2026-12-20' }, 'invalid_title'],
      [{ title: '   ', kind: 'anniversary', target_date: '2026-12-20' }, 'invalid_title'],
      [{ title: 'x'.repeat(51), kind: 'anniversary', target_date: '2026-12-20' }, 'invalid_title'],
      [{ title: 'x', target_date: '2026-12-20' }, 'invalid_kind'],
      [{ title: 'x', kind: 'holiday', target_date: '2026-12-20' }, 'invalid_kind'],
      [{ title: 'x', kind: 'anniversary', target_date: '2025-02-29' }, 'invalid_target_date'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-04-31' }, 'invalid_target_date'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-13-01' }, 'invalid_target_date'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-1-1' }, 'invalid_target_date'],
      [{ title: 'x', kind: 'anniversary', target_date: '1899-12-31' }, 'invalid_target_date'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', repeat_rule: 'daily' }, 'invalid_repeat_rule'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', calendar_type: 'gregorian' }, 'invalid_calendar_type'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: [2] }, 'invalid_remind_days'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: ['1'] }, 'invalid_remind_days'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: 7 }, 'invalid_remind_days'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', remind_days: [1, 1] }, 'invalid_remind_days'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', milestones: [0] }, 'invalid_milestones'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', milestones: ['100'] }, 'invalid_milestones'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', note: 'a'.repeat(501) }, 'invalid_note'],
      [{ title: 'x', kind: 'anniversary', target_date: '2026-12-20', foo: 1 }, 'unknown_field'],
    ];
    const before = (db.prepare(`SELECT COUNT(*) AS n FROM anniversaries`).get() as Json).n;
    for (const [payload, code] of cases) {
      const r = await api('POST', '/api/anniversaries', payload);
      assert.equal(r.status, 400, `${JSON.stringify(payload).slice(0, 90)} → ${r.status} ${JSON.stringify(r.body)}`);
      assert.equal(r.body.error, code, `${JSON.stringify(payload).slice(0, 90)} error code（实际 ${r.body.error}: ${r.body.message}）`);
      assert.ok(typeof r.body.message === 'string' && r.body.message.length > 0, '应带中文说明');
    }
    const badLunar = await api('POST', '/api/anniversaries', { title: '非法农历生日', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 2, lunar_day: 30 });
    assert.equal(badLunar.status, 400);
    assert.equal(badLunar.body.error, 'invalid_lunar_date');
    assert.ok(badLunar.body.message.includes('二月'), `应带可读说明：${badLunar.body.message}`);
    const badLeap = await api('POST', '/api/anniversaries', { title: '非法闰月', kind: 'birthday', calendar_type: 'lunar', lunar_year: 2026, lunar_month: 6, lunar_day: 1, lunar_leap: true });
    assert.equal(badLeap.status, 400);
    assert.equal(badLeap.body.error, 'invalid_lunar_date');
    const badMonthly = await api('POST', '/api/anniversaries', { title: '农历按月', kind: 'birthday', calendar_type: 'lunar', target_date: '2026-09-25', repeat_rule: 'monthly' });
    assert.equal(badMonthly.status, 400);
    assert.equal(badMonthly.body.error, 'invalid_repeat_rule');
    const notObj = await api('POST', '/api/anniversaries', '[1,2,3]');
    assert.equal(notObj.status, 400);
    assert.equal(notObj.body.error, 'invalid_body');
    const after = (db.prepare(`SELECT COUNT(*) AS n FROM anniversaries`).get() as Json).n;
    assert.equal(after, before, '非法输入不应落库');
  });

  // 播种其余测试数据
  await check('播种：倒数日未来/遥远、提醒 7/3/1/2 天、当天生日、闰日生日、里程碑今天/7 天后', async () => {
    await createOk('A3', { title: '期末考试', kind: 'countdown', target_date: '2027-01-10', milestones: [] });
    await createOk('A4', { title: '遥远的旅行', kind: 'countdown', target_date: '2027-06-01', milestones: [] });
    await createOk('R7', { title: '七天后纪念', kind: 'anniversary', target_date: '2026-12-27', repeat_rule: 'none', milestones: [] });
    await createOk('R3', { title: '三天后纪念', kind: 'anniversary', target_date: '2026-12-23', repeat_rule: 'none', milestones: [] });
    await createOk('R1', { title: '一天后倒数', kind: 'countdown', target_date: '2026-12-21', milestones: [] });
    await createOk('R2', { title: '两天后倒数', kind: 'countdown', target_date: '2026-12-22', milestones: [] });
    const r0 = await createOk('R0', { title: '妈妈生日', kind: 'birthday', target_date: '2000-12-20', repeat_rule: 'yearly', milestones: [] });
    assert.equal(r0.repeat_rule, 'yearly');
    await createOk('M1', { title: '记账一百天', kind: 'anniversary', target_date: '2026-09-11', repeat_rule: 'none', milestones: [100] });
    await createOk('M7', { title: '阅读一百天', kind: 'anniversary', target_date: '2026-09-18', repeat_rule: 'none', milestones: [100] });
    const b1 = await createOk('B1', { title: '闰日生日', kind: 'birthday', target_date: '2020-02-29', repeat_rule: 'yearly', remind_days: [1], milestones: [100, 365, 1000] });
    assert.deepEqual(b1.remind_days, [1]);
  });

  await check('列表/单个：仅返回本人；owner_id 查询参数越权 403；kind 过滤与非法 kind 400', async () => {
    const list = await api('GET', '/api/anniversaries');
    assert.equal(list.status, 200);
    assert.equal(list.body.owner_id, ADMIN_ID);
    assert.equal(list.body.count, Object.keys(created).length);
    assert.ok(list.body.items.every((i: Json) => i.owner_id === ADMIN_ID));
    const ids = new Set(list.body.items.map((i: Json) => i.id));
    for (const k of Object.keys(created)) assert.ok(ids.has(created[k]?.id), `列表缺少 ${k}`);

    const one = await api('GET', `/api/anniversaries/${created['A1']?.id}`);
    assert.equal(one.status, 200);
    assert.equal(one.body.item.title, '结婚纪念日');
    assert.deepEqual(one.body.item.remind_days, [1, 3, 7]);

    const asSecondOwner = await api('GET', `/api/anniversaries?owner_id=${SECOND_ID}`);
    assert.equal(asSecondOwner.status, 403);
    assert.equal(asSecondOwner.body.error, 'forbidden');
    const selfOwner = await api('GET', `/api/anniversaries?owner_id=${ADMIN_ID}`);
    assert.equal(selfOwner.status, 200);
    const emptyOwner = await api('GET', '/api/anniversaries?owner_id=');
    assert.equal(emptyOwner.status, 400);
    const upcomingAsSecond = await api('GET', `/api/anniversaries/upcoming?owner_id=${SECOND_ID}&today=2026-12-20`);
    assert.equal(upcomingAsSecond.status, 403);
    const remindersAsSecond = await api('GET', `/api/anniversaries/reminders?owner_id=${SECOND_ID}&today=2026-12-20`);
    assert.equal(remindersAsSecond.status, 403);

    const kinds = await api('GET', '/api/anniversaries?kind=countdown');
    assert.equal(kinds.status, 200);
    assert.ok(kinds.body.items.length > 0);
    assert.ok(kinds.body.items.every((i: Json) => i.kind === 'countdown'));
    const badKind = await api('GET', '/api/anniversaries?kind=holiday');
    assert.equal(badKind.status, 400);
    assert.equal(badKind.body.error, 'invalid_kind');

    const badOwnerCreate = await api('POST', '/api/anniversaries', { title: '越权', kind: 'anniversary', target_date: '2026-12-20', owner_id: SECOND_ID });
    assert.equal(badOwnerCreate.status, 403);
    const notExists = await api('GET', '/api/anniversaries/no-such-id');
    assert.equal(notExists.status, 404);
    assert.equal(notExists.body.error, 'not_found');
  });

  await check('upcoming（today=2026-12-20，days=30）：today→future 排序、周年正数、已过倒数、窗口过滤、里程碑、闰日生日', async () => {
    const r = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20');
    assert.equal(r.status, 200);
    assert.equal(r.body.today, '2026-12-20');
    assert.equal(r.body.days, 30);
    assert.equal(r.body.owner_id, ADMIN_ID);
    const items: Json[] = r.body.items;
    const byId = new Map(items.map((i) => [i.id, i]));
    const get = (k: string): Json => {
      const it = byId.get(created[k]?.id);
      assert.ok(it, `upcoming 缺少 ${k}`);
      return it;
    };
    // 窗口：A4（163 天后倒数）在 30 天窗口外；A2（已过 5 天的固定倒数）不滚动、也不在窗口内 → 均排除
    assert.equal(byId.has(created['A4']?.id), false);
    assert.equal(byId.has(created['A2']?.id), false);
    assert.equal(r.body.count, items.length);
    assert.equal(items.length, Object.keys(created).length - 2);

    // A1：周年正数 + 距下次周年倒数
    const a1 = get('A1');
    assert.equal(a1.owner_id, ADMIN_ID);
    // 2026-12-20 恰好是 2016-12-20 的第十个周年：today、days_remaining=0、计数不跳年，下一次 occurrence 才是 2027-12-20
    assert.equal(a1.direction, 'today');
    assert.equal(a1.next_occurrence, '2026-12-20');
    assert.equal(a1.days_remaining, 0);
    assert.equal(a1.elapsed_days, diffDays('2016-12-20', '2026-12-20'));
    assert.equal(a1.elapsed_days, 3652);
    assert.equal(a1.years_count, 10);
    assert.equal(a1.next_anniversary_number, 11);
    assert.equal(a1.is_today, true);
    assert.deepEqual(a1.remind_days, [1, 3, 7]);
    assert.deepEqual(a1.milestones, [100, 365, 1000]);
    assert.deepEqual(a1.next_milestone, { type: 'years', value: 11, date: '2027-12-20', days_remaining: 365, label: '11 周年' });

    // R0：生日当天
    const r0 = get('R0');
    assert.equal(r0.direction, 'today');
    assert.equal(r0.next_occurrence, '2026-12-20');
    assert.equal(r0.days_remaining, 0);
    assert.equal(r0.is_today, true);
    assert.equal(r0.years_count, 26);
    assert.equal(r0.elapsed_days, diffDays('2000-12-20', '2026-12-20'));
    assert.equal(r0.next_anniversary_number, 27);
    // 重复周年/生日：下一个整年（27 周岁）总是里程碑候选；milestones=[] 只关掉整数天里程碑
    assert.deepEqual(r0.next_milestone, { type: 'years', value: 27, date: '2027-12-20', days_remaining: 365, label: '27 周岁' });

    // A3：未来倒数
    const a3 = get('A3');
    assert.equal(a3.direction, 'future');
    assert.equal(a3.days_remaining, 21);
    assert.equal(a3.next_occurrence, '2027-01-10');
    assert.equal(a3.elapsed_days, 0);
    assert.equal(a3.years_count, 0);
    assert.equal(a3.days_passed, 0);

    // R7 / R3 / R1 / R2 剩余天数
    assert.equal(get('R7').days_remaining, 7);
    assert.equal(get('R7').direction, 'future');
    assert.equal(get('R3').days_remaining, 3);
    assert.equal(get('R1').days_remaining, 1);
    assert.equal(get('R2').days_remaining, 2);

    // M1：一次性周年已 100 天，里程碑 100 天当天，无下一次 occurrence
    const m1 = get('M1');
    assert.equal(m1.direction, 'past');
    assert.equal(m1.next_occurrence, null);
    assert.equal(m1.days_remaining, null);
    assert.equal(m1.elapsed_days, 100);
    assert.deepEqual(m1.next_milestone, { type: 'days', value: 100, date: '2026-12-20', days_remaining: 0, label: '100 天' });

    // 排序：today 在前，然后 future 按 days_remaining 升序，再 past
    const rank = (d: string): number => (d === 'today' ? 0 : d === 'future' ? 1 : 2);
    const firstFutureIndex = items.findIndex((i) => i.direction === 'future');
    const firstPastIndex = items.findIndex((i) => i.direction === 'past');
    assert.ok(firstFutureIndex > 0, '应有 today 项排在前面');
    assert.ok(firstPastIndex > firstFutureIndex, 'past 项应排在 future 之后');
    for (let i = 1; i < items.length; i++) {
      const prev = items[i - 1] as Json;
      const cur = items[i] as Json;
      assert.ok(rank(prev.direction) <= rank(cur.direction), `排序方向错位 @${i}: ${prev.direction} → ${cur.direction}`);
      if (cur.direction === 'future' && prev.direction === 'future') {
        assert.ok((prev.days_remaining as number) <= (cur.days_remaining as number), `future 未按剩余天数升序 @${i}`);
      }
    }
    const futureItems = items.filter((i) => i.direction === 'future');
    assert.deepEqual(futureItems.map((i) => i.days_remaining), [...futureItems.map((i) => i.days_remaining)].sort((a, b) => a - b));
    assert.ok(items.every((i) => i.direction !== 'future' || i.days_remaining <= 30));

    // days=200 时 A4 出现；days=21 时 A3 在、R7 不在（窗口按天收紧）
    const wide = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20&days=200');
    const wideIds = new Set(wide.body.items.map((i: Json) => i.id));
    assert.ok(wideIds.has(created['A4']?.id));
    assert.equal(wide.body.days, 200);
    assert.equal((wide.body.items as Json[]).find((i) => i.id === created['A4']?.id)?.days_remaining, 163);
    // days=6：窗口收紧到 6 天，3 天后的 R3 仍在、7 天后的 R7 与 21 天后的 A3 被排除
    const tight = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20&days=6');
    const tightIds = new Set(tight.body.items.map((i: Json) => i.id));
    assert.equal(tight.body.days, 6);
    assert.ok(tightIds.has(created['R3']?.id));
    assert.equal(tightIds.has(created['A3']?.id), false);
    assert.equal(tightIds.has(created['R7']?.id), false);
    for (const bad of ['days=0', 'days=abc', 'days=-1', 'days=36501', 'days=1.5', 'today=2026-02-30', 'today=2026-13-01', 'today=2026-1-1']) {
      const badRes = await api('GET', `/api/anniversaries/upcoming?${bad}`);
      assert.equal(badRes.status, 400, bad);
      assert.equal(badRes.body.error, 'invalid_query', bad);
    }
    const maxDays = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20&days=36500');
    assert.equal(maxDays.status, 200);
  });

  await check('upcoming 闰日生日（B1）：2024-02-28 倒数 1 天 / 2024-02-29 当天 4 岁 / 2025-02-28 当天 5 岁 / 2025-03-01 倒数 2026-02-28', async () => {
    const at = async (today: string): Promise<Json> => {
      const r = await api('GET', `/api/anniversaries/upcoming?today=${today}&days=36500`);
      assert.equal(r.status, 200);
      const it = (r.body.items as Json[]).find((i) => i.id === created['B1']?.id);
      assert.ok(it, `${today} 缺少 B1`);
      return it;
    };
    const d1 = await at('2024-02-28');
    assert.equal(d1.direction, 'past');
    assert.equal(d1.years_count, 3);
    assert.equal(d1.next_occurrence, '2024-02-29');
    assert.equal(d1.days_remaining, 1);
    assert.deepEqual(d1.next_milestone, { type: 'years', value: 4, date: '2024-02-29', days_remaining: 1, label: '4 周岁' });
    const d2 = await at('2024-02-29');
    assert.equal(d2.direction, 'today');
    assert.equal(d2.years_count, 4);
    assert.equal(d2.days_remaining, 0);
    assert.equal(d2.next_occurrence, '2024-02-29');
    assert.equal(d2.is_today, true);
    const d3 = await at('2025-02-27');
    assert.equal(d3.years_count, 4);
    assert.equal(d3.next_occurrence, '2025-02-28');
    assert.equal(d3.days_remaining, 1);
    const d4 = await at('2025-02-28');
    assert.equal(d4.direction, 'today');
    assert.equal(d4.years_count, 5);
    assert.equal(d4.next_occurrence, '2025-02-28');
    assert.equal(d4.days_remaining, 0);
    const d5 = await at('2025-03-01');
    assert.equal(d5.direction, 'past');
    assert.equal(d5.years_count, 5);
    assert.equal(d5.next_occurrence, '2026-02-28');
    assert.equal(d5.days_remaining, diffDays('2025-03-01', '2026-02-28'));
  });

  await check('reminders（today=2026-12-20）：当天+提前 1/3/7 天命中，2 天不命中；dedup_key=id:occurrence:days_before；里程碑单独 key', async () => {
    const r = await api('GET', '/api/anniversaries/reminders?today=2026-12-20');
    assert.equal(r.status, 200);
    assert.equal(r.body.today, '2026-12-20');
    assert.equal(r.body.owner_id, ADMIN_ID);
    assert.equal(r.body.count, 7);
    assert.equal(r.body.due_count, 7);
    assert.equal(r.body.acknowledged_count, 0);
    const items: Json[] = r.body.items;
    assert.ok(!items.some((i) => i.anniversary_id === created['A4']?.id), '163 天后的倒数不应提醒');
    assert.ok(!items.some((i) => i.anniversary_id === created['R2']?.id), '提前 2 天不在 1/3/7 中，不应提醒');
    const keySet = new Set(items.map((i) => i.dedup_key));
    const expectKeys = [
      `${created['A1']?.id}:2026-12-20:0`,
      `${created['R0']?.id}:2026-12-20:0`,
      `${created['R1']?.id}:2026-12-21:1`,
      `${created['R3']?.id}:2026-12-23:3`,
      `${created['R7']?.id}:2026-12-27:7`,
      `${created['M1']?.id}:milestone:days:100:2026-12-20:0`,
      `${created['M7']?.id}:milestone:days:100:2026-12-27:7`,
    ];
    for (const k of expectKeys) assert.ok(keySet.has(k), `提醒缺少 ${k}`);
    assert.equal(keySet.size, 7);
    for (const it of items) {
      assert.equal(it.acknowledged, false);
      assert.equal(typeof it.message, 'string');
      assert.equal(it.owner_id, undefined, '提醒项不暴露 owner 之外的多余字段');
      if (it.reminder_type === 'occasion') {
        assert.equal(it.dedup_key, `${it.anniversary_id}:${it.occurrence_date}:${it.days_before}`);
        assert.ok([0, 1, 3, 7].includes(it.days_before));
      } else {
        assert.equal(it.reminder_type, 'milestone');
        assert.ok(it.dedup_key.startsWith(`${it.anniversary_id}:milestone:`));
        assert.ok([0, 1, 3, 7].includes(it.days_before));
      }
    }
    const a1Rem = items.find((i) => i.dedup_key === expectKeys[0]);
    assert.equal(a1Rem?.days_before, 0);
    assert.equal(a1Rem?.label, '今天');
    const m7Rem = items.find((i) => i.dedup_key === expectKeys[6]);
    assert.equal(m7Rem?.reminder_type, 'milestone');
    assert.equal(m7Rem?.label, '提前 7 天 · 100 天');
    assert.ok(m7Rem?.message.includes('阅读一百天'));
    // days_before 升序（0 → 7）
    for (let i = 1; i < items.length; i++) assert.ok((items[i - 1]?.days_before as number) <= (items[i]?.days_before as number));

    // 非法参数
    const badToday = await api('GET', '/api/anniversaries/reminders?today=2026-02-29');
    assert.equal(badToday.status, 400);
    const badFlag = await api('GET', '/api/anniversaries/reminders?today=2026-12-20&include_acknowledged=maybe');
    assert.equal(badFlag.status, 400);
    const withAck = await api('GET', '/api/anniversaries/reminders?today=2026-12-20&include_acknowledged=1');
    assert.equal(withAck.status, 200);
    assert.ok((withAck.body.items as Json[]).every((i) => i.acknowledged === false));
  });

  await check('提醒 ack：幂等写入日志、默认列表剔除已确认、include_acknowledged=1 带标记；非法 key 400 且整批不落库', async () => {
    const r7Key = `${created['R7']?.id}:2026-12-27:7`;
    const m7Key = `${created['M7']?.id}:milestone:days:100:2026-12-27:7`;
    const ack = await api('POST', '/api/anniversaries/reminders/ack', { today: '2026-12-20', dedup_keys: [r7Key, m7Key] });
    assert.equal(ack.status, 200, JSON.stringify(ack.body));
    assert.equal(ack.body.ok, true);
    assert.equal(ack.body.acknowledged, 2);
    assert.equal(ack.body.newly_logged, 2);
    assert.deepEqual(ack.body.dedup_keys, [r7Key, m7Key]);
    // 日志行字段
    const logRows = db.prepare(`SELECT * FROM anniversary_reminder_log WHERE owner_id = ? ORDER BY dedup_key ASC`).all(ADMIN_ID) as Json[];
    assert.equal(logRows.length, 2);
    const r7Log = logRows.find((l) => l.dedup_key === r7Key);
    assert.ok(r7Log);
    assert.equal(r7Log.anniversary_id, created['R7']?.id);
    assert.equal(r7Log.reminder_type, 'occasion');
    assert.equal(r7Log.occurrence_date, '2026-12-27');
    assert.equal(r7Log.days_before, 7);
    assert.ok(r7Log.logged_at);
    const m7Log = logRows.find((l) => l.dedup_key === m7Key);
    assert.equal(m7Log?.reminder_type, 'milestone');
    assert.equal(m7Log?.occurrence_date, '2026-12-27');
    // 重复 ack：幂等，newly_logged=0
    const again = await api('POST', '/api/anniversaries/reminders/ack', { today: '2026-12-20', dedup_key: r7Key });
    assert.equal(again.status, 200);
    assert.equal(again.body.acknowledged, 1);
    assert.equal(again.body.newly_logged, 0);
    assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM anniversary_reminder_log WHERE owner_id = ?`).get(ADMIN_ID) as Json).n, 2);

    // 默认列表剔除已确认（7 → 5）
    const after = await api('GET', '/api/anniversaries/reminders?today=2026-12-20');
    assert.equal(after.body.count, 5);
    assert.equal(after.body.due_count, 7);
    assert.equal(after.body.acknowledged_count, 2);
    const afterKeys = new Set((after.body.items as Json[]).map((i) => i.dedup_key));
    assert.equal(afterKeys.has(r7Key), false);
    assert.equal(afterKeys.has(m7Key), false);
    assert.ok(afterKeys.has(`${created['R1']?.id}:2026-12-21:1`));

    // include_acknowledged=1 返回 7 条并标注
    const all = await api('GET', '/api/anniversaries/reminders?today=2026-12-20&include_acknowledged=1');
    assert.equal(all.body.count, 7);
    const acked = (all.body.items as Json[]).filter((i) => i.acknowledged).map((i) => i.dedup_key).sort();
    assert.deepEqual(acked, [r7Key, m7Key].sort());
    const notAcked = (all.body.items as Json[]).filter((i) => !i.acknowledged);
    assert.equal(notAcked.length, 5);

    // 非法 key：400，且同一批里合法的 key 也不落库
    const r1Key = `${created['R1']?.id}:2026-12-21:1`;
    const bad = await api('POST', '/api/anniversaries/reminders/ack', { today: '2026-12-20', dedup_keys: [r1Key, 'bogus-key'] });
    assert.equal(bad.status, 400);
    assert.equal(bad.body.error, 'invalid_dedup_key');
    assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM anniversary_reminder_log WHERE owner_id = ?`).get(ADMIN_ID) as Json).n, 2, '整批校验失败不应部分写入');
    const still = await api('GET', '/api/anniversaries/reminders?today=2026-12-20');
    assert.ok((still.body.items as Json[]).some((i) => i.dedup_key === r1Key), 'R1 未被误确认');
    // 非法请求体
    for (const [payload, code] of [
      [{ today: '2026-12-20' }, 'invalid_dedup_key'],
      [{ today: '2026-12-20', dedup_key: '' }, 'invalid_dedup_key'],
      [{ today: '2026-12-20', dedup_key: 1 }, 'invalid_dedup_key'],
      [{ today: '2026-12-20', dedup_keys: [] }, 'invalid_dedup_keys'],
      [{ today: '2026-12-20', dedup_keys: 'x' }, 'invalid_dedup_keys'],
      [{ today: '2026-12-20', dedup_key: r1Key, extra: 1 }, 'unknown_field'],
      [{ today: '2026-02-29', dedup_key: r1Key }, 'invalid_query'],
    ] as Array<[Json, string]>) {
      const res = await api('POST', '/api/anniversaries/reminders/ack', payload);
      assert.equal(res.status, 400, JSON.stringify(payload));
      assert.equal(res.body.error, code, JSON.stringify(payload));
    }
  });

  await check('提醒去重跨天：已 ack 7 天前 key 不影响 3 天前 key（新 dedup_key 会再提醒）；当天 key 与提前 key 不同', async () => {
    // 2026-12-24：R7 剩 3 天 → 新 key；M7 里程碑剩 3 天 → 新 key
    const at24 = await api('GET', '/api/anniversaries/reminders?today=2026-12-24');
    assert.equal(at24.status, 200);
    const list = at24.body.items as Json[];
    const keys = list.map((i) => i.dedup_key).sort();
    assert.deepEqual(keys, [
      `${created['M7']?.id}:milestone:days:100:2026-12-27:3`,
      `${created['R7']?.id}:2026-12-27:3`,
    ].sort());
    assert.ok(list.every((i) => i.days_before === 3));
    // 2026-12-27：R7 当天 → key 0；M7 里程碑当天 → key 0；R0 已过不提醒
    const at27 = await api('GET', '/api/anniversaries/reminders?today=2026-12-27');
    const keys27 = new Set((at27.body.items as Json[]).map((i) => i.dedup_key));
    assert.ok(keys27.has(`${created['R7']?.id}:2026-12-27:0`));
    assert.ok(keys27.has(`${created['M7']?.id}:milestone:days:100:2026-12-27:0`));
    assert.equal(keys27.has(`${created['R7']?.id}:2026-12-27:7`), false);
    // 2026-12-21：R1 当天 key=0（R1 在 12-20 的提前 1 天 key 未被 ack）
    const at21 = await api('GET', '/api/anniversaries/reminders?today=2026-12-21');
    const keys21 = new Set((at21.body.items as Json[]).map((i) => i.dedup_key));
    assert.ok(keys21.has(`${created['R1']?.id}:2026-12-21:0`));
    assert.equal(keys21.has(`${created['R1']?.id}:2026-12-21:1`), false);
    // 2025-12-20（去年）：A1 的 occurrence 是 2025-12-20，不会与 2026 的 ack 冲突
    const lastYear = await api('GET', '/api/anniversaries/reminders?today=2025-12-20');
    const a1Key2025 = (lastYear.body.items as Json[]).find((i) => i.anniversary_id === created['A1']?.id)?.dedup_key;
    assert.equal(a1Key2025, `${created['A1']?.id}:2025-12-20:0`);
  });

  await check('owner 隔离：第二成员看不到/改不了管理员数据；提醒/ack/分享卡/upcoming 均隔离', async () => {
    const secondCreate = await api('POST', '/api/anniversaries', { title: '他的生日', kind: 'birthday', target_date: '1990-12-23', repeat_rule: 'yearly', milestones: [] }, SECOND);
    assert.equal(secondCreate.status, 201);
    const s1 = secondCreate.body.item;
    created['S1'] = s1;
    assert.equal(s1.owner_id, SECOND_ID);
    await createOk('ADMIN_EXTRA', { title: '管理员待删项', kind: 'countdown', target_date: '2026-12-20', milestones: [] });

    const secondList = await api('GET', '/api/anniversaries', undefined, SECOND);
    assert.equal(secondList.status, 200);
    assert.equal(secondList.body.owner_id, SECOND_ID);
    assert.equal(secondList.body.count, 1);
    assert.equal(secondList.body.items[0].id, s1.id);
    assert.ok(!secondList.body.items.some((i: Json) => i.id === created['A1']?.id));

    const adminList = await api('GET', '/api/anniversaries');
    assert.ok(!(adminList.body.items as Json[]).some((i) => i.id === s1.id), '管理员列表不应出现第二成员的数据');

    // 单条越权：读/改/删/分享卡 → 403；数据不变
    for (const [m, u, p] of [
      ['GET', `/api/anniversaries/${created['A1']?.id}`, undefined],
      ['PUT', `/api/anniversaries/${created['A1']?.id}`, { title: '被篡改' }],
      ['PATCH', `/api/anniversaries/${created['A1']?.id}`, { title: '被篡改' }],
      ['DELETE', `/api/anniversaries/${created['A1']?.id}`, undefined],
      ['POST', `/api/anniversaries/${created['A1']?.id}/share-card`, { today: '2026-12-20' }],
    ] as Array<[string, string, Json | undefined]>) {
      const r = await api(m, u, p, SECOND);
      assert.equal(r.status, 403, `${m} ${u} → ${r.status}`);
      assert.equal(r.body.error, 'forbidden');
    }
    const untouched = await api('GET', `/api/anniversaries/${created['A1']?.id}`);
    assert.equal(untouched.body.item.title, '结婚纪念日');
    assert.equal(untouched.body.item.deleted_at, undefined);

    // 管理员访问第二成员单条 → 403
    for (const [m, u, p] of [
      ['GET', `/api/anniversaries/${s1.id}`, undefined],
      ['PUT', `/api/anniversaries/${s1.id}`, { title: '被篡改' }],
      ['DELETE', `/api/anniversaries/${s1.id}`, undefined],
      ['POST', `/api/anniversaries/${s1.id}/share-card`, { today: '2026-12-20' }],
      ['GET', `/api/anniversaries/upcoming?owner_id=${SECOND_ID}&today=2026-12-20`, undefined],
      ['GET', `/api/anniversaries/reminders?owner_id=${SECOND_ID}&today=2026-12-20`, undefined],
      ['POST', '/api/anniversaries', { title: '越权建', kind: 'anniversary', target_date: '2026-12-20', owner_id: SECOND_ID }],
    ] as Array<[string, string, Json | undefined]>) {
      const r = await api(m, u, p);
      assert.equal(r.status, 403, `${m} ${u} → ${r.status}`);
    }

    // 第二成员 upcoming：只含自己的 S1；不含管理员任何条目
    const secondUpcoming = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20&days=30', undefined, SECOND);
    assert.equal(secondUpcoming.status, 200);
    assert.deepEqual((secondUpcoming.body.items as Json[]).map((i) => i.id), [s1.id]);
    const s1c = secondUpcoming.body.items[0];
    assert.equal(s1c.direction, 'past');
    assert.equal(s1c.years_count, 35);
    assert.equal(s1c.next_occurrence, '2026-12-23');
    assert.equal(s1c.days_remaining, 3);

    // 第二成员 reminders：只有 S1 自己的提前 3 天提醒（生日当天到期 + 第 36 个生日里程碑，两个独立 key），不混入管理员项
    const secondRem = await api('GET', '/api/anniversaries/reminders?today=2026-12-20', undefined, SECOND);
    assert.equal(secondRem.status, 200);
    assert.equal(secondRem.body.count, 2);
    assert.deepEqual((secondRem.body.items as Json[]).map((i) => i.dedup_key).sort(), [`${s1.id}:2026-12-23:3`, `${s1.id}:milestone:years:36:2026-12-23:3`].sort());
    assert.ok((secondRem.body.items as Json[]).every((i) => i.title === '他的生日' && i.anniversary_id === s1.id));
    assert.deepEqual((secondRem.body.items as Json[]).map((i) => i.reminder_type).sort(), ['milestone', 'occasion']);

    // 第二成员 ack 管理员的 key → 400 invalid_dedup_key（不是他的应提醒项）；带 owner_id=管理员 → 403
    const stealKey = `${created['R1']?.id}:2026-12-21:1`;
    const steal = await api('POST', '/api/anniversaries/reminders/ack', { today: '2026-12-20', dedup_key: stealKey }, SECOND);
    assert.equal(steal.status, 400);
    assert.equal(steal.body.error, 'invalid_dedup_key');
    const stealOwner = await api('POST', '/api/anniversaries/reminders/ack', { today: '2026-12-20', dedup_key: `${s1.id}:2026-12-23:3`, owner_id: ADMIN_ID }, SECOND);
    assert.equal(stealOwner.status, 403);
    assert.equal(stealOwner.body.error, 'forbidden');
    // 用自己的 key ack 成功且只写自己的日志
    const ownAck = await api('POST', '/api/anniversaries/reminders/ack', { today: '2026-12-20', dedup_key: `${s1.id}:2026-12-23:3`, owner_id: SECOND_ID }, SECOND);
    assert.equal(ownAck.status, 200);
    assert.equal(ownAck.body.newly_logged, 1);
    assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM anniversary_reminder_log WHERE owner_id = ?`).get(SECOND_ID) as Json).n, 1);
    // 第二成员 ack 掉「到期」提醒后列表只剩里程碑提醒；管理员列表不受影响
    const secondRemAfter = await api('GET', '/api/anniversaries/reminders?today=2026-12-20', undefined, SECOND);
    assert.equal(secondRemAfter.body.count, 1);
    assert.equal(secondRemAfter.body.items[0].dedup_key, `${s1.id}:milestone:years:36:2026-12-23:3`);
    const adminRemAfter = await api('GET', '/api/anniversaries/reminders?today=2026-12-20&include_acknowledged=1');
    assert.equal(adminRemAfter.body.count, 8, '管理员列表仍为 7 + ADMIN_EXTRA 当天 1 条');
    // 管理员 own key ack 不变
    assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM anniversary_reminder_log WHERE owner_id = ?`).get(ADMIN_ID) as Json).n, 2);
  });

  await check('更新（PUT/PATCH）：局部更新保留未提供字段；规范值落库；空/非法/未知字段/农历/不存在/越权 owner 均拒绝', async () => {
    const id = created['A2']?.id as string;
    const upd = await api('PUT', `/api/anniversaries/${id}`, { title: ' 项目上线倒数（改） ', note: ' 一次修订 ', remind_days: [7, 1], milestones: [50, 30], owner_id: ADMIN_ID });
    assert.equal(upd.status, 200, JSON.stringify(upd.body));
    const it = upd.body.item;
    assert.equal(it.id, id);
    assert.equal(it.title, '项目上线倒数（改）');
    assert.equal(it.note, '一次修订');
    assert.deepEqual(it.remind_days, [1, 7]);
    assert.deepEqual(it.milestones, [30, 50]);
    assert.equal(it.kind, 'countdown', '未提供的 kind 应保留');
    assert.equal(it.target_date, '2026-12-15');
    assert.equal(it.repeat_rule, 'none');
    assert.equal(it.calendar_type, 'solar');
    assert.equal(it.owner_id, ADMIN_ID);
    assert.equal(it.created_at, created['A2']?.created_at);
    const row = db.prepare(`SELECT * FROM anniversaries WHERE id = ?`).get(id) as Json;
    assert.equal(row.remind_days, '[1,7]');
    assert.equal(row.milestones, '[30,50]');
    assert.equal(row.kind, 'countdown');
    assert.equal(row.target_date, '2026-12-15');
    assert.equal(row.note, '一次修订');

    const patched = await api('PATCH', `/api/anniversaries/${id}`, { note: 'PATCH 备注' });
    assert.equal(patched.status, 200);
    assert.equal(patched.body.item.note, 'PATCH 备注');
    assert.deepEqual(patched.body.item.remind_days, [1, 7]);

    const badCases: Array<[Json, string]> = [
      [{}, 'empty_update'],
      [{ foo: 1 }, 'unknown_field'],
      [{ title: '' }, 'invalid_title'],
      [{ title: 'x'.repeat(51) }, 'invalid_title'],
      [{ kind: 'holiday' }, 'invalid_kind'],
      [{ target_date: '2025-02-29' }, 'invalid_target_date'],
      [{ repeat_rule: 'hourly' }, 'invalid_repeat_rule'],
      [{ calendar_type: 'gregorian' }, 'invalid_calendar_type'],
      [{ remind_days: [2] }, 'invalid_remind_days'],
      [{ milestones: ['x'] }, 'invalid_milestones'],
      [{ note: 'a'.repeat(501) }, 'invalid_note'],
      [{ owner_id: SECOND_ID }, 'forbidden'],
    ];
    for (const [payload, code] of badCases) {
      const r = await api('PUT', `/api/anniversaries/${id}`, payload);
      assert.equal(r.status, code === 'forbidden' ? 403 : 400, JSON.stringify(payload));
      assert.equal(r.body.error, code, JSON.stringify(payload));
    }
    const unchanged = await api('GET', `/api/anniversaries/${id}`);
    assert.equal(unchanged.body.item.title, '项目上线倒数（改）');
    assert.equal(unchanged.body.item.note, 'PATCH 备注');
    assert.deepEqual(unchanged.body.item.remind_days, [1, 7]);
    const notFound = await api('PUT', '/api/anniversaries/no-such-id', { title: 'x' });
    assert.equal(notFound.status, 404);
    assert.equal(notFound.body.error, 'not_found');
    const arrBody = await api('PUT', `/api/anniversaries/${id}`, '[1]');
    assert.equal(arrBody.status, 400);
    assert.equal(arrBody.body.error, 'invalid_body');
  });

  await check('分享卡片：本人可生成（纯文本+JSON）；字段随方向变化；越权/不存在/非法参数被拒', async () => {
    const r = await api('POST', `/api/anniversaries/${created['A1']?.id}/share-card`, { today: '2026-12-20' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.id, created['A1']?.id);
    assert.equal(r.body.generated_for, '2026-12-20');
    assert.equal(r.body.card.title, '结婚纪念日');
    assert.equal(r.body.card.kind, 'anniversary');
    assert.equal(r.body.card.kind_label, '纪念日');
    assert.equal(r.body.card.direction, 'today');
    assert.equal(r.body.card.headline, '已相伴');
    assert.equal(r.body.card.big_number, 3652);
    assert.equal(r.body.card.big_number_label, '天');
    assert.equal(r.body.card.date_label, '自 2016-12-20');
    assert.ok(String(r.body.card.next_label).includes('今天正是10 周年'));
    assert.ok(String(r.body.card.milestone_label).includes('11 周年'));
    assert.equal(r.body.card.note, '十年');
    assert.equal(typeof r.body.text, 'string');
    assert.ok(r.body.text.includes('「结婚纪念日」'));
    assert.ok(r.body.text.includes('已相伴 3652 天'));
    assert.ok(r.body.text.includes('十年'));
    assert.ok(!('image' in r.body), '不生成图片，仅纯文本/JSON');

    // 空请求体 / 无 today：使用北京时间当天（至少有合法 generated_for）
    const noBody = await api('POST', `/api/anniversaries/${created['A3']?.id}/share-card`, {});
    assert.equal(noBody.status, 200);
    assert.equal(noBody.body.generated_for, beijingToday());
    const a3 = await api('POST', `/api/anniversaries/${created['A3']?.id}/share-card`, { today: '2026-12-20' });
    assert.equal(a3.body.card.direction, 'future');
    assert.equal(a3.body.card.headline, '还有');
    assert.equal(a3.body.card.big_number, 21);
    assert.ok(a3.body.text.includes('还有 21 天'));
    const a2 = await api('POST', `/api/anniversaries/${created['A2']?.id}/share-card`, { today: '2026-12-20' });
    assert.equal(a2.body.card.headline, '已过');
    assert.equal(a2.body.card.big_number, 5);
    assert.ok(a2.body.text.includes('已过 5 天'));
    const r0 = await api('POST', `/api/anniversaries/${created['R0']?.id}/share-card`, { today: '2026-12-20' });
    assert.equal(r0.body.card.headline, '已走过');
    assert.equal(r0.body.card.kind_label, '生日');
    assert.ok(r0.body.text.includes('今天正是26 周岁'));

    const extraField = await api('POST', `/api/anniversaries/${created['A1']?.id}/share-card`, { today: '2026-12-20', image: true });
    assert.equal(extraField.status, 400);
    assert.equal(extraField.body.error, 'unknown_field');
    const badToday = await api('POST', `/api/anniversaries/${created['A1']?.id}/share-card`, { today: '2026-02-30' });
    assert.equal(badToday.status, 400);
    assert.equal(badToday.body.error, 'invalid_query');
    const badOwner = await api('POST', `/api/anniversaries/${created['A1']?.id}/share-card`, { today: '2026-12-20', owner_id: SECOND_ID });
    assert.equal(badOwner.status, 403);
    const missing = await api('POST', '/api/anniversaries/no-such-id/share-card', { today: '2026-12-20' });
    assert.equal(missing.status, 404);
  });

  await check('删除：软删后单条 404、列表/upcoming/reminders 不再包含；重复删除 404；他人先 403', async () => {
    const id = created['ADMIN_EXTRA']?.id as string;
    // 删除前：ADMIN_EXTRA 是今天到期的倒数日，出现在 upcoming 与 reminders
    const beforeRem = await api('GET', '/api/anniversaries/reminders?today=2026-12-20');
    assert.ok((beforeRem.body.items as Json[]).some((i) => i.anniversary_id === id));
    const beforeUpcoming = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20');
    assert.ok((beforeUpcoming.body.items as Json[]).some((i) => i.id === id));

    const secondDelete = await api('DELETE', `/api/anniversaries/${id}`, undefined, SECOND);
    assert.equal(secondDelete.status, 403);

    const del = await api('DELETE', `/api/anniversaries/${id}`);
    assert.equal(del.status, 200);
    assert.deepEqual(del.body, { ok: true, id });
    const row = db.prepare(`SELECT deleted_at, updated_at FROM anniversaries WHERE id = ?`).get(id) as Json;
    assert.ok(typeof row.deleted_at === 'string' && row.deleted_at.length > 0, '应为软删除（deleted_at 非空）');

    const getAfter = await api('GET', `/api/anniversaries/${id}`);
    assert.equal(getAfter.status, 404);
    assert.equal(getAfter.body.error, 'not_found');
    const secondGet = await api('GET', `/api/anniversaries/${id}`, undefined, SECOND);
    assert.equal(secondGet.status, 404, '已删除记录对他人同样 404');
    const delAgain = await api('DELETE', `/api/anniversaries/${id}`);
    assert.equal(delAgain.status, 404);
    const putAfter = await api('PUT', `/api/anniversaries/${id}`, { title: '复活' });
    assert.equal(putAfter.status, 404);

    const listAfter = await api('GET', '/api/anniversaries');
    assert.ok(!(listAfter.body.items as Json[]).some((i) => i.id === id));
    // created 里还包含第二成员的 S1 与已删的 ADMIN_EXTRA，管理员列表 = 全部 - S1 - 已删
    assert.equal(listAfter.body.count, Object.keys(created).length - 2);
    const upcomingAfter = await api('GET', '/api/anniversaries/upcoming?today=2026-12-20');
    assert.ok(!(upcomingAfter.body.items as Json[]).some((i) => i.id === id));
    const remAfter = await api('GET', '/api/anniversaries/reminders?today=2026-12-20&include_acknowledged=1');
    assert.ok(!(remAfter.body.items as Json[]).some((i) => i.anniversary_id === id));
    assert.equal(remAfter.body.count, 7, '删除后回到 7 条');

    // 删除第二成员自己的记录不影响管理员；管理员删除自己的记录不影响第二成员
    const delS1 = await api('DELETE', `/api/anniversaries/${created['S1']?.id}`, undefined, SECOND);
    assert.equal(delS1.status, 200);
    const adminList2 = await api('GET', '/api/anniversaries');
    assert.equal(adminList2.body.count, Object.keys(created).length - 2);
    const s1After = await api('GET', `/api/anniversaries/${created['S1']?.id}`, undefined, SECOND);
    assert.equal(s1After.status, 404);
  });

  await check('越权/不存在的 ack、share-card 不存在 id、未知路由不误命中', async () => {
    const r1 = await api('POST', '/api/anniversaries/reminders/ack', 'not-json');
    assert.equal(r1.status, 400);
    const getRem = await api('GET', '/api/anniversaries/reminders/not-a-route');
    assert.equal(getRem.status, 404);
  });
} catch (e) {
  const msg = e instanceof Error ? `${e.message}\n${e.stack ?? ''}` : String(e);
  failures.push(`[${currentSection}] 未捕获异常: ${msg}`);
  console.error(`\nUNCAUGHT in ${currentSection}: ${msg}`);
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
  try {
    rmSync(tmpDir, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}

// ===========================================================================
console.log(`\n===== 纪念日检查结果：${passed} 通过，${failures.length} 失败 =====`);
if (failures.length > 0) {
  console.error(failures.join('\n'));
  process.exit(1);
}
