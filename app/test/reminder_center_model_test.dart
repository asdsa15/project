// 提醒中心只读模型单测：来源、开关归属、仅本机、安静时段顺延、最近同步、空计划。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/reminder_center_model.dart';
import 'package:lifeos_app/services/reminders.dart';

void main() {
  group('提醒中心模型：分类来源与归属', () {
    final now = DateTime(2026, 12, 21, 7); // 周一 07:00

    Map<String, List<Map<String, dynamic>>> sampleData() => {
      'todos': [
        {'id': 't1', 'due_date': '2026-12-22', 'name': '交水费'},
      ],
      'medications': [
        {'id': 'm1', 'person_name': '妈妈', 'schedule_time': '23:10'},
      ],
    };

    test('计划条目与 planReminders 同源同序，安静时段顺延被保留并标注', () {
      final planned = planReminders(
        now,
        {'todos', 'medications'},
        '22:00-08:00',
        sampleData(),
        'u1',
        '甲',
      );
      final model = ReminderCenterModel.build(
        now: now,
        enabledTypes: {'todos', 'medications'},
        quietHours: '22:00-08:00',
        data: sampleData(),
        memberId: 'u1',
        memberName: '甲',
      );

      expect(model.rows.length, planned.length);
      // 待办 1 条 + 用药未来 30 天每日 1 条（均在安静时段内顺延到次日 08:00）。
      expect(model.rows.length, 31);
      expect(
        model.rows.map((r) => r.key).toList(),
        planned.map((e) => e['key']).toList(),
      );
      expect(
        model.rows.map((r) => r.scheduledAt.millisecondsSinceEpoch).toList(),
        planned.map((e) => e['at']).toList(),
      );
      expect(model.plannedCount, 31);
      expect(model.rows.every((r) => r.enabled), isTrue);

      // 待办截止：2026-12-22 09:00，未被顺延。
      final todo = model.rows.firstWhere((r) => r.kind == 'todos');
      final todoPlan = planned.firstWhere(
        (e) => (e['key'] as String).startsWith('todos-'),
      );
      expect(todo.sourceTitle, reminderLabels['todos']);
      expect(todo.title, '待办截止');
      expect(todo.body, '2026-12-22 · 交水费');
      expect(todo.scheduledAt, DateTime(2026, 12, 22, 9));
      expect(todo.scheduledLabel, '2026-12-22 09:00 周二');
      expect(todo.shiftedByQuietHours, isFalse);
      expect(todoPlan.containsKey('shifted_by_quiet_hours'), isFalse);
      expect(todo.provenance, '本人设置（甲 · 成员配置）');
      expect(todo.key, 'todos-t1-2026-12-22');

      // 用药提醒：23:10 落在 22:00-08:00 安静时段，顺延到次日 08:00。
      final med = model.rows.firstWhere((r) => r.kind == 'medications');
      expect(med.scheduledAt, DateTime(2026, 12, 22, 8));
      expect(med.scheduledLabel, '2026-12-22 08:00 周二');
      expect(med.scheduledClockLabel, '08:00');
      expect(med.shiftedByQuietHours, isTrue);
      expect(med.key, 'medications-m1-2026-12-22');
      expect(med.body, contains('妈妈'));
      // 顺延标记不进入通知正文，也不改变原有稳定 key。
      expect(med.body, isNot(contains('shifted')));
    });

    test('按来源分组：七类全列，开启/关闭/已开启但为空，关闭方式指向现有设置页', () {
      final model = ReminderCenterModel.build(
        now: now,
        enabledTypes: {'todos', 'medications', 'exams'},
        quietHours: '22:00-08:00',
        data: sampleData(),
        memberId: 'u1',
        memberName: '甲',
      );

      expect(model.groups.map((g) => g.kind).toList(), [
        'medications',
        'subscriptions',
        'certificates',
        'exams',
        'todos',
        'packages',
        'chores',
      ]);
      expect(model.enabledTypeCount, 3);
      expect(model.totalTypeCount, 7);

      final todos = model.groups.firstWhere((g) => g.kind == 'todos');
      expect(todos.sourceTitle, '待办截止');
      expect(todos.enabled, isTrue);
      expect(todos.controlledBySwitch, isTrue);
      expect(todos.hasRows, isTrue);
      expect(todos.statusLabel, '已开启');
      expect(todos.offHint, contains('日常提醒与静默时段'));
      expect(todos.offHint, contains('取消勾选「待办截止」'));

      // 关闭的来源：无计划行，仍展示并说明不会排程。
      final exams = model.groups.firstWhere((g) => g.kind == 'exams');
      expect(exams.enabled, isTrue);
      expect(exams.rows, isEmpty);
      expect(exams.enabledButEmpty, isTrue);
      expect(model.enabledButEmptyGroups.map((g) => g.kind), ['exams']);

      final subscriptions = model.groups.firstWhere(
        (g) => g.kind == 'subscriptions',
      );
      expect(subscriptions.enabled, isFalse);
      expect(subscriptions.rows, isEmpty);
      expect(subscriptions.enabledButEmpty, isFalse);
      expect(subscriptions.statusLabel, '已关闭');
      expect(subscriptions.offHint, contains('勾选「订阅扣费」并保存即可重新开启'));
      expect(model.disabledTypeCount, 4);
    });

    test('仅本机通道为固定语义文案，所有行均来自本机计划', () {
      final model = ReminderCenterModel.build(
        now: now,
        enabledTypes: {'todos'},
        quietHours: '22:00-08:00',
        data: sampleData(),
      );
      expect(ReminderCenterRow.localOnly, isTrue);
      expect(ReminderCenterRow.localOnlyText, '仅本机：是（此提醒只在本机系统通知排程，不经服务器推送）');
      expect(model.rows, isNotEmpty);
      expect(model.nextAt, model.rows.first.scheduledAt);
      expect(model.nextLabel, model.rows.first.scheduledLabel);
    });

    test('安静时段摘要：默认、非法回落、起止相同视为关闭', () {
      expect(quietHoursSummary('22:00-08:00'), '22:00–08:00');
      expect(quietHoursSummary('13:00-14:00'), '13:00–14:00');
      expect(quietHoursSummary('08:00-08:00'), '已关闭');
      expect(quietHoursSummary(''), '22:00–08:00');
      expect(quietHoursSummary('坏数据'), '22:00–08:00');
    });
  });

  group('提醒中心模型：待核对账单自动提醒', () {
    test('待核对存在时按待核对数量自动排程，独立于分类开关，来源标注自动汇总', () {
      final now = DateTime(2026, 12, 21, 19); // 19:00，20:30 计划尚未到点
      final data = <String, List<Map<String, dynamic>>>{
        'pending_reviews': [
          {
            'id': 'p1',
            'occurred_at': now
                .subtract(const Duration(days: 3))
                .toIso8601String(),
          },
        ],
      };
      final model = ReminderCenterModel.build(
        now: now,
        enabledTypes: const <String>{},
        quietHours: '22:00-08:00',
        data: data,
      );

      // 所有分类开关关闭，但待核对提醒仍应出现。
      expect(model.hasEnabledTypes, isFalse);
      expect(model.rows.length, 7);
      expect(model.rows.every((r) => r.kind == pendingReviewKind), isTrue);

      final first = model.rows.first;
      expect(first.key, 'pending-review-2026-12-21');
      expect(first.title, '核对账单');
      expect(first.body, '有 1 笔账单待核对（含 1 笔已逾期）');
      expect(first.scheduledAt, DateTime(2026, 12, 21, 20, 30));
      expect(first.shiftedByQuietHours, isFalse);
      expect(first.provenance, contains('待核对账单自动汇总'));
      expect(first.provenance, isNot(contains('本人设置')));

      final pendingGroup = model.groups.firstWhere(
        (g) => g.kind == pendingReviewKind,
      );
      expect(pendingGroup.enabled, isTrue);
      expect(pendingGroup.controlledBySwitch, isFalse);
      expect(pendingGroup.statusLabel, '自动排程');
      expect(pendingGroup.rows.length, 7);
      expect(pendingGroup.offHint, contains('处理完所有待核对账单后自动停止'));
      expect(pendingGroup.offHint, contains('不受提醒分类开关控制'));
      expect(model.groups.where((g) => g.enabled).length, 1);
      expect(reminderSourceTitle(pendingReviewKind), '核对账单');
    });

    test('待核对 20:30 落在安静时段内也会顺延到时段结束并标注', () {
      final now = DateTime(2026, 12, 21, 19);
      final model = ReminderCenterModel.build(
        now: now,
        enabledTypes: const <String>{},
        quietHours: '20:00-22:00',
        data: {
          'pending_reviews': [
            {
              'id': 'p1',
              'occurred_at': DateTime(2026, 12, 21).toIso8601String(),
            },
          ],
        },
      );

      final first = model.rows.first;
      expect(first.scheduledAt, DateTime(2026, 12, 21, 22));
      expect(first.scheduledLabel, '2026-12-21 22:00 周一');
      expect(first.body, '有 1 笔账单待核对');
      expect(first.shiftedByQuietHours, isTrue);
      expect(model.nextAt, DateTime(2026, 12, 21, 22));
      expect(model.quietHoursLabel, '20:00–22:00');
    });

    test('无待核对数据时不产生待核对分组', () {
      final now = DateTime(2026, 12, 21, 19);
      final model = ReminderCenterModel.build(
        now: now,
        enabledTypes: const <String>{},
        quietHours: '22:00-08:00',
        data: const <String, List<Map<String, dynamic>>>{},
      );
      expect(model.groups.any((g) => g.kind == pendingReviewKind), isFalse);
      expect(model.rows, isEmpty);
    });
  });

  group('提醒中心模型：最近同步与空状态', () {
    test('最近同步：优先 lastSyncedAt，否则解析 lastSyncTime，缺失为尚未同步/未知', () {
      expect(
        formatLastSync(DateTime(2026, 12, 20, 9, 5), '2026-01-01T00:00:00'),
        '2026-12-20 09:05',
      );
      expect(formatLastSync(null, '2026-12-19T23:30:00'), '2026-12-19 23:30');
      expect(formatLastSync(null, null), '尚未同步 / 未知');
      expect(formatLastSync(null, ''), '尚未同步 / 未知');
      expect(formatLastSync(null, 'not-a-time'), '尚未同步 / 未知');

      final synced = ReminderCenterModel.build(
        now: DateTime(2026, 12, 21, 7),
        enabledTypes: const <String>{},
        quietHours: '22:00-08:00',
        data: const {},
        lastSyncedAt: DateTime(2026, 12, 20, 9, 5),
        lastSyncTime: '2026-12-18T00:00:00',
      );
      expect(synced.hasLastSyncTime, isTrue);
      expect(synced.lastSyncLabel, '2026-12-20 09:05');

      final never = ReminderCenterModel.build(
        now: DateTime(2026, 12, 21, 7),
        enabledTypes: const <String>{},
        quietHours: '22:00-08:00',
        data: const {},
      );
      expect(never.hasLastSyncTime, isFalse);
      expect(never.lastSyncLabel, '尚未同步 / 未知');
    });

    test('全关且无数据：空计划、无下一条、七类均为关闭，hasSavedPrefs 透传', () {
      final model = ReminderCenterModel.build(
        now: DateTime(2026, 12, 21, 7),
        enabledTypes: const <String>{},
        quietHours: '22:00-08:00',
        data: const <String, List<Map<String, dynamic>>>{},
        hasSavedPrefs: false,
      );
      expect(model.rows, isEmpty);
      expect(model.plannedCount, 0);
      expect(model.nextAt, isNull);
      expect(model.nextLabel, isNull);
      expect(model.hasEnabledTypes, isFalse);
      expect(model.hasSavedPrefs, isFalse);
      expect(model.groups.length, 7);
      expect(model.groups.every((g) => !g.enabled && g.rows.isEmpty), isTrue);
    });

    test('配置归属：未载入成员设置 / 有成员名 / 仅成员 id / 仅配置', () {
      expect(
        reminderProvenance(hasMemberSettings: false, memberName: '甲'),
        '成员配置未载入',
      );
      expect(
        reminderProvenance(
          hasMemberSettings: true,
          memberName: '甲',
          memberId: 'u1',
        ),
        '本人设置（甲 · 成员配置）',
      );
      expect(
        reminderProvenance(hasMemberSettings: true, memberId: 'u1'),
        '本人设置（当前成员配置）',
      );
      expect(reminderProvenance(hasMemberSettings: true), '本人设置（成员配置）');
    });
  });

  group('提醒中心模型：与 AppState.scheduleReminders 共用计划', () {
    test('AppState.buildReminderPlan 与 planReminders 结果一致，模型行与之对齐', () {
      final now = DateTime(2026, 12, 21, 7);
      final state = AppState()
        ..currentMember = {'id': 'u1', 'name': '甲'}
        ..memberSettings = {
          'notify_prefs_json': jsonEncode({'todos': true, 'medications': true}),
          'quiet_hours': '22:00-08:00',
        }
        ..todos = [
          {'id': 't1', 'due_date': '2026-12-22', 'name': '交水费'},
        ]
        ..medications = [
          {'id': 'm1', 'person_name': '妈妈', 'schedule_time': '23:10'},
        ]
        ..lastSyncedAt = DateTime(2026, 12, 20, 9, 5);
      addTearDown(() => state.dispose());

      final plan = state.buildReminderPlan(now: now);
      final direct = planReminders(
        now,
        reminderTypes(state.memberSettings),
        '22:00-08:00',
        state.reminderPlanData(),
        'u1',
        '甲',
      );
      expect(plan, direct);
      expect(plan.length, 31);

      final model = ReminderCenterModel.fromState(state, now: now);
      expect(model.hasSavedPrefs, isTrue);
      expect(model.enabledTypes, {'todos', 'medications'});
      expect(model.rows.length, plan.length);
      expect(
        model.rows.map((r) => r.key).toList(),
        plan.map((e) => e['key']).toList(),
      );
      expect(
        model.rows.map((r) => r.scheduledAt.millisecondsSinceEpoch).toList(),
        plan.map((e) => e['at']).toList(),
      );
      // scheduleReminders 直接复用 buildReminderPlan：这里只读验证同一入口，不触发原生调用。
      expect(
        model.rows.map((r) => r.title).toList(),
        plan.map((e) => e['title']).toList(),
      );
      expect(
        model.rows.map((r) => r.body).toList(),
        plan.map((e) => e['body']).toList(),
      );
      expect(model.provenance, '本人设置（甲 · 成员配置）');
      expect(model.lastSyncLabel, '2026-12-20 09:05');
      // 用药未来 30 天全部被安静时段顺延；待办 09:00 不受影响。
      expect(model.rows.where((r) => r.shiftedByQuietHours).length, 30);
      expect(
        model.rows
            .where((r) => r.kind == 'todos')
            .every((r) => !r.shiftedByQuietHours),
        isTrue,
      );
    });

    test('未保存过提醒设置时 hasSavedPrefs=false，且 AppState 不产生任何计划', () {
      final now = DateTime(2026, 12, 21, 7);
      final state = AppState()
        ..currentMember = {'id': 'u1', 'name': '甲'}
        ..todos = [
          {'id': 't1', 'due_date': '2026-12-22', 'name': '交水费'},
        ];
      addTearDown(() => state.dispose());

      expect(state.buildReminderPlan(now: now), isEmpty);
      final model = ReminderCenterModel.fromState(state, now: now);
      expect(model.hasSavedPrefs, isFalse);
      expect(model.hasEnabledTypes, isFalse);
      expect(model.rows, isEmpty);
      expect(model.lastSyncLabel, '尚未同步 / 未知');
    });
  });
}
