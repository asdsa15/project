// 农历 / 二十四节气 / 中国法定节日纯函数测试（不依赖 Flutter，不读网络）。
// 运行：flutter test --no-pub test/lunar_calendar_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/lunar_calendar.dart';
import 'package:lifeos_app/utils/solar_terms.dart';

DateTime _d(int y, int m, int d) => DateTime(y, m, d);

void main() {
  group('solarToLunar / lunarToSolar 已知日期', () {
    test('春节（正月初一）2024–2035 关键年份', () {
      final cases = <List<int>>[
        [2024, 2, 10, 2024],
        [2025, 1, 29, 2025],
        [2026, 2, 17, 2026],
        [2027, 2, 6, 2027],
        [2028, 1, 26, 2028],
        [2030, 2, 3, 2030],
        [2035, 2, 8, 2035],
        [2000, 2, 5, 2000],
        [1900, 1, 31, 1900],
      ];
      for (final c in cases) {
        final l = solarToLunar(_d(c[0], c[1], c[2]))!;
        expect(l.lunarYear, c[3], reason: '${c[0]}-${c[1]}-${c[2]} 农历年');
        expect(l.lunarMonth, 1, reason: '${c[0]}-${c[1]}-${c[2]} 正月');
        expect(l.lunarDay, 1, reason: '${c[0]}-${c[1]}-${c[2]} 初一');
        expect(l.isLeap, isFalse);
        expect(l.festival, '春节');
        final back = lunarToSolar(c[3], 1, 1);
        expect(back, isNotNull);
        expect('${back!.year}-${back.month}-${back.day}', '${c[0]}-${c[1]}-${c[2]}');
      }
    });

    test('传统节日：2026 年中秋/端午/元宵/七夕/重阳，2026 农历腊八/小年跨到 2027 公历', () {
      final midAutumn = solarToLunar(_d(2026, 9, 25))!;
      expect(midAutumn.lunarYear, 2026);
      expect(midAutumn.lunarMonth, 8);
      expect(midAutumn.lunarDay, 15);
      expect(midAutumn.monthName, '八月');
      expect(midAutumn.dayName, '十五');
      expect(midAutumn.label, '农历八月十五');
      expect(midAutumn.festival, '中秋节');
      expect(midAutumn.yearGanZhi, '丙午');
      expect(midAutumn.zodiac, '马');
      expect(midAutumn.yearlyLabel, '2026 丙午年');
      expect(midAutumn.fullLabel, '农历八月十五 · 2026 丙午年');

      expect(solarToLunar(_d(2026, 6, 19))!.festival, '端午节');
      expect(solarToLunar(_d(2026, 3, 3))!.festival, '元宵节');
      expect(solarToLunar(_d(2026, 8, 19))!.festival, '七夕节');
      expect(solarToLunar(_d(2026, 10, 18))!.festival, '重阳节');

      final laba = solarToLunar(_d(2027, 1, 15))!;
      expect(laba.lunarYear, 2026);
      expect(laba.monthName, '腊月');
      expect(laba.dayName, '初八');
      expect(laba.label, '农历腊月初八');
      expect(laba.festival, '腊八节');
      expect(laba.fullLabel, '农历腊月初八 · 2026 丙午年');
      expect(lunarToLabel(_d(2027, 1, 15)), '农历腊月初八');
      expect(lunarToLabel(_d(2027, 1, 15), withYear: true), '农历腊月初八 · 2026 丙午年');

      final xiaonian = solarToLunar(_d(2027, 1, 30))!;
      expect(xiaonian.lunarYear, 2026);
      expect(xiaonian.lunarMonth, 12);
      expect(xiaonian.lunarDay, 23);
      expect(xiaonian.festival, '小年');
      expect(lunarMonthName(12), '腊月');
      expect(lunarMonthName(11), '冬月');
      expect(lunarMonthName(1), '正月');
    });

    test('除夕：腊月最后一天（2023 腊月三十 / 2025、2026 腊月廿九）', () {
      final eve2024 = solarToLunar(_d(2024, 2, 9))!;
      expect(eve2024.lunarYear, 2023);
      expect(eve2024.lunarMonth, 12);
      expect(eve2024.lunarDay, 30);
      expect(eve2024.festival, '除夕');
      expect(eve2024.isNewYearEve, isTrue);

      final eve2026 = solarToLunar(_d(2026, 2, 16))!;
      expect(eve2026.lunarYear, 2025);
      expect(eve2026.lunarMonth, 12);
      expect(eve2026.lunarDay, 29);
      expect(eve2026.festival, '除夕');
      expect(eve2026.isNewYearEve, isTrue);

      final eve2027 = solarToLunar(_d(2027, 2, 5))!;
      expect(eve2027.lunarYear, 2026);
      expect(eve2027.lunarDay, 29);
      expect(eve2027.festival, '除夕');

      expect(solarToLunar(_d(2026, 2, 15))!.festival, isNull); // 腊月廿八
      expect(solarToLunar(_d(2026, 2, 17))!.festival, '春节');
    });

    test('闰月：2025 闰六月、2028 闰五月、2031 闰三月；闰月不重复过节日', () {
      expect(lunarLeapMonth(2025), 6);
      expect(lunarLeapMonth(2026), 0);
      expect(lunarLeapMonth(2028), 5);
      expect(lunarLeapMonth(2031), 3);
      expect(lunarLeapDays(2025), 29);
      expect(lunarLeapDays(2028), 29);
      expect(lunarMonthDays(2025, 6), 30);
      expect(lunarMonthDays(2025, 6, isLeap: true), 29);
      expect(lunarMonthDays(2025, 6, isLeap: true), 29);

      final leap1 = solarToLunar(_d(2025, 7, 25))!;
      expect(leap1.lunarYear, 2025);
      expect(leap1.lunarMonth, 6);
      expect(leap1.lunarDay, 1);
      expect(leap1.isLeap, isTrue);
      expect(leap1.monthName, '闰六月');
      expect(leap1.label, '农历闰六月初一');

      final regular1 = solarToLunar(_d(2025, 6, 25))!;
      expect(regular1.lunarMonth, 6);
      expect(regular1.lunarDay, 1);
      expect(regular1.isLeap, isFalse);
      expect(regular1.monthName, '六月');

      final leap2028 = solarToLunar(_d(2028, 6, 23))!;
      expect(leap2028.lunarYear, 2028);
      expect(leap2028.lunarMonth, 5);
      expect(leap2028.lunarDay, 1);
      expect(leap2028.isLeap, isTrue);
      expect(leap2028.monthName, '闰五月');

      expect(lunarToSolar(2025, 6, 1, isLeap: true), _d(2025, 7, 25));
      expect(lunarToSolar(2025, 6, 1), _d(2025, 6, 25));
      expect(lunarToSolar(2028, 5, 1, isLeap: true), _d(2028, 6, 23));

      // 闰月不重复过节日：闰五月初五不是端午节（2025 闰六月，闰六月初五也不是）
      expect(lunarFestivalOf(5, 5, isLeap: true), isNull);
      expect(lunarFestivalOf(6, 5, isLeap: true), isNull);
      expect(lunarToSolar(2025, 6, 5, isLeap: true), isNotNull);
      expect(lunarFestivalOf(5, 5), '端午节');
      expect(lunarFestivalOf(8, 15), '中秋节');
      expect(lunarFestivalOf(1, 15), '元宵节');
      expect(lunarFestivalOf(7, 7), '七夕节');
      expect(lunarFestivalOf(9, 9), '重阳节');
      expect(lunarFestivalOf(12, 8), '腊八节');
      expect(lunarFestivalOf(12, 23), '小年');
      expect(lunarFestivalOf(1, 1), '春节');
      expect(lunarFestivalOf(2, 2), '龙头节');
      expect(lunarFestivalOf(1, 16), isNull);
      expect(lunarFestivalOf(13, 1), isNull);
      expect(lunarFestivalOf(12, 30, lunarYear: 2023), '除夕');
      expect(lunarFestivalOf(12, 30, lunarYear: 2025), isNull);
      expect(lunarFestivalOf(12, 29, lunarYear: 2025), '除夕');
      expect(lunarFestivalOf(12, 30), '除夕'); // 未传年份时按 30 兜底
    });

    test('lunarToSolar 非法输入返回 null', () {
      expect(lunarToSolar(2026, 2, 30), isNull); // 2026 二月小月（29 天）
      expect(lunarToSolar(2025, 2, 30), isNull);
      expect(lunarToSolar(2026, 12, 30), isNull); // 2026 腊月小月
      expect(lunarToSolar(2026, 6, 1, isLeap: true), isNull); // 2026 无闰六月
      expect(lunarToSolar(2026, 8, 15, isLeap: true), isNull);
      expect(lunarToSolar(2025, 13, 1), isNull);
      expect(lunarToSolar(2025, 0, 1), isNull);
      expect(lunarToSolar(2025, 1, 0), isNull);
      expect(lunarToSolar(2025, 1, 31), isNull);
      expect(lunarToSolar(1899, 1, 1), isNull);
      expect(lunarToSolar(2101, 1, 1), isNull);
      // 边界：农历 2100 腊月初一 → 2100-12-31；再往后越界
      expect(lunarToSolar(2100, 12, 1), _d(2100, 12, 31));
      expect(lunarToSolar(1900, 1, 1), _d(1900, 1, 31));
      expect(solarToLunar(_d(1900, 1, 30)), isNull);
      expect(solarToLunar(_d(2101, 1, 1)), isNull);
    });

    test('往返性质：1900–2100 抽样逐日往返一致，2024–2035 全量逐日往返一致', () {
      // 1900-01-31 ~ 2100-12-31 每隔 11 天抽样，农历 → 公历 → 农历往返
      var day = DateTime.utc(1900, 1, 31);
      final end = DateTime.utc(2100, 12, 31);
      var checked = 0;
      while (!day.isAfter(end)) {
        final d = DateTime(day.year, day.month, day.day);
        final l = solarToLunar(d);
        expect(l, isNotNull, reason: '$d');
        final back = lunarToSolar(l!.lunarYear, l.lunarMonth, l.lunarDay, isLeap: l.isLeap);
        expect(back, isNotNull, reason: '$d $l');
        expect('${back!.year}-${back.month}-${back.day}', '${d.year}-${d.month}-${d.day}', reason: '$d $l');
        day = day.add(const Duration(days: 11));
        checked++;
      }
      expect(checked, greaterThan(6000));

      // 2024–2035 全量逐日：公历 → 农历 → 公历 + 农历年/月天数自洽
      for (var y = 2024; y <= 2035; y++) {
        var cur = DateTime(y, 1, 1);
        while (cur.year == y) {
          final l = solarToLunar(cur)!;
          final back = lunarToSolar(l.lunarYear, l.lunarMonth, l.lunarDay, isLeap: l.isLeap)!;
          expect('${back.year}-${back.month}-${back.day}', '${cur.year}-${cur.month}-${cur.day}', reason: '$cur $l');
          expect(l.lunarMonth >= 1 && l.lunarMonth <= 12, isTrue);
          expect(l.lunarDay >= 1 && l.lunarDay <= lunarMonthDays(l.lunarYear, l.lunarMonth, isLeap: l.isLeap), isTrue);
          cur = DateTime(cur.year, cur.month, cur.day + 1);
        }
      }
      // 每年月数合计 = 年天数
      for (var y = 1900; y <= 2100; y++) {
        var sum = 0;
        for (var m = 1; m <= 12; m++) {
          sum += lunarMonthDays(y, m);
        }
        sum += lunarLeapDays(y);
        expect(sum, lunarYearDays(y), reason: '农历 $y 年天数');
      }
    });
  });

  group('nextLunarOccurrence / nextLunarOccurrenceInfo', () {
    test('普通农历生日逐年重复：中秋、春节、端午、跨年腊月', () {
      final a = nextLunarOccurrenceInfo(month: 8, day: 15, from: _d(2026, 12, 20))!;
      expect(a.date, _d(2027, 9, 15));
      expect(a.lunarYear, 2027);
      expect(a.month, 8);
      expect(a.day, 15);
      expect(a.isLeap, isFalse);
      expect(a.adjusted, isFalse);
      expect(a.label, '农历八月十五');

      final todayHit = nextLunarOccurrenceInfo(month: 8, day: 15, from: _d(2026, 9, 25))!;
      expect(todayHit.date, _d(2026, 9, 25));
      expect(todayHit.lunarYear, 2026);

      final nextDay = nextLunarOccurrenceInfo(month: 8, day: 15, from: _d(2026, 9, 26))!;
      expect(nextDay.date, _d(2027, 9, 15));

      expect(nextLunarOccurrence(month: 1, day: 1, from: _d(2026, 12, 20)), _d(2027, 2, 6));
      expect(nextLunarOccurrence(month: 5, day: 5, from: _d(2026, 12, 20)), _d(2027, 6, 9));
      expect(nextLunarOccurrence(month: 8, day: 15, from: _d(2027, 1, 1)), _d(2027, 9, 15));
      expect(nextLunarOccurrence(month: 8, day: 15, from: _d(2028, 1, 1)), _d(2028, 10, 3));
      expect(nextLunarOccurrence(month: 5, day: 5, from: _d(2028, 1, 1)), _d(2028, 5, 28));
      expect(nextLunarOccurrence(month: 8, day: 15, from: _d(2035, 1, 1)), _d(2035, 9, 16));

      // 跨年腊月：2026 农历腊月初八 / 廿三 落在公历 2027-01
      final laba = nextLunarOccurrenceInfo(month: 12, day: 8, from: _d(2026, 12, 20))!;
      expect(laba.date, _d(2027, 1, 15));
      expect(laba.lunarYear, 2026);
      expect(nextLunarOccurrence(month: 12, day: 23, from: _d(2026, 12, 20)), _d(2027, 1, 30));
    });

    test('闰月生日：当年有该闰月优先闰月，无则回退平月同日；平月生日不会漂到闰月', () {
      // 2025 有闰六月：从 2025-06-01 起 → 闰六月初一 2025-07-25
      final leapHit = nextLunarOccurrenceInfo(month: 6, day: 1, isLeapOriginal: true, from: _d(2025, 6, 1))!;
      expect(leapHit.date, _d(2025, 7, 25));
      expect(leapHit.isLeap, isTrue);
      expect(leapHit.adjusted, isFalse);
      expect(leapHit.lunarYear, 2025);
      // 闰月当天命中当天
      final leapToday = nextLunarOccurrenceInfo(month: 6, day: 1, isLeapOriginal: true, from: _d(2025, 7, 25))!;
      expect(leapToday.date, _d(2025, 7, 25));
      expect(leapToday.isLeap, isTrue);
      // 2026 无闰六月 → 回退平月六月初一 2026-07-14
      final leapFallback = nextLunarOccurrenceInfo(month: 6, day: 1, isLeapOriginal: true, from: _d(2025, 8, 1))!;
      expect(leapFallback.date, _d(2026, 7, 14));
      expect(leapFallback.isLeap, isFalse);
      expect(leapFallback.adjusted, isFalse);

      // 平月生日（非闰月）：2025-07-26 在平六月初一之后、闰六月初一前后都不会漂到闰月
      final regular = nextLunarOccurrenceInfo(month: 6, day: 1, from: _d(2025, 7, 26))!;
      expect(regular.date, _d(2026, 7, 14));
      expect(regular.isLeap, isFalse);
      // 2025-06-01 之前 → 平六月初一 2025-06-25（不是闰六月）
      final regular2 = nextLunarOccurrenceInfo(month: 6, day: 1, from: _d(2025, 5, 1))!;
      expect(regular2.date, _d(2025, 6, 25));
      expect(regular2.isLeap, isFalse);

      // 2028 闰五月：从 2028-01-01 → 闰五月初一 2028-06-23；之后 2029 无闰五月 → 平五月初一 2029-06-12
      final leap2028 = nextLunarOccurrenceInfo(month: 5, day: 1, isLeapOriginal: true, from: _d(2028, 1, 1))!;
      expect(leap2028.date, _d(2028, 6, 23));
      expect(leap2028.isLeap, isTrue);
      final fallback2029 = nextLunarOccurrenceInfo(month: 5, day: 1, isLeapOriginal: true, from: _d(2028, 6, 24))!;
      expect(fallback2029.date, _d(2029, 6, 12));
      expect(fallback2029.isLeap, isFalse);
    });

    test('小月三十回退：腊月三十遇 29 天月回退到廿九并标记 adjusted', () {
      // 2023 腊月有三十：2024-02-09 不调整
      final exact = nextLunarOccurrenceInfo(month: 12, day: 30, from: _d(2024, 1, 1))!;
      expect(exact.date, _d(2024, 2, 9));
      expect(exact.adjusted, isFalse);
      expect(exact.day, 30);

      // 2025 腊月只有 29 天 → 2026-02-16（廿九），标记 adjusted，实际 day=29
      final fallback1 = nextLunarOccurrenceInfo(month: 12, day: 30, from: _d(2026, 1, 1))!;
      expect(fallback1.date, _d(2026, 2, 16));
      expect(fallback1.adjusted, isTrue);
      expect(fallback1.day, 29);
      expect(fallback1.dayName, '廿九');
      expect(fallback1.lunarYear, 2025);

      // 2026 腊月 29 天 → 2027-02-05（廿九）
      final fallback2 = nextLunarOccurrenceInfo(month: 12, day: 30, from: _d(2026, 12, 20))!;
      expect(fallback2.date, _d(2027, 2, 5));
      expect(fallback2.adjusted, isTrue);
      expect(fallback2.day, 29);

      // 腊月廿九不需要调整
      final d29 = nextLunarOccurrenceInfo(month: 12, day: 29, from: _d(2026, 12, 20))!;
      expect(d29.date, _d(2027, 2, 5));
      expect(d29.adjusted, isFalse);
      expect(d29.day, 29);

      // 2027 腊月 29 天 → 2028-01-25
      expect(nextLunarOccurrence(month: 12, day: 30, from: _d(2028, 1, 1)), _d(2028, 1, 25));
      // 非法月日
      expect(nextLunarOccurrenceInfo(month: 0, day: 1), isNull);
      expect(nextLunarOccurrenceInfo(month: 13, day: 1), isNull);
      expect(nextLunarOccurrenceInfo(month: 1, day: 0), isNull);
      expect(nextLunarOccurrenceInfo(month: 1, day: 31), isNull);
    });

    test('lunarOccurrenceInLunarYear：用于整年周年（含小月回退）', () {
      expect(lunarOccurrenceInLunarYear(lunarYear: 2027, month: 8, day: 15), _d(2027, 9, 15));
      expect(lunarOccurrenceInLunarYear(lunarYear: 2025, month: 12, day: 30), _d(2026, 2, 16));
      expect(lunarOccurrenceInLunarYear(lunarYear: 2025, month: 6, day: 1, isLeapOriginal: true), _d(2025, 7, 25));
      expect(lunarOccurrenceInLunarYear(lunarYear: 2026, month: 6, day: 1, isLeapOriginal: true), _d(2026, 7, 14));
      expect(lunarOccurrenceInLunarYear(lunarYear: 1899, month: 1, day: 1), isNull);
    });
  });

  group('二十四节气（1900–2100，北京时间）', () {
    String fmt(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    String term(int y, int idx) => fmt(solarTermDate(y, idx)!);

    test('2024–2026 已知节气日期', () {
      // 2024
      expect(term(2024, 2), '2024-02-04'); // 立春
      expect(term(2024, 6), '2024-04-04'); // 清明
      expect(term(2024, 11), '2024-06-21'); // 夏至
      expect(term(2024, 15), '2024-08-22'); // 处暑
      expect(term(2024, 17), '2024-09-22'); // 秋分
      expect(term(2024, 23), '2024-12-21'); // 冬至
      // 2025
      expect(term(2025, 0), '2025-01-05'); // 小寒
      expect(term(2025, 2), '2025-02-03'); // 立春
      expect(term(2025, 3), '2025-02-18'); // 雨水
      expect(term(2025, 6), '2025-04-04'); // 清明
      expect(term(2025, 11), '2025-06-21'); // 夏至
      expect(term(2025, 23), '2025-12-21'); // 冬至
      // 2026
      expect(term(2026, 0), '2026-01-05'); // 小寒
      expect(term(2026, 1), '2026-01-20'); // 大寒
      expect(term(2026, 2), '2026-02-04'); // 立春
      expect(term(2026, 3), '2026-02-18'); // 雨水
      expect(term(2026, 4), '2026-03-05'); // 惊蛰
      expect(term(2026, 5), '2026-03-20'); // 春分
      expect(term(2026, 6), '2026-04-05'); // 清明
      expect(term(2026, 7), '2026-04-20'); // 谷雨
      expect(term(2026, 8), '2026-05-05'); // 立夏
      expect(term(2026, 9), '2026-05-21'); // 小满
      expect(term(2026, 10), '2026-06-05'); // 芒种
      expect(term(2026, 11), '2026-06-21'); // 夏至
      expect(term(2026, 12), '2026-07-07'); // 小暑
      expect(term(2026, 13), '2026-07-23'); // 大暑
      expect(term(2026, 14), '2026-08-07'); // 立秋
      expect(term(2026, 15), '2026-08-23'); // 处暑
      expect(term(2026, 16), '2026-09-07'); // 白露
      expect(term(2026, 17), '2026-09-23'); // 秋分
      expect(term(2026, 18), '2026-10-08'); // 寒露
      expect(term(2026, 19), '2026-10-23'); // 霜降
      expect(term(2026, 20), '2026-11-07'); // 立冬
      expect(term(2026, 21), '2026-11-22'); // 小雪
      expect(term(2026, 22), '2026-12-07'); // 大雪
      expect(term(2026, 23), '2026-12-22'); // 冬至
    });

    test('2027（与 AppState.kSolarTerms 静态表一致）、2028、2030、2035 抽查', () {
      // 2027 与既有静态表逐条一致
      final expect2027 = <int, String>{
        0: '2027-01-05',
        1: '2027-01-20',
        2: '2027-02-04',
        3: '2027-02-19',
        4: '2027-03-06',
        5: '2027-03-21',
        6: '2027-04-05',
        7: '2027-04-20',
        8: '2027-05-06',
        9: '2027-05-21',
        10: '2027-06-06',
        11: '2027-06-21',
      };
      for (final e in expect2027.entries) {
        expect(term(2027, e.key), e.value, reason: '2027 #${e.key}');
      }
      expect(term(2027, 14), '2027-08-08'); // 立秋
      expect(term(2027, 23), '2027-12-22'); // 冬至

      // 2028
      expect(term(2028, 2), '2028-02-04'); // 立春
      expect(term(2028, 6), '2028-04-04'); // 清明
      expect(term(2028, 9), '2028-05-20'); // 小满
      expect(term(2028, 11), '2028-06-21'); // 夏至
      expect(term(2028, 15), '2028-08-22'); // 处暑
      expect(term(2028, 17), '2028-09-22'); // 秋分
      expect(term(2028, 23), '2028-12-21'); // 冬至

      // 2030
      expect(term(2030, 2), '2030-02-04'); // 立春
      expect(term(2030, 6), '2030-04-05'); // 清明
      expect(term(2030, 23), '2030-12-22'); // 冬至

      // 2035
      expect(term(2035, 2), '2035-02-04'); // 立春
      expect(term(2035, 6), '2035-04-05'); // 清明
      expect(term(2035, 11), '2035-06-21'); // 夏至
      expect(term(2035, 17), '2035-09-23'); // 秋分
      expect(term(2035, 23), '2035-12-22'); // 冬至
    });

    test('solarTermsOfYear / solarTermOn / 越界与提示文案', () {
      final terms = solarTermsOfYear(2026);
      expect(terms.length, 24);
      expect(terms.first.name, '小寒');
      expect(terms.last.name, '冬至');
      expect(terms.map((t) => t.name).toList(), kSolarTermNames);
      // 全年日期严格递增
      for (var i = 1; i < terms.length; i++) {
        expect(terms[i].date.isAfter(terms[i - 1].date), isTrue, reason: '${terms[i - 1]} → ${terms[i]}');
      }
      expect(solarTermOn(_d(2026, 12, 22)), '冬至');
      expect(solarTermOn(_d(2026, 12, 21)), isNull);
      expect(solarTermOn(_d(2027, 2, 4)), '立春');
      expect(solarTermOn(_d(2028, 4, 4)), '清明');
      expect(solarTermDate(1899, 0), isNull);
      expect(solarTermDate(2101, 0), isNull);
      expect(solarTermDate(2026, 24), isNull);
      expect(solarTermDate(2026, -1), isNull);
      expect(solarTermsOfYear(1800), isEmpty);
      expect(solarTermDate(1900, 2), isNotNull);
      expect(solarTermDate(2100, 23), isNotNull);
      expect(upcomingSolarTermHint(_d(2026, 12, 20)), '距「冬至」还有 2 天（2026-12-22）');
      expect(upcomingSolarTermHint(_d(2026, 12, 22)), '今日节气：冬至');
      expect(upcomingSolarTermHint(_d(2026, 12, 23)), '距「小寒」还有 13 天（2027-01-05）');
      expect(nextSolarTerm(_d(2026, 12, 23))?.name, '小寒');
    });
  });

  group('中国法定节日动态生成（替代 kCnHolidays 静态表）', () {
    test('2026 法定节日：元旦/除夕/春节/清明/劳动/端午/中秋/国庆', () {
      expect(cnHolidayOf(_d(2026, 1, 1)), '元旦');
      expect(cnHolidayOf(_d(2026, 1, 2)), isNull);
      expect(cnHolidayOf(_d(2026, 2, 16)), '除夕');
      expect(cnHolidayOf(_d(2026, 2, 17)), '春节');
      expect(cnHolidayOf(_d(2026, 2, 18)), '春节');
      expect(cnHolidayOf(_d(2026, 2, 19)), '春节');
      expect(cnHolidayOf(_d(2026, 2, 20)), isNull);
      expect(cnHolidayOf(_d(2026, 4, 5)), '清明节');
      expect(cnHolidayOf(_d(2026, 4, 4)), isNull);
      expect(cnHolidayOf(_d(2026, 5, 1)), '劳动节');
      expect(cnHolidayOf(_d(2026, 6, 19)), '端午节');
      expect(cnHolidayOf(_d(2026, 9, 25)), '中秋节');
      expect(cnHolidayOf(_d(2026, 10, 1)), '国庆节');
      expect(cnHolidayOf(_d(2026, 10, 3)), '国庆节');
      expect(cnHolidayOf(_d(2026, 10, 4)), isNull);
      expect(isCnHoliday(_d(2026, 9, 25)), isTrue);
      expect(isCnHoliday(_d(2026, 9, 24)), isFalse);
    });

    test('2027 年 6 月后仍有效：2027/2028/2030/2035 春节、中秋、清明、元旦、国庆', () {
      expect(cnHolidayOf(_d(2027, 2, 6)), '春节');
      expect(cnHolidayOf(_d(2027, 9, 15)), '中秋节');
      expect(cnHolidayOf(_d(2027, 1, 1)), '元旦');
      expect(cnHolidayOf(_d(2027, 10, 1)), '国庆节');

      expect(cnHolidayOf(_d(2028, 1, 26)), '春节');
      expect(cnHolidayOf(_d(2028, 4, 4)), '清明节');
      expect(cnHolidayOf(_d(2028, 5, 28)), '端午节');
      expect(cnHolidayOf(_d(2028, 10, 3)), '中秋节');

      expect(cnHolidayOf(_d(2030, 2, 3)), '春节');
      expect(cnHolidayOf(_d(2035, 2, 8)), '春节');
      expect(cnHolidayOf(_d(2035, 6, 10)), '端午节');
      expect(cnHolidayOf(_d(2035, 9, 16)), '中秋节');
      expect(cnHolidayOf(_d(2035, 1, 1)), '元旦');
    });

    test('cnHolidaySetForYear 生成年度集合（含农历节日，2027 年后仍可用）', () {
      final s2026 = cnHolidaySetForYear(2026);
      for (final d in ['2026-01-01', '2026-02-16', '2026-02-17', '2026-04-05', '2026-05-01', '2026-06-19', '2026-09-25', '2026-10-01']) {
        expect(s2026.contains(d), isTrue, reason: d);
      }
      expect(s2026.contains('2026-02-14'), isFalse);
      final s2028 = cnHolidaySetForYear(2028);
      expect(s2028.contains('2028-01-26'), isTrue); // 2028 春节
      expect(s2028.contains('2028-10-03'), isTrue); // 2028 中秋
      expect(s2028.length, greaterThan(9));
      expect(cnHolidaySetForYear(1800), isEmpty);
    });
  });
}
