// v2.3 §10.4 工作与轮班验收：
//  - 发薪日/信用卡/余额/通勤/限行日期计算与提醒；
//  - 工作与提醒页添加、手工记录标签、忙闲授权开关持久化；
//  - 跨夜班只计一次、家庭只看本人允许的忙闲。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/life_planner/work_reminders_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/population_store.dart';
import 'package:lifeos_app/utils/population_utils.dart';
import 'package:lifeos_app/utils/shift_schedule.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _WorkFakeState extends AppState {
  _WorkFakeState({String memberId = 'workA'}) {
    serverUrl = '';
    apiKey = '';
    currentMember = <String, dynamic>{
      'id': memberId,
      'name': '我',
      'role': 'member',
    };
  }
}

void _tallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(500, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Map<String, dynamic> _template({
  String id = 'night',
  String start = '22:00',
  String end = '06:00',
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'workA',
      'name': '夜班',
      'start_time': start,
      'end_time': end,
      'start_date': '2026-03-02',
      'cycle_days': 1,
      'is_active': 1,
    };

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('日期计算', () {
    test('月末夹取：31 日在 2 月夹到 28/29，跨年下月', () {
      expect(popClampedMonthlyDate(2026, 2, 31), DateTime(2026, 2, 28));
      expect(popClampedMonthlyDate(2024, 2, 31), DateTime(2024, 2, 29));
      expect(popClampedMonthlyDate(2026, 4, 31), DateTime(2026, 4, 30));
      expect(nextMonthlyOccurrence(31, DateTime(2026, 2, 10)), DateTime(2026, 2, 28));
      expect(nextMonthlyOccurrence(31, DateTime(2026, 2, 28)), DateTime(2026, 2, 28));
      expect(nextMonthlyOccurrence(31, DateTime(2026, 3, 1)), DateTime(2026, 3, 31));
      expect(nextMonthlyOccurrence(5, DateTime(2026, 12, 21)), DateTime(2027, 1, 5));
    });

    test('信用卡账单日/还款日与即将扣费提醒', () {
      final now = DateTime(2026, 12, 21, 8);
      final card = <String, dynamic>{
        'id': 'c1',
        'kind': kWorkKindCreditCard,
        'name': '招行信用卡',
        'bill_day': 25,
        'due_day': 23,
        'credit_limit': 20000,
      };
      final alerts = workReminderAlerts(<Map<String, dynamic>>[card], now: now);
      expect(
        alerts.any((a) => a.kind == kWorkKindCreditCard && a.text.contains('2 天后还款')),
        isTrue,
      );
      expect(
        workReminderSummary(card, now),
        contains('下次还款 2026-12-23（2 天后）'),
      );
      final billDay = workReminderAlerts(
        <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'c2',
            'kind': kWorkKindCreditCard,
            'name': '招行信用卡',
            'bill_day': 21,
            'due_day': 10,
          },
        ],
        now: now,
      );
      expect(billDay.any((a) => a.text.contains('今天账单日')), isTrue);
    });

    test('余额阈值：余额 ≤ 预警触发，显示手工记录时间', () {
      final low = <String, dynamic>{
        'kind': kWorkKindUtility,
        'name': '手机话费',
        'utility_type': 'phone',
        'balance': 15,
        'threshold': 20,
        'last_recorded_at': '2026-12-20',
      };
      final st = utilityBalanceStatus(low);
      expect(st.low, isTrue);
      expect(utilityManualRecordLabel(low), '手工记录 · 记录于 2026-12-20');
      final equal = utilityBalanceStatus(
        <String, dynamic>{...low, 'balance': 20},
      );
      expect(equal.low, isTrue, reason: '余额等于阈值也预警');
      final ok = utilityBalanceStatus(
        <String, dynamic>{...low, 'balance': 50},
      );
      expect(ok.low, isFalse);
      final alerts = workReminderAlerts(
        <Map<String, dynamic>>[low],
        now: DateTime(2026, 12, 21, 8),
      );
      expect(
        alerts.single.text,
        '手机话费 余额 ¥15 已低于预警 ¥20（手工记录 · 记录于 2026-12-20）',
      );
    });

    test('通勤提醒：出发前 60 分钟内且仅限通勤日', () {
      final row = <String, dynamic>{
        'id': 'm1',
        'kind': kWorkKindCommute,
        'name': '上班',
        'depart_time': '08:30',
        'weekdays': <int>[1, 2, 3, 4, 5],
        'route': '地铁 1 号线',
      };
      final monday = DateTime(2026, 12, 21, 8, 0); // 周一 08:00
      final st = commuteStatusToday(row, monday);
      expect(st, isNotNull);
      expect(st!.minutesUntil, 30);
      expect(commuteStatusToday(row, DateTime(2026, 12, 21, 9, 0)), isNull);
      expect(commuteStatusToday(row, DateTime(2026, 12, 20, 8, 0)), isNull); // 周日
      final alerts = workReminderAlerts(<Map<String, dynamic>>[row], now: monday);
      expect(alerts.single.text, contains('08:30 出发'));
      expect(alerts.single.text, contains('地铁 1 号线'));
    });

    test('限行提醒：尾号 + 周几映射（示例尾号分组与手动覆盖）', () {
      final monday = DateTime(2026, 12, 21, 8, 0); // 周一
      final friday = DateTime(2026, 12, 25, 8, 0); // 周五
      final row = <String, dynamic>{
        'id': 't1',
        'kind': kWorkKindTrafficRestriction,
        'name': '限行提醒',
        'city': '示例市',
        'plate': '川A12345',
        'preset': kTrafficRestrictionPresetTailPairId,
        'start_time': '07:00',
        'end_time': '20:00',
      };
      expect(plateLastDigit('川A12345'), '5');
      expect(plateLastDigit('川A1234X'), '4');
      expect(plateLastDigit('川AB'), isNull);

      final mon = trafficRestrictionToday(row, monday);
      expect(mon.restricted, isFalse); // 周一限 1/6，尾号 5 不限
      final fri = trafficRestrictionToday(row, friday);
      expect(fri.restricted, isTrue); // 周五限 5/0
      expect(fri.restrictedNow, isTrue);
      expect(fri.windowLabel, '07:00-20:00');
      final afterWindow = trafficRestrictionToday(row, DateTime(2026, 12, 25, 21, 0));
      expect(afterWindow.restricted, isTrue);
      expect(afterWindow.restrictedNow, isFalse);

      final alerts = workReminderAlerts(<Map<String, dynamic>>[row], now: friday);
      expect(alerts.single.text, contains('今日限行'));
      expect(alerts.single.text, contains('尾号 5'));

      // 手动映射覆盖示例：周一限尾号 5。
      final manual = <String, dynamic>{
        ...row,
        'preset': kTrafficRestrictionPresetManual,
        'rules': '1=5;5=0',
      };
      expect(trafficRestrictionToday(manual, monday).restricted, isTrue);
      expect(trafficRestrictionToday(manual, friday).restricted, isFalse);
      expect(parseTrafficRestrictionRules('1=1,6;2=2,7')[2], <String>{'2', '7'});
    });

    test('发薪日提醒与需要留意优先级', () {
      final reminders = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'p1',
          'kind': kWorkKindPayday,
          'name': '发薪日',
          'day_of_month': 22,
        },
      ];
      final now = DateTime(2026, 12, 21, 9);
      final alerts = workReminderAlerts(reminders, now: now);
      expect(alerts.single.text, '发薪日 明天（2026-12-22）');
      final hints = buildPopulationHints(now: now, workReminders: reminders);
      expect(hints.single.kind, 'work');
      expect(hints.single.text, contains('明天'));

      final paydayToday = workReminderAlerts(
        reminders,
        now: DateTime(2026, 12, 22, 9),
      );
      expect(paydayToday.single.text, '发薪日 今天（2026-12-22）');
    });
  });

  group('跨夜班只计一次 / 家庭忙闲授权', () {
    test('22:00–06:00 跨夜班按一次计算，不因两天覆盖重复累计', () {
      final occs = expandShifts(
        templates: <Map<String, dynamic>>[_template()],
        exceptions: const <Map<String, dynamic>>[],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 3),
        includeCarryIn: true,
      );
      expect(occs, hasLength(2));
      expect(occs.first.crossDay, isTrue);
      expect(occs.first.durationMinutes, 480);
      expect(occs.first.timeLabel, '22:00 – 次日 06:00');
      // 月历/周视图在起始日与次日都显示跨夜班（覆盖自然日口径），不是重复班次。
      expect(shiftsOnDay(occs, DateTime(2026, 3, 2)), hasLength(1));
      expect(shiftsOnDay(occs, DateTime(2026, 3, 3)), hasLength(2));

      // 3/2 00:00 ~ 3/4 06:00：两班各 8 小时，共 960 分钟（若按两天重复累计会得到 1440+）。
      expect(
        shiftMinutesCountedOnce(
          occs,
          from: DateTime(2026, 3, 2),
          to: DateTime(2026, 3, 4, 6),
        ),
        960,
      );
      // 3/2 00:00 ~ 3/3 06:00：只有第一班完整覆盖，计 480 分钟一次。
      expect(
        shiftMinutesCountedOnce(
          occs,
          from: DateTime(2026, 3, 2),
          to: DateTime(2026, 3, 3, 6),
        ),
        480,
      );
      // 列表重复传入同一班次也只计一次。
      expect(
        shiftMinutesCountedOnce(
          <ShiftOccurrence>[...occs, ...occs],
          from: DateTime(2026, 3, 2),
          to: DateTime(2026, 3, 4, 6),
        ),
        960,
      );
    });

    test('家庭只看本人允许的忙闲（默认关闭）', () {
      final occs = expandShifts(
        templates: <Map<String, dynamic>>[_template(start: '09:00', end: '17:00')],
        exceptions: const <Map<String, dynamic>>[],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 2),
      );
      expect(occs, hasLength(1));
      expect(
        familyVisibleBusyFree(shareAllowed: false, ownOccurrences: occs),
        isEmpty,
      );
      expect(
        familyVisibleBusyFree(shareAllowed: true, ownOccurrences: occs),
        hasLength(1),
      );
      expect(busyFreeShareAllowed(null), isFalse);
      expect(busyFreeShareAllowed(<String, dynamic>{'allowed': false}), isFalse);
      expect(busyFreeShareAllowed(<String, dynamic>{'allowed': true}), isTrue);
    });
  });

  group('工作与提醒页', () {
    testWidgets('展示提醒/手工记录标签，添加发薪日并持久化忙闲开关', (tester) async {
      _tallViewport(tester);
      final s = _WorkFakeState();
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      await store.add(PopulationStore.collectionWorkReminders, <String, dynamic>{
        'kind': kWorkKindUtility,
        'name': '手机话费',
        'utility_type': 'phone',
        'balance': 10,
        'threshold': 20,
        'last_recorded_at': '2026-12-20',
      });
      await store.add(PopulationStore.collectionWorkReminders, <String, dynamic>{
        'kind': kWorkKindTrafficRestriction,
        'name': '限行提醒',
        'city': '示例市',
        'plate': '川A12345',
        'preset': kTrafficRestrictionPresetTailPairId,
        'start_time': '07:00',
        'end_time': '20:00',
      });
      await tester.pumpWidget(
        MaterialApp(home: WorkRemindersPage(state: s, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('work-reminders-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-reminders-summary')), findsOneWidget);
      expect(find.textContaining('余额 ¥10 已低于预警 ¥20'), findsWidgets);
      expect(find.textContaining('手工记录 · 记录于 2026-12-20'), findsWidgets);

      // 添加发薪日。
      await tester.tap(find.byKey(const ValueKey('work-reminder-add-payday')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('work-form-day1')), '25');
      await tester.tap(find.byKey(const ValueKey('work-form-save')));
      await tester.pumpAndSettle();
      final saved = store.items(PopulationStore.collectionWorkReminders);
      expect(saved.any((r) => r['kind'] == kWorkKindPayday && r['day_of_month'] == 25), isTrue);

      // 忙闲开关默认关闭，打开后持久化到当前成员本机。
      expect(
        busyFreeShareAllowed(store.pref(PopulationStore.keyBusyFreeShare)),
        isFalse,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('work-busy-free-switch')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('work-busy-free-switch')));
      await tester.pumpAndSettle();
      expect(
        busyFreeShareAllowed(store.pref(PopulationStore.keyBusyFreeShare)),
        isTrue,
      );
      final store2 = PopulationStore(s);
      addTearDown(store2.dispose);
      await store2.ensureLoaded();
      expect(
        busyFreeShareAllowed(store2.pref(PopulationStore.keyBusyFreeShare)),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('手动映射限行规则表单校验', (tester) async {
      _tallViewport(tester);
      final s = _WorkFakeState();
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      await tester.pumpWidget(
        MaterialApp(home: WorkRemindersPage(state: s, store: store)),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('work-reminder-add-traffic_restriction')),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('work-form-plate')), '川A12345');
      await tester.enterText(find.byKey(const ValueKey('work-form-rules')), 'bad');
      await tester.tap(find.byKey(const ValueKey('work-form-save')));
      await tester.pumpAndSettle();
      expect(find.textContaining('限行规则格式如'), findsOneWidget);
      expect(store.items(PopulationStore.collectionWorkReminders), isEmpty);

      await tester.enterText(find.byKey(const ValueKey('work-form-rules')), '1=5;5=0');
      await tester.tap(find.byKey(const ValueKey('work-form-save')));
      await tester.pumpAndSettle();
      final saved = store.items(PopulationStore.collectionWorkReminders);
      expect(saved, hasLength(1));
      expect(saved.single['rules'], '1=5;5=0');
      expect(saved.single['plate'], '川A12345');
      expect(tester.takeException(), isNull);
    });
  });
}
