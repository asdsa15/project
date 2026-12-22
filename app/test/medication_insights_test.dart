// LifeOS v1.6 服药打卡依从性 + 余药续方提醒：纯逻辑单元测试。
// 与 server/scripts/check-medication-insights.mts 同口径（北京时间、每日时段、7/30 天窗口、streak、余药状态）。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/medication_insights.dart';

Map<String, dynamic> med({
  String id = 'm1',
  String schedule = '08:00, 20:00',
  dynamic createdAt = '2026-12-01T00:00:00.000Z',
  dynamic isActive = 1,
  dynamic stockQty,
  String stockUnit = '',
  dynamic dosePerTake,
  dynamic remindDays,
  dynamic remind,
  dynamic takenSlotsJson,
  dynamic lastTakenDate,
  String name = '测试药',
}) {
  return <String, dynamic>{
    'id': id,
    'owner_id': 'u1',
    'person_name': '我',
    'med_name': name,
    'dosage': '1 片',
    'schedule_time': schedule,
    'taken_slots_json': takenSlotsJson ?? '',
    'last_taken_date': lastTakenDate ?? '',
    'is_active': isActive,
    'created_at': createdAt,
    'updated_at': createdAt,
    'deleted_at': null,
    'stock_qty': stockQty,
    'stock_unit': stockUnit,
    'dose_per_take': dosePerTake,
    'refill_remind_days': remindDays,
    'refill_remind': remind,
  };
}

Map<String, dynamic> logRow({
  String? id,
  String medId = 'm1',
  String date = '2026-12-10',
  String slot = '08:00',
  String? at,
  dynamic deletedAt,
}) {
  return <String, dynamic>{
    'id': id ?? '$medId|$date|$slot',
    'owner_id': 'u1',
    'medication_id': medId,
    'slot': slot,
    'taken_date': date,
    'taken_at': at ?? '${date}T00:05:00.000Z',
    'deleted_at': deletedAt,
  };
}

