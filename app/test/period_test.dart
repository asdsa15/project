import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/course_time.dart';
import 'package:lifeos_app/utils/period.dart';

void main() {
  const beijing = Duration(hours: 8);

  group('账期时区（本地账本时区 / 北京时间）', () {
    test('北京时间 3 月 1 日 00:15 计入 3 月而不是 2 月', () {
      // 北京时间 2026-03-01 00:15 == UTC 2026-02-28 16:15
      final instant = DateTime.utc(2026, 2, 28, 16, 15);
      // 旧实现按 UTC 字符串前缀会落入 2026-02
      expect(instant.toIso8601String().substring(0, 7), '2026-02');
      expect(monthKeyLocal(instant, utcOffset: beijing), '2026-03');
      expect(
        isInLocalMonth(instant, instant, utcOffset: beijing),
        isTrue,
      );
      // 北京时间 2 月 28 日 23:59:59 == UTC 15:59:59，仍属 2 月
      expect(
        isInLocalMonth(
          DateTime.utc(2026, 2, 28, 15, 59, 59),
          instant,
          utcOffset: beijing,
        ),
        isFalse,
      );
      // 3 月区间：[2026-02-28T16:00Z, 2026-03-31T16:00Z)
      final range = monthRangeUtc(instant, utcOffset: beijing);
      expect(range.startUtc, DateTime.utc(2026, 2, 28, 16));
      expect(range.endUtc, DateTime.utc(2026, 3, 31, 16));
    });

    test('带 +08:00 偏移、Z、以及无偏移本地字符串的 occurred_at 按绝对时间比较', () {
      final range = monthRangeUtc(
        DateTime.utc(2026, 2, 28, 16, 15),
        utcOffset: beijing,
      );
      final withOffset = parseLedgerTimestamp('2026-03-01T00:15:00+08:00');
      expect(withOffset, DateTime.utc(2026, 2, 28, 16, 15));
      expect(isInUtcRange(withOffset!, range), isTrue);
      // Z 时间：北京时间 3 月 1 日 00:15
      expect(
        isInUtcRange(parseLedgerTimestamp('2026-02-28T16:15:00.000Z')!, range),
        isTrue,
      );
      // 边界：左闭右开
      expect(
        isInUtcRange(parseLedgerTimestamp('2026-02-28T23:59:59+08:00')!, range),
        isFalse,
      );
      expect(
        isInUtcRange(parseLedgerTimestamp('2026-03-31T23:59:59+08:00')!, range),
        isTrue,
      );
      expect(
        isInUtcRange(parseLedgerTimestamp('2026-04-01T00:00:00+08:00')!, range),
        isFalse,
      );
      // 无偏移字符串按设备本地时区解释，再转 UTC 比较
      final localNoOffset = parseLedgerTimestamp('2026-03-15 08:30:00');
      expect(localNoOffset, isNotNull);
      expect(isInLocalMonth(localNoOffset!, DateTime(2026, 3, 1)), isTrue);
      // 非法/空值不抛异常
      expect(parseLedgerTimestamp(null), isNull);
      expect(parseLedgerTimestamp(''), isNull);
      expect(parseLedgerTimestamp('not-a-date'), isNull);
    });

    test('设备本地时区：本地 3 月 1 日 00:15 属于 3 月', () {
      final local = DateTime(2026, 3, 1, 0, 15);
      expect(monthKeyLocal(local), '2026-03');
      expect(monthKeyLocal(local.toUtc()), '2026-03');
      final range = monthRangeUtc(local);
      expect(range.startUtc, DateTime(2026, 3, 1).toUtc());
      expect(range.endUtc, DateTime(2026, 4, 1).toUtc());
      expect(isInLocalMonth(local.toUtc(), local), isTrue);
      // 本地 2 月最后一刻不属于 3 月
      expect(
        isInLocalMonth(DateTime(2026, 2, 28, 23, 59, 59).toUtc(), local),
        isFalse,
      );
      // 本地 3 月最后一刻属于 3 月，4 月 1 日 00:00 不属于
      expect(
        isInLocalMonth(DateTime(2026, 3, 31, 23, 59, 59).toUtc(), local),
        isTrue,
      );
      expect(isInLocalMonth(DateTime(2026, 4, 1).toUtc(), local), isFalse);
    });

    test('跨年与月份键规范化', () {
      final range = monthRangeUtc(
        DateTime.utc(2026, 12, 15),
        utcOffset: beijing,
      );
      expect(range.startUtc, DateTime.utc(2026, 11, 30, 16));
      expect(range.endUtc, DateTime.utc(2026, 12, 31, 16));
      expect(
        monthKeyLocal(DateTime.utc(2026, 12, 31, 16), utcOffset: beijing),
        '2027-01',
      );
      expect(normalizeMonthKey('2026-3'), '2026-03');
      expect(normalizeMonthKey(' 2026-12 '), '2026-12');
      expect(normalizeMonthKey('2026-13'), isNull);
      expect(normalizeMonthKey('2026-00'), isNull);
      expect(normalizeMonthKey('2026/03'), isNull);
      expect(normalizeMonthKey(''), isNull);
    });
  });

  group('金额整数分', () {
    test('0.1 + 0.2 等于 30 分', () {
      expect(toCents(0.1), 10);
      expect(toCents(0.2), 20);
      expect(toCents(0.1 + 0.2), 30);
      expect(sumCents([0.1, 0.2]), 30);
      expect(fromCents(sumCents([0.1, 0.2])), 0.3);
      expect(normalizeAmount(0.1 + 0.2), 0.3);
      expect(normalizeAmount(19.999), 20.0);
      expect(toCents(12.345), 1235);
      expect(() => toCents(double.nan), throwsArgumentError);
      expect(() => toCents(double.infinity), throwsArgumentError);
    });

    test('本月已确认支出按本地账期、整数分聚合（排除待确认/收入/跨月）', () {
      final txns = <Map<String, dynamic>>[
        // 北京 3/1 00:15（UTC 仍是 2/28）
        {
          'amount': 0.1,
          'type': 'expense',
          'category': '餐饮',
          'confirm_status': 'confirmed',
          'occurred_at': '2026-02-28T16:15:00.000Z',
        },
        {
          'amount': 0.2,
          'type': 'expense',
          'category': '餐饮',
          'confirm_status': 'confirmed',
          'occurred_at': '2026-03-15T04:00:00.000Z',
        },
        // 待确认不计
        {
          'amount': 5.0,
          'type': 'expense',
          'category': '交通',
          'confirm_status': 'pending',
          'occurred_at': '2026-03-15T04:00:00.000Z',
        },
        // 收入不计
        {
          'amount': 100.0,
          'type': 'income',
          'category': '工资',
          'confirm_status': 'confirmed',
          'occurred_at': '2026-03-15T04:00:00.000Z',
        },
        // 北京 2/28 23:59:59，不计
        {
          'amount': 7.77,
          'type': 'expense',
          'category': '餐饮',
          'confirm_status': 'confirmed',
          'occurred_at': '2026-02-28T15:59:59.000Z',
        },
        // 北京 4/1 00:00，右开不计
        {
          'amount': 9.99,
          'type': 'expense',
          'category': '日用',
          'confirm_status': 'confirmed',
          'occurred_at': '2026-03-31T16:00:00.000Z',
        },
        // 北京 3/31 23:59:59，计入
        {
          'amount': 1.1,
          'type': 'expense',
          'category': '日用',
          'confirm_status': 'confirmed',
          'occurred_at': '2026-03-31T15:59:59.000Z',
        },
        // 退款冲减：负金额原样计入
        {
          'amount': -0.2,
          'type': 'expense',
          'category': '餐饮',
          'confirm_status': 'confirmed',
          'occurred_at': '2026-03-20T04:00:00+08:00',
        },
        // 非法时间/金额不计
        {
          'amount': 3.0,
          'type': 'expense',
          'category': '其他',
          'confirm_status': 'confirmed',
          'occurred_at': '',
        },
      ];
      final byCat = monthlyExpenseCentsByCategory(
        txns,
        DateTime.utc(2026, 3, 15),
        utcOffset: beijing,
      );
      expect(byCat['餐饮'], 10); // 10 + 20 - 20
      expect(byCat['日用'], 110);
      expect(byCat.containsKey('交通'), isFalse);
      expect(byCat.containsKey('工资'), isFalse);
      expect(byCat.containsKey('其他'), isFalse);
      expect(byCat['总预算'], 120);
      expect(fromCents(byCat['总预算']!), 1.2);
    });
  });

  group('课表节次时间', () {
    test('作息结束时间：第 1 节 08:00–08:45，第 2 节 08:55–09:40', () {
      expect(periodStartMinutes(1), 8 * 60);
      expect(periodEndMinutes(1), 8 * 60 + 45);
      expect(periodStartMinutes(2), 8 * 60 + 55);
      expect(periodEndMinutes(2), 9 * 60 + 40);
      expect(kPeriodEndTimes[12], '22:25');
      // 缺作息返回 null，不虚构 08:00
      expect(periodStartMinutes(13), isNull);
      expect(periodEndMinutes(13), isNull);
      final slot = CourseSlot.fromCourse({
        'start_period': 1,
        'end_period': 2,
      });
      expect(slot.startMinute, 8 * 60);
      expect(slot.endMinute, 9 * 60 + 40);
      expect(slot.hasTime, isTrue);
    });

    test('08:00–09:40 两连堂：09:05 仍上课中，09:40 切换下一节', () {
      final courses = <Map<String, dynamic>>[
        {
          'id': 'a',
          'name': '高数',
          'start_period': 1,
          'end_period': 2,
          'start_week': 1,
          'end_week': 16,
          'parity': 'all',
        },
        {
          'id': 'b',
          'name': '英语',
          'start_period': 3,
          'end_period': 3,
          'start_week': 1,
          'end_week': 16,
          'parity': 'all',
        },
      ];
      // 07:59 未开始
      expect(ongoingCourseAt(courses, 7 * 60 + 59), isNull);
      expect(nextCourseAt(courses, 7 * 60 + 59)?['id'], 'a');
      // 08:00 上课中
      expect(ongoingCourseAt(courses, 8 * 60)?['id'], 'a');
      // 08:50 连堂中间课间仍属于这门课
      expect(ongoingCourseAt(courses, 8 * 60 + 50)?['id'], 'a');
      // 09:05 仍显示上课中，不提前切到下一节
      expect(ongoingCourseAt(courses, 9 * 60 + 5)?['id'], 'a');
      expect(nextCourseAt(courses, 9 * 60 + 5)?['id'], 'a');
      // 09:39 仍上课中
      expect(ongoingCourseAt(courses, 9 * 60 + 39)?['id'], 'a');
      // 09:40 结束（左闭右开）：不再上课中，next 切到下一节
      expect(ongoingCourseAt(courses, 9 * 60 + 40), isNull);
      expect(nextCourseAt(courses, 9 * 60 + 40)?['id'], 'b');
      // 10:00 下一节开始
      expect(ongoingCourseAt(courses, 10 * 60)?['id'], 'b');
      // 10:45 之后全部结束
      expect(ongoingCourseAt(courses, 10 * 60 + 45), isNull);
      expect(nextCourseAt(courses, 10 * 60 + 45), isNull);
    });

    test('单双周/周次范围/节假日/停课字段兼容', () {
      final odd = <String, dynamic>{
        'id': 'odd',
        'weekday': 1,
        'start_period': 1,
        'end_period': 1,
        'start_week': 1,
        'end_week': 16,
        'parity': 'odd',
      };
      final all = <Map<String, dynamic>>[
        odd,
        {...odd, 'id': 'even', 'parity': 'even'},
        {...odd, 'id': 'paused', 'parity': 'all', 'is_active': 0},
        {
          ...odd,
          'id': 'off',
          'parity': 'all',
          'suspended_weeks': [3, 4],
        },
        {...odd, 'id': 'statusPaused', 'parity': 'all', 'status': 'paused'},
        {...odd, 'id': 'isPaused', 'parity': 'all', 'is_paused': true},
        {...odd, 'id': 'range', 'parity': 'all', 'start_week': 5, 'end_week': 8},
        {
          ...odd,
          'id': 'deleted',
          'parity': 'all',
          'deleted_at': '2026-09-01T00:00:00.000Z',
        },
      ];
      // 2026-09-07 是第 1 周周一；9/21 是第 3 周周一（单周）
      final mondayWeek3 = DateTime(2026, 9, 21);
      expect(mondayWeek3.weekday, DateTime.monday);
      expect(weekNumberFor(mondayWeek3, '2026-09-07'), 3);
      expect(
        weekNumberFor(DateTime(2026, 9, 7), '2026-09-07'),
        1,
      );
      // 学期开始前按第 1 周
      expect(weekNumberFor(DateTime(2026, 8, 31), '2026-09-07'), 1);

      final day = coursesForDay(
        now: mondayWeek3,
        courses: all,
        termStartDate: '2026-09-07',
      );
      expect(day.map((c) => c['id']).toList(), ['odd']);

      // 第 4 周（9/28）为双周：只上 even
      final week4 = DateTime(2026, 9, 28);
      expect(weekNumberFor(week4, '2026-09-07'), 4);
      final day4 = coursesForDay(
        now: week4,
        courses: all,
        termStartDate: '2026-09-07',
      );
      expect(day4.map((c) => c['id']).toList(), ['even']);

      // 法定节假日（学校/通用假期）当天全部跳过
      expect(
        coursesForDay(
          now: mondayWeek3,
          courses: all,
          termStartDate: '2026-09-07',
          holidays: const {'2026-09-21'},
        ),
        isEmpty,
      );
      // 周二不排课
      expect(
        coursesForDay(
          now: DateTime(2026, 9, 22),
          courses: all,
          termStartDate: '2026-09-07',
        ),
        isEmpty,
      );

      expect(isCourseActiveInWeek(odd, 3), isTrue);
      expect(isCourseActiveInWeek(odd, 4), isFalse);
      expect(
        isCourseActiveInWeek({...odd, 'parity': 'even'}, 4),
        isTrue,
      );
      expect(
        isCourseActiveInWeek({...odd, 'parity': 'all', 'is_active': 1}, 3),
        isTrue,
      );
      expect(
        isCourseActiveInWeek(
          {...odd, 'parity': 'all', 'status': 'active'},
          3,
        ),
        isTrue,
      );
      // 停课周字符串形式也兼容
      expect(
        isCourseActiveInWeek(
          {...odd, 'parity': 'all', 'suspended_weeks': '3, 5'},
          3,
        ),
        isFalse,
      );
      expect(
        isCourseActiveInWeek(
          {...odd, 'parity': 'all', 'suspended_weeks': '3, 5'},
          4,
        ),
        isTrue,
      );
    });

    test('缺作息时返回节次信息，不虚构 08:00', () {
      final unknown = <String, dynamic>{
        'id': 'late',
        'name': '晚课',
        'start_period': 13,
        'end_period': 14,
      };
      final slot = CourseSlot.fromCourse(unknown);
      expect(slot.startPeriod, 13);
      expect(slot.endPeriod, 14);
      expect(slot.startMinute, isNull);
      expect(slot.endMinute, isNull);
      expect(slot.hasTime, isFalse);
      expect(slot.statusAt(8 * 60), CourseTiming.unknown);
      expect(ongoingCourseAt([unknown], 8 * 60), isNull);
      // 无法判定已结束：保留该课程以展示节次，而不是谎称已结束
      expect(nextCourseAt([unknown], 8 * 60)?['id'], 'late');
      expect(nextCourseAt([unknown], 23 * 60 + 59)?['id'], 'late');

      // 自定义作息可整体替换；结束表缺项时按每节时长推算
      const custom = PeriodTimetable(
        startTimes: {1: '08:30', 2: '09:30'},
        endTimes: {},
        periodDurationMinutes: 50,
      );
      final cs = CourseSlot.fromCourse(
        {'start_period': 1, 'end_period': 2},
        timetable: custom,
      );
      expect(cs.startMinute, 8 * 60 + 30);
      expect(cs.endMinute, 10 * 60 + 20); // 09:30 + 50
      expect(
        ongoingCourseAt(
          [
            {'start_period': 1, 'end_period': 2},
          ],
          8 * 60 + 40,
          timetable: custom,
        ),
        isNotNull,
      );
      expect(
        ongoingCourseAt(
          [
            {'start_period': 1, 'end_period': 2},
          ],
          10 * 60 + 20,
          timetable: custom,
        ),
        isNull,
      );
    });
  });
}
