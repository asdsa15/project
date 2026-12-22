// LifeOS v1.7 · p13-app-a 页面冒烟测试（家庭作业 / 班次排班）
//
// AppState 在测试环境不能发网络请求，这里沿用 app/test/action_v17_test.dart 的
// 子类注入方式：_FakeAppState 只把 init / syncResource / upsertLocalResource /
// deleteItem 覆盖为纯内存实现（语义与 AppState._optimisticUpsert / deleteItem
// 保持一致：已存在同 id 行 → 合并字段；不存在 → 插入队首；删除 → 从本地列表移除），
// 不修改 app_state.dart / api_client.dart。页面通过 `XxxPage(state: fake)` 注入，
// 同时保留无参构造（回退 AppState.activeInstance）。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/homework_page.dart';
import 'package:lifeos_app/pages/shift_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/shift_schedule.dart';
import 'package:shared_preferences/shared_preferences.dart';

const double _kLogicalWidth = 420;
const double _kLogicalHeight = 1400;

String _ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

/// 纯本地替身：不发任何网络请求，只记录并应用页面写操作。
class _FakeAppState extends AppState {
  /// 每次 [upsertLocalResource] 的 `{resource, row}` 记录（row 为页面传入的原始写入）。
  final List<Map<String, dynamic>> saved = <Map<String, dynamic>>[];

  /// 每次 [deleteItem] 的 `resource:id` 记录。
  final List<String> deleted = <String>[];

  List<Map<String, dynamic>>? _list(String resource) {
    switch (resource) {
      case 'homework':
        return homework;
      case 'shift-templates':
        return shiftTemplates;
      case 'shift-exceptions':
        return shiftExceptions;
    }
    return null;
  }

  @override
  Future<void> init() async {}

  @override
  Future<void> syncResource(String resource) async {}

  @override
  Future<void> upsertLocalResource(
    String resource,
    Map<String, dynamic> row,
  ) async {
    saved.add(<String, dynamic>{
      'resource': resource,
      'row': Map<String, dynamic>.from(row),
    });
    final list = _list(resource);
    if (list == null) return;
    final rowId = row['id']?.toString();
    final index = list.indexWhere(
      (e) => e['id']?.toString() == rowId,
    );
    if (index >= 0) {
      // 与 AppState._optimisticUpsert 一致：同 id 合并字段，而不是整行替换。
      list[index] = <String, dynamic>{...list[index], ...row};
    } else {
      list.insert(0, Map<String, dynamic>.from(row));
    }
    notifyListeners();
  }

  @override
  Future<void> deleteItem(String resource, String id) async {
    deleted.add('$resource:$id');
    _list(resource)?.removeWhere((e) => e['id']?.toString() == id);
    notifyListeners();
  }
}

Future<_FakeAppState> _fakeState({String memberId = 'm1'}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final fake = _FakeAppState();
  fake.currentMember = <String, dynamic>{
    'id': memberId,
    'name': '小满',
    'role': 'member',
  };
  fake.courses = <Map<String, dynamic>>[
    <String, dynamic>{'id': 'c-math', 'name': '高等数学', 'owner_id': memberId},
    <String, dynamic>{'id': 'c-other', 'name': '别人的课', 'owner_id': 'other'},
  ];
  return fake;
}

Future<void> _pumpPage(WidgetTester tester, Widget page) async {
  tester.view.physicalSize = const Size(
    _kLogicalWidth * 3,
    _kLogicalHeight * 3,
  );
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: page));
  await tester.pumpAndSettle();
}

/// 页面主体的纵向 ListView 对应的 Scrollable（SHIFT 页里还有横向的
/// SingleChildScrollView 与月历 GridView，所以显式取 ListView 的第一个后代）。
Finder _outerScrollable() => find
    .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
    .first;

/// 在页面主体列表里向下滚动，直到懒加载的目标被构建出来。
Future<void> _scrollOuterTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(finder, 300.0, scrollable: _outerScrollable());
  await tester.pumpAndSettle();
}