void main() {
  group('时间/日期解析', () {
    test('parseSchedule：逗号/中文逗号/空格/顿号/分号分隔，HH:mm 校验，去重升序', () {
      expect(parseSchedule('08:00, 20:00'), <String>['08:00', '20:00']);
      expect(parseSchedule('20:00，8:05 08:00'), <String>['08:00', '08:05', '20:00']);
      expect(parseSchedule('  21：30、07:00；21:30,07:00 '), <String>['07:00', '21:30']);
      expect(parseSchedule('08:00，20:00，08:00'), <String>['08:00', '20:00']);
    });

    test('parseSchedule：非法输入安全兜底', () {
      expect(parseSchedule(null), isEmpty);
      expect(parseSchedule(123), isEmpty);
      expect(parseSchedule(''), isEmpty);
      expect(parseSchedule('24:00, 12:60, 8:5, abc, 12:00:00, 0800'), isEmpty);
      expect(parseSchedule('08:00, 99:00, 20:30'), <String>['08:00', '20:30']);
      expect(parseSchedule(List<String>.of(<String>['08:00'])), isEmpty);
    });

    test('normalizeSlot / invalidScheduleTokens', () {
      expect(normalizeSlot('8:00'), '08:00');
      expect(normalizeSlot('08：30'), '08:30');
      expect(normalizeSlot(' 23:59 '), '23:59');
      expect(normalizeSlot('24:00'), isNull);
      expect(normalizeSlot('08:60'), isNull);
      expect(normalizeSlot('08:0'), isNull);
      expect(normalizeSlot(8), isNull);
      expect(normalizeSlot(null), isNull);
      expect(invalidScheduleTokens('08:00, 99:00，20:30'), <String>['99:00']);
      expect(invalidScheduleTokens('08:00 20:30'), isEmpty);
    });

    test('isValidDay：严格 YYYY-MM-DD 且真实日历日', () {
      expect(isValidDay('2026-12-20'), isTrue);
      expect(isValidDay('2024-02-29'), isTrue);
      expect(isValidDay('2026-02-29'), isFalse);
      expect(isValidDay('2026-02-30'), isFalse);
      expect(isValidDay('2026-13-01'), isFalse);
      expect(isValidDay('2026-00-10'), isFalse);
      expect(isValidDay('2026-12-1'), isFalse);
      expect(isValidDay('2026-12-01 '), isFalse);
      expect(isValidDay('2026/12/01'), isFalse);
      expect(isValidDay(null), isFalse);
    });

    test('北京时间：UTC 16:00 跨日；无时区 at 按 +08:00 解释', () {
      final beforeMidnight = beijingClock(DateTime.utc(2026, 12, 20, 15, 59));
      expect(beforeMidnight.date, '2026-12-20');
      expect(beforeMidnight.minutes, 23 * 60 + 59);
      final atMidnight = beijingClock(DateTime.utc(2026, 12, 20, 16, 0));
      expect(atMidnight.date, '2026-12-21');
      expect(atMidnight.minutes, 0);
      final morning = beijingClock(DateTime.utc(2026, 12, 20, 0, 5));
      expect(morning.date, '2026-12-20');
      expect(morning.minutes, 8 * 60 + 5);
      expect(beijingToday(DateTime.utc(2026, 12, 20, 16, 0)), '2026-12-21');

      expect(normalizeTakenAt('2026-12-20T08:05:00+08:00'), '2026-12-20T00:05:00.000Z');
      expect(normalizeTakenAt('2026-12-20T00:05:00Z'), '2026-12-20T00:05:00.000Z');
      expect(normalizeTakenAt('2026-12-20 08:05'), '2026-12-20T00:05:00.000Z');
      expect(normalizeTakenAt('2026-12-20T08:05:00'), '2026-12-20T00:05:00.000Z');
      expect(normalizeTakenAt('2026-12-20T08:05:00+0800'), '2026-12-20T00:05:00.000Z');
      expect(
        normalizeTakenAt(null, DateTime.utc(2026, 12, 20, 1, 2, 3)),
        '2026-12-20T01:02:03.000Z',
      );
      expect(normalizeTakenAt('', DateTime.utc(2026, 12, 20, 1, 2, 3)), '2026-12-20T01:02:03.000Z');
      expect(normalizeTakenAt('2026-02-30T08:00:00+08:00'), isNull);
      expect(normalizeTakenAt('2026-12-20T25:00:00+08:00'), isNull);
      expect(normalizeTakenAt('not-a-date'), isNull);
      expect(normalizeTakenAt(12345), isNull);
    });

    test('日期平移与差值', () {
      expect(shiftDay('2026-12-01', -6), '2026-11-25');
      expect(shiftDay('2026-12-31', 1), '2027-01-01');
      expect(shiftDay('2024-02-28', 1), '2024-02-29');
      expect(shiftDay('bad', 1), '');
      expect(shiftDay('2026-12-01', double.nan), '');
      expect(diffDays('2026-12-20', '2026-12-13'), 7);
      expect(diffDays('2026-12-13', '2026-12-20'), -7);
      expect(diffDays('2026-12-20', 'bad'), isNull);
    });

    test('时区：创建日期按北京时间换算', () {
      // 2026-12-16T00:00 北京时间 == 2026-12-15T16:00Z
      final edge = med(createdAt: '2026-12-15T16:00:00.000Z', schedule: '08:00');
      expect(createdDayOf(edge), '2026-12-16');
      expect(dueSlotsFor(edge, '2026-12-15'), isEmpty);
      expect(dueSlotsFor(edge, '2026-12-16'), <String>['08:00']);
      final before = med(createdAt: '2026-12-15T15:59:59.000Z', schedule: '08:00');
      expect(createdDayOf(before), '2026-12-15');
      expect(dueSlotsFor(before, '2026-12-15'), <String>['08:00']);
      expect(createdDayOf(<String, dynamic>{'created_at': 'not-a-date'}), isNull);
      expect(createdDayOf(<String, dynamic>{}), isNull);
    });
  });

  group('应服时段与当日状态', () {
    test('dueSlotsFor：仅未删除、在服且不早于创建日', () {
      expect(dueSlotsFor(med(), '2026-12-10'), <String>['08:00', '20:00']);
      expect(dueSlotsFor(med(isActive: 0), '2026-12-10'), isEmpty);
      expect(dueSlotsFor(med(isActive: '0'), '2026-12-10'), isEmpty);
      expect(dueSlotsFor((med()..['deleted_at'] = '2026-12-05T00:00:00.000Z'), '2026-12-10'), isEmpty);
      expect(dueSlotsFor(med(), '2026-11-30'), isEmpty);
      expect(dueSlotsFor(med(), '2026-12-01'), <String>['08:00', '20:00']);
      expect(dueSlotsFor(med(), 'not-a-day'), isEmpty);
      expect(dueSlotsFor(med(schedule: '  '), '2026-12-10'), isEmpty);
      expect(dueSlotsFor(med(isActive: null), '2026-12-10'), <String>['08:00', '20:00']);
    });

    test('doseSlotsForDay：今天按 nowMinutes（严格小于才漏服），past=future 规则', () {
      final m = med(schedule: '08:00, 12:30, 20:00');
      final taken = effectiveTaken(m, null);
      final slots = doseSlotsForDay(m, taken, '2026-12-20', '2026-12-20', nowMinutes: 12 * 60 + 30);
      expect(slots.map((s) => s.slot).toList(), <String>['08:00', '12:30', '20:00']);
      expect(slots.map((s) => s.status).toList(), <String>['missed', 'pending', 'pending']);
      final later = doseSlotsForDay(m, taken, '2026-12-20', '2026-12-20', nowMinutes: 20 * 60 + 1);
      expect(later.map((s) => s.status).toList(), <String>['missed', 'missed', 'missed']);
      final early = doseSlotsForDay(m, taken, '2026-12-20', '2026-12-20', nowMinutes: 0);
      expect(early.map((s) => s.status).toList(), <String>['pending', 'pending', 'pending']);
      // 历史日：未打卡一律 missed；未来日：pending
      expect(
        doseSlotsForDay(m, taken, '2026-12-19', '2026-12-20', nowMinutes: 0).map((s) => s.status).toSet(),
        <String>{'missed'},
      );
      expect(
        doseSlotsForDay(m, taken, '2026-12-21', '2026-12-20', nowMinutes: 1439).map((s) => s.status).toSet(),
        <String>{'pending'},
      );
    });

    test('doseSlotsForDay：补看历史日期（actualToday 晚于 today）全部按 missed/pending 判定', () {
      final m = med(schedule: '08:00, 20:00');
      final taken = effectiveTaken(m, null);
      final past = doseSlotsForDay(m, taken, '2026-12-18', '2026-12-18', nowMinutes: 0, actualToday: '2026-12-20');
      expect(past.map((s) => s.status).toList(), <String>['missed', 'missed']);
      final future = doseSlotsForDay(m, taken, '2026-12-22', '2026-12-22', nowMinutes: 1439, actualToday: '2026-12-20');
      expect(future.map((s) => s.status).toList(), <String>['pending', 'pending']);
    });

    test('打卡标记：已服覆盖漏服/待服；旧版字段与日志合并，日志优先', () {
      final m = med(schedule: '08:00, 20:00');
      final logs = <Map<String, dynamic>>[logRow(date: '2026-12-20', slot: '8:00', at: '2026-12-20T00:05:00.000Z')];
      final taken = effectiveTaken(m, logs);
      expect(taken['2026-12-20|08:00']?.source, 'log');
      expect(taken['2026-12-20|08:00']?.takenAt, '2026-12-20T00:05:00.000Z');
      final slots = doseSlotsForDay(m, taken, '2026-12-20', '2026-12-20', nowMinutes: 21 * 60);
      expect(slots.map((s) => s.status).toList(), <String>['taken', 'missed']);
      expect(countSlots(slots), (due: 2, taken: 1, pending: 0, missed: 1));
      expect(overallDayStatus(2, 1, 1), 'partial');
      expect(overallDayStatus(2, 2, 0), 'done');
      expect(overallDayStatus(2, 0, 2), 'missed');
      expect(overallDayStatus(2, 0, 0), 'pending');
      expect(overallDayStatus(0, 0, 0), 'none');
    });

    test('effectiveTaken：旧版 taken_slots_json/last_taken_date、软删日志、越界日志兜底', () {
      final m = med(schedule: '08:00, 20:00', takenSlotsJson: '{"8:00":"2026-12-19","13:00":"2026-12-19"}', lastTakenDate: '2026-12-18');
      final taken = effectiveTaken(m, <Map<String, dynamic>>[
        logRow(date: '2026-12-19', slot: '08:00', at: '2026-12-19T00:01:00.000Z', deletedAt: '2026-12-19T01:00:00.000Z'),
        logRow(medId: 'other', date: '2026-12-19', slot: '20:00'),
        logRow(medId: 'other', date: '2026-12-19', slot: 'bad-slot'),
        logRow(medId: 'other', date: '2026-99-99', slot: '20:00'),
        logRow(date: '2026-12-20', slot: '20:00', at: '2026-12-20T12:00:00.000Z'),
      ]);
      // last_taken_date 只补 missing 槽位：08:00 已有 taken_slots_json 的 12-19，不被 12-18 覆盖
      expect(taken.keys.toSet(), <String>{
        '2026-12-19|08:00', '2026-12-18|20:00', '2026-12-20|20:00',
      });
      expect(taken['2026-12-19|08:00']?.source, 'legacy');
      expect(taken['2026-12-19|08:00']?.takenAt, '2026-12-19T08:00:00+08:00');
      expect(taken['2026-12-20|20:00']?.source, 'log');
      expect(effectiveTaken(m, null).containsKey('2026-12-19|13:00'), isFalse);
      // taken_slots_json 为对象形式同样兼容；非法 JSON 安全兜底
      final asMap = med(schedule: '08:00', takenSlotsJson: <String, dynamic>{'08:00': '2026-12-17'});
      expect(effectiveTaken(asMap, null)['2026-12-17|08:00']?.source, 'legacy');
      expect(legacyTakenMap(med(schedule: '08:00', takenSlotsJson: '{bad json')), isEmpty);
      expect(legacyTakenMap(med(schedule: '08:00', takenSlotsJson: '[1,2]')), isEmpty);
      expect(sanitizeStockQty('abc'), isNull);
      expect(isMedicationActive(<String, dynamic>{}), isTrue);
    });
  });

  group('依从率 7/30 天与 streak', () {
    final m = med(schedule: '08:00, 20:00', createdAt: '2026-12-01T00:00:00.000Z');
    final logs = <Map<String, dynamic>>[
      // 12-04 两次、12-05 两次、12-09 一次、12-10 一次 → 共 6 次
      for (final s in <String>['08:00', '20:00']) ...<Map<String, dynamic>>[
        logRow(date: '2026-12-04', slot: s),
        logRow(date: '2026-12-05', slot: s),
      ],
      logRow(date: '2026-12-09', slot: '08:00'),
      logRow(date: '2026-12-10', slot: '08:00'),
      // 窗口外（30 天窗口之外）与创建日之前的不应计入
      logRow(date: '2026-10-01', slot: '08:00'),
      logRow(date: '2026-11-25', slot: '08:00'),
    ];
    final taken = effectiveTaken(m, logs);

    test('7 天窗口（含 today，12-04..12-10）：应服 14、已服 6、0.4286', () {
      final w = adherenceForRange(m, taken, '2026-12-10', 7);
      expect(w.days, 7);
      expect(w.expected, 14);
      expect(w.taken, 6);
      expect(w.rate, closeTo(6 / 14, 1e-4));
      expect(w.percentText, '42.9%');
    });

    test('30 天窗口按创建日起算：12-01..12-10 共 10 天 → 应服 20、已服 6、0.3', () {
      final w = adherenceForRange(m, taken, '2026-12-10', 30);
      expect(w.days, 30);
      expect(w.expected, 20);
      expect(w.taken, 6);
      expect(w.rate, closeTo(0.3, 1e-4));
      expect(w.percentText, '30.0%');
    });

    test('创建日恰为 30 天窗口首日 / 窗口完全早于创建日', () {
      final fresh = med(schedule: '08:00', createdAt: '2025-11-10T16:00:00.000Z'); // 北京 2025-11-11 00:00
      final t = effectiveTaken(fresh, null);
      // 2025-12-10 往前 30 天 = 2025-11-11..2025-12-10，创建日 2025-11-11 → 30 天全在窗口内
      expect(adherenceForRange(fresh, t, '2025-12-10', 30).expected, 30);
      // 创建日 2025-11-12 则只算 29 天
      final fresh2 = med(schedule: '08:00', createdAt: '2025-11-11T16:00:00.000Z'); // 北京 2025-11-12 00:00
      expect(adherenceForRange(fresh2, effectiveTaken(fresh2, null), '2025-12-10', 30).expected, 29);
      // 窗口完全早于创建日 → 应服 0、rate=null
      final future = adherenceForRange(med(createdAt: '2026-12-20T00:00:00.000Z'), effectiveTaken(med(createdAt: '2026-12-20T00:00:00.000Z'), null), '2026-12-01', 7);
      expect(future.expected, 0);
      expect(future.taken, 0);
      expect(future.rate, isNull);
      expect(future.percentText, '—');
    });

    test('非法输入兜底：非法日期、<=0 天、停用/软删、负 days 截断', () {
      expect(adherenceForRange(m, taken, 'bad-day', 7).expected, 0);
      expect(adherenceForRange(m, taken, '2026-12-10', 0).expected, 0);
      expect(adherenceForRange(m, taken, '2026-12-10', -3).days, -3);
      expect(adherenceForRange(m, taken, '2026-12-10', -3).expected, 0);
      expect(adherenceForRange(med(isActive: 0), taken, '2026-12-10', 7).expected, 0);
      expect(adherenceForRange((med()..['deleted_at'] = '2026-12-02T00:00:00.000Z'), taken, '2026-12-10', 7).expected, 0);
      expect(adherenceForRange(med(schedule: ''), taken, '2026-12-10', 7).expected, 0);
      expect(adherenceForRange(m, taken, '2026-12-10', 100000).days, kMaxWindowDays);
    });

    test('streak：今天未完成不打断，缺一天即断，从创建日起算', () {
      final s = med(schedule: '08:00, 20:00', createdAt: '2026-12-01T00:00:00.000Z');
      final streakLogs = <Map<String, dynamic>>[];
      void completeDay(String d) {
        for (final slot in <String>['08:00', '20:00']) {
          streakLogs.add(logRow(date: d, slot: slot));
        }
      }

      // 12-06 断；12-07..12-10 全天完成；12-11（今天）只打了早上
      completeDay('2026-12-05');
      completeDay('2026-12-07');
      completeDay('2026-12-08');
      completeDay('2026-12-09');
      completeDay('2026-12-10');
      streakLogs.add(logRow(date: '2026-12-11', slot: '08:00'));
      final t = effectiveTaken(s, streakLogs);
      expect(streakFor(s, t, '2026-12-11'), 4);
      // 今天全部完成 → +1
      streakLogs.add(logRow(date: '2026-12-11', slot: '20:00'));
      expect(streakFor(s, effectiveTaken(s, streakLogs), '2026-12-11'), 5);
      // 今天完全没打 → 仍从昨天起算 4
      expect(streakFor(s, effectiveTaken(s, streakLogs.sublist(0, streakLogs.length - 2)), '2026-12-11'), 4);
      // 昨天没完成 → 0
      expect(streakFor(s, effectiveTaken(s, <Map<String, dynamic>>[logRow(date: '2026-12-11', slot: '08:00')]), '2026-12-11'), 0);
      // 创建日之前不累计
      final onlyBefore = <Map<String, dynamic>>[
        logRow(date: '2026-11-30', slot: '08:00'),
        logRow(date: '2026-11-30', slot: '20:00'),
      ];
      expect(streakFor(s, effectiveTaken(s, onlyBefore), '2026-12-01'), 0);
      expect(streakFor(s, effectiveTaken(s, streakLogs), 'bad'), 0);
      expect(streakFor(med(isActive: 0), t, '2026-12-11'), 0);
    });

    test('streak：旧版 taken_slots_json 也计入', () {
      final s = med(schedule: '08:00, 20:00', createdAt: '2026-12-01T00:00:00.000Z', takenSlotsJson: '{"08:00":"2026-12-10","20:00":"2026-12-10"}');
      expect(streakFor(s, effectiveTaken(s, null), '2026-12-10'), 1);
    });
  });

  group('余药/续方估算', () {
    test('余量状态：low ≤ 提醒天数；empty ≤ 0；ok；unknown（空/非法/无时段）', () {
      Map<String, dynamic> s({dynamic qty, dynamic dose, dynamic days, dynamic remind, String sched = '08:00, 20:00'}) =>
          med(schedule: sched, stockQty: qty, dosePerTake: dose, remindDays: days, remind: remind);

      final low = stockInsightFor(s(qty: 10, dose: 2)); // 每日 4 → 2.5 天
      expect(low.dailyUsage, 4);
      expect(low.remainingDays, 2.5);
      expect(low.status, 'low');
      expect(low.alert, isTrue);
      expect(low.refillRemindDays, 7);
      expect(low.refillRemind, isTrue);
      expect(low.dosePerTake, 2);

      // 关闭提醒：状态仍是 low，但 alert=false
      final muted = stockInsightFor(s(qty: 10, dose: 2, remind: 0));
      expect(muted.status, 'low');
      expect(muted.alert, isFalse);
      expect(muted.refillRemind, isFalse);

      // low 边界：恰好等于阈值 → low；略大 → ok
      expect(stockInsightFor(s(qty: 14, dose: 1)).status, 'low'); // 3.5 天 ≤ 7? 14/2=7 → low
      expect(stockInsightFor(s(qty: 14, dose: 1)).remainingDays, 7);
      expect(stockInsightFor(s(qty: 14.2, dose: 1)).status, 'ok');
      expect(stockInsightFor(s(qty: 10, dose: 1, days: 5)).status, 'low'); // 10/2=5 ≤ 5
      expect(stockInsightFor(s(qty: 10.2, dose: 1, days: 5)).status, 'ok');

      final empty = stockInsightFor(s(qty: 0));
      expect(empty.status, 'empty');
      expect(empty.remainingDays, 0);
      expect(empty.alert, isTrue);
      expect(stockInsightFor(s(qty: -3)).status, 'empty');

      for (final unknown in <Map<String, dynamic>>[s(), s(qty: 'abc'), s(qty: null), s(qty: 10, sched: ''), s(qty: 10, sched: 'bad')]) {
        final u = stockInsightFor(unknown);
        expect(u.status, 'unknown', reason: '${unknown['stock_qty']} / ${unknown['schedule_time']}');
        expect(u.remainingDays, isNull);
        expect(u.alert, isFalse);
      }
      expect(stockInsightFor(s(qty: double.nan)).status, 'unknown');
      expect(stockInsightFor(s(qty: double.infinity)).status, 'unknown');

      // 非法 dose / remindDays 安全默认
      expect(stockInsightFor(s(qty: 10, dose: -2)).dosePerTake, 1);
      expect(stockInsightFor(s(qty: 10, dose: 'x')).dosePerTake, 1);
      expect(stockInsightFor(s(qty: 10, days: 'x')).refillRemindDays, 7);
      expect(stockInsightFor(s(qty: 10, days: -5)).refillRemindDays, 0);
      expect(stockInsightFor(s(qty: 10, days: 9999)).refillRemindDays, kMaxRefillRemindDays);
      expect(stockInsightFor(med(stockUnit: '  粒  ')).stockUnit, '粒');
      expect(stockInsightFor(med(stockUnit: 'x' * 40)).stockUnit.length, 24);
      expect(stockInsightFor(<String, dynamic>{'schedule_time': '08:00', 'stock_unit': 123}).stockUnit, '');
      expect(stockInsightFor(s(qty: 10, dose: 0.5)).dailyUsage, 1);
    });

    test('parseAddQty：缺省 1、正数、≤10000、3 位小数、非法类型', () {
      expect(parseAddQty(null).ok, isTrue);
      expect(parseAddQty(null).addQty, 1);
      expect(parseAddQty(5).addQty, 5);
      expect(parseAddQty(2.3456).addQty, 2.346);
      expect(parseAddQty(10000).ok, isTrue);
      expect(parseAddQty(0.0004).ok, isFalse);
      expect(parseAddQty(0.0004).code, 'invalid_add_qty');
      for (final bad in <dynamic>[0, -2, '5', true, <int>[5], <String, dynamic>{}, double.nan, double.infinity]) {
        final r = parseAddQty(bad);
        expect(r.ok, isFalse, reason: '$bad');
        expect(r.code, 'invalid_add_qty', reason: '$bad');
      }
      expect(parseAddQty(10000.01).code, 'add_qty_too_large');
      expect(parseAddQty(10001).code, 'add_qty_too_large');
    });

    test('nextStockQty：累加、空/负从 0 起算、3 位小数、上限 100000', () {
      final a = nextStockQty(10, 5);
      expect(a.ok, isTrue);
      expect(a.stockQty, 15);
      expect(nextStockQty(null, 3).stockQty, 3);
      expect(nextStockQty('', 3).stockQty, 3);
      expect(nextStockQty(-2, 3).stockQty, 3);
      expect(nextStockQty('abc', 3).stockQty, 3);
      expect(nextStockQty(0.1, 0.2).stockQty, 0.3);
      final limit = nextStockQty(100000, 1);
      expect(limit.ok, isFalse);
      expect(limit.code, 'stock_limit');
      expect(nextStockQty(99999, 1000).ok, isFalse);
      expect(nextStockQty(99998, 2).ok, isTrue);
      expect(nextStockQty(99998, 2).stockQty, 100000);
    });
  });

  group('离线旧版字段写回', () {
    test('legacyToggleFields：打卡/撤销/全时段同日完成回写 last_taken_date', () {
      final m = med(schedule: '20:00, 08:00', createdAt: '2026-12-01T00:00:00.000Z');
      final a = legacyToggleFields(m, slot: '08:00', date: '2026-12-20', taken: true);
      expect(a['last_taken_date'], '');
      expect(a['taken_slots_json'], '{"08:00":"2026-12-20","20:00":""}');
      // 应用后继续打 20:00 → 全部完成
      m['taken_slots_json'] = a['taken_slots_json'];
      m['last_taken_date'] = a['last_taken_date'];
      final b = legacyToggleFields(m, slot: '20:00', date: '2026-12-20', taken: true);
      expect(b['last_taken_date'], '2026-12-20');
      expect(b['taken_slots_json'], '{"08:00":"2026-12-20","20:00":"2026-12-20"}');
      // 撤销一个 → last_taken_date 清空，另一个保留
      m['taken_slots_json'] = b['taken_slots_json'];
      m['last_taken_date'] = b['last_taken_date'];
      final c = legacyToggleFields(m, slot: '08:00', date: '2026-12-20', taken: false);
      expect(c['last_taken_date'], '');
      expect(c['taken_slots_json'], '{"08:00":"","20:00":"2026-12-20"}');
      // 第二天只打一个时段 → last_taken_date 不应沿用前一天
      m['taken_slots_json'] = c['taken_slots_json'];
      m['last_taken_date'] = c['last_taken_date'];
      final d = legacyToggleFields(m, slot: '08:00', date: '2026-12-21', taken: true);
      expect(d['last_taken_date'], '');
      expect(d['taken_slots_json'], '{"08:00":"2026-12-21","20:00":"2026-12-20"}');
      // 撤销别的日期：不清除当天记录
      m['taken_slots_json'] = d['taken_slots_json'];
      final e = legacyToggleFields(m, slot: '20:00', date: '2026-12-19', taken: false);
      expect(e['taken_slots_json'], d['taken_slots_json']);
      // 非法 slot/date 不崩溃不改动
      final f = legacyToggleFields(m, slot: '99:99', date: 'bad', taken: true);
      expect(f['taken_slots_json'], d['taken_slots_json']);
    });

    test('findRawMedication：按 id 查找，容忍 null/缺 id', () {
      final rows = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'a', 'med_name': 'A'},
        <String, dynamic>{'id': 'b', 'med_name': 'B'},
        <String, dynamic>{'med_name': 'no-id'},
      ];
      expect(findRawMedication(rows, 'b')?['med_name'], 'B');
      expect(findRawMedication(rows, 'zzz'), isNull);
    });
  });

  group('汇总与 JSON 解析', () {
    final meds = <Map<String, dynamic>>[
      med(id: 'm1', name: '阿莫西林', schedule: '08:00, 20:00', createdAt: '2026-12-01T00:00:00.000Z', stockQty: 10, stockUnit: '粒', dosePerTake: 1, remindDays: 7, remind: 1), // 10/2=5 天 → low
      med(id: 'm2', name: '维生素D', schedule: '09:00', createdAt: '2026-12-01T00:00:00.000Z', stockQty: 0, stockUnit: '粒', dosePerTake: 1), // empty
      med(id: 'm3', name: '降压药', schedule: '07:30', createdAt: '2026-12-01T00:00:00.000Z', stockQty: null), // unknown
      med(id: 'm4', name: '钙片', schedule: '12:00', createdAt: '2026-12-01T00:00:00.000Z', stockQty: 100, dosePerTake: 1, remindDays: 7), // 100 天 → ok
      med(id: 'm5', name: '已停用', schedule: '08:00', isActive: 0, createdAt: '2026-12-01T00:00:00.000Z'),
      med(id: 'm6', name: '已删除', schedule: '08:00', createdAt: '2026-12-01T00:00:00.000Z')..['deleted_at'] = '2026-12-02T00:00:00.000Z',
    ];
    final logs = <Map<String, dynamic>>[
      logRow(medId: 'm1', date: '2026-12-20', slot: '08:00', at: '2026-12-20T00:05:00.000Z'),
      logRow(medId: 'm2', date: '2026-12-20', slot: '09:00', at: '2026-12-20T01:05:00.000Z'),
      logRow(medId: 'm1', date: '2026-12-19', slot: '08:00'),
      logRow(medId: 'm1', date: '2026-12-19', slot: '20:00'),
      logRow(medId: 'm1', date: '2026-12-18', slot: '08:00'),
      logRow(medId: 'm1', date: '2026-12-18', slot: '20:00'),
      // 不在服药物的日志不计
      logRow(medId: 'm5', date: '2026-12-20', slot: '08:00'),
    ];

    test('buildMedicationInsights：过滤停用/软删，汇总今日、依从率、streak 与余药计数', () {
      final p = buildMedicationInsights(meds, logs, today: '2026-12-20', nowMinutes: 12 * 60 + 30, actualToday: '2026-12-20');
      expect(p.today, '2026-12-20');
      expect(p.timezone, 'Asia/Shanghai');
      expect(p.medications.map((m) => m.id).toList(), <String>['m1', 'm2', 'm3', 'm4']);
      final m1 = p.medications[0];
      expect(m1.schedule, <String>['08:00', '20:00']);
      expect(m1.today.slots.map((s) => s.status).toList(), <String>['taken', 'pending']);
      expect(m1.today.slots.first.source, 'log');
      expect(m1.today.due, 2);
      expect(m1.today.taken, 1);
      expect(m1.today.pending, 1);
      expect(m1.today.missed, 0);
      expect(m1.today.status, 'partial');
      expect(m1.today.completionRate, 0.5);
      expect(m1.streak, 2); // 12-18、12-19 全天完成；今天（12-20）尚未完成不打断
      expect(m1.stock.status, 'low');
      expect(m1.stock.remainingDays, 5);
      final m2 = p.medications[1];
      expect(m2.today.slots.single.status, 'taken');
      expect(m2.today.status, 'done');
      expect(m2.stock.status, 'empty');
      expect(m2.stock.alert, isTrue);
      final m3 = p.medications[2];
      expect(m3.today.slots.single.status, 'missed'); // 07:30 已过且未打卡 → missed
      final m4 = p.medications[3];
      expect(m4.today.slots.single.status, 'missed'); // 12:00 < 12:30
      expect(m4.stock.status, 'ok');
      expect(m4.stock.remainingDays, 100);

      final s = p.summary;
      expect(s.medications, 4);
      expect(s.dueToday, 2 + 1 + 1 + 1);
      expect(s.takenToday, 2);
      expect(s.pendingToday, 1);
      expect(s.missedToday, 2);
      expect(s.completedToday, 1);
      expect(s.completionRate, closeTo(2 / 5, 1e-4));
      expect(s.completionPercentText, '40.0%');
      expect(s.needsRefill, 2); // m1 low + m2 empty
      expect(s.low, 1);
      expect(s.empty, 1);
      expect(s.unknown, 1);
      expect(s.ok, 1);
      expect(s.streakMax, 2);
      expect(s.allDoneToday, isFalse);
      // 7 天窗口 12-14..12-20：m1 14 次、其余各 7 次；已服 = m1 五次（12-18×2、12-19×2、12-20×1）+ m2 一次
      expect(s.adherence7d.expected, 14 + 7 + 7 + 7);
      expect(s.adherence7d.taken, 6);
      expect(s.adherence7d.rate, closeTo(6 / 35, 1e-4));
      // 30 天窗口 11-21..12-20，自创建日 12-01 起算：m1 20 天×2=40、其余 20 天×1=20 各
      expect(s.adherence30d.expected, 40 + 20 + 20 + 20);
      expect(s.adherence30d.taken, 6);
      expect(s.adherence30d.rate, closeTo(6 / 100, 1e-4));
    });

    test('buildMedicationInsights：非法 today 回退北京时间今天；空/非法药与 logs 安全兜底', () {
      final p = buildMedicationInsights(meds, logs, today: '2026-02-30', nowMinutes: -5);
      expect(p.today, beijingToday());
      final empty = buildMedicationInsights(null, null);
      expect(empty.medications, isEmpty);
      expect(empty.summary.medications, 0);
      expect(empty.summary.dueToday, 0);
      expect(empty.summary.completionRate, isNull);
      expect(empty.summary.completionPercentText, '—');
      expect(empty.summary.allDoneToday, isFalse);
      expect(empty.summary.adherence7d.percentText, '—');
      // nowMinutes 越界夹取：超过 24h 仍按全部时段已过处理
      final late = buildMedicationInsights(<Map<String, dynamic>>[med(schedule: '23:59')], null, today: '2026-12-20', nowMinutes: 99999, actualToday: '2026-12-20');
      expect(late.medications.single.today.slots.single.status, 'missed');
      final early = buildMedicationInsights(<Map<String, dynamic>>[med(schedule: '00:00')], null, today: '2026-12-20', nowMinutes: -50, actualToday: '2026-12-20');
      expect(early.medications.single.today.slots.single.status, 'pending');
    });

    test('JSON 解析：与服务端 /api/medication-insights 返回结构对齐', () {
      final json = <String, dynamic>{
        'today': '2026-12-20',
        'timezone': 'Asia/Shanghai',
        'actual_today': '2026-12-20',
        'now_minutes': 750,
        'medications': <dynamic>[
          <String, dynamic>{
            'id': 'm1',
            'owner_id': 'u1',
            'person_name': '我',
            'med_name': '阿莫西林',
            'dosage': '0.5g',
            'schedule_time': '08:00, 20:00',
            'schedule': <String>['08:00', '20:00'],
            'is_active': 1,
            'stock_qty': 10.0,
            'stock_unit': '粒',
            'dose_per_take': 1.0,
            'refill_remind_days': 7,
            'refill_remind': 1,
            'created_at': '2026-12-01T00:00:00.000Z',
            'today': <String, dynamic>{
              'date': '2026-12-20',
              'due': 2,
              'taken': 1,
              'pending': 1,
              'missed': 0,
              'status': 'partial',
              'slots': <dynamic>[
                <String, dynamic>{'slot': '08:00', 'status': 'taken', 'taken_at': '2026-12-20T00:05:00.000Z', 'source': 'log'},
                <String, dynamic>{'slot': '20:00', 'status': 'pending'},
              ],
            },
            'adherence': <String, dynamic>{
              '7d': <String, dynamic>{'days': 7, 'expected': 14, 'taken': 9, 'rate': 0.6429},
              '30d': <String, dynamic>{'days': 30, 'expected': 20, 'taken': 9, 'rate': 0.45},
            },
            'streak': 3,
            'stock': <String, dynamic>{
              'status': 'low',
              'stock_qty': 10.0,
              'stock_unit': '粒',
              'dose_per_take': 1.0,
              'daily_usage': 2.0,
              'remaining_days': 5.0,
              'refill_remind_days': 7,
              'refill_remind': 1,
              'alert': true,
            },
          },
        ],
        'summary': <String, dynamic>{
          'medications': 1,
          'due_today': 2,
          'taken_today': 1,
          'pending_today': 1,
          'missed_today': 0,
          'completed_today': 0,
          'completion_rate': 0.5,
          'adherence_7d': <String, dynamic>{'expected': 14, 'taken': 9, 'rate': 0.6429},
          'adherence_30d': <String, dynamic>{'expected': 20, 'taken': 9, 'rate': 0.45},
          'needs_refill': 1,
          'low': 1,
          'empty': 0,
          'unknown': 0,
          'ok': 0,
          'streak_max': 3,
          'all_done_today': false,
        },
      };
      final p = MedicationInsightsPayload.fromJson(json);
      expect(p.today, '2026-12-20');
      expect(p.actualToday, '2026-12-20');
      expect(p.nowMinutes, 750);
      final m = p.medications.single;
      expect(m.id, 'm1');
      expect(m.medName, '阿莫西林');
      expect(m.personName, '我');
      expect(m.dosage, '0.5g');
      expect(m.schedule, <String>['08:00', '20:00']);
      expect(m.isActive, 1);
      expect(m.stockQty, 10);
      expect(m.stockUnit, '粒');
      expect(m.today.status, 'partial');
      expect(m.today.completionRate, 0.5);
      expect(m.today.slots.first.isTaken, isTrue);
      expect(m.today.slots.first.source, 'log');
      expect(m.today.slots.last.isPending, isTrue);
      expect(m.adherence7d.expected, 14);
      expect(m.adherence7d.taken, 9);
      expect(m.adherence7d.percentText, '64.3%');
      expect(m.adherence30d.percentText, '45.0%');
      expect(m.streak, 3);
      expect(m.stock.isLow, isTrue);
      expect(m.stock.alert, isTrue);
      expect(m.stock.remainingDays, 5);
      expect(m.stock.dailyUsage, 2);
      final s = p.summary;
      expect(s.medications, 1);
      expect(s.dueToday, 2);
      expect(s.takenToday, 1);
      expect(s.pendingToday, 1);
      expect(s.completedToday, 0);
      expect(s.completionPercentText, '50.0%');
      expect(s.adherence7d.percentText, '64.3%');
      expect(s.adherence30d.percentText, '45.0%');
      expect(s.needsRefill, 1);
      expect(s.low, 1);
      expect(s.streakMax, 3);
      expect(s.allDoneToday, isFalse);
    });

    test('JSON 解析：空对象/缺字段安全兜底（不抛异常）', () {
      final p = MedicationInsightsPayload.fromJson(<String, dynamic>{});
      expect(p.today, beijingToday());
      expect(p.timezone, 'Asia/Shanghai');
      expect(p.medications, isEmpty);
      expect(p.summary.medications, 0);
      expect(p.summary.completionRate, isNull);
      expect(p.summary.adherence7d.rate, isNull);
      expect(p.summary.adherence7d.percentText, '—');
      final m = MedicationInsight.fromJson(<String, dynamic>{});
      expect(m.id, '');
      expect(m.schedule, isEmpty);
      expect(m.today.slots, isEmpty);
      expect(m.today.status, 'none');
      expect(m.stock.status, 'unknown');
      expect(m.stock.refillRemind, isTrue);
      expect(m.stock.refillRemindDays, kDefaultRefillRemindDays);
      final slot = SlotInsight.fromJson(<String, dynamic>{'slot': '7:30', 'status': 'missed'});
      expect(slot.slot, '07:30');
      expect(slot.isMissed, isTrue);
    });

    test('medicationInsight：无效 today 回退真实北京时间今天', () {
      final m = medicationInsight(med(), today: 'bad');
      expect(m.today.date, beijingToday());
      expect(m.schedule, <String>['08:00', '20:00']);
      expect(m.adherence7d.days, 7);
      expect(m.adherence7d.expected, greaterThanOrEqualTo(0));
      expect(medicationInsight(med(stockQty: 10, dosePerTake: 2, schedule: '08:00')).stock.status, 'low');
      expect(takenMarkFor(effectiveTaken(med(schedule: '08:00'), <Map<String, dynamic>>[logRow(date: '2026-12-20', slot: '8:00')]), '2026-12-20', '08:00')?.source, 'log');
    });
  });
}
