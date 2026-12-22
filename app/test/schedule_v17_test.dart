import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/schedule_page.dart';
import 'package:lifeos_app/services/app_state.dart';

/// v1.7 课表测试替身：固定周次/节假日，不依赖当前系统日期与网络。
class _FakeScheduleState extends AppState {
  _FakeScheduleState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'me', 'name': '我', 'role': 'member'};
  }

  final int week = 5;
  final bool todayHoliday = false;

  @override
  int get currentWeekNumber => week;

  @override
  bool get isTodayHoliday => todayHoliday;

  void refresh() => notifyListeners();
}

void _useSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(420, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  group('schedule v1.7 纯逻辑', () {
    test('scheduleIsMyCourse：只认本人 owner_id，不混入他人或无主课程', () {
      expect(scheduleIsMyCourse({'owner_id': 'me'}, 'me'), isTrue);
      expect(scheduleIsMyCourse({'owner_id': ' me '}, 'me'), isTrue);
      expect(scheduleIsMyCourse({'owner_id': 'm2'}, 'me'), isFalse);
      expect(scheduleIsMyCourse({}, 'me'), isFalse);
      expect(scheduleIsMyCourse({'owner_id': ''}, 'me'), isFalse);
      // 未选择家庭成员：只兼容没有任何归属的旧本地课程。
      expect(scheduleIsMyCourse({}, null), isTrue);
      expect(scheduleIsMyCourse({'owner_id': 'me'}, null), isFalse);
      expect(scheduleIsMyCourse({'owner_id': 'me'}, '  '), isFalse);
    });

    test('scheduleUpcomingHomework：仅待提交、按截止时间升序、近 7 天含今天与第 7 天', () {
      final now = DateTime(2026, 12, 20, 10, 0);
      final rows = <Map<String, dynamic>>[
        // 服务端作业行的状态字段是 submit_status（见 utils/homework_model.dart fromRow）。
        {'id': 'h1', 'title': '今天交', 'submit_status': 'pending', 'due_date': '2026-12-20'},
        {'id': 'h2', 'title': '两天后', 'submit_status': 'pending', 'due_date': '2026-12-22'},
        {'id': 'h3', 'title': '第七天', 'submit_status': 'pending', 'due_date': '2026-12-27'},
        {'id': 'h4', 'title': '第八天', 'submit_status': 'pending', 'due_date': '2026-12-28'},
        {'id': 'h5', 'title': '昨天', 'submit_status': 'pending', 'due_date': '2026-12-19'},
        {'id': 'h6', 'title': '已提交', 'submit_status': 'submitted', 'due_date': '2026-12-21'},
        {'id': 'h7', 'title': '已批改', 'submit_status': 'graded', 'due_date': '2026-12-21'},
        {'id': 'h8', 'title': '无期限', 'submit_status': 'pending'},
        {
          'id': 'h9',
          'title': '今天已过',
          'submit_status': 'pending',
          'due_date': '2026-12-20',
          'due_time': '08:00',
        },
      ];

      final dueSoon = scheduleUpcomingHomework(rows, now: now);
      expect(dueSoon.map((e) => e.id).toList(), ['h9', 'h1', 'h2', 'h3']);
      expect(
        dueSoon.map((e) => scheduleHomeworkCountdown(e, now)).toList(),
        ['已截止', '今天截止', '还有 2 天', '还有 7 天'],
      );
      expect(scheduleUpcomingHomework(rows, now: now, days: 2).map((e) => e.id).toList(), ['h9', 'h1', 'h2']);
      expect(scheduleUpcomingHomework(const [], now: now), isEmpty);
    });
  });

  group('schedule v1.7 页面', () {
    testWidgets('课表只显示本人课程，时间地点与作业截止提示可读，且空态有引导', (tester) async {
      _useSurface(tester);
      final state = _FakeScheduleState();
      final today = DateTime.now();
      state.courses = [
        {
          'id': 'c1',
          'name': '我的高数',
          'owner_id': 'me',
          'weekday': today.weekday,
          'start_period': 1,
          'end_period': 2,
          'start_week': 1,
          'end_week': 20,
          'parity': 'all',
          'location': 'A101',
        },
        {
          'id': 'c2',
          'name': '家人英语',
          'owner_id': 'm2',
          'weekday': today.weekday,
          'start_period': 3,
          'end_period': 4,
          'start_week': 1,
          'end_week': 20,
          'parity': 'all',
          'location': 'B202',
        },
      ];
      final due = DateTime(today.year, today.month, today.day).add(const Duration(days: 2));
      final dueStr =
          '${due.year}-${due.month.toString().padLeft(2, '0')}-${due.day.toString().padLeft(2, '0')}';
      state.homework = [
        {'id': 'h1', 'title': '高数作业第三章', 'submit_status': 'pending', 'due_date': dueStr},
      ];

      await tester.pumpWidget(MaterialApp(home: SchedulePage(state: state)));
      await tester.pump();

      expect(find.byKey(const ValueKey('schedule-course-c1')), findsOneWidget);
      expect(find.byKey(const ValueKey('schedule-course-c2')), findsNothing);
      expect(find.text('我的高数'), findsOneWidget);
      expect(find.text('家人英语'), findsNothing);
      expect(find.text('A101'), findsOneWidget);
      expect(find.text('B202'), findsNothing);
      expect(find.byKey(const ValueKey('schedule-homework-hint')), findsOneWidget);
      expect(find.byKey(const ValueKey('schedule-homework-h1')), findsOneWidget);
      expect(find.textContaining('高数作业第三章'), findsWidgets);
      expect(find.text('近 7 天 1 项'), findsOneWidget);

      // 只剩他人课程时等同于本人无课：给出可读空态，不展示他人课程。
      state.courses = [state.courses.last];
      state.refresh();
      await tester.pump();
      expect(find.byKey(const ValueKey('schedule-course-c2')), findsNothing);
      expect(find.text('本周暂无本人课程'), findsOneWidget);
      expect(find.textContaining('只显示你自己的课程'), findsOneWidget);

      state.homework = [];
      state.refresh();
      await tester.pump();
      expect(find.byKey(const ValueKey('schedule-homework-hint')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有作业时，作业提示卡给出近 7 天暂无待提交的可读文案', (tester) async {
      _useSurface(tester);
      final state = _FakeScheduleState();
      state.homework = [
        {
          'id': 'old',
          'title': '上学期作业',
          'submit_status': 'pending',
          'due_date': '2020-01-01',
        },
      ];
      await tester.pumpWidget(MaterialApp(home: SchedulePage(state: state)));
      await tester.pump();

      expect(find.byKey(const ValueKey('schedule-homework-hint')), findsOneWidget);
      expect(find.text('近 7 天暂无待提交的作业截止'), findsOneWidget);
      expect(find.text('本周暂无本人课程'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
