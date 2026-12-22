// v1.7 本周视图测试：纯函数（周起始日、条目聚合、跨日班次归属起始日、作业截止时刻、
// 空日折叠数据、班次周期/例外）+ WeekViewPage 组件（空日折叠为一行「无安排」、
// 上一周/下一周/回本周、偏好联动、窄屏高密度不溢出）。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/week_view_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/week_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 锚点：2026-12-23 周三；周一起始的周 = 12-21(一)..12-27(日)；周日起始 = 12-20(日)..12-26(六)。
final DateTime _anchor = DateTime(2026, 12, 23);
const String _termStart = '2026-09-07'; // 2026-12-21 是第 16 周（偶数周）。

List<WeekItem> _items(WeekViewData w, String dateKey) =>
    w.days.firstWhere((d) => d.dateKey == dateKey).items;

List<WeekItem> _ofType(List<WeekItem> items, WeekItemType type) =>
    items.where((i) => i.type == type).toList();

Map<String, dynamic> _course(
  String id, {
  String owner = 'm1',
  Object? weekday = 1,
  String name = '课程',
  Object? startPeriod,
  Object? endPeriod,
  String? startTime,
  String? endTime,
  Object? startWeek,
  Object? endWeek,
  String? parity,
  String? teacher,
  String? location,
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': owner,
      'weekday': weekday,
      'name': name,
      if (startPeriod != null) 'start_period': startPeriod,
      if (endPeriod != null) 'end_period': endPeriod,
      if (startTime != null) 'start_time': startTime,
      if (endTime != null) 'end_time': endTime,
      if (startWeek != null) 'start_week': startWeek,
      if (endWeek != null) 'end_week': endWeek,
      if (parity != null) 'parity': parity,
      if (teacher != null) 'teacher': teacher,
      if (location != null) 'location': location,
    };

void main() {
  group('周起始日与日期工具', () {
    test('weekStartFor：周一起始与周日起始', () {
      // 周三。
      expect(weekStartFor(_anchor, 1), DateTime(2026, 12, 21));
      expect(weekStartFor(_anchor, 7), DateTime(2026, 12, 20));
      // 周一：周一起始落在当天；周日起始落在前一天。
      expect(weekStartFor(DateTime(2026, 12, 21), 1), DateTime(2026, 12, 21));
      expect(weekStartFor(DateTime(2026, 12, 21), 7), DateTime(2026, 12, 20));
      // 周日：周一起始落在 6 天前；周日起始落在当天。
      expect(weekStartFor(DateTime(2026, 12, 27), 1), DateTime(2026, 12, 21));
      expect(weekStartFor(DateTime(2026, 12, 27), 7), DateTime(2026, 12, 27));
      // 带时分秒的锚点按日历日归一。
      expect(
        weekStartFor(DateTime(2026, 12, 23, 23, 59, 59), 1),
        DateTime(2026, 12, 21),
      );
    });

    test('normalizeWeekStartsOn：只接受 7=周日，其余回退 1=周一', () {
      expect(normalizeWeekStartsOn(7), 7);
      expect(normalizeWeekStartsOn(DateTime.sunday), 7);
      expect(normalizeWeekStartsOn(1), 1);
      expect(normalizeWeekStartsOn(null), 1);
      expect(normalizeWeekStartsOn(3), 1);
    });

    test('shiftWeek 跨月/跨年', () {
      expect(shiftWeek(DateTime(2026, 12, 21), 1), DateTime(2026, 12, 28));
      expect(shiftWeek(DateTime(2026, 12, 21), -1), DateTime(2026, 12, 14));
      expect(shiftWeek(DateTime(2026, 12, 28), 1), DateTime(2027, 1, 4));
      expect(shiftWeek(DateTime(2026, 12, 21), 0), DateTime(2026, 12, 21));
    });

    test('parseWeekday：1..7、0=周日、数字字符串、英文/中文星期名', () {
      expect(parseWeekday(1), 1);
      expect(parseWeekday(7), 7);
      expect(parseWeekday(0), 7);
      expect(parseWeekday('3'), 3);
      expect(parseWeekday('0'), 7);
      expect(parseWeekday('MON'), 1);
      expect(parseWeekday('Tuesday'), 2);
      expect(parseWeekday(' 周三 '), 3);
      expect(parseWeekday('星期四'), 4);
      expect(parseWeekday('周五'), 5);
      expect(parseWeekday('周六'), 6);
      expect(parseWeekday('周日'), 7);
      expect(parseWeekday('星期天'), 7);
      expect(parseWeekday(8), isNull);
      expect(parseWeekday(-1), isNull);
      expect(parseWeekday(''), isNull);
      expect(parseWeekday(null), isNull);
      expect(parseWeekday('周八'), isNull);
    });

    test('parseDateOnly：多种日期形态与非法值', () {
      expect(parseDateOnly('2026-12-21'), DateTime(2026, 12, 21));
      expect(parseDateOnly('2026/12/21'), DateTime(2026, 12, 21));
      expect(parseDateOnly('2026-12-21T10:00:00'), DateTime(2026, 12, 21));
      expect(parseDateOnly('2026-12-21 10:00:00'), DateTime(2026, 12, 21));
      expect(parseDateOnly('2026年12月21日'), DateTime(2026, 12, 21));
      expect(parseDateOnly(''), isNull);
      expect(parseDateOnly('not-a-date'), isNull);
      expect(parseDateOnly(null), isNull);
      expect(parseDateOnly('2026-02-30'), isNull);
    });
  });

  group('WeekView 条目聚合', () {
    test('按 weekStart 偏好生成 7 天（周一/周日）', () {
      final mon = buildWeekView(anchor: _anchor, weekStartsOn: 1);
      expect(mon.weekStartsOn, 1);
      expect(mon.weekStart, DateTime(2026, 12, 21));
      expect(mon.weekEnd, DateTime(2026, 12, 27));
      expect(mon.days.length, 7);
      expect(mon.days.first.date.weekday, DateTime.monday);
      expect(mon.days.last.date.weekday, DateTime.sunday);
      expect(
        mon.days.map((d) => d.dateKey).toList(),
        <String>[
          '2026-12-21',
          '2026-12-22',
          '2026-12-23',
          '2026-12-24',
          '2026-12-25',
          '2026-12-26',
          '2026-12-27',
        ],
      );

      final sun = buildWeekView(anchor: _anchor, weekStartsOn: 7);
      expect(sun.weekStartsOn, 7);
      expect(sun.weekStart, DateTime(2026, 12, 20));
      expect(sun.weekEnd, DateTime(2026, 12, 26));
      expect(sun.days.length, 7);
      expect(sun.days.first.date.weekday, DateTime.sunday);
      expect(sun.days.last.date.weekday, DateTime.saturday);
      expect(sun.days.first.dateKey, '2026-12-20');
      expect(sun.days.last.dateKey, '2026-12-26');
    });

    test('本人课程：仅 owner_id==当前成员，weekday 兼容数字/字符串，时间优先显式时刻否则节次', () {
      final w = buildWeekView(
        anchor: _anchor,
        weekStartsOn: 1,
        memberId: 'm1',
        termStartDate: _termStart,
        courses: <Map<String, dynamic>>[
          _course('c1',
              weekday: 1,
              name: '高等数学',
              startPeriod: 1,
              endPeriod: 2,
              teacher: '张老师',
              location: 'A101'),
          _course('c2', owner: 'm2', weekday: 1, name: '别人的课', startTime: '08:00', endTime: '09:00'),
          _course('c3', weekday: '2', name: '大学英语', startTime: '10:00', endTime: '11:30'),
          _course('c4', weekday: '周三', name: '体育', startTime: '14:00'),
          // 第 16 周不在 10..12 周范围内。
          _course('c5', weekday: '3', name: '已结课', startWeek: 10, endWeek: 12, startTime: '16:00', endTime: '17:00'),
          // 第 16 周为偶数周：odd 排除、even 保留。
          _course('c6', weekday: 4, name: '单周实验', parity: 'odd', startPeriod: 5, endPeriod: 6),
          _course('c7', weekday: 4, name: '双周实验', parity: 'even', startPeriod: 5, endPeriod: 6),
          // 周次字段为字符串也兼容。
          _course('c8', weekday: '6', name: '周末选修', startWeek: '1', endWeek: '18', startTime: '09:00', endTime: '10:30'),
        ],
      );

      final mon = _ofType(_items(w, '2026-12-21'), WeekItemType.course);
      expect(mon.map((i) => i.title).toList(), <String>['高等数学']);
      expect(mon.single.timeLabel, '08:00–09:40');
      expect(mon.single.subtitle, '张老师 · A101');
      expect(mon.single.id, 'course-c1');
      expect(mon.single.hasTime, isTrue);

      final tue = _ofType(_items(w, '2026-12-22'), WeekItemType.course);
      expect(tue.map((i) => i.title).toList(), <String>['大学英语']);
      expect(tue.single.timeLabel, '10:00–11:30');

      final wed = _ofType(_items(w, '2026-12-23'), WeekItemType.course);
      expect(wed.map((i) => i.title).toList(), <String>['体育']);
      expect(wed.single.timeLabel, '14:00');

      final thu = _ofType(_items(w, '2026-12-24'), WeekItemType.course);
      expect(thu.map((i) => i.title).toList(), <String>['双周实验']);
      expect(thu.single.timeLabel, '14:00–15:40');

      final sat = _ofType(_items(w, '2026-12-26'), WeekItemType.course);
      expect(sat.map((i) => i.title).toList(), <String>['周末选修']);

      // 所有条里绝不出现别人的课与未开课课程。
      final allTitles = w.days.expand((d) => d.items).map((i) => i.title).toList();
      expect(allTitles.contains('别人的课'), isFalse);
      expect(allTitles.contains('已结课'), isFalse);
      expect(allTitles.contains('单周实验'), isFalse);
      expect(_ofType(w.days.expand((d) => d.items).toList(), WeekItemType.course).length, 5);
    });

    test('memberId 为空时不展示任何课程（不泄漏全部课程）', () {
      final w = buildWeekView(
        anchor: _anchor,
        memberId: null,
        courses: <Map<String, dynamic>>[
          _course('c1', weekday: 1, name: '高等数学', startPeriod: 1, endPeriod: 2),
        ],
      );
      expect(w.isEmpty, isTrue);
      expect(_ofType(w.days.expand((d) => d.items).toList(), WeekItemType.course), isEmpty);

      final blank = buildWeekView(
        anchor: _anchor,
        memberId: '  ',
        courses: <Map<String, dynamic>>[
          _course('c1', owner: '', weekday: 1, name: '无主课程', startPeriod: 1),
        ],
      );
      expect(blank.isEmpty, isTrue);
    });

    test('待办：仅未完成且 due_date 落在该天；完成/取消/已删除/无日期排除', () {
      final w = buildWeekView(
        anchor: _anchor,
        todos: <Map<String, dynamic>>[
          <String, dynamic>{'id': 't1', 'title': '交水费', 'due_date': '2026-12-22'},
          <String, dynamic>{'id': 't2', 'title': '已完成待办', 'due_date': '2026-12-22', 'is_completed': 1},
          <String, dynamic>{'id': 't3', 'title': '取消的待办', 'due_date': '2026-12-22', 'status': 'cancelled'},
          <String, dynamic>{'id': 't4', 'title': '已删除待办', 'due_date': '2026-12-22', 'deleted_at': '2026-12-20T08:00:00'},
          <String, dynamic>{'id': 't5', 'title': '无日期待办'},
          <String, dynamic>{'id': 't6', 'title': '下周待办', 'due_date': '2026-12-30'},
          <String, dynamic>{'id': 't7', 'title': '带时刻待办', 'due_date': '2026-12-23', 'due_time': '18:30', 'is_top_focus': 1},
          <String, dynamic>{'id': 't8', 'title': '布尔完成待办', 'due_date': '2026-12-24', 'done': true},
          <String, dynamic>{'id': 't9', 'title': '状态完成待办', 'due_date': '2026-12-24', 'status': 'done'},
        ],
      );
      final tue = _ofType(_items(w, '2026-12-22'), WeekItemType.todo);
      expect(tue.map((i) => i.title).toList(), <String>['交水费']);
      expect(tue.single.timeLabel, '');
      expect(tue.single.subtitle, '');
      expect(tue.single.id, 'todo-t1');
      expect(tue.single.sortMinutes, WeekItem.noTimeSortMinutes);

      final wed = _ofType(_items(w, '2026-12-23'), WeekItemType.todo);
      expect(wed.single.timeLabel, '18:30');
      expect(wed.single.subtitle, '重点待办');

      expect(_ofType(_items(w, '2026-12-24'), WeekItemType.todo), isEmpty);

      final allTodoTitles = _ofType(w.days.expand((d) => d.items).toList(), WeekItemType.todo).map((i) => i.title).toSet();
      expect(allTodoTitles, <String>{'交水费', '带时刻待办'});
    });

    test('作业：按 due_date 归日；有 due_time 显示 HH:mm，无则空；副标题含课程名与提交状态', () {
      final w = buildWeekView(
        anchor: _anchor,
        courses: <Map<String, dynamic>>[
          _course('c1', owner: 'm9', weekday: 1, name: '线性代数'),
        ],
        homework: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'h1', 'title': '线代作业5', 'course_id': 'c1', 'due_date': '2026-12-24', 'due_time': '23:59'},
          <String, dynamic>{'id': 'h2', 'title': '读书笔记', 'due_date': '2026-12-24'},
          <String, dynamic>{'id': 'h3', 'title': '已提交的作业', 'course_id': 'c1', 'due_date': '2026-12-25', 'due_time': '12:00', 'submit_status': 'submitted'},
          <String, dynamic>{'id': 'h4', 'title': '下周作业', 'due_date': '2027-01-04', 'due_time': '09:00'},
          <String, dynamic>{'id': 'h5', 'title': '已删除作业', 'due_date': '2026-12-24', 'deleted_at': '2026-12-20T08:00:00'},
        ],
      );

      final thu = _ofType(_items(w, '2026-12-24'), WeekItemType.homework);
      expect(thu.map((i) => i.title).toList(), <String>['线代作业5', '读书笔记']);
      final h1 = thu.firstWhere((i) => i.id == 'homework-h1');
      expect(h1.timeLabel, '23:59');
      expect(h1.hasTime, isTrue);
      expect(h1.sortMinutes, 23 * 60 + 59);
      expect(h1.subtitle, '线性代数');
      final h2 = thu.firstWhere((i) => i.id == 'homework-h2');
      expect(h2.timeLabel, '');
      expect(h2.hasTime, isFalse);
      expect(h2.subtitle, '');
      // 23:59 的作业排在无时刻作业之前。
      expect(thu.indexOf(h1), lessThan(thu.indexOf(h2)));

      final fri = _ofType(_items(w, '2026-12-25'), WeekItemType.homework);
      expect(fri.single.timeLabel, '12:00');
      expect(fri.single.subtitle, '线性代数 · 已提交');
      expect(fri.single.typeLabel, '作业');

      final allHomework = _ofType(w.days.expand((d) => d.items).toList(), WeekItemType.homework);
      expect(allHomework.map((i) => i.title).toSet(), <String>{'线代作业5', '读书笔记', '已提交的作业'});
    });

    test('考试：exam_date + name，可选 start_time', () {
      final w = buildWeekView(
        anchor: _anchor,
        exams: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'e1', 'name': '概率论期末', 'exam_date': '2026-12-25', 'start_time': '09:00', 'notes': '闭卷'},
          <String, dynamic>{'id': 'e2', 'name': '无时刻考试', 'exam_date': '2026-12-26'},
          <String, dynamic>{'id': 'e3', 'name': '无效日期考试', 'exam_date': 'bad'},
        ],
      );
      final fri = _ofType(_items(w, '2026-12-25'), WeekItemType.exam);
      expect(fri.single.id, 'exam-e1');
      expect(fri.single.title, '概率论期末');
      expect(fri.single.timeLabel, '09:00');
      expect(fri.single.subtitle, '闭卷');
      expect(fri.single.typeLabel, '考试');
      final sat = _ofType(_items(w, '2026-12-26'), WeekItemType.exam);
      expect(sat.single.timeLabel, '');
      expect(_ofType(w.days.expand((d) => d.items).toList(), WeekItemType.exam).length, 2);
    });

    test('家庭事件：有 event_date 的当日事件 + repeat_yearly 年度重复事件', () {
      final w = buildWeekView(
        anchor: _anchor,
        events: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'ev1', 'title': '家庭聚餐', 'event_date': '2026-12-26', 'start_time': '18:00', 'notes': '外婆家'},
          <String, dynamic>{'id': 'ev2', 'title': '妈妈生日', 'event_date': '2024-12-22', 'repeat_yearly': '1'},
          <String, dynamic>{'id': 'ev3', 'title': '去年的活动', 'event_date': '2025-12-23'},
          <String, dynamic>{'id': 'ev4', 'title': '未开始的年度事件', 'event_date': '2028-12-24', 'repeat_yearly': true},
          <String, dynamic>{'id': 'ev5', 'title': '无日期事件'},
          <String, dynamic>{'id': 'ev6', 'title': '已删除事件', 'event_date': '2026-12-26', 'deleted_at': '2026-12-01T00:00:00'},
        ],
      );
      final sat = _ofType(_items(w, '2026-12-26'), WeekItemType.event);
      expect(sat.map((i) => i.title).toList(), <String>['家庭聚餐']);
      expect(sat.single.timeLabel, '18:00');
      expect(sat.single.subtitle, '外婆家');
      expect(sat.single.id, 'event-ev1');
      expect(sat.single.typeLabel, '事件');

      final tue = _ofType(_items(w, '2026-12-22'), WeekItemType.event);
      expect(tue.map((i) => i.title).toList(), <String>['妈妈生日']);
      expect(tue.single.timeLabel, '');

      final wed = _ofType(_items(w, '2026-12-23'), WeekItemType.event);
      expect(wed, isEmpty, reason: '非重复的往年事件不应出现');
      expect(_ofType(_items(w, '2026-12-24'), WeekItemType.event), isEmpty,
          reason: '尚未到起始年份的年度事件不应出现');
      expect(_ofType(w.days.expand((d) => d.items).toList(), WeekItemType.event).length, 2);
    });

    test('同年同日重复事件与当天多类型条目混合排序：按时刻升序，无时刻排最后，同刻按类型再按标题', () {
      final w = buildWeekView(
        anchor: _anchor,
        memberId: 'm1',
        termStartDate: _termStart,
        courses: <Map<String, dynamic>>[
          _course('c1', weekday: 1, name: '早八课', startTime: '08:00', endTime: '09:40'),
          _course('c2', weekday: 1, name: '晚课', startTime: '19:00', endTime: '20:40'),
        ],
        todos: <Map<String, dynamic>>[
          <String, dynamic>{'id': 't1', 'title': '周一待办', 'due_date': '2026-12-21'},
          <String, dynamic>{'id': 't2', 'title': '晨跑打卡', 'due_date': '2026-12-21', 'due_time': '08:00'},
        ],
        homework: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'h1', 'title': '周一作业', 'due_date': '2026-12-21', 'due_time': '08:00'},
        ],
        exams: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'e1', 'name': '周一考试', 'exam_date': '2026-12-21', 'start_time': '10:00'},
        ],
        events: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'ev1', 'title': '周一聚餐', 'event_date': '2026-12-21', 'start_time': '19:00'},
        ],
      );
      final mon = _items(w, '2026-12-21');
      expect(mon.map((i) => i.title).toList(), <String>[
        // 08:00 同刻：课程(rank0) → 作业(rank3) → 待办(rank4)
        '早八课',
        '周一作业',
        '晨跑打卡',
        // 10:00 考试
        '周一考试',
        // 19:00 同刻：课程(rank0) → 事件(rank5)
        '晚课',
        '周一聚餐',
        // 无时刻待办排最后
        '周一待办',
      ]);
      expect(mon.map((i) => i.sortMinutes).toList(), <int>[
        480,
        480,
        480,
        600,
        19 * 60,
        19 * 60,
        WeekItem.noTimeSortMinutes,
      ]);
      expect(mon.map((i) => i.sortMinutes).toList(), orderedEquals(mon.map((i) => i.sortMinutes).toList()..sort()));
    });

    test('空日：无条目即 isEmpty；统计 busyDayCount / itemCount / isEmpty', () {
      final w = buildWeekView(
        anchor: _anchor,
        weekStartsOn: 1,
        todos: <Map<String, dynamic>>[
          <String, dynamic>{'id': 't1', 'title': '只有周三有安排', 'due_date': '2026-12-23'},
          <String, dynamic>{'id': 't2', 'title': '周三第二项', 'due_date': '2026-12-23', 'due_time': '09:00'},
        ],
      );
      expect(w.days.length, 7);
      expect(w.busyDayCount, 1);
      expect(w.itemCount, 2);
      expect(w.isEmpty, isFalse);
      expect(w.days.where((d) => d.isEmpty).map((d) => d.dateKey).toList(), <String>[
        '2026-12-21',
        '2026-12-22',
        '2026-12-24',
        '2026-12-25',
        '2026-12-26',
        '2026-12-27',
      ]);
      expect(w.days.firstWhere((d) => d.dateKey == '2026-12-23').isEmpty, isFalse);

      final empty = buildWeekView(anchor: _anchor);
      expect(empty.isEmpty, isTrue);
      expect(empty.itemCount, 0);
      expect(empty.busyDayCount, 0);
      expect(empty.days.every((d) => d.isEmpty), isTrue);
      expect(empty.days.length, 7);
    });
  });

  group('班次展开：周期 / 起始日 / 跨日归属起始日', () {
    Map<String, dynamic> nightTemplate() => <String, dynamic>{
          'id': 't-night',
          'name': '夜班',
          'start_time': '22:00',
          'end_time': '06:00',
          'cross_day': 1,
          'start_date': '2026-12-21',
          'cycle_days': 7,
          'is_active': 1,
          'color': '#123456',
        };

    test('跨日班次只出现在起始日：22:00–次日06:00，时长 8 小时', () {
      final mon = expandShiftsForDate(date: DateTime(2026, 12, 21), templates: <Map<String, dynamic>>[nightTemplate()]);
      expect(mon.length, 1);
      final s = mon.single;
      expect(s.templateId, 't-night');
      expect(s.title, '夜班');
      expect(s.date, DateTime(2026, 12, 21));
      expect(s.startMinutes, 22 * 60);
      expect(s.endMinutes, 6 * 60);
      expect(s.crossDay, isTrue);
      expect(s.timeLabel, '22:00–次日06:00');
      expect(s.startText, '22:00');
      expect(s.endText, '06:00');
      expect(s.durationMinutes, 480);
      expect(s.absoluteStart, 22 * 60);
      expect(s.absoluteEnd, 24 * 60 + 6 * 60);
      expect(s.isException, isFalse);
      expect(s.note, '');
      expect(s.color, '#123456');

      // 次日（周二）不再出现。
      expect(expandShiftsForDate(date: DateTime(2026, 12, 22), templates: <Map<String, dynamic>>[nightTemplate()]), isEmpty);
      // 下周一再次出现。
      final nextMon = expandShiftsForDate(date: DateTime(2026, 12, 28), templates: <Map<String, dynamic>>[nightTemplate()]);
      expect(nextMon.length, 1);
      expect(nextMon.single.date, DateTime(2026, 12, 28));
    });

    test('未标 cross_day 但结束时刻<=开始时刻，同样视为跨日', () {
      final tpl = <String, dynamic>{
        'id': 't1',
        'name': '大夜',
        'start_time': '20:00',
        'end_time': '04:00',
        'start_date': '2026-12-21',
        'cycle_days': 7,
      };
      final list = expandShiftsForDate(date: DateTime(2026, 12, 21), templates: <Map<String, dynamic>>[tpl]);
      expect(list.single.crossDay, isTrue);
      expect(list.single.timeLabel, '20:00–次日04:00');
      expect(list.single.durationMinutes, 480);
      // 同名同日的结束日归属次日的班次不应生成。
      expect(expandShiftsForDate(date: DateTime(2026, 12, 22), templates: <Map<String, dynamic>>[tpl]), isEmpty);
    });

    test('白班 08:00–16:00 不跨日', () {
      final tpl = <String, dynamic>{
        'id': 't-day',
        'name': '白班',
        'start_time': '08:00',
        'end_time': '16:00',
        'start_date': '2026-12-21',
        'cycle_days': 7,
      };
      final list = expandShiftsForDate(date: DateTime(2026, 12, 21), templates: <Map<String, dynamic>>[tpl]);
      expect(list.single.crossDay, isFalse);
      expect(list.single.timeLabel, '08:00–16:00');
      expect(list.single.durationMinutes, 480);
    });

    test('cycle_days / start_date：间隔 2 天轮转、起始日前不展开、停用模板不展开', () {
      final tpl = <String, dynamic>{
        'id': 't2',
        'name': '轮转班',
        'start_time': '09:00',
        'end_time': '17:00',
        'start_date': '2026-12-21',
        'cycle_days': 2,
        'is_active': 1,
      };
      final week = expandShiftsInRange(
        start: DateTime(2026, 12, 21),
        endInclusive: DateTime(2026, 12, 27),
        templates: <Map<String, dynamic>>[tpl],
      );
      expect(week.map((s) => s.date).toList(), <DateTime>[
        DateTime(2026, 12, 21),
        DateTime(2026, 12, 23),
        DateTime(2026, 12, 25),
        DateTime(2026, 12, 27),
      ]);
      // 起始日之前不出现。
      expect(expandShiftsForDate(date: DateTime(2026, 12, 20), templates: <Map<String, dynamic>>[tpl]), isEmpty);
      expect(expandShiftsForDate(date: DateTime(2026, 12, 19), templates: <Map<String, dynamic>>[tpl]), isEmpty);
      // 下一周期：12-29 命中（diff = 8）。
      expect(expandShiftsForDate(date: DateTime(2026, 12, 29), templates: <Map<String, dynamic>>[tpl]).length, 1);
      expect(expandShiftsForDate(date: DateTime(2026, 12, 28), templates: <Map<String, dynamic>>[tpl]), isEmpty);

      // 停用。
      final off = <String, dynamic>{...tpl, 'is_active': 0};
      expect(expandShiftsInRange(start: DateTime(2026, 12, 21), endInclusive: DateTime(2026, 12, 27), templates: <Map<String, dynamic>>[off]), isEmpty);
      final offBool = <String, dynamic>{...tpl, 'is_active': false};
      expect(expandShiftsInRange(start: DateTime(2026, 12, 21), endInclusive: DateTime(2026, 12, 27), templates: <Map<String, dynamic>>[offBool]), isEmpty);

      // 已删除。
      final deleted = <String, dynamic>{...tpl, 'deleted_at': '2026-12-01T00:00:00'};
      expect(expandShiftsInRange(start: DateTime(2026, 12, 21), endInclusive: DateTime(2026, 12, 27), templates: <Map<String, dynamic>>[deleted]), isEmpty);
    });

    test('cycle_days 缺省/非法回退 7；start_date 缺失/非法不展开；脏时刻跳过', () {
      List<ShiftOccurrence> on(DateTime d, Map<String, dynamic> tpl) =>
          expandShiftsForDate(date: d, templates: <Map<String, dynamic>>[tpl]);
      final base = <String, dynamic>{
        'id': 't3',
        'name': '周班',
        'start_time': '09:00',
        'end_time': '17:00',
        'start_date': '2026-12-21',
      };
      // 无 cycle_days → 7 天周期。
      expect(on(DateTime(2026, 12, 21), base).length, 1);
      expect(on(DateTime(2026, 12, 22), base), isEmpty);
      expect(on(DateTime(2026, 12, 28), base).length, 1);
      // cycle_days 非法/0 → 7。
      for (final bad in <Object>['abc', 0, -3, '']) {
        final tpl = <String, dynamic>{...base, 'cycle_days': bad};
        expect(on(DateTime(2026, 12, 21), tpl).length, 1, reason: 'cycle_days=$bad');
        expect(on(DateTime(2026, 12, 22), tpl), isEmpty, reason: 'cycle_days=$bad');
      }
      // 数字字符串可解析为周期。
      final strCycle = <String, dynamic>{...base, 'cycle_days': '3'};
      expect(on(DateTime(2026, 12, 24), strCycle).length, 1);
      expect(on(DateTime(2026, 12, 23), strCycle), isEmpty);

      // 无 start_date。
      final noStart = <String, dynamic>{...base}..remove('start_date');
      expect(on(DateTime(2026, 12, 21), noStart), isEmpty);
      final badStart = <String, dynamic>{...base, 'start_date': 'oops'};
      expect(on(DateTime(2026, 12, 21), badStart), isEmpty);

      // 脏时刻：无结束时刻 / 无开始时刻 / 非法字符串。
      final noEnd = <String, dynamic>{...base}..remove('end_time');
      expect(on(DateTime(2026, 12, 21), noEnd), isEmpty);
      final noStartTime = <String, dynamic>{...base}..remove('start_time');
      expect(on(DateTime(2026, 12, 21), noStartTime), isEmpty);
      final badClock = <String, dynamic>{...base, 'start_time': '25:99'};
      expect(on(DateTime(2026, 12, 21), badClock), isEmpty);
    });

    test('同一天多个班次按开始时刻排序', () {
      final list = expandShiftsForDate(
        date: DateTime(2026, 12, 21),
        templates: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'n', 'name': '夜班', 'start_time': '22:00', 'end_time': '06:00', 'start_date': '2026-12-21', 'cycle_days': 1},
          <String, dynamic>{'id': 'd', 'name': '白班', 'start_time': '08:00', 'end_time': '16:00', 'start_date': '2026-12-21', 'cycle_days': 1},
          <String, dynamic>{'id': 'e', 'name': '晚班', 'start_time': '14:00', 'end_time': '22:00', 'start_date': '2026-12-21', 'cycle_days': 1},
        ],
      );
      expect(list.map((s) => s.title).toList(), <String>['白班', '晚班', '夜班']);
    });
  });

  group('班次例外：cancel / override / swap', () {
    // 白班：每周一 08:00–16:00，2026-12-21 起。
    Map<String, dynamic> dayTemplate() => <String, dynamic>{
          'id': 't-day',
          'name': '白班',
          'start_time': '08:00',
          'end_time': '16:00',
          'start_date': '2026-12-21',
          'cycle_days': 7,
          'is_active': 1,
        };
    Map<String, dynamic> ex(String id, String date, String kind, {Map<String, dynamic> extra = const <String, dynamic>{}}) => <String, dynamic>{
          'id': id,
          'template_id': 't-day',
          'date': date,
          'kind': kind,
          ...extra,
        };
    List<ShiftOccurrence> on(DateTime date, List<Map<String, dynamic>> exceptions) => expandShiftsForDate(
          date: date,
          templates: <Map<String, dynamic>>[dayTemplate()],
          exceptions: exceptions,
        );

    test('cancel：当天班次取消；非计划日的 cancel 无效果', () {
      final exceptions = <Map<String, dynamic>>[ex('e1', '2026-12-28', 'cancel')];
      expect(on(DateTime(2026, 12, 28), exceptions), isEmpty);
      // 未被取消的周一照常。
      expect(on(DateTime(2026, 12, 21), exceptions).single.timeLabel, '08:00–16:00');
      expect(on(DateTime(2027, 1, 4), exceptions).single.timeLabel, '08:00–16:00');
      // 非计划日 cancel 不影响相邻计划日。
      final offDayCancel = <Map<String, dynamic>>[ex('e2', '2026-12-22', 'cancel')];
      expect(on(DateTime(2026, 12, 21), offDayCancel).length, 1);
    });

    test('override：用 override_start/override_end 替换时段，仅影响当天；缺省字段沿用模板', () {
      final exceptions = <Map<String, dynamic>>[
        ex('e1', '2027-01-04', 'override', extra: <String, dynamic>{'override_start': '10:00', 'override_end': '18:00', 'note': '上午培训'}),
      ];
      final s = on(DateTime(2027, 1, 4), exceptions).single;
      expect(s.startMinutes, 10 * 60);
      expect(s.endMinutes, 18 * 60);
      expect(s.timeLabel, '10:00–18:00');
      expect(s.crossDay, isFalse);
      expect(s.isException, isTrue);
      expect(s.exceptionKind, 'override');
      expect(s.note, '上午培训');
      // 前后周不受影响。
      expect(on(DateTime(2026, 12, 28), exceptions).single.timeLabel, '08:00–16:00');
      expect(on(DateTime(2027, 1, 11), exceptions).single.timeLabel, '08:00–16:00');
      expect(on(DateTime(2027, 1, 11), exceptions).single.isException, isFalse);

      // 只改结束时刻 → 开始沿用模板。
      final onlyEnd = <Map<String, dynamic>>[
        ex('e2', '2027-01-11', 'override', extra: <String, dynamic>{'override_end': '12:00'}),
      ];
      expect(on(DateTime(2027, 1, 11), onlyEnd).single.timeLabel, '08:00–12:00');
      // 只改开始时刻 → 结束沿用模板。
      final onlyStart = <Map<String, dynamic>>[
        ex('e3', '2027-01-18', 'override', extra: <String, dynamic>{'override_start': '09:30'}),
      ];
      expect(on(DateTime(2027, 1, 18), onlyStart).single.timeLabel, '09:30–16:00');
      // 只有备注没有替代时段 → 时段沿用模板，备注保留。
      final noteOnly = <Map<String, dynamic>>[
        ex('e4', '2027-01-25', 'override', extra: <String, dynamic>{'note': '仅备注'}),
      ];
      final s2 = on(DateTime(2027, 1, 25), noteOnly).single;
      expect(s2.timeLabel, '08:00–16:00');
      expect(s2.note, '仅备注');
      expect(s2.isException, isTrue);
    });

    test('swap：备注 + 可选替代时段；无替代时段保留模板时段', () {
      final noTime = <Map<String, dynamic>>[
        ex('e1', '2027-02-01', 'swap', extra: <String, dynamic>{'note': '和小李换班'}),
      ];
      final s1 = on(DateTime(2027, 2, 1), noTime).single;
      expect(s1.timeLabel, '08:00–16:00');
      expect(s1.isException, isTrue);
      expect(s1.exceptionKind, 'swap');
      expect(s1.note, '和小李换班');

      final withTime = <Map<String, dynamic>>[
        ex('e2', '2027-02-08', 'swap', extra: <String, dynamic>{'override_start': '07:00', 'override_end': '15:00', 'note': '早班顶岗'}),
      ];
      final s2 = on(DateTime(2027, 2, 8), withTime).single;
      expect(s2.timeLabel, '07:00–15:00');
      expect(s2.note, '早班顶岗');
      expect(s2.exceptionKind, 'swap');
      expect(on(DateTime(2027, 2, 15), withTime).single.timeLabel, '08:00–16:00');
    });

    test('override 成跨日：按替换后时段判定跨日，且次日不重复', () {
      final exceptions = <Map<String, dynamic>>[
        ex('e1', '2027-03-01', 'override', extra: <String, dynamic>{'override_start': '23:00', 'override_end': '05:00', 'note': '顶大夜'}),
      ];
      final s = on(DateTime(2027, 3, 1), exceptions).single;
      expect(s.crossDay, isTrue);
      expect(s.timeLabel, '23:00–次日05:00');
      expect(s.durationMinutes, 360);
      expect(on(DateTime(2027, 3, 2), exceptions), isEmpty);
      // 跨日替换也把原本白班的 cross_day 语义覆盖掉；下周模板仍不跨日。
      expect(on(DateTime(2027, 3, 8), exceptions).single.crossDay, isFalse);
    });

    test('非计划日：override/swap 带完整替代时段才补班；cancel 与不完整时段不补', () {
      final addShift = <Map<String, dynamic>>[
        ex('e1', '2026-12-23', 'swap', extra: <String, dynamic>{'override_start': '09:00', 'override_end': '13:00', 'note': '临时顶班'}),
      ];
      final add = on(DateTime(2026, 12, 23), addShift);
      expect(add.length, 1);
      expect(add.single.timeLabel, '09:00–13:00');
      expect(add.single.isException, isTrue);
      expect(add.single.exceptionKind, 'swap');
      expect(add.single.note, '临时顶班');
      expect(add.single.date, DateTime(2026, 12, 23));

      // 不完整的替代时段不补班。
      final incomplete = <Map<String, dynamic>>[
        ex('e2', '2026-12-24', 'override', extra: <String, dynamic>{'override_start': '09:00'}),
      ];
      expect(on(DateTime(2026, 12, 24), incomplete), isEmpty);

      // 非计划日 cancel 不补班。
      final cancel = <Map<String, dynamic>>[ex('e3', '2026-12-25', 'cancel')];
      expect(on(DateTime(2026, 12, 25), cancel), isEmpty);

      // 非计划日 swap 仅备注不补班。
      final noteOnly = <Map<String, dynamic>>[
        ex('e4', '2026-12-26', 'swap', extra: <String, dynamic>{'note': '只是备注'}),
      ];
      expect(on(DateTime(2026, 12, 26), noteOnly), isEmpty);
    });

    test('已删除例外忽略；同一天多条例外取最后一条；缺省 kind 视为 override', () {
      // 已删除的 cancel 不生效。
      final deleted = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'e1', 'template_id': 't-day', 'date': '2026-12-28', 'kind': 'cancel', 'deleted_at': '2026-12-01T00:00:00'},
      ];
      expect(on(DateTime(2026, 12, 28), deleted).single.timeLabel, '08:00–16:00');

      // 先 cancel 后 override → 后者生效。
      final lastWins = <Map<String, dynamic>>[
        ex('e1', '2027-01-04', 'cancel'),
        ex('e2', '2027-01-04', 'override', extra: <String, dynamic>{'override_start': '11:00', 'override_end': '19:00'}),
      ];
      final s = on(DateTime(2027, 1, 4), lastWins).single;
      expect(s.timeLabel, '11:00–19:00');
      expect(s.isException, isTrue);
      // 反过来先 override 后 cancel → 取消。
      final cancelWins = <Map<String, dynamic>>[
        ex('e1', '2027-01-04', 'override', extra: <String, dynamic>{'override_start': '11:00', 'override_end': '19:00'}),
        ex('e2', '2027-01-04', 'cancel'),
      ];
      expect(on(DateTime(2027, 1, 4), cancelWins), isEmpty);

      // 缺省 kind（空/缺键）按 override 处理。
      final noKind = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'e1', 'template_id': 't-day', 'date': '2027-01-11', 'override_start': '12:00', 'override_end': '20:00'},
      ];
      final s2 = on(DateTime(2027, 1, 11), noKind).single;
      expect(s2.timeLabel, '12:00–20:00');
      expect(s2.isException, isTrue);

      // 别的模板 id / 无 template_id / 已删除例外的脏数据被忽略。
      final others = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'x1', 'template_id': 'other', 'date': '2027-01-18', 'kind': 'cancel'},
        <String, dynamic>{'id': 'x2', 'date': '2027-01-18', 'kind': 'cancel'},
      ];
      expect(on(DateTime(2027, 1, 18), others).single.timeLabel, '08:00–16:00');
    });

    test('日期字段带时间的例外同样按日历日命中', () {
      final exceptions = <Map<String, dynamic>>[
        ex('e1', '2026-12-28T00:00:00', 'cancel'),
      ];
      expect(on(DateTime(2026, 12, 28), exceptions), isEmpty);
    });
  });

  group('buildWeekView 班次集成（跨日归属起始日 + 例外）', () {
    Map<String, dynamic> nightTemplate() => <String, dynamic>{
          'id': 't-night',
          'name': '夜班',
          'start_time': '22:00',
          'end_time': '06:00',
          'cross_day': 1,
          'start_date': '2026-12-21',
          'cycle_days': 7,
          'is_active': 1,
        };
    Map<String, dynamic> dayTemplate() => <String, dynamic>{
          'id': 't-day',
          'name': '白班',
          'start_time': '08:00',
          'end_time': '16:00',
          'start_date': '2026-12-21',
          'cycle_days': 7,
          'is_active': 1,
        };

    test('夜班周：周一 22:00–次日06:00，全周只出现 1 次，周二不重复', () {
      final w = buildWeekView(
        anchor: _anchor,
        weekStartsOn: 1,
        shiftTemplates: <Map<String, dynamic>>[nightTemplate()],
      );
      expect(w.itemCount, 1);
      expect(w.busyDayCount, 1);
      final mon = _ofType(_items(w, '2026-12-21'), WeekItemType.shift);
      expect(mon.length, 1);
      final item = mon.single;
      expect(item.id, 'shift-t-night-2026-12-21');
      expect(item.title, '夜班');
      expect(item.timeLabel, '22:00–次日06:00');
      expect(item.subtitle, '');
      expect(item.sortMinutes, 22 * 60);
      expect(item.hasTime, isTrue);
      expect(item.typeLabel, '班次');
      expect(item.raw['template_id'], 't-night');
      expect(item.raw['date'], '2026-12-21');
      expect(item.raw['start_time'], '22:00');
      expect(item.raw['end_time'], '06:00');
      expect(item.raw['cross_day'], 1);
      // 整周只有 1 条班次（不会在周二再出现）。
      expect(_ofType(w.days.expand((d) => d.items).toList(), WeekItemType.shift).length, 1);
      for (final key in <String>['2026-12-22', '2026-12-23', '2026-12-24', '2026-12-25', '2026-12-26', '2026-12-27']) {
        expect(_ofType(_items(w, key), WeekItemType.shift), isEmpty, reason: key);
      }
      expect(w.days.firstWhere((d) => d.dateKey == '2026-12-22').isEmpty, isTrue);

      // 周日起始的同一周：12-20..12-26 仍只在周一出现（12-21），周日 12-27 不属于该周。
      final sunWeek = buildWeekView(
        anchor: _anchor,
        weekStartsOn: 7,
        shiftTemplates: <Map<String, dynamic>>[nightTemplate()],
      );
      final sunShifts = _ofType(sunWeek.days.expand((d) => d.items).toList(), WeekItemType.shift);
      expect(sunShifts.length, 1);
      final sunDay = sunWeek.days.firstWhere((d) => d.items.isNotEmpty);
      expect(sunDay.dateKey, '2026-12-21');
    });

    test('例外集成：cancel 不出现；override/swap 显示调整后的时刻与中文说明', () {
      // 第 1 周：12-21 正常。
      final w1 = buildWeekView(
        anchor: DateTime(2026, 12, 21),
        weekStartsOn: 1,
        shiftTemplates: <Map<String, dynamic>>[dayTemplate()],
      );
      expect(_items(w1, '2026-12-21').single.title, '白班');
      expect(_items(w1, '2026-12-21').single.timeLabel, '08:00–16:00');
      expect(_items(w1, '2026-12-21').single.subtitle, '');

      // 12-28 取消。
      final cancel = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'e1', 'template_id': 't-day', 'date': '2026-12-28', 'kind': 'cancel'},
      ];
      final w2 = buildWeekView(
        anchor: DateTime(2026, 12, 28),
        weekStartsOn: 1,
        shiftTemplates: <Map<String, dynamic>>[dayTemplate()],
        shiftExceptions: cancel,
      );
      expect(w2.isEmpty, isTrue);
      expect(w2.days.every((d) => d.isEmpty), isTrue);

      // 2027-01-04 调班 10:00–18:00。
      final override = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'e2',
          'template_id': 't-day',
          'date': '2027-01-04',
          'kind': 'override',
          'override_start': '10:00',
          'override_end': '18:00',
          'note': '调班备注',
        },
      ];
      final w3 = buildWeekView(
        anchor: DateTime(2027, 1, 4),
        shiftTemplates: <Map<String, dynamic>>[dayTemplate()],
        shiftExceptions: override,
      );
      final o = _ofType(_items(w3, '2027-01-04'), WeekItemType.shift).single;
      expect(o.timeLabel, '10:00–18:00');
      expect(o.subtitle, '调班：调班备注');
      expect(o.sortMinutes, 10 * 60);
      expect(o.raw['start_time'], '10:00');
      expect(o.raw['end_time'], '18:00');
      expect(o.raw['cross_day'], 0);
      expect(o.raw['note'], '调班备注');
      // 下一周恢复模板。
      final w4 = buildWeekView(
        anchor: DateTime(2027, 1, 11),
        shiftTemplates: <Map<String, dynamic>>[dayTemplate()],
        shiftExceptions: override,
      );
      expect(_ofType(_items(w4, '2027-01-11'), WeekItemType.shift).single.timeLabel, '08:00–16:00');

      // 2027-01-18 换班（仅备注）。
      final swap = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'e3',
          'template_id': 't-day',
          'date': '2027-01-18',
          'kind': 'swap',
          'note': '和小李换班',
        },
      ];
      final w5 = buildWeekView(
        anchor: DateTime(2027, 1, 18),
        shiftTemplates: <Map<String, dynamic>>[dayTemplate()],
        shiftExceptions: swap,
      );
      final sw = _ofType(_items(w5, '2027-01-18'), WeekItemType.shift).single;
      expect(sw.timeLabel, '08:00–16:00');
      expect(sw.subtitle, '换班：和小李换班');

      // 非计划日的临时顶班在周视图里补出，并带「换班：」前缀。
      final extra = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'e4',
          'template_id': 't-day',
          'date': '2027-01-20',
          'kind': 'swap',
          'override_start': '09:00',
          'override_end': '13:00',
          'note': '临时顶班',
        },
      ];
      final w6 = buildWeekView(
        anchor: DateTime(2027, 1, 18),
        shiftTemplates: <Map<String, dynamic>>[dayTemplate()],
        shiftExceptions: extra,
      );
      expect(w6.busyDayCount, 2, reason: '周一白班 + 周三临时顶班');
      final extraItem = _ofType(_items(w6, '2027-01-20'), WeekItemType.shift).single;
      expect(extraItem.timeLabel, '09:00–13:00');
      expect(extraItem.subtitle, '换班：临时顶班');
    });
  });

  group('WeekViewPage 组件', () {
    AppState makeState({
      int weekStartsOn = 7,
      bool withItems = true,
    }) {
      final s = AppState();
      s.currentMember = <String, dynamic>{'id': 'm1', 'name': '阿澈', 'role': 'member'};
      s.termStartDate = _termStart;
      s.memberSettings = <String, dynamic>{
        'home_json': jsonEncode(<String, dynamic>{'week_starts_on': weekStartsOn}),
      };
      if (withItems) {
        s.courses = <Map<String, dynamic>>[
          _course('c1', weekday: 1, name: '高等数学', startTime: '08:00', endTime: '09:40'),
          _course('c2', owner: 'm2', weekday: 1, name: '别人的课', startTime: '10:00', endTime: '11:00'),
          _course('c3', weekday: 1, name: '线性代数', startPeriod: 3, endPeriod: 4),
        ];
        s.homework = <Map<String, dynamic>>[
          <String, dynamic>{'id': 'h1', 'title': '线代作业5', 'due_date': '2026-12-24', 'due_time': '23:59'},
          <String, dynamic>{'id': 'h2', 'title': '读书笔记', 'due_date': '2026-12-24'},
        ];
        s.exams = <Map<String, dynamic>>[
          <String, dynamic>{'id': 'e1', 'name': '概率论期末', 'exam_date': '2026-12-25', 'start_time': '09:00'},
        ];
        s.todos = <Map<String, dynamic>>[
          <String, dynamic>{'id': 't1', 'title': '交水费', 'due_date': '2026-12-23'},
          <String, dynamic>{'id': 't2', 'title': '已完成待办', 'due_date': '2026-12-23', 'is_completed': 1},
        ];
        s.events = <Map<String, dynamic>>[
          <String, dynamic>{'id': 'ev1', 'title': '家庭聚餐', 'event_date': '2026-12-26', 'start_time': '18:00'},
        ];
        s.shiftTemplates = <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 't-night',
            'name': '夜班',
            'start_time': '22:00',
            'end_time': '06:00',
            'cross_day': 1,
            'start_date': '2026-12-22',
            'cycle_days': 7,
            'is_active': 1,
          },
        ];
      }
      return s;
    }

    void useTallView(WidgetTester tester, {Size size = const Size(480, 3200)}) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    Future<void> pumpWeek(
      WidgetTester tester,
      AppState state, {
      double textScale = 1.0,
    }) async {
      await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: WeekViewPage(
          state: state,
          initialDate: DateTime(2026, 12, 23),
          now: () => DateTime(2026, 12, 23, 9, 0),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('按偏好周日起始展示 7 天；空日折叠为「无安排」；课程仅本人；跨日班次只出现一次', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      useTallView(tester);
      final state = makeState(weekStartsOn: 7);
      await pumpWeek(tester, state);

      expect(find.text('本周视图'), findsOneWidget);
      expect(find.byKey(const ValueKey('week_view_range')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_range'))).data,
        '2026年12月20日 – 12月26日',
      );
      // 有安排：周一(12-21 两门课)、周二(12-22 夜班)、周三(12-23 待办)、周四(12-24 作业)、周五(12-25 考试)、周六(12-26 事件) → 6 天；周日(12-20)空。
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_stats'))).data,
        '周日起始 · 6 天有安排 · 共 8 项',
      );
      expect(find.text('本周'), findsOneWidget);

      // 7 天的卡片都在；空日只有一行「无安排」。
      for (final key in <String>['2026-12-20', '2026-12-21', '2026-12-22', '2026-12-23', '2026-12-24', '2026-12-25', '2026-12-26']) {
        expect(find.byKey(ValueKey('week_day_$key')), findsOneWidget, reason: key);
      }
      expect(find.text('无安排'), findsOneWidget);
      expect(find.byKey(const ValueKey('week_day_empty_2026-12-20')), findsOneWidget);
      for (final key in <String>['2026-12-21', '2026-12-22', '2026-12-23', '2026-12-24', '2026-12-25', '2026-12-26']) {
        expect(find.byKey(ValueKey('week_day_empty_$key')), findsNothing, reason: key);
      }

      // 周一：本人两门课；别人的课不出现。
      expect(find.text('高等数学'), findsOneWidget);
      expect(find.text('线性代数'), findsOneWidget);
      expect(find.text('08:00–09:40'), findsOneWidget);
      expect(find.text('10:00–11:40'), findsOneWidget);
      expect(find.text('别人的课'), findsNothing);
      // 作业：有时间显示 HH:mm，无时间不显示时刻；题型标签「作业」出现两次。
      expect(find.text('线代作业5'), findsOneWidget);
      expect(find.text('23:59'), findsOneWidget);
      expect(find.text('读书笔记'), findsOneWidget);
      expect(find.text('作业'), findsNWidgets(2));
      // 待办只显示未完成。
      expect(find.text('交水费'), findsOneWidget);
      expect(find.text('已完成待办'), findsNothing);
      // 考试、家庭事件。
      expect(find.text('概率论期末'), findsOneWidget);
      expect(find.text('09:00'), findsOneWidget);
      expect(find.text('家庭聚餐'), findsOneWidget);
      expect(find.text('18:00'), findsOneWidget);
      // 跨日班次只出现一次，时间标签为 22:00–次日06:00。
      expect(find.text('夜班'), findsOneWidget);
      expect(find.text('22:00–次日06:00'), findsOneWidget);
      expect(find.text('班次'), findsOneWidget);
      // 今天(12-23)标记。
      expect(find.text('今天'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('上一周 / 下一周 / 回本周：范围、空周折叠与本周标记', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      useTallView(tester);
      final state = makeState(weekStartsOn: 7);
      await pumpWeek(tester, state);

      String range() => tester.widget<Text>(find.byKey(const ValueKey('week_view_range'))).data!;

      // 下一周：12-27..2027-01-02，跨年范围带年份。
      // 周循环条目会继续落到下一周：周一(12-28)两门本人课程、周二(12-29)夜班（7 天周期），
      // 其余 5 天（12-27、12-30、12-31、01-01、01-02）为空 → 5 行「无安排」。
      await tester.tap(find.byKey(const ValueKey('week_view_next')));
      await tester.pumpAndSettle();
      expect(range(), '2026年12月27日 – 2027年1月2日');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_stats'))).data,
        '周日起始 · 2 天有安排 · 共 3 项',
      );
      expect(find.text('无安排'), findsNWidgets(5));
      expect(find.byKey(const ValueKey('week_day_empty_2026-12-27')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_day_empty_2027-01-02')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_day_2026-12-28')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_day_2026-12-29')), findsOneWidget);
      expect(find.text('高等数学'), findsOneWidget);
      expect(find.text('线性代数'), findsOneWidget);
      expect(find.text('夜班'), findsOneWidget);
      expect(find.text('22:00–次日06:00'), findsOneWidget);
      expect(find.text('别人的课'), findsNothing);
      expect(find.text('本周'), findsNothing);
      expect(find.text('今天'), findsNothing);

      // 回本周。
      await tester.tap(find.byKey(const ValueKey('week_view_today')));
      await tester.pumpAndSettle();
      expect(range(), '2026年12月20日 – 12月26日');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_stats'))).data,
        '周日起始 · 6 天有安排 · 共 8 项',
      );
      expect(find.text('本周'), findsOneWidget);
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('夜班'), findsOneWidget);

      // 上一周：12-13..12-19；周一(12-14)两门本人课程仍在，但夜班模板 12-22 才起始 → 本周无夜班，
      // 其余 6 天为空。
      await tester.tap(find.byKey(const ValueKey('week_view_prev')));
      await tester.pumpAndSettle();
      expect(range(), '2026年12月13日 – 12月19日');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_stats'))).data,
        '周日起始 · 1 天有安排 · 共 2 项',
      );
      expect(find.text('无安排'), findsNWidgets(6));
      expect(find.byKey(const ValueKey('week_day_empty_2026-12-13')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_day_2026-12-14')), findsOneWidget);
      expect(find.text('高等数学'), findsOneWidget);
      expect(find.text('线性代数'), findsOneWidget);
      expect(find.text('夜班'), findsNothing);
      expect(find.text('交水费'), findsNothing);
      expect(find.text('本周'), findsNothing);

      // 再下一周回到本周，再下一周回到下一周（连续切换锚点正确）。
      await tester.tap(find.byKey(const ValueKey('week_view_next')));
      await tester.pumpAndSettle();
      expect(range(), '2026年12月20日 – 12月26日');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_stats'))).data,
        '周日起始 · 6 天有安排 · 共 8 项',
      );
      await tester.tap(find.byKey(const ValueKey('week_view_next')));
      await tester.pumpAndSettle();
      expect(range(), '2026年12月27日 – 2027年1月2日');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_stats'))).data,
        '周日起始 · 2 天有安排 · 共 3 项',
      );
      expect(find.text('本周'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('偏好变更后响应式刷新：周日起始 ↔ 周一起始（课程、统计、空日随之变化）', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      useTallView(tester);
      final state = makeState(weekStartsOn: 7);
      await pumpWeek(tester, state);
      String range() => tester.widget<Text>(find.byKey(const ValueKey('week_view_range'))).data!;
      String stats() => tester.widget<Text>(find.byKey(const ValueKey('week_view_stats'))).data!;
      expect(range(), '2026年12月20日 – 12月26日');
      // 周日空 → 6 天有安排。
      expect(find.text('无安排'), findsOneWidget);

      // 切到周一起始：12-21..12-27；新加入周日 12-27（只有年度重复事件外，无常规条目）→ 周日起始时空的 12-20 被移出，12-27 空。
      await state.patchMemberSettings(<String, dynamic>{
        'home_json': jsonEncode(<String, dynamic>{'week_starts_on': 1}),
      });
      await tester.pumpAndSettle();
      expect(range(), '2026年12月21日 – 12月27日');
      expect(stats(), startsWith('周一起始'));
      expect(find.text('无安排'), findsOneWidget);
      expect(find.byKey(const ValueKey('week_day_empty_2026-12-27')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_day_2026-12-20')), findsNothing);
      // 周一仍显示两门本人课程与夜班（夜班模板从 12-22 起，周一不受影响 → 周一只有两门课）。
      expect(find.text('高等数学'), findsOneWidget);
      expect(find.text('线性代数'), findsOneWidget);
      expect(find.text('夜班'), findsOneWidget);

      // 再切回周日起始。
      await state.patchMemberSettings(<String, dynamic>{
        'home_json': jsonEncode(<String, dynamic>{'week_starts_on': 7}),
      });
      await tester.pumpAndSettle();
      expect(range(), '2026年12月20日 – 12月26日');
      expect(stats(), startsWith('周日起始'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('无 memberSettings / 无成员时安全渲染：不崩溃、不泄漏课程', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      useTallView(tester);
      final state = makeState(weekStartsOn: 1, withItems: false);
      state.memberSettings = null;
      state.currentMember = null;
      state.courses = <Map<String, dynamic>>[
        _course('c1', owner: 'm1', weekday: 1, name: '不该出现的课'),
      ];
      state.todos = <Map<String, dynamic>>[
        <String, dynamic>{'id': 't1', 'title': '公共待办', 'due_date': '2026-12-23'},
      ];
      await pumpWeek(tester, state);
      // 默认周一起始。
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('week_view_range'))).data,
        '2026年12月21日 – 12月27日',
      );
      expect(find.text('不该出现的课'), findsNothing);
      expect(find.text('公共待办'), findsOneWidget);
      expect(find.text('无安排'), findsNWidgets(6));
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄屏（320 宽）+ 1.3 倍字号高密度不溢出', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      useTallView(tester, size: const Size(320, 640));
      final state = makeState(weekStartsOn: 1);
      // 更长的标题与跨日班次备注，压测 ellipsis。
      state.homework = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'h-long',
          'title': '非常非常非常非常非常非常长的作业标题需要折行或省略号截断',
          'due_date': '2026-12-24',
          'due_time': '23:59',
        },
      ];
      state.shiftExceptions = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'ex1',
          'template_id': 't-night',
          'date': '2026-12-22',
          'kind': 'swap',
          'note': '和小李换班后需要连续顶两个大夜班的备注',
        },
      ];
      state.events = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'ev-long',
          'title': '一个名字非常非常长的家庭聚餐活动安排',
          'event_date': '2026-12-26',
          'start_time': '18:00',
        },
      ];
      await pumpWeek(tester, state, textScale: 1.3);
      expect(tester.takeException(), isNull);
      expect(find.text('本周视图'), findsOneWidget);

      // 逐屏滚动到底，确保后面日期的条目也全部布局无溢出。
      final list = find.byKey(const ValueKey('week_view_list'));
      for (var i = 0; i < 8; i++) {
        await tester.drag(list, const Offset(0, -500));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'scroll step $i');
      }
      expect(tester.takeException(), isNull);
    });
  });
}
