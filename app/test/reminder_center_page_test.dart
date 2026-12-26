// 提醒中心页面 Widget 测试：只读展示、来源分组、顺延标注、空状态与跳转现有开关页。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/settings/reminder_autorecord_settings_page.dart';
import 'package:lifeos_app/pages/settings/reminder_center_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/reminder_center_model.dart';

void main() {
  final now = DateTime(2026, 12, 21, 7); // 周一 07:00

  AppState buildState({bool savedPrefs = true, bool withData = true}) {
    final state = AppState()
      ..currentMember = {'id': 'u1', 'name': '甲'}
      ..lastSyncedAt = DateTime(2026, 12, 20, 9, 5);
    if (savedPrefs) {
      state.memberSettings = {
        'notify_prefs_json': jsonEncode({'todos': true}),
        // 20:00-22:00：待核对汇总的 20:30 会被顺延到 22:00。
        'quiet_hours': '20:00-22:00',
      };
    }
    if (withData) {
      state.todos = [
        {'id': 't1', 'due_date': '2026-12-22', 'name': '交水电费'},
      ];
      state.transactions = [
        {
          'id': 'tx1',
          'owner_id': 'u1',
          'confirm_status': 'pending',
          'occurred_at': '2026-12-21T10:00:00',
          'amount': 12.5,
        },
      ];
    }
    return state;
  }

  Future<void> pumpCenter(
    WidgetTester tester,
    AppState state, {
    bool settle = true,
  }) async {
    tester.view.physicalSize = const Size(900, 3600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: ReminderCenterPage(state: state, now: now),
      ),
    );
    if (settle) await tester.pumpAndSettle();
  }

  String textOf(WidgetTester tester, String key) =>
      (tester.widget<Text>(find.byKey(ValueKey(key)))).data ?? '';

  testWidgets('只读展示：概览、仅本机、来源分组、安静时段顺延与最近同步', (tester) async {
    final state = buildState();
    addTearDown(state.dispose);
    await pumpCenter(tester, state);

    expect(find.text('提醒中心'), findsOneWidget);
    expect(find.text(ReminderCenterRow.localOnlyText), findsOneWidget);
    expect(find.textContaining('本机系统通知排程'), findsWidgets);

    expect(textOf(tester, 'reminder_center_enabled_types'), '1 / 7 类');
    // 待办 1 条 + 待核对每日 7 条（20:30 顺延到 22:00，仍全部在未来）。
    expect(textOf(tester, 'reminder_center_planned_count'), '8 条');
    expect(textOf(tester, 'reminder_center_quiet_hours'), '20:00–22:00');
    expect(textOf(tester, 'reminder_center_next'), '2026-12-21 22:00 周一');
    expect(
      textOf(tester, 'reminder_center_last_sync'),
      '最近同步：2026-12-20 09:05',
    );
    expect(find.textContaining('本人设置（甲 · 成员配置）'), findsWidgets);

    // 已开启来源：待办截止
    expect(
      find.byKey(const ValueKey('reminder_center_group_todos')),
      findsOneWidget,
    );
    expect(find.text('待办截止'), findsWidgets);
    expect(find.text('2026-12-22 · 交水电费'), findsOneWidget);
    expect(find.text('2026-12-22 09:00 周二'), findsOneWidget);
    expect(find.textContaining('取消勾选「待办截止」并保存'), findsOneWidget);

    // 已关闭来源：仍列出并明确不会排程。
    expect(
      find.byKey(const ValueKey('reminder_center_group_exams')),
      findsOneWidget,
    );
    expect(find.text('已关闭，不会在本机排程。'), findsNWidgets(6));
    expect(find.textContaining('勾选「考试」并保存即可重新开启'), findsOneWidget);

    // 待核对账单：独立于分类开关，顺延到 22:00 的 7 条并逐条标注。
    expect(
      find.byKey(const ValueKey('reminder_center_group_pending_reviews')),
      findsOneWidget,
    );
    expect(find.text('核对账单'), findsWidgets);
    expect(find.text('有 1 笔账单待核对'), findsNWidgets(7));
    expect(find.text('在安静时段内，已顺延至 22:00'), findsNWidgets(7));
    expect(find.textContaining('不受提醒分类开关控制'), findsOneWidget);
    expect(find.textContaining('待核对账单自动汇总'), findsWidgets);

    // 不泄漏凭据：测试状态里没有 apiKey，页面上也不应出现任何密钥字段。
    expect(find.textContaining('apiKey'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey('reminder_center_manage_button')),
    );
    await tester.pumpAndSettle();
    expect(find.text('提醒与自动记账'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('profile_reminder_schedule_entry')),
      findsOneWidget,
    );
  });

  testWidgets('全关且未保存过设置：可操作空状态 + 7 类关闭 + 引导去设置页', (tester) async {
    final state = buildState(savedPrefs: false, withData: false);
    addTearDown(state.dispose);
    await pumpCenter(tester, state);

    expect(
      find.byKey(const ValueKey('reminder_center_empty_state')),
      findsOneWidget,
    );
    expect(find.text('尚未保存提醒设置'), findsOneWidget);
    expect(textOf(tester, 'reminder_center_enabled_types'), '0 / 7 类');
    expect(textOf(tester, 'reminder_center_planned_count'), '0 条');
    expect(textOf(tester, 'reminder_center_next'), '未来暂无计划提醒');
    expect(
      textOf(tester, 'reminder_center_last_sync'),
      '最近同步：2026-12-20 09:05',
    );
    expect(find.text('已关闭，不会在本机排程。'), findsNWidgets(7));
    expect(
      find.byKey(const ValueKey('reminder_center_empty_action')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey('reminder_center_empty_action')),
    );
    await tester.pumpAndSettle();
    expect(find.text('提醒与自动记账'), findsOneWidget);
  });

  testWidgets('可发现性：现有提醒设置页有提醒中心入口，点击进入只读页', (tester) async {
    final state = buildState();
    addTearDown(state.dispose);
    tester.view.physicalSize = const Size(900, 3600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: ReminderAutorecordSettingsPage(state: state),
      ),
    );
    await tester.pumpAndSettle();

    final entry = find.byKey(const ValueKey('profile_reminder_center_entry'));
    expect(entry, findsOneWidget);
    expect(find.text('提醒中心 · 来源与关闭方式'), findsOneWidget);
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.text('提醒中心'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('reminder_center_manage_button')),
      findsOneWidget,
    );
    expect(find.text(ReminderCenterRow.localOnlyText), findsOneWidget);
    expect(find.text('提醒中心 · 来源与关闭方式'), findsNothing);
  });
}
