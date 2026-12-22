// LifeOS v1.6 纪念日：纯函数边界 + 页面/表单/删除/分享/窄屏 Widget 测试。
// 运行：flutter test --no-pub test/anniversary_test.dart
// 全程使用 FakeAnniversaryApi，不连真实网络、不读真实 SharedPreferences。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/anniversary_page.dart';
import 'package:lifeos_app/services/anniversary_service.dart';
import 'package:lifeos_app/utils/anniversary.dart';
import 'package:lifeos_app/utils/lunar_calendar.dart';

Anniversary _rec({
  String id = 'A',
  String title = '测试纪念日',
  AnniversaryKind kind = AnniversaryKind.anniversary,
  String target = '2016-12-20',
  RepeatRule repeat = RepeatRule.yearly,
  String calendar = 'solar',
  List<int> remind = const <int>[1, 3, 7],
  List<int> milestones = const <int>[100, 365, 1000],
  String note = '',
}) =>
    Anniversary(
      id: id,
      title: title,
      kind: kind,
      targetDate: target,
      repeatRule: repeat,
      calendarType: calendar,
      remindDays: remind,
      milestones: milestones,
      note: note,
    );

DateTime _d(int y, int m, int d) => DateTime(y, m, d);

/// Widget 测试默认画布只有 800x600；列表页/表单较长，用高画布避免 ListView 懒加载导致未构建的项找不到。
void _useTallView(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 4800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class FakeAnniversaryApi implements AnniversaryApi {
  FakeAnniversaryApi({List<Anniversary> seed = const <Anniversary>[], DateTime? today})
      : items = [...seed],
        fixedToday = today ?? DateTime(2026, 12, 20);

  final List<Anniversary> items;
  DateTime fixedToday;
  bool failNextLoad = false;
  final List<String> acked = <String>[];
  int deletedCalls = 0;
  int _seq = 0;

  List<ComputedAnniversary> get _computed => items.map((e) => computeAnniversary(e, fixedToday)).toList();

  @override
  Future<List<Anniversary>> list() async {
    if (failNextLoad) {
      failNextLoad = false;
      throw const AnniversaryApiException(0, '模拟网络错误');
    }
    return [...items];
  }

  @override
  Future<List<ComputedAnniversary>> upcoming({int days = 30, DateTime? today}) async {
    if (failNextLoad) {
      failNextLoad = false;
      throw const AnniversaryApiException(0, '模拟网络错误');
    }
    return sortUpcoming(_computed.where((c) => withinUpcomingWindow(c, days)).toList());
  }

  @override
  Future<List<AnniversaryReminder>> reminders({DateTime? today}) async {
    if (failNextLoad) {
      failNextLoad = false;
      throw const AnniversaryApiException(0, '模拟网络错误');
    }
    return buildReminders(items, fixedToday).where((r) => !acked.contains(r.dedupKey)).toList();
  }

  @override
  Future<Anniversary> create(Anniversary draft) async {
    final saved = Anniversary(
      id: 'new-${++_seq}',
      ownerId: 'fake-owner',
      title: draft.title,
      kind: draft.kind,
      targetDate: draft.targetDate,
      repeatRule: draft.repeatRule,
      calendarType: draft.calendarType,
      remindDays: draft.remindDays,
      milestones: draft.milestones,
      note: draft.note,
    );
    items.add(saved);
    return saved;
  }

  @override
  Future<Anniversary> update(String id, Anniversary draft) async {
    final idx = items.indexWhere((e) => e.id == id);
    if (idx < 0) throw const AnniversaryApiException(404, '不存在');
    final saved = Anniversary(
      id: id,
      ownerId: items[idx].ownerId,
      title: draft.title,
      kind: draft.kind,
      targetDate: draft.targetDate,
      repeatRule: draft.repeatRule,
      calendarType: draft.calendarType,
      remindDays: draft.remindDays,
      milestones: draft.milestones,
      note: draft.note,
    );
    items[idx] = saved;
    return saved;
  }

  @override
  Future<void> delete(String id) async {
    deletedCalls++;
    items.removeWhere((e) => e.id == id);
  }

  @override
  Future<ShareCardResult> shareCard(String id, {DateTime? today}) async {
    final matches = _computed.where((e) => e.id == id).toList();
    if (matches.isEmpty) throw const AnniversaryApiException(404, '不存在');
    final c = matches.first;
    return ShareCardResult(
      id: id,
      generatedFor: formatDate(fixedToday),
      text: buildLocalShareCardText(c, today: fixedToday),
      card: <String, dynamic>{},
    );
  }

  @override
  Future<int> acknowledgeReminders(List<String> dedupKeys, {DateTime? today}) async {
    var n = 0;
    for (final k in dedupKeys) {
      if (!acked.contains(k)) {
        acked.add(k);
        n++;
      }
    }
    return n;
  }
}

Widget _host(FakeAnniversaryApi api) => MaterialApp(
      home: AnniversaryPage(service: api, today: api.fixedToday),
    );

void main() {
  String? copiedText;
  setUp(() {
    copiedText = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  group('日历日期纯运算', () {
    test('闰年与每月天数', () {
      expect(isLeapYear(2024), isTrue);
      expect(isLeapYear(2025), isFalse);
      expect(isLeapYear(2000), isTrue);
      expect(isLeapYear(1900), isFalse);
      expect(daysInMonth(2024, 2), 29);
      expect(daysInMonth(2025, 2), 28);
      expect(daysInMonth(2026, 4), 30);
      expect(parseDateOnly('2025-02-29'), isNull);
      expect(parseDateOnly('2024-02-29'), isNotNull);
      expect(parseDateOnly('2026-04-31'), isNull);
      expect(parseDateOnly('2026-13-01'), isNull);
      expect(parseDateOnly('2026-1-1'), isNull);
      expect(formatDate(_d(2026, 1, 5)), '2026-01-05');
    });

    test('短月：1/31 monthly 在 2 月取 2/28 或 2/29、4 月取 4/30', () {
      expect(formatDate(occurrenceInMonth(31, 2025, 2)), '2025-02-28');
      expect(formatDate(occurrenceInMonth(31, 2024, 2)), '2024-02-29');
      expect(formatDate(occurrenceInMonth(31, 2026, 4)), '2026-04-30');
      expect(formatDate(occurrenceInMonth(31, 2026, 5)), '2026-05-31');
      const rule = RepeatRule.monthly;
      final target = _d(2026, 1, 31);
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 1, 31))!), '2026-01-31');
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 2, 1))!), '2026-02-28');
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 2, 28))!), '2026-02-28');
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 3, 1))!), '2026-03-31');
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 4, 1))!), '2026-04-30');
      // 闰年：2028-01-31 之后到 2028-02 → 2028-02-29
      final t2 = _d(2028, 1, 31);
      expect(formatDate(nextOccurrence(t2, rule, _d(2028, 2, 1))!), '2028-02-29');
      expect(formatDate(nextOccurrence(t2, rule, _d(2028, 2, 29))!), '2028-02-29');
      expect(formatDate(nextOccurrence(t2, rule, _d(2028, 3, 1))!), '2028-03-31');
    });

    test('yearly：2/29 在平年取 2/28；12/31 正常跨年', () {
      const rule = RepeatRule.yearly;
      final feb29 = _d(2024, 2, 29);
      expect(formatDate(nextOccurrence(feb29, rule, _d(2024, 2, 28))!), '2024-02-29');
      expect(formatDate(nextOccurrence(feb29, rule, _d(2024, 2, 29))!), '2024-02-29');
      expect(formatDate(nextOccurrence(feb29, rule, _d(2024, 3, 1))!), '2025-02-28');
      expect(formatDate(nextOccurrence(feb29, rule, _d(2025, 2, 28))!), '2025-02-28');
      expect(formatDate(nextOccurrence(feb29, rule, _d(2025, 3, 1))!), '2026-02-28');
      expect(formatDate(nextOccurrence(feb29, rule, _d(2027, 3, 1))!), '2028-02-29');

      final dec31 = _d(2025, 12, 31);
      expect(formatDate(nextOccurrence(dec31, rule, _d(2026, 1, 1))!), '2026-12-31');
      expect(formatDate(nextOccurrence(dec31, rule, _d(2026, 12, 31))!), '2026-12-31');
      expect(formatDate(nextOccurrence(dec31, rule, _d(2027, 1, 1))!), '2027-12-31');
    });

    test('weekly：跨月/跨年按 7 天整数倍推进', () {
      const rule = RepeatRule.weekly;
      final target = _d(2026, 12, 20);
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 12, 20))!), '2026-12-20');
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 12, 21))!), '2026-12-27');
      expect(formatDate(nextOccurrence(target, rule, _d(2026, 12, 27))!), '2026-12-27');
      expect(formatDate(nextOccurrence(target, rule, _d(2027, 1, 1))!), '2027-01-03');
      expect(formatDate(nextOccurrence(target, rule, _d(2027, 1, 3))!), '2027-01-03');
      expect(formatDate(nextOccurrence(target, rule, _d(2027, 1, 4))!), '2027-01-10');
    });

    test('repeat none：target >= today 返回 target，否则 null', () {
      final t = _d(2026, 12, 20);
      expect(formatDate(nextOccurrence(t, RepeatRule.none, _d(2026, 12, 19))!), '2026-12-20');
      expect(formatDate(nextOccurrence(t, RepeatRule.none, _d(2026, 12, 20))!), '2026-12-20');
      expect(nextOccurrence(t, RepeatRule.none, _d(2026, 12, 21)), isNull);
    });

    test('diffDays / addDays 用日历序数，不受夏令时影响', () {
      expect(diffDays(_d(2026, 12, 20), _d(2027, 12, 20)), 365);
      expect(diffDays(_d(2016, 12, 20), _d(2026, 12, 20)), 3652);
      expect(diffDays(_d(2024, 2, 28), _d(2024, 3, 1)), 2);
      expect(formatDate(addDays(_d(2026, 12, 31), 1)), '2027-01-01');
      expect(formatDate(addDays(_d(2024, 2, 28), 1)), '2024-02-29');
      expect(formatDate(addDays(_d(2024, 3, 1), -1)), '2024-02-29');
      expect(formatDate(addDays(_d(2026, 3, 1), -1)), '2026-02-28');
      expect(diffDays(_d(2026, 6, 1), _d(2026, 10, 1)), 122);
    });
  });

  group('computeAnniversary 正数 / 倒数', () {
    test('固定倒数日：未来 / 当天 / 已过（不滚到未来）', () {
      final r = _rec(id: 'C', kind: AnniversaryKind.countdown, repeat: RepeatRule.none, target: '2026-12-25', milestones: <int>[]);
      final before = computeAnniversary(r, _d(2026, 11, 25));
      expect(before.direction, AnniversaryDirection.future);
      expect(before.daysRemaining, 30);
      expect(before.daysPassed, 0);
      expect(before.nextAnniversaryNumber, isNull);
      expect(before.isToday, isFalse);

      final today = computeAnniversary(r, _d(2026, 12, 25));
      expect(today.direction, AnniversaryDirection.today);
      expect(today.daysRemaining, 0);
      expect(today.isToday, isTrue);
      expect(formatDate(today.nextOccurrence!), '2026-12-25');

      final after = computeAnniversary(r, _d(2026, 12, 28));
      expect(after.direction, AnniversaryDirection.past);
      expect(after.daysRemaining, -3);
      expect(after.daysPassed, 3);
      expect(after.elapsedDays, 3);
      expect(after.isOverdueCountdown, isTrue);
      expect(formatDate(after.nextOccurrence!), '2026-12-25'); // 固定目标，不滚到未来
      expect(after.nextMilestone, isNull);
    });

    test('倒数日里程碑只对未来有效（target - N 天）', () {
      final r = _rec(id: 'C', kind: AnniversaryKind.countdown, repeat: RepeatRule.none, target: '2026-12-25', milestones: <int>[1, 5, 30]);
      final c = computeAnniversary(r, _d(2026, 12, 20));
      expect(c.nextMilestone!.type, 'days_before');
      expect(c.nextMilestone!.value, 5);
      expect(formatDate(c.nextMilestone!.date), '2026-12-20');
      expect(c.nextMilestone!.daysRemaining, 0);
      expect(c.nextMilestone!.label, '倒数 5 天');
      final c2 = computeAnniversary(r, _d(2026, 12, 21));
      expect(c2.nextMilestone!.value, 1);
      expect(formatDate(c2.nextMilestone!.date), '2026-12-24');
      expect(c2.nextMilestone!.daysRemaining, 3);
    });

    test('周年正数：今天当天 days_remaining=0 且计数不跳年', () {
      final r = _rec(id: 'A1', target: '2016-12-20', repeat: RepeatRule.yearly, milestones: <int>[100, 365, 1000]);
      final c = computeAnniversary(r, _d(2026, 12, 20));
      expect(c.direction, AnniversaryDirection.today);
      expect(c.isToday, isTrue);
      expect(c.elapsedDays, 3652);
      expect(c.yearsCount, 10);
      expect(c.nextAnniversaryNumber, 11);
      expect(formatDate(c.nextOccurrence!), '2026-12-20');
      expect(c.daysRemaining, 0);
      expect(c.nextMilestone!.type, 'years');
      expect(c.nextMilestone!.value, 11);
      expect(formatDate(c.nextMilestone!.date), '2027-12-20');
      expect(c.nextMilestone!.daysRemaining, 365);
      expect(c.nextMilestone!.label, '11 周年');
      // 不重复列出今天已实现的里程碑
      expect(c.nextMilestone!.date.isAfter(_d(2026, 12, 20)), isTrue);
    });

    test('周年正数：今天之后仍为正数，下一次周年在未来', () {
      final r = _rec(id: 'A1', target: '2016-12-20', repeat: RepeatRule.yearly);
      final c = computeAnniversary(r, _d(2026, 12, 21));
      expect(c.direction, AnniversaryDirection.past);
      expect(c.elapsedDays, 3653);
      expect(c.yearsCount, 10);
      expect(c.nextAnniversaryNumber, 11);
      expect(formatDate(c.nextOccurrence!), '2027-12-20');
      expect(c.daysRemaining, 364); // 2026-12-21 → 2027-12-20
      expect(c.nextMilestone!.value, 11);
      expect(formatDate(c.nextMilestone!.date), '2027-12-20');
      expect(c.nextMilestone!.daysRemaining, 364);
    });

    test('一年内的新纪念日：已开始正数，同时给出第 1 个周年倒数', () {
      final r = _rec(id: 'A3', target: '2026-12-05', repeat: RepeatRule.yearly, milestones: <int>[]);
      final c = computeAnniversary(r, _d(2026, 12, 20));
      expect(c.direction, AnniversaryDirection.past);
      expect(c.elapsedDays, 15);
      expect(c.yearsCount, 0);
      expect(c.nextAnniversaryNumber, 1);
      expect(formatDate(c.nextOccurrence!), '2027-12-05');
      expect(c.daysRemaining, 350);
      expect(c.nextMilestone!.type, 'years');
      expect(c.nextMilestone!.value, 1);
      expect(c.nextMilestone!.label, '1 周年');
      expect(c.nextMilestone!.daysRemaining, 350);
    });

    test('repeat=none 的纪念日：当天 today，之后 past 且无下一次', () {
      final r = _rec(id: 'M', target: '2026-12-20', repeat: RepeatRule.none);
      final today = computeAnniversary(r, _d(2026, 12, 20));
      expect(today.direction, AnniversaryDirection.today);
      expect(today.daysRemaining, 0);
      expect(formatDate(today.nextOccurrence!), '2026-12-20');
      expect(today.nextAnniversaryNumber, isNull);
      final after = computeAnniversary(r, _d(2026, 12, 21));
      expect(after.direction, AnniversaryDirection.past);
      expect(after.nextOccurrence, isNull);
      expect(after.daysRemaining, isNull);
      expect(after.elapsedDays, 1);
      expect(after.yearsCount, 0);
    });

    test('生日：闰日 2/29 在平年按 2/28 过；周岁正确', () {
      final r = _rec(id: 'B1', kind: AnniversaryKind.birthday, target: '2024-02-29', repeat: RepeatRule.yearly, milestones: <int>[100, 365, 1000]);
      final a = computeAnniversary(r, _d(2024, 2, 28));
      expect(a.direction, AnniversaryDirection.future);
      expect(a.daysRemaining, 1);
      expect(formatDate(a.nextOccurrence!), '2024-02-29');
      expect(a.yearsCount, 0);

      final b = computeAnniversary(r, _d(2024, 2, 29));
      expect(b.direction, AnniversaryDirection.today);
      expect(b.daysRemaining, 0);
      expect(b.yearsCount, 0);
      expect(b.nextAnniversaryNumber, 1);

      final c = computeAnniversary(r, _d(2025, 2, 28));
      expect(c.direction, AnniversaryDirection.today);
      expect(c.yearsCount, 1);
      expect(formatDate(c.nextOccurrence!), '2025-02-28');
      expect(c.daysRemaining, 0);

      final d = computeAnniversary(r, _d(2025, 3, 1));
      expect(d.direction, AnniversaryDirection.past);
      expect(d.yearsCount, 1);
      expect(formatDate(d.nextOccurrence!), '2026-02-28');
      expect(d.daysRemaining, 364);
    });

    test('未开始的生日/纪念日：future，倒数到 target', () {
      final r = _rec(id: 'F', kind: AnniversaryKind.birthday, target: '2026-12-25', repeat: RepeatRule.yearly, milestones: <int>[]);
      final c = computeAnniversary(r, _d(2026, 12, 20));
      expect(c.direction, AnniversaryDirection.future);
      expect(c.daysRemaining, 5);
      expect(formatDate(c.nextOccurrence!), '2026-12-25');
      expect(c.nextAnniversaryNumber, 1);
      expect(c.elapsedDays, 0);
      expect(c.yearsCount, 0);
    });
  });

  group('sortUpcoming / withinUpcomingWindow', () {
    test('今天 → 未来（天数升序）→ 正数（有下一次在前按剩余天数升序；无下一次按已过天数降序）', () {
      final today = _d(2026, 12, 20);
      final items = [
        _rec(id: 'past-far', target: '2016-12-20', repeat: RepeatRule.none), // 无下一次，已过 3652
        _rec(id: 'future-10', kind: AnniversaryKind.countdown, target: '2026-12-30', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'past-next3', target: '2015-12-23', repeat: RepeatRule.yearly), // 下一次 3 天后
        _rec(id: 'today', target: '2016-12-20', repeat: RepeatRule.yearly),
        _rec(id: 'future-2', kind: AnniversaryKind.countdown, target: '2026-12-22', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'past-next365', target: '2015-12-19', repeat: RepeatRule.yearly, milestones: <int>[]), // 下一次 2027-12-19（364 天后）
        _rec(id: 'past-none', target: '2026-12-18', repeat: RepeatRule.none, milestones: <int>[]), // 无下一次，已过 2
      ].map((e) {
        // past-far 与 today 同 id 冲突风险：给不同 id 已在上面区分（today vs past-next365 同为 2016-12-20）
        return computeAnniversary(e, today);
      }).toList();
      final sorted = sortUpcoming(items);
      expect(sorted.map((e) => e.id).toList(), ['today', 'future-2', 'future-10', 'past-next3', 'past-next365', 'past-far', 'past-none']);
    });

    test('窗口：已开始的正数恒保留；已过固定倒数排除；未来受 days 限制', () {
      final today = _d(2026, 12, 20);
      final positive = computeAnniversary(_rec(id: 'P', target: '2016-12-20', repeat: RepeatRule.yearly), today);
      final countdownPast = computeAnniversary(
          _rec(id: 'CP', kind: AnniversaryKind.countdown, target: '2026-12-15', repeat: RepeatRule.none, milestones: <int>[]), today);
      final future7 = computeAnniversary(
          _rec(id: 'F7', kind: AnniversaryKind.countdown, target: '2026-12-27', repeat: RepeatRule.none, milestones: <int>[]), today);
      final future30 = computeAnniversary(
          _rec(id: 'F30', kind: AnniversaryKind.countdown, target: '2027-01-19', repeat: RepeatRule.none, milestones: <int>[]), today);
      expect(withinUpcomingWindow(positive, 1), isTrue); // 正数始终保留
      expect(withinUpcomingWindow(countdownPast, 30), isFalse);
      expect(withinUpcomingWindow(future7, 7), isTrue);
      expect(withinUpcomingWindow(future7, 6), isFalse);
      expect(withinUpcomingWindow(future30, 30), isTrue);
      expect(withinUpcomingWindow(future30, 29), isFalse);
    });
  });

  group('农历纪念日纯函数（与服务端等价）', () {
    test('农历八月十五生日：下一次公历 2027-09-15 / 2028-10-03，方向与整年数', () {
      final r = _rec(id: 'L1', title: '农历中秋生日', kind: AnniversaryKind.birthday, target: '2026-09-25', calendar: 'lunar', milestones: <int>[]);
      final before = computeAnniversary(r, _d(2026, 9, 20));
      expect(before.direction, AnniversaryDirection.future);
      expect(formatDate(before.nextOccurrence!), '2026-09-25');
      expect(before.daysRemaining, 5);
      expect(before.yearsCount, 0);

      final today = computeAnniversary(r, _d(2026, 9, 25));
      expect(today.direction, AnniversaryDirection.today);
      expect(today.daysRemaining, 0);
      expect(today.yearsCount, 0);
      expect(today.nextAnniversaryNumber, 1);
      expect(formatDate(today.nextMilestone!.date), '2027-09-15');
      expect(today.nextMilestone!.label, '1 周岁');

      final after = computeAnniversary(r, _d(2026, 12, 20));
      expect(after.direction, AnniversaryDirection.past);
      expect(formatDate(after.nextOccurrence!), '2027-09-15');
      expect(after.daysRemaining, diffDays(_d(2026, 12, 20), _d(2027, 9, 15)));
      expect(after.yearsCount, 0);
      expect(after.nextAnniversaryNumber, 1);
      expect(after.isLunar, isTrue);
      expect(after.lunarAnchorLabel, '农历八月十五');
      expect(lunarNextOccurrenceSummary(after), '农历八月十五 · 下一次公历 2027-09-15（269 天后）');
      expect(lunarNextOccurrenceSummary(today), '农历八月十五 · 下一次公历 2026-09-25（就是今天）');

      final nextYear = computeAnniversary(r, _d(2027, 9, 15));
      expect(nextYear.direction, AnniversaryDirection.today);
      expect(nextYear.yearsCount, 1);
      expect(nextYear.nextAnniversaryNumber, 2);
      expect(formatDate(nextYear.nextMilestone!.date), '2028-10-03');

      final pastNext = computeAnniversary(r, _d(2027, 9, 16));
      expect(pastNext.direction, AnniversaryDirection.past);
      expect(formatDate(pastNext.nextOccurrence!), '2028-10-03');
      expect(pastNext.yearsCount, 1);
      expect(pastNext.nextAnniversaryNumber, 2);
    });

    test('闰月生日（2025 闰六月初一）：当年优先闰月、次年回退平月；平月不漂到闰月', () {
      final leap = _rec(id: 'L2', title: '闰六月生日', kind: AnniversaryKind.birthday, target: '2025-07-25', calendar: 'lunar', milestones: <int>[]);
      expect(formatDate(computeAnniversary(leap, _d(2025, 6, 1)).nextOccurrence!), '2025-07-25');
      final onDay = computeAnniversary(leap, _d(2025, 7, 25));
      expect(onDay.direction, AnniversaryDirection.today);
      expect(onDay.daysRemaining, 0);
      final fallback = computeAnniversary(leap, _d(2025, 8, 1));
      expect(fallback.direction, AnniversaryDirection.past);
      expect(formatDate(fallback.nextOccurrence!), '2026-07-14');
      expect(fallback.yearsCount, 0);
      expect(fallback.nextAnniversaryNumber, 1);
      final fallbackToday = computeAnniversary(leap, _d(2026, 7, 14));
      expect(fallbackToday.direction, AnniversaryDirection.today);
      expect(fallbackToday.yearsCount, 1);
      expect(formatDate(fallbackToday.nextMilestone!.date), '2027-07-04');

      final regular = _rec(id: 'L3', title: '平六月生日', kind: AnniversaryKind.birthday, target: '2025-06-25', calendar: 'lunar', milestones: <int>[]);
      final after = computeAnniversary(regular, _d(2025, 7, 26));
      expect(formatDate(after.nextOccurrence!), '2026-07-14');
      expect(after.direction, AnniversaryDirection.past);
    });

    test('腊月三十遇小月回退廿九；跨年腊八；提醒窗口基于下一次公历日期', () {
      final eve = _rec(id: 'L4', title: '腊月三十生日', kind: AnniversaryKind.birthday, target: '2024-02-09', calendar: 'lunar', milestones: <int>[]);
      final next1 = computeAnniversary(eve, _d(2026, 1, 1));
      expect(formatDate(next1.nextOccurrence!), '2026-02-16'); // 2025 腊月 29 天
      expect(next1.yearsCount, 1);
      expect(next1.nextAnniversaryNumber, 2);
      expect(computeAnniversary(eve, _d(2024, 2, 9)).direction, AnniversaryDirection.today);

      final laba = _rec(id: 'L5', title: '腊八', target: '2027-01-15', calendar: 'lunar', milestones: <int>[]);
      final before = computeAnniversary(laba, _d(2026, 12, 20));
      expect(before.direction, AnniversaryDirection.future);
      expect(before.daysRemaining, 26);
      final after = computeAnniversary(laba, _d(2027, 1, 16));
      expect(after.direction, AnniversaryDirection.past);
      expect(formatDate(after.nextOccurrence!), '2028-01-04');

      final rec = _rec(id: 'R1', title: '农历中秋生日', kind: AnniversaryKind.birthday, target: '2026-09-25', calendar: 'lunar', milestones: <int>[]);
      List<String> keys(DateTime day) => buildReminders([rec], day)
          .where((x) => x.reminderType == 'occasion')
          .map((x) => x.dedupKey)
          .toList();
      expect(keys(_d(2027, 9, 8)), <String>['R1:2027-09-15:7']);
      expect(keys(_d(2027, 9, 12)), <String>['R1:2027-09-15:3']);
      expect(keys(_d(2027, 9, 14)), <String>['R1:2027-09-15:1']);
      expect(keys(_d(2027, 9, 15)), <String>['R1:2027-09-15:0']);
      expect(keys(_d(2027, 9, 10)), isEmpty);
      expect(keys(_d(2026, 9, 18)), <String>['R1:2026-09-25:7']);
    });

    test('validateAnniversaryDraft 农历校验与 copyWith 保留 calendarType', () {
      expect(
        validateAnniversaryDraft(
          title: '农历生日',
          targetDate: '2026-09-25',
          remindDays: const <int>[1],
          milestones: const <int>[],
          note: '',
          calendarType: 'lunar',
          lunarMonth: 2,
          lunarDay: 30,
          lunarYear: 2026,
        ),
        contains('没有三十'),
      );
      expect(
        validateAnniversaryDraft(
          title: '农历生日',
          targetDate: '2026-09-25',
          remindDays: const <int>[1],
          milestones: const <int>[],
          note: '',
          calendarType: 'lunar',
          lunarMonth: 8,
          lunarDay: 15,
          lunarYear: 2026,
        ),
        isNull,
      );
      expect(
        validateAnniversaryDraft(
          title: 'x',
          targetDate: '2026-09-25',
          remindDays: const <int>[1],
          milestones: const <int>[],
          note: '',
          calendarType: 'lunar',
          lunarMonth: 6,
          lunarDay: 1,
          lunarLeap: true,
          lunarYear: 2026,
        ),
        contains('没有闰六月'),
      );
      final a = _rec(calendar: 'lunar').copyWith(title: '改名');
      expect(a.calendarType, 'lunar');
      final parsed = Anniversary.fromJson(<String, dynamic>{
        'id': 'x',
        'title': '农历',
        'kind': 'birthday',
        'target_date': '2026-09-25',
        'repeat_rule': 'yearly',
        'calendar_type': 'lunar',
      });
      expect(parsed.calendarType, 'lunar');
      expect(parsed.toWriteJson()['calendar_type'], 'lunar');
      expect(lunarToLabel(_d(2026, 9, 25)), '农历八月十五');
    });
  });

  group('buildReminders 提前 1/3/7 天 + 当天 + 里程碑 + dedup_key', () {
    final today = _d(2026, 12, 20);

    test('当天必提醒；提前天数只在 remind_days 中命中；2 天不命中', () {
      final records = [
        _rec(id: 'TODAY', title: '今天生日', kind: AnniversaryKind.birthday, target: '2000-12-20', repeat: RepeatRule.yearly, milestones: <int>[]),
        _rec(id: 'D1', title: '一天后', kind: AnniversaryKind.countdown, target: '2026-12-21', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'D3', title: '三天后', kind: AnniversaryKind.countdown, target: '2026-12-23', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'D7', title: '七天后', kind: AnniversaryKind.countdown, target: '2026-12-27', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'D2', title: '两天后不提醒', kind: AnniversaryKind.countdown, target: '2026-12-22', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'OFF', title: '只提醒当天', kind: AnniversaryKind.countdown, target: '2026-12-23', repeat: RepeatRule.none, remind: <int>[], milestones: <int>[]),
      ];
      final rs = buildReminders(records, today);
      expect(rs.map((r) => r.dedupKey).toList(), ['TODAY:2026-12-20:0', 'D1:2026-12-21:1', 'D3:2026-12-23:3', 'D7:2026-12-27:7']);
      expect(rs.every((r) => r.reminderType == 'occasion'), isTrue);
      expect(rs.every((r) => r.acknowledged == false), isTrue);
      final d3 = rs.firstWhere((r) => r.anniversaryId == 'D3');
      expect(d3.label, '提前 3 天');
      expect(d3.occurrenceDate, '2026-12-23');
      expect(d3.message.contains('三天后'), isTrue);
      expect(d3.message.contains('还有 3 天'), isTrue);
      final todayR = rs.first;
      expect(todayR.label, '今天');
      expect(todayR.message.contains('就是今天'), isTrue);
    });

    test('已开始的重复周年/生日（direction=past）下一次周年在窗口内同样命中', () {
      // 2015-12-23 的周年：今天 2026-12-20 时为「已开始正数」，下一次周年 2026-12-23 还有 3 天
      final r = _rec(id: 'Y3', title: '相识纪念日', target: '2015-12-23', repeat: RepeatRule.yearly, milestones: <int>[]);
      final c = computeAnniversary(r, today);
      expect(c.direction, AnniversaryDirection.past);
      expect(c.daysRemaining, 3);
      final rs = buildReminders([r], today);
      expect(rs.map((x) => x.dedupKey).toList(), ['Y3:2026-12-23:3', 'Y3:milestone:years:11:2026-12-23:3']);
      expect(rs.first.reminderType, 'occasion');
      expect(rs.first.occurrenceDate, '2026-12-23');
      // 不在 remind_days 里的提前天数不命中
      final off = _rec(id: 'Y3off', title: '相识纪念日', target: '2015-12-23', repeat: RepeatRule.yearly, remind: <int>[1, 7], milestones: <int>[]);
      expect(buildReminders([off], today), isEmpty);
    });

    test('已过期的固定倒数日不提醒；过去的一次性纪念日不提醒', () {
      final overdue = _rec(id: 'OD', title: '已过期', kind: AnniversaryKind.countdown, target: '2026-12-15', repeat: RepeatRule.none, milestones: <int>[]);
      final oldOnce = _rec(id: 'ONCE', title: '过去一次性', target: '2025-12-20', repeat: RepeatRule.none, milestones: <int>[]);
      expect(buildReminders([overdue, oldOnce], today), isEmpty);
    });

    test('里程碑提醒：当天 + 提前 1/3/7 天；dedup_key 含 type/value/date/days_before；与到期提醒各自独立', () {
      // 2016-12-20 + 3652 天 = 2026-12-20（今天正好 3652 天？不：3652 不是里程碑）。用自定义 milestone = 3653 → 2026-12-21。
      final r = _rec(
        id: 'MS',
        title: '结婚纪念日',
        kind: AnniversaryKind.anniversary,
        target: '2016-12-20',
        repeat: RepeatRule.yearly,
        milestones: <int>[3653, 100, 4000],
      );
      final rs = buildReminders([r], today);
      final keys = rs.map((x) => x.dedupKey).toList();
      // 到期：今天就是 2026-12-20（occasion）；里程碑：3653 天 = 2026-12-21（提前 1 天，milestone）
      expect(keys, contains('MS:2026-12-20:0'));
      expect(keys, contains('MS:milestone:days:3653:2026-12-21:1'));
      final ms = rs.firstWhere((x) => x.reminderType == 'milestone');
      expect(ms.daysBefore, 1);
      expect(ms.label, '提前 1 天 · 3653 天');
      expect(ms.message.contains('即将达成里程碑'), isTrue);
      expect(ms.message.contains('2026-12-21'), isTrue);
      // 4000 天在多个提前窗口之外
      expect(keys.where((k) => k.contains('4000')), isEmpty);

      // 整年周年自动生成「years」里程碑（与 milestones 是否含整数天无关；milestones=[] 仍提醒整年）
      final r2 = _rec(id: 'YR', title: '周年', target: '2015-12-23', repeat: RepeatRule.yearly, milestones: <int>[]);
      final rs2 = buildReminders([r2], today);
      expect(rs2.map((x) => x.dedupKey).toList(), containsAll(<String>[
        'YR:2026-12-23:3',
        'YR:milestone:years:11:2026-12-23:3',
      ]));
      final ms2 = rs2.firstWhere((x) => x.reminderType == 'milestone');
      expect(ms2.label, '提前 3 天 · 11 周年');
      expect(ms2.message.contains('即将达成里程碑：11 周年'), isTrue);
    });

    test('里程碑当天：label 为「今天 · …」，消息为「今天达成里程碑」', () {
      final r = _rec(id: 'MS0', title: '入职纪念日', target: '2025-12-20', repeat: RepeatRule.yearly, milestones: <int>[365]);
      final rs = buildReminders([r], today);
      final ms = rs.firstWhere((x) => x.reminderType == 'milestone' && x.dedupKey.contains('days:365'));
      expect(ms.daysBefore, 0);
      expect(ms.occurrenceDate, '2026-12-20');
      expect(ms.label, '今天 · 365 天');
      expect(ms.message, '「入职纪念日」今天达成里程碑：365 天');
    });

    test('dedup_key 稳定且互不重复', () {
      final records = [
        _rec(id: 'A', title: 'A', target: '2015-12-23', repeat: RepeatRule.yearly, milestones: <int>[100, 365, 1000]),
        _rec(id: 'B', title: 'B', kind: AnniversaryKind.countdown, target: '2026-12-23', repeat: RepeatRule.none, milestones: <int>[3]),
        _rec(id: 'C', title: 'C', kind: AnniversaryKind.birthday, target: '2000-12-20', repeat: RepeatRule.yearly, milestones: <int>[100, 365, 1000]),
      ];
      final rs = buildReminders(records, today);
      final keys = rs.map((r) => r.dedupKey).toList();
      expect(keys.toSet().length, keys.length);
      expect(buildReminders(records, today).map((r) => r.dedupKey).toList(), keys); // 纯函数确定可重复
      // 两个不同奖项/不同天数的提醒 key 不同
      final aKeys = keys.where((k) => k.startsWith('A:')).toList();
      expect(aKeys, containsAll(<String>['A:milestone:years:11:2026-12-23:3']));
      expect(keys.where((k) => k.startsWith('C:')), contains('C:2026-12-20:0'));
    });
  });

  group('表单校验纯函数 + 分享文本', () {
    test('validateAnniversaryDraft', () {
      expect(validateAnniversaryDraft(title: '  ', targetDate: '2026-12-20', remindDays: const <int>[1], milestones: const <int>[100], note: ''), '请填写标题');
      expect(validateAnniversaryDraft(title: 'x' * 51, targetDate: '2026-12-20', remindDays: const <int>[1], milestones: const <int>[100], note: ''), '标题不能超过 50 个字');
      expect(validateAnniversaryDraft(title: 'ok', targetDate: '2025-02-29', remindDays: const <int>[1], milestones: const <int>[100], note: ''), contains('YYYY-MM-DD'));
      expect(validateAnniversaryDraft(title: 'ok', targetDate: '2026-12-20', remindDays: const <int>[2], milestones: const <int>[100], note: ''), '提醒只能提前 1/3/7 天');
      expect(validateAnniversaryDraft(title: 'ok', targetDate: '2026-12-20', remindDays: const <int>[1], milestones: const <int>[0], note: ''), contains('1–36500'));
      expect(validateAnniversaryDraft(title: 'ok', targetDate: '2026-12-20', remindDays: const <int>[1], milestones: const <int>[36501], note: ''), contains('1–36500'));
      expect(validateAnniversaryDraft(title: 'ok', targetDate: '2026-12-20', remindDays: const <int>[1, 7], milestones: const <int>[], note: 'n' * 501), '备注不能超过 500 个字');
      expect(validateAnniversaryDraft(title: 'ok', targetDate: '2026-12-20', remindDays: const <int>[1, 7], milestones: const <int>[], note: ''), isNull);
    });

    test('buildLocalShareCardText 包含标题/大数字/日期/里程碑/备注', () {
      final r = _rec(id: 'A1', title: '结婚纪念日', target: '2016-12-20', repeat: RepeatRule.yearly, note: '十年');
      final c = computeAnniversary(r, _d(2026, 12, 20));
      final text = buildLocalShareCardText(c, today: _d(2026, 12, 20));
      expect(text, contains('「结婚纪念日」'));
      expect(text, contains('纪念日 · 就是今天'));
      expect(text, contains('3652 天'));
      expect(text, contains('始于 2016-12-20'));
      expect(text, contains('今天是第 10 个周年'));
      expect(text, contains('下一个里程碑：11 周年 · 2027-12-20（还有 365 天）'));
      expect(text, contains('备注：十年'));
      expect(text, contains('LifeOS 纪念日 · 2026-12-20'));

      final cd = computeAnniversary(_rec(id: 'C', title: '项目上线', kind: AnniversaryKind.countdown, target: '2026-12-25', repeat: RepeatRule.none), _d(2026, 12, 20));
      final t2 = buildLocalShareCardText(cd, today: _d(2026, 12, 20));
      expect(t2, contains('倒数日 · 还有'));
      expect(t2, contains('5 天'));
      expect(t2, contains('还有 5 天 · 2026-12-25'));
    });
  });

  group('AnniversaryPage 渲染', () {
    testWidgets('空态：显示说明与新增按钮，点击进入表单', (tester) async {
      final api = FakeAnniversaryApi();
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_empty_state')), findsOneWidget);
      expect(find.text('还没有纪念日或倒数日'), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_group_positive')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_group_countdown')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('anniversary_empty_add_button')));
      await tester.pumpAndSettle();
      expect(find.text('新增纪念日'), findsWidgets);
      expect(find.byKey(const ValueKey('anniversary_form')), findsOneWidget);
    });

    testWidgets('列表：正数/倒数分组、大数字、日期、到期与里程碑 chip', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi(seed: [
        _rec(id: 'A1', title: '结婚纪念日', target: '2016-12-20', repeat: RepeatRule.yearly),
        _rec(id: 'C7', title: '项目上线', kind: AnniversaryKind.countdown, target: '2026-12-27', repeat: RepeatRule.none, milestones: <int>[100]),
        _rec(id: 'CO', title: '已过期倒数', kind: AnniversaryKind.countdown, target: '2026-12-15', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'B1', title: '妈妈生日', kind: AnniversaryKind.birthday, target: '2000-12-20', repeat: RepeatRule.yearly, milestones: <int>[]),
        _rec(id: 'RF', title: '每月复盘', kind: AnniversaryKind.countdown, target: '2026-10-31', repeat: RepeatRule.monthly, milestones: <int>[]),
      ]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('anniversary_empty_state')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_group_positive')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_group_countdown')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_card_A1')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_card_C7')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_card_CO')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_card_B1')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_card_RF')), findsOneWidget);

      // A1 今天正好 10 周年：大数字 3652，今天 chip，11 周年里程碑 chip
      final a1 = find.byKey(const ValueKey('anniversary_card_A1'));
      expect(find.descendant(of: a1, matching: find.text('3652')), findsOneWidget);
      expect(find.descendant(of: a1, matching: find.text('天 · 就是今天')), findsOneWidget);
      expect(find.descendant(of: a1, matching: find.byKey(const ValueKey('anniversary_today_chip_A1'))), findsOneWidget);
      expect(find.descendant(of: a1, matching: find.byKey(const ValueKey('anniversary_milestone_chip_A1'))), findsOneWidget);
      expect(find.descendant(of: a1, matching: find.textContaining('里程碑 11 周年（2027-12-20 · 还有 365 天）')), findsOneWidget);
      expect(find.descendant(of: a1, matching: find.textContaining('今天 · 2026-12-20')), findsOneWidget);
      expect(find.descendant(of: a1, matching: find.textContaining('婚姻')).evaluate().isEmpty, isTrue);

      // C7：未来 7 天倒数；大数字 7；里程碑为倒数 100 天（已过 → 无）
      final c7 = find.byKey(const ValueKey('anniversary_card_C7'));
      expect(find.descendant(of: c7, matching: find.text('7')), findsOneWidget);
      expect(find.descendant(of: c7, matching: find.text('天 · 还有')), findsOneWidget);
      expect(find.descendant(of: c7, matching: find.textContaining('还有 7 天 · 2026-12-27')), findsOneWidget);

      // CO：已过期倒数 → 已过 5 天 chip；大数字 5；仍留在倒数分组
      final co = find.byKey(const ValueKey('anniversary_card_CO'));
      expect(find.descendant(of: co, matching: find.text('5')), findsOneWidget);
      expect(find.descendant(of: co, matching: find.byKey(const ValueKey('anniversary_overdue_chip_CO'))), findsOneWidget);
      expect(find.descendant(of: co, matching: find.textContaining('已过 5 天')), findsWidgets);

      // RF：10-31 的每月倒计时，今天 12-20，下一发生日应为 2026-12-31，还有 11 天
      final rf = find.byKey(const ValueKey('anniversary_card_RF'));
      expect(find.descendant(of: rf, matching: find.text('11')), findsOneWidget);
      expect(find.descendant(of: rf, matching: find.textContaining('2026-12-31')), findsOneWidget);

      // B1：今天生日（2000-12-20 → 26 岁），大数字 9497 天
      final b1 = find.byKey(const ValueKey('anniversary_card_B1'));
      expect(find.descendant(of: b1, matching: find.textContaining('天 · 今天生日')), findsOneWidget);
    });

    testWidgets('分组顺序：今天 → 未来天数升序 → 已过/正数', (tester) async {
      final api = FakeAnniversaryApi(seed: [
        _rec(id: 'F10', title: '十天后', kind: AnniversaryKind.countdown, target: '2026-12-30', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'T', title: '今天', kind: AnniversaryKind.countdown, target: '2026-12-20', repeat: RepeatRule.none, milestones: <int>[]),
        _rec(id: 'F2', title: '两天后', kind: AnniversaryKind.countdown, target: '2026-12-22', repeat: RepeatRule.none, milestones: <int>[]),
      ]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      final yT = tester.getTopLeft(find.byKey(const ValueKey('anniversary_card_T'))).dy;
      final yF2 = tester.getTopLeft(find.byKey(const ValueKey('anniversary_card_F2'))).dy;
      final yF10 = tester.getTopLeft(find.byKey(const ValueKey('anniversary_card_F10'))).dy;
      expect(yT, lessThan(yF2));
      expect(yF2, lessThan(yF10));
    });

    testWidgets('错误态与重试', (tester) async {
      final api = FakeAnniversaryApi(seed: [_rec(id: 'A1', title: '结婚纪念日')])..failNextLoad = true;
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_error')), findsOneWidget);
      expect(find.textContaining('加载失败'), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_retry_button')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('anniversary_retry_button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_error')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_card_A1')), findsOneWidget);
    });

    testWidgets('提醒标记：显示今日提醒，点「知道了」ack 后消失且不重复提醒', (tester) async {
      final api = FakeAnniversaryApi(seed: [
        _rec(id: 'C7', title: '项目上线', kind: AnniversaryKind.countdown, target: '2026-12-27', repeat: RepeatRule.none, milestones: <int>[]),
      ]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      const key = 'C7:2026-12-27:7';
      expect(find.byKey(const ValueKey('anniversary_reminders_header')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_reminder_$key')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_reminder_chip_C7')), findsOneWidget);
      expect(find.textContaining('还有 7 天（提前 7 天提醒）'), findsOneWidget);
      expect(find.text('提前 7 天'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('anniversary_reminder_ack_$key')));
      await tester.pumpAndSettle();
      expect(api.acked, contains(key));
      expect(find.byKey(const ValueKey('anniversary_reminder_$key')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_reminders_header')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_reminder_chip_C7')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_card_C7')), findsOneWidget);
      expect(find.text('已标记为已提醒'), findsOneWidget);
    });
  });

  group('AnniversaryPage 表单 / 删除 / 分享', () {
    testWidgets('新增表单：校验标题/日期/里程碑，日期选择器，保存后回列表', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi();
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_empty_add_button')));
      await tester.pumpAndSettle();

      // 空标题
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pump();
      expect(find.text('请填写标题'), findsOneWidget);
      expect(api.items, isEmpty);

      // 填标题但没选日期
      await tester.enterText(find.byKey(const ValueKey('anniversary_form_title')), '相恋纪念日');
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pump();
      expect(find.byKey(const ValueKey('anniversary_form_error')), findsOneWidget);
      expect(find.text('请选择日期'), findsOneWidget);
      expect(api.items, isEmpty);

      // 日期选择器（默认 initialDate=注入的今天 2026-12-20）
      await tester.tap(find.byKey(const ValueKey('anniversary_form_date')));
      await tester.pumpAndSettle();
      expect(find.text('选择目标日期'), findsOneWidget);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(find.text('2026-12-20'), findsOneWidget);

      // 非法里程碑
      await tester.enterText(find.byKey(const ValueKey('anniversary_form_milestones')), '0,abc');
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pump();
      expect(find.textContaining('里程碑需为 1–36500 的整数'), findsWidgets);
      expect(api.items, isEmpty);

      // 修正里程碑 + 选择提醒 3 天 & 取消 1 天
      await tester.enterText(find.byKey(const ValueKey('anniversary_form_milestones')), '100,365');
      await tester.tap(find.byKey(const ValueKey('anniversary_form_remind_1')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pumpAndSettle();

      expect(api.items.length, 1);
      final created = api.items.first;
      expect(created.title, '相恋纪念日');
      expect(created.kind, AnniversaryKind.anniversary);
      expect(created.repeatRule, RepeatRule.yearly);
      expect(created.targetDate, '2026-12-20');
      expect(created.milestones, <int>[100, 365]);
      expect(created.remindDays, <int>[3, 7]);
      // 回到列表并刷新
      expect(find.byKey(const ValueKey('anniversary_form')), findsNothing);
      expect(find.byKey(ValueKey('anniversary_card_${created.id}')), findsOneWidget);
    });

    testWidgets('表单：切换为倒数日默认不重复；空里程碑合法', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi();
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_add_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_form_kind_countdown')));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('anniversary_form_title')), '项目上线倒计时');
      await tester.tap(find.byKey(const ValueKey('anniversary_form_date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('anniversary_form_milestones')), '');
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pumpAndSettle();
      expect(api.items.length, 1);
      expect(api.items.first.kind, AnniversaryKind.countdown);
      expect(api.items.first.repeatRule, RepeatRule.none);
      expect(api.items.first.milestones, isEmpty);
    });

    testWidgets('编辑：操作菜单 → 编辑，标题与类型回填并可保存', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi(seed: [_rec(id: 'A1', title: '旧标题', target: '2016-12-20', note: '旧备注')]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_card_A1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_action_edit')));
      await tester.pumpAndSettle();
      expect(find.text('编辑纪念日'), findsWidgets);
      expect(find.text('旧标题'), findsOneWidget);
      expect(find.text('2026-12-20'), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('anniversary_form_title')), '新标题');
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pumpAndSettle();
      expect(api.items.length, 1);
      expect(api.items.first.id, 'A1');
      expect(api.items.first.title, '新标题');
      expect(api.items.first.note, '旧备注'); // 未改字段保留
      expect(find.text('新标题'), findsWidgets);
    });

    testWidgets('删除：底部确认（不用 AlertDialog）→ 取消不删，确认后删除并回到空态', (tester) async {
      final api = FakeAnniversaryApi(seed: [_rec(id: 'A1', title: '要删的纪念日')]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('anniversary_card_A1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_action_delete')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('删除「要删的纪念日」？'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('anniversary_delete_cancel')));
      await tester.pumpAndSettle();
      expect(api.items.length, 1);
      expect(api.deletedCalls, 0);

      await tester.tap(find.byKey(const ValueKey('anniversary_card_A1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_action_delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_delete_confirm')));
      await tester.pumpAndSettle();
      expect(api.deletedCalls, 1);
      expect(api.items, isEmpty);
      expect(find.byKey(const ValueKey('anniversary_empty_state')), findsOneWidget);
      expect(find.text('已删除「要删的纪念日」'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('分享卡片预览：底部弹层展示纯文本，可复制到剪贴板', (tester) async {
      final api = FakeAnniversaryApi(seed: [_rec(id: 'A1', title: '结婚纪念日', target: '2016-12-20', note: '十年')]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_card_A1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_action_share')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('anniversary_share_sheet')), findsOneWidget);
      expect(find.text('分享卡片预览'), findsOneWidget);
      expect(find.text('服务端卡片'), findsOneWidget);
      final textFinder = find.byKey(const ValueKey('anniversary_share_text'));
      expect(textFinder, findsOneWidget);
      final text = tester.widget<SelectableText>(textFinder).data ?? '';
      expect(text, contains('「结婚纪念日」'));
      expect(text, contains('3652 天'));
      expect(text, contains('11 周年'));
      expect(text, contains('备注：十年'));

      await tester.tap(find.byKey(const ValueKey('anniversary_share_copy')));
      await tester.pumpAndSettle();
      expect(copiedText, text);
      expect(find.text('已复制卡片文本'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('anniversary_share_close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_share_sheet')), findsNothing);
    });

    testWidgets('农历新增：切换农历 → 选月份/日期 → 预览下一次公历 → 保存 calendar_type=lunar', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi();
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_add_button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('anniversary_form_title')), '妈妈农历生日');
      await tester.tap(find.byKey(const ValueKey('anniversary_form_kind_birthday')));
      await tester.pump();
      // 默认公历：有公历日期按钮
      expect(find.byKey(const ValueKey('anniversary_form_date')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('anniversary_form_calendar_lunar')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_form_date')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_form_lunar_month')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_form_lunar_day')), findsOneWidget);
      // 默认值为今天（2026-12-20）的农历月日（冬月十二）
      expect(find.text('冬月'), findsOneWidget);
      expect(find.text('十二'), findsOneWidget);
      // 选择八月
      await tester.tap(find.byKey(const ValueKey('anniversary_form_lunar_month')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-八月')));
      await tester.pumpAndSettle();
      // 选择十五
      await tester.tap(find.byKey(const ValueKey('anniversary_form_lunar_day')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-十五')));
      await tester.pumpAndSettle();
      expect(find.text('八月'), findsOneWidget);
      expect(find.text('十五'), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_form_lunar_preview')), findsOneWidget);
      expect(find.textContaining('农历八月十五 · 下一次公历 2027-09-15'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pumpAndSettle();
      expect(api.items.length, 1);
      final created = api.items.first;
      expect(created.title, '妈妈农历生日');
      expect(created.kind, AnniversaryKind.birthday);
      expect(created.calendarType, 'lunar');
      expect(created.targetDate, '2027-09-15');
      expect(created.repeatRule, RepeatRule.yearly);
      // 返回列表：展示农历与下一次公历
      expect(find.byKey(ValueKey('anniversary_lunar_chip_${created.id}')), findsOneWidget);
      expect(find.byKey(ValueKey('anniversary_lunar_next_${created.id}')), findsOneWidget);
      expect(find.textContaining('农历八月十五 · 下一次公历 2027-09-15'), findsWidgets);
    });

    testWidgets('农历节日快捷项：点「中秋节」自动填农历八月十五并补标题，保存成功', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi();
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_empty_add_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_form_calendar_lunar')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_form_festival_中秋节')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('anniversary_form_festival_中秋节')));
      await tester.pumpAndSettle();
      expect(find.text('八月'), findsOneWidget);
      expect(find.text('十五'), findsOneWidget);
      expect(find.textContaining('农历八月十五 · 下一次公历 2027-09-15'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pumpAndSettle();
      expect(api.items.length, 1);
      expect(api.items.first.title, '中秋节');
      expect(api.items.first.calendarType, 'lunar');
      expect(api.items.first.targetDate, '2027-09-15');
      // 农历记录只显示每年/不重复两个重复选项
      await tester.tap(find.byKey(const ValueKey('anniversary_add_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_form_calendar_lunar')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_form_repeat_yearly')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_form_repeat_none')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_form_repeat_monthly')), findsNothing);
      expect(find.byKey(const ValueKey('anniversary_form_repeat_weekly')), findsNothing);
    });

    testWidgets('闰月选项：编辑 2025 闰六月初一的农历记录回显「闰六月」，保存不改农历月日保留原锚点', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi(seed: [
        _rec(id: 'L2', title: '闰六月生日', kind: AnniversaryKind.birthday, target: '2025-07-25', calendar: 'lunar', milestones: <int>[]),
      ]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_card_L2')), findsOneWidget);
      expect(find.textContaining('农历闰六月初一'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('anniversary_card_L2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_action_edit')));
      await tester.pumpAndSettle();
      expect(find.text('闰六月'), findsOneWidget);
      expect(find.text('初一'), findsOneWidget);
      // 打开月份下拉：2025 年有闰六月选项
      await tester.tap(find.byKey(const ValueKey('anniversary_form_lunar_month')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-dropdown-option-闰六月')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-闰六月')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_form_save')));
      await tester.pumpAndSettle();
      expect(api.items.length, 1);
      expect(api.items.first.calendarType, 'lunar');
      expect(api.items.first.targetDate, '2025-07-25'); // 未改农历月日：保留原锚点
    });

    testWidgets('农历记录详情弹层展示农历与下一次公历日期', (tester) async {
      _useTallView(tester);
      final api = FakeAnniversaryApi(seed: [
        _rec(id: 'L1', title: '农历中秋生日', kind: AnniversaryKind.birthday, target: '2026-09-25', calendar: 'lunar', milestones: <int>[]),
      ]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_card_L1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_detail_lunar_L1')), findsOneWidget);
      expect(find.textContaining('农历八月十五 · 下一次公历 2027-09-15'), findsWidgets);
    });

    testWidgets('分享卡片：服务端失败时回退本地文本并标注「本地生成」', (tester) async {
      final api = _ThrowingShareApi(seed: [_rec(id: 'A1', title: '结婚纪念日', target: '2016-12-20')]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_card_A1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_action_share')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('anniversary_share_sheet')), findsOneWidget);
      expect(find.text('本地生成'), findsOneWidget);
      final text = tester.widget<SelectableText>(find.byKey(const ValueKey('anniversary_share_text'))).data ?? '';
      expect(text, contains('「结婚纪念日」'));
      expect(text, contains('3652 天'));
    });
  });

  group('320dp 窄屏', () {
    testWidgets('列表与表单在 320dp 宽度下可滚动且无溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = FakeAnniversaryApi(seed: [
        // 目标日都避开 1/3/7 天提醒窗口，保证 320x640 首屏可见第一张卡（提醒卡片已由其他用例覆盖）
        _rec(id: 'A1', title: '一个非常非常长的结婚纪念日标题用来验证窄屏换行是否正常不会溢出', target: '2016-12-10', repeat: RepeatRule.yearly, note: '备注'),
        _rec(id: 'C7', title: '项目上线倒计时', kind: AnniversaryKind.countdown, target: '2027-01-15', repeat: RepeatRule.none, milestones: <int>[100, 365, 1000]),
        _rec(id: 'B1', title: '妈妈生日', kind: AnniversaryKind.birthday, target: '2000-12-10', repeat: RepeatRule.yearly, milestones: <int>[100, 365, 1000, 3650, 36500]),
        _rec(id: 'RF', title: '每月复盘', kind: AnniversaryKind.countdown, target: '2026-10-31', repeat: RepeatRule.monthly, milestones: <int>[1, 3, 7]),
        _rec(id: 'RD', title: '每周家庭日', kind: AnniversaryKind.anniversary, target: '2026-12-01', repeat: RepeatRule.yearly, milestones: <int>[7, 30], remind: <int>[]),
      ]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('anniversary_card_A1')), findsOneWidget);

      // 滚动到底
      await tester.drag(find.byKey(const ValueKey('anniversary_list')), const Offset(0, -900));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.drag(find.byKey(const ValueKey('anniversary_list')), const Offset(0, 900));
      await tester.pumpAndSettle();

      // 打开新增表单：窄屏字段/按钮可滚动
      await tester.tap(find.byKey(const ValueKey('anniversary_add_button')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.drag(find.byKey(const ValueKey('anniversary_form')), const Offset(0, -700));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('anniversary_form_save')), findsOneWidget);
    });

    testWidgets('360dp 窄屏：农历表单（月份/日期下拉 + 节日 chips）可滚动且无溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = FakeAnniversaryApi(seed: [
        _rec(id: 'L1', title: '一个很长的农历生日标题用来验证窄屏换行', kind: AnniversaryKind.birthday, target: '2026-09-25', calendar: 'lunar', milestones: <int>[]),
      ]);
      await tester.pumpWidget(_host(api));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('anniversary_card_L1')), findsOneWidget);
      expect(find.byKey(const ValueKey('anniversary_lunar_chip_L1')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('anniversary_add_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('anniversary_form_calendar_lunar')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.drag(find.byKey(const ValueKey('anniversary_form')), const Offset(0, -900));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}

class _ThrowingShareApi extends FakeAnniversaryApi {
  _ThrowingShareApi({super.seed});

  @override
  Future<ShareCardResult> shareCard(String id, {DateTime? today}) async {
    throw const AnniversaryApiException(0, '模拟分享接口失败');
  }
}