/// 把当前可见的（或已构建的）目标滚到视口顶部，避免被 FAB / 键盘区域遮挡后点击。
Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

/// SnackBar 默认 4s 自动消失；让计时器走完，避免测试结束时报告 pending timer。
Future<void> _drainSnackBars(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

void main() {
  group('HomeworkPage 冒烟', () {
    testWidgets('空态：标题、筛选 chips、FAB 与空态文案', (tester) async {
      final fake = await _fakeState();
      await _pumpPage(tester, HomeworkPage(state: fake));

      expect(find.byKey(const ValueKey('homework-page')), findsOneWidget);
      expect(find.text('家庭作业'), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-fab')), findsOneWidget);
      expect(find.text('布置作业'), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-empty')), findsOneWidget);
      expect(find.text('还没有作业'), findsOneWidget);

      for (final value in <String>['all', 'pending', 'submitted', 'graded']) {
        expect(
          find.byKey(ValueKey('homework-filter-$value')),
          findsOneWidget,
          reason: '缺少状态筛选 chip: $value',
        );
      }
      expect(find.text('全部'), findsOneWidget);
      expect(find.text('待提交'), findsOneWidget);
      expect(find.text('已提交'), findsOneWidget);
      expect(find.text('已批改'), findsOneWidget);

      expect(fake.homework, isEmpty);
      expect(fake.saved, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('布置作业：标题必填校验；填写后保存写库并刷新列表', (tester) async {
      final fake = await _fakeState();
      await _pumpPage(tester, HomeworkPage(state: fake));

      await tester.tap(find.byKey(const ValueKey('homework-fab')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('homework-save')), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-title-field')), findsOneWidget);

      // 1) 空标题直接保存 → 校验失败，不写库
      await _reveal(tester, find.byKey(const ValueKey('homework-save')));
      await tester.tap(find.byKey(const ValueKey('homework-save')));
      await tester.pumpAndSettle();
      expect(find.text('请填写作业标题'), findsOneWidget);
      expect(fake.saved, isEmpty);
      expect(fake.homework, isEmpty);

      // 2) 填标题（带首尾空格，保存时应 trim）后再保存
      await _reveal(tester, find.byKey(const ValueKey('homework-title-field')));
      await tester.enterText(
        find.byKey(const ValueKey('homework-title-field')),
        '  数学练习册 P12  ',
      );
      await tester.pump();

      await _reveal(tester, find.byKey(const ValueKey('homework-save')));
      await tester.tap(find.byKey(const ValueKey('homework-save')));
      await tester.pumpAndSettle();

      expect(fake.saved, hasLength(1));
      final write = fake.saved.single;
      expect(write['resource'], 'homework');
      final row = write['row'] as Map<String, dynamic>;
      expect(row['id'], isA<String>());
      expect((row['id'] as String).isNotEmpty, isTrue);
      expect(row['owner_id'], 'm1');
      expect(row['title'], '数学练习册 P12');
      expect(row['course_id'], isNull);
      expect(row['due_date'], isNull);
      expect(row['due_time'], isNull);
      expect(row['submit_status'], 'pending');
      expect(row['submitted_at'], isNull);
      expect(row['resource_url'], isNull);
      expect(row['description'], '');

      // 弹层关闭；乐观写入后列表出现新卡片（无截止日期 → 无期限组）
      expect(find.byKey(const ValueKey('homework-save')), findsNothing);
      expect(fake.homework, hasLength(1));
      final id = row['id'] as String;
      expect(find.byKey(ValueKey('homework-card-$id')), findsOneWidget);
      expect(find.text('数学练习册 P12'), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-empty')), findsNothing);
      expect(
        find.byKey(const ValueKey('homework-group-noDeadline')),
        findsOneWidget,
      );

      await _drainSnackBars(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('列表：紧急度分组、超期提示、标记已提交走 upsertLocalResource', (tester) async {
      final fake = await _fakeState();
      final now = DateTime.now();
      final yesterday = DateTime(now.year, now.month, now.day - 1);
      fake.homework.addAll(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'hw-overdue',
          'owner_id': 'm1',
          'title': '已过期的数学作业',
          'course_id': 'c-math',
          'due_date': _ymd(yesterday),
          'due_time': '23:59',
          'submit_status': 'pending',
          'submitted_at': null,
        },
        <String, dynamic>{
          'id': 'hw-none',
          'owner_id': 'm1',
          'title': '无期限读书笔记',
          'course_id': null,
          'due_date': null,
          'due_time': null,
          'submit_status': 'submitted',
          'submitted_at': '2026-01-01T08:00:00.000',
        },
      ]);
      await _pumpPage(tester, HomeworkPage(state: fake));

      // 已截止组在前、无期限组在后，两组各 1 项
      expect(find.byKey(const ValueKey('homework-group-overdue')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('homework-group-noDeadline')),
        findsOneWidget,
      );
      expect(find.text('1 项'), findsNWidgets(2));
      expect(find.text('已过期的数学作业'), findsOneWidget);
      expect(find.text('无期限读书笔记'), findsOneWidget);

      // 超期红色提示 + 课程名（来自 fake.courses）
      expect(
        find.byKey(const ValueKey('homework-overdue-hw-overdue')),
        findsOneWidget,
      );
      expect(find.textContaining('已超期'), findsOneWidget);
      expect(find.text('高等数学'), findsOneWidget);
      expect(find.text('别人的课'), findsNothing);

      // 已提交项显示「撤销提交」，待提交项显示「标记已提交」
      expect(
        find.byKey(const ValueKey('homework-undo-hw-none')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('homework-submit-hw-overdue')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('homework-submit-hw-overdue')),
      );
      await tester.pumpAndSettle();

      expect(fake.saved, hasLength(1));
      final write = fake.saved.single;
      expect(write['resource'], 'homework');
      final payload = write['row'] as Map<String, dynamic>;
      expect(payload['id'], 'hw-overdue');
      expect(payload['submit_status'], 'submitted');
      expect(payload['submitted_at'], isA<String>());
      expect(
        DateTime.tryParse(payload['submitted_at'] as String),
        isNotNull,
      );

      // 与真实 AppState._optimisticUpsert 一致：按 id 合并，不丢标题与截止时间
      final stored = fake.homework.firstWhere((e) => e['id'] == 'hw-overdue');
      expect(stored['submit_status'], 'submitted');
      expect(stored['submitted_at'], payload['submitted_at']);
      expect(stored['title'], '已过期的数学作业');
      expect(stored['due_date'], _ymd(yesterday));
      expect(stored['due_time'], '23:59');

      // 卡片刷新：出现「撤销提交」，标题仍在
      expect(
        find.byKey(const ValueKey('homework-submit-hw-overdue')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('homework-undo-hw-overdue')),
        findsOneWidget,
      );
      expect(find.text('已过期的数学作业'), findsOneWidget);

      // 撤销提交 → pending + submitted_at=null（补丁合并同样保留标题）
      await tester.tap(
        find.byKey(const ValueKey('homework-undo-hw-overdue')),
      );
      await tester.pumpAndSettle();
      expect(fake.saved, hasLength(2));
      final undo = fake.saved.last['row'] as Map<String, dynamic>;
      expect(undo['submit_status'], 'pending');
      expect(undo['submitted_at'], isNull);
      final afterUndo = fake.homework.firstWhere((e) => e['id'] == 'hw-overdue');
      expect(afterUndo['submit_status'], 'pending');
      expect(afterUndo['submitted_at'], isNull);
      expect(afterUndo['title'], '已过期的数学作业');

      await _drainSnackBars(tester);
      expect(tester.takeException(), isNull);
    });
  });

  group('ShiftPage 冒烟', () {
    testWidgets('空态：标题、今日无班、视图切换、模板空态与 FAB', (tester) async {
      final fake = await _fakeState();
      await _pumpPage(tester, ShiftPage(state: fake));

      expect(find.byKey(const ValueKey('shift-page')), findsOneWidget);
      expect(find.text('班次排班'), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-today-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-today-empty')), findsOneWidget);
      expect(find.textContaining('今日无班'), findsWidgets);
      expect(find.text('周视图'), findsOneWidget);
      expect(find.text('月视图'), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-fab')), findsOneWidget);
      expect(find.text('新建模板'), findsWidgets);
      expect(find.byKey(const ValueKey('shift-new-template')), findsOneWidget);

      // 周视图 7 天空态：buildShiftWeekDays 是自然周（周一起始 Monday..Sunday），
      // 不是「今日起 7 天」；今天若是周日，明天（下周一）属于下一周，不在本视图。
      final now = DateTime.now();
      final monday = DateTime(now.year, now.month, now.day - (now.weekday - 1));
      for (var i = 0; i < 7; i++) {
        final day = DateTime(monday.year, monday.month, monday.day + i);
        expect(
          find.byKey(ValueKey('shift-day-${formatShiftYmd(day)}')),
          findsOneWidget,
          reason: '缺少周视图日卡 ${formatShiftYmd(day)}',
        );
      }
      expect(find.text('无班'), findsWidgets);

      // 模板管理区空态
      await _scrollOuterTo(
        tester,
        find.byKey(const ValueKey('shift-templates-empty')),
      );
      expect(
        find.byKey(const ValueKey('shift-templates-empty')),
        findsOneWidget,
      );
      expect(find.text('还没有班次模板'), findsOneWidget);
      expect(find.text('我的模板'), findsOneWidget);

      expect(fake.shiftTemplates, isEmpty);
      expect(fake.saved, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('新建模板：名称必填校验、默认当日班次提示、保存写入 shift-templates', (tester) async {
      final fake = await _fakeState();
      await _pumpPage(tester, ShiftPage(state: fake));

      await tester.tap(find.byKey(const ValueKey('shift-fab')));
      await tester.pumpAndSettle();
      expect(find.text('新建班次模板'), findsWidgets);
      expect(find.byKey(const ValueKey('template-save')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-name-field')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('template-same-day-hint')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('template-cross-day-hint')), findsNothing);

      // 1) 空名称直接保存 → 校验失败，不写库
      await _reveal(tester, find.byKey(const ValueKey('template-save')));
      await tester.tap(find.byKey(const ValueKey('template-save')));
      await tester.pumpAndSettle();
      expect(find.text('请填写班次名称'), findsOneWidget);
      expect(fake.saved, isEmpty);
      expect(fake.shiftTemplates, isEmpty);

      // 2) 填名称后按默认值保存（09:00–17:00，每 7 天，起始日今天，启用）
      await _reveal(tester, find.byKey(const ValueKey('template-name-field')));
      await tester.enterText(
        find.byKey(const ValueKey('template-name-field')),
        '  夜班  ',
      );
      await tester.pump();
      await _reveal(tester, find.byKey(const ValueKey('template-save')));
      await tester.tap(find.byKey(const ValueKey('template-save')));
      await tester.pumpAndSettle();

      expect(fake.saved, hasLength(1));
      final write = fake.saved.single;
      expect(write['resource'], 'shift-templates');
      final row = write['row'] as Map<String, dynamic>;
      expect(row['id'], isA<String>());
      expect((row['id'] as String).isNotEmpty, isTrue);
      expect(row['owner_id'], 'm1');
      expect(row['name'], '夜班');
      expect(row['start_time'], '09:00');
      expect(row['end_time'], '17:00');
      expect(row['cross_day'], 0);
      expect(row['cycle_days'], 7);
      expect(row['start_date'], formatShiftYmd(DateTime.now()));
      expect(row['color'], matches(RegExp(r'^#[0-9a-fA-F]{6}$')));
      expect(row['is_active'], 1);

      // 弹层关闭；乐观写入后模板卡片与今日班次刷新
      expect(find.byKey(const ValueKey('template-save')), findsNothing);
      expect(fake.shiftTemplates, hasLength(1));
      final id = row['id'] as String;
      await _scrollOuterTo(
        tester,
        find.byKey(ValueKey('shift-template-card-$id')),
      );
      expect(find.byKey(ValueKey('shift-template-card-$id')), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-templates-empty')), findsNothing);
      expect(find.text('夜班'), findsWidgets);

      await _drainSnackBars(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('跨日模板：今日卡跨日标记、月历格子点开当天详情、添加例外表单、编辑模板显示跨日提示', (tester) async {
      final fake = await _fakeState();
      fake.shiftTemplates.add(<String, dynamic>{
        'id': 'tpl-night',
        'owner_id': 'm1',
        'name': '夜班',
        'start_time': '22:00',
        'end_time': '06:00',
        'cross_day': 1,
        'start_date': '2020-01-01',
        'cycle_days': 1,
        'color': '#6366F1',
        'notes': '',
        'is_active': 1,
      });
      await _pumpPage(tester, ShiftPage(state: fake));
      final now = DateTime.now();

      // 1) 今日班次卡：有班、跨日标记、次日结束时间
      expect(find.byKey(const ValueKey('shift-today-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-today-empty')), findsNothing);
      expect(find.textContaining('次日 06:00'), findsWidgets);
      expect(find.text('跨日'), findsWidgets);
      expect(find.text('夜班'), findsWidgets);

      // 2) 切到月视图 → 今日格子
      await tester.tap(find.text('月视图'));
      await tester.pumpAndSettle();
      final todayCell = find.byKey(
        ValueKey('shift-cell-${formatShiftYmd(now)}'),
      );
      await _scrollOuterTo(tester, todayCell);
      await _reveal(tester, todayCell);
      expect(todayCell, findsOneWidget);

      // 3) 点今天 → 当天详情（含「添加例外」）
      await tester.tap(todayCell);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('shift-add-exception')), findsOneWidget);
      expect(find.byKey(const ValueKey('shift-day-empty')), findsNothing);

      // 4) 添加例外 → 例外表单（选模板 / 日期 / 类型 / 备注）
      await tester.tap(find.byKey(const ValueKey('shift-add-exception')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('exception-save')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('exception-template-field')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('exception-date-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('exception-kind-cancel')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('exception-kind-override')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('exception-kind-swap')), findsOneWidget);
      expect(find.byKey(const ValueKey('exception-note-field')), findsOneWidget);
      expect(find.text('添加例外'), findsWidgets);

      // 关闭例外表单（仅查看，不写库）
      await tester.tap(find.byKey(const ValueKey('exception-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('exception-save')), findsNothing);

      // 5) 滚到模板管理区 → 编辑跨日模板 → 表单显示跨日提示
      final editBtn = find.byKey(const ValueKey('shift-template-edit-tpl-night'));
      await _scrollOuterTo(tester, editBtn);
      await _reveal(tester, editBtn);
      await tester.tap(editBtn);
      await tester.pumpAndSettle();
      expect(find.text('编辑班次模板'), findsWidgets);
      expect(
        find.byKey(const ValueKey('template-cross-day-hint')),
        findsOneWidget,
      );
      expect(find.textContaining('跨日班次：结束时间为次日 06:00'), findsOneWidget);
      expect(find.byKey(const ValueKey('template-same-day-hint')), findsNothing);

      // 关闭模板表单 → 纯查看不产生任何写操作
      await tester.tap(find.byKey(const ValueKey('template-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('template-cross-day-hint')), findsNothing);

      expect(fake.saved, isEmpty);
      expect(fake.deleted, isEmpty);
      expect(fake.shiftTemplates, hasLength(1));
      expect(tester.takeException(), isNull);
    });
  });
}
