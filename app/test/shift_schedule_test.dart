// 班次排班纯逻辑单测（LifeOS v1.7 §7.2）：
// 周期重复、跨日归属起始日、cancel / override / swap、区间边界、未到 start_date
// 不命中、月历格生成、今日班次卡（进行中/下一个/今日无班）。纯 Dart，无网络依赖。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/shift_schedule.dart';

Map<String, dynamic> tpl({
  String id = 't1',
  String name = '早班',
  String start = '09:00',
  String end = '17:00',
  String startDate = '2026-03-02',
  Object cycle = 1,
  String color = '#2563EB',
  String notes = '',
  Object? active = 1,
  String owner = 'u1',
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': owner,
      'name': name,
      'start_time': start,
      'end_time': end,
      'start_date': startDate,
      'cycle_days': cycle,
      'color': color,
      'notes': notes,
      'is_active': active,
    };

Map<String, dynamic> ex({
  String id = 'e1',
  String templateId = 't1',
  String date = '2026-03-04',
  String kind = 'cancel',
  String? start,
  String? end,
  String note = '',
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'u1',
      'template_id': templateId,
      'date': date,
      'kind': kind,
      'override_start': start,
      'override_end': end,
      'note': note,
    };

List<String> datesOf(List<ShiftOccurrence> list) =>
    list.map((o) => o.date).toList();

void main() {
  group('解析与模板模型', () {
    test('parseShiftHm / formatShiftHm', () {
      expect(parseShiftHm('09:00'), 540);
      expect(parseShiftHm('9:05'), 545);
      expect(parseShiftHm(' 22:30 '), 22 * 60 + 30);
      expect(parseShiftHm('00:00'), 0);
      expect(parseShiftHm('23:59'), 1439);
      expect(parseShiftHm('24:00'), isNull);
      expect(parseShiftHm('09:60'), isNull);
      expect(parseShiftHm('abc'), isNull);
      expect(parseShiftHm(''), isNull);
      expect(parseShiftHm(null), isNull);
      expect(formatShiftHm(540), '09:00');
      expect(formatShiftHm(390), '06:30');
      expect(formatShiftHm(1440), '00:00');
      expect(formatShiftHm(0), '00:00');
    });

    test('parseShiftYmd / formatShiftYmd / shiftWeekdayLabel', () {
      expect(parseShiftYmd('2026-03-02'), DateTime(2026, 3, 2));
      expect(parseShiftYmd('2026/3/2'), DateTime(2026, 3, 2));
      expect(parseShiftYmd('2026-02-30'), isNull);
      expect(parseShiftYmd('2026-13-01'), isNull);
      expect(parseShiftYmd(''), isNull);
      expect(parseShiftYmd(null), isNull);
      expect(formatShiftYmd(DateTime(2026, 3, 2, 22, 30)), '2026-03-02');
      expect(shiftWeekdayLabel(DateTime(2026, 3, 2).weekday), '周一');
      expect(shiftWeekdayLabel(DateTime(2026, 3, 8).weekday), '周日');
      expect(
        kShiftWeekdayLabels,
        <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'],
      );
    });

    test('颜色解析：hex → ARGB int，支持 #RRGGBB / RRGGBB / #AARRGGBB', () {
      expect(parseShiftColorValue('#2563EB'), 0xFF2563EB);
      expect(parseShiftColorValue('2563eb'), 0xFF2563EB);
      expect(parseShiftColorValue(' #16A34A '), 0xFF16A34A);
      expect(parseShiftColorValue('#802563EB'), 0x802563EB);
      expect(parseShiftColorValue('#12'), isNull);
      expect(parseShiftColorValue('#GGGGGG'), isNull);
      expect(parseShiftColorValue('red'), isNull);
      expect(parseShiftColorValue(''), isNull);
      expect(parseShiftColorValue(null), isNull);
      expect(normalizeShiftColor('2563eb'), '#2563EB');
      expect(normalizeShiftColor('#ff0000'), '#FF0000');
      expect(normalizeShiftColor('oops'), isNull);
      expect(kShiftColorPresets.length, 8);
      for (final hex in kShiftColorPresets) {
        expect(parseShiftColorValue(hex), isNotNull, reason: hex);
        expect(normalizeShiftColor(hex), hex);
      }
    });

    test('ShiftTemplate.fromRow：时段、跨日判定、周期容错、启停开关', () {
      final day = ShiftTemplate.fromRow(tpl());
      expect(day.id, 't1');
      expect(day.name, '早班');
      expect(day.startTime, '09:00');
      expect(day.endTime, '17:00');
      expect(day.crossDay, isFalse);
      expect(day.durationMinutes, 480);
      expect(day.timeLabel, '09:00 – 17:00');
      expect(day.cycleDays, 1);
      expect(day.startDate, '2026-03-02');
      expect(day.color, '#2563EB');
      expect(day.isActive, isTrue);

      final night = ShiftTemplate.fromRow(tpl(start: '22:00', end: '06:00'));
      expect(night.crossDay, isTrue);
      expect(night.durationMinutes, 480);
      expect(night.timeLabel, '22:00 – 次日 06:00');

      // end == start 也视为跨日（满 24 小时）
      final allDay = ShiftTemplate.fromRow(tpl(start: '08:00', end: '08:00'));
      expect(allDay.crossDay, isTrue);
      expect(allDay.durationMinutes, 1440);

      // 周期非法回退 7，合法范围 1..31
      expect(ShiftTemplate.fromRow(tpl(cycle: 0)).cycleDays, 7);
      expect(ShiftTemplate.fromRow(tpl(cycle: 40)).cycleDays, 7);
      expect(ShiftTemplate.fromRow(tpl(cycle: '5')).cycleDays, 5);
      expect(ShiftTemplate.fromRow(tpl(cycle: 31)).cycleDays, 31);

      // 启停：缺省启用；0 / false / 'false' 停用；兼容旧字段 enabled
      expect(ShiftTemplate.fromRow(tpl(active: null)).isActive, isTrue);
      expect(ShiftTemplate.fromRow(tpl(active: 0)).isActive, isFalse);
      expect(ShiftTemplate.fromRow(tpl(active: false)).isActive, isFalse);
      expect(ShiftTemplate.fromRow(tpl(active: 'false')).isActive, isFalse);
      expect(ShiftTemplate.fromRow(tpl(active: '0')).isActive, isFalse);
      final legacy = <String, dynamic>{
        ...tpl(),
        'enabled': 0,
      }..remove('is_active');
      expect(ShiftTemplate.fromRow(legacy).isActive, isFalse);

      // 起始日非法 → null，永不命中
      expect(
        ShiftTemplate.fromRow(tpl(startDate: 'not-a-date')).startDate,
        isNull,
      );
    });

    test('ShiftException.fromRow：类型归一化与兼容字段', () {
      final cancel = ShiftException.fromRow(ex(kind: 'cancel'));
      expect(cancel.kind, 'cancel');
      expect(cancel.isCancel, isTrue);
      expect(cancel.kindLabel, '取消');
      expect(cancel.hasOverrideTimes, isFalse);

      final override = ShiftException.fromRow(
        ex(kind: 'override', start: '10:00', end: '12:30', note: '提前'),
      );
      expect(override.kind, 'override');
      expect(override.isOverride, isTrue);
      expect(override.kindLabel, '调整时间');
      expect(override.hasOverrideTimes, isTrue);
      expect(override.overrideStart, '10:00');
      expect(override.overrideEnd, '12:30');
      expect(override.note, '提前');

      final swap = ShiftException.fromRow(ex(kind: ' SWAP ', note: '换班'));
      expect(swap.kind, 'swap');
      expect(swap.isSwap, isTrue);
      expect(swap.kindLabel, '换班');
      expect(swap.note, '换班');

      // 未知类型回退 override；日期被归一化；非法日期为空串
      expect(ShiftException.fromRow(ex(kind: 'weird')).kind, 'override');
      expect(
        ShiftException.fromRow(ex(date: '2026/3/4')).date,
        '2026-03-04',
      );
      expect(ShiftException.fromRow(ex(date: 'bad')).date, '');

      // 兼容旧字段 start_time / end_time
      final legacy = <String, dynamic>{
        'id': 'e9',
        'template_id': 't1',
        'date': '2026-03-04',
        'kind': 'override',
        'start_time': '13:00',
        'end_time': '18:00',
      };
      final legacyEx = ShiftException.fromRow(legacy);
      expect(legacyEx.overrideStart, '13:00');
      expect(legacyEx.overrideEnd, '18:00');
      expect(legacyEx.hasOverrideTimes, isTrue);
    });
  });

  group('expandShifts：周期重复', () {
    test('每 1 天重复：区间内每天都命中', () {
      final occs = expandShifts(
        templates: [tpl(cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 8),
      );
      expect(datesOf(occs), <String>[
        '2026-03-02',
        '2026-03-03',
        '2026-03-04',
        '2026-03-05',
        '2026-03-06',
        '2026-03-07',
        '2026-03-08',
      ]);
      final o = occs.first;
      expect(o.templateId, 't1');
      expect(o.name, '早班');
      expect(o.start, DateTime(2026, 3, 2, 9, 0));
      expect(o.end, DateTime(2026, 3,2, 17, 0));
      expect(o.crossDay, isFalse);
      expect(o.startTime, '09:00');
      expect(o.endTime, '17:00');
      expect(o.timeLabel, '09:00 – 17:00');
      expect(o.durationMinutes, 480);
      expect(o.note, '');
      expect(o.isAdjusted, isFalse);
      expect(o.exceptionId, isNull);
      expect(o.color, '#2563EB');
    });

    test('每 2 天重复：从 start_date 起每隔一天命中（(date-start).days % cycle == 0，to 为闭区间）', () {
      final occs = expandShifts(
        templates: [tpl(cycle: 2)],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 8),
      );
      // to 是闭区间：3/8 距 3/2 为 6 天，可被 2 整除，也命中
      expect(
        datesOf(occs),
        <String>['2026-03-02', '2026-03-04', '2026-03-06', '2026-03-08'],
      );

      // 区间从周期中间开始：只取命中的 03-04
      final slice = expandShifts(
        templates: [tpl(cycle: 2)],
        exceptions: const [],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 5),
      );
      expect(datesOf(slice), <String>['2026-03-04']);
      expect(slice.single.start, DateTime(2026, 3, 4, 9, 0));
    });

    test('每 7 天重复（每周同一 weekday）', () {
      final occs = expandShifts(
        templates: [tpl(cycle: 7)],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 31),
      );
      expect(
        datesOf(occs),
        <String>['2026-03-02', '2026-03-09', '2026-03-16', '2026-03-23', '2026-03-30'],
      );
    });

    test('未到 start_date 不命中；从 start_date 当天开始命中', () {
      final occs = expandShifts(
        templates: [tpl(startDate: '2026-03-10', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 1),
        to: DateTime(2026, 3, 12),
      );
      expect(
        datesOf(occs),
        <String>['2026-03-10', '2026-03-11', '2026-03-12'],
      );

      final before = expandShifts(
        templates: [tpl(startDate: '2026-03-10', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 1),
        to: DateTime(2026, 3, 9),
      );
      expect(before, isEmpty);
    });

    test('周期 3 天 + start_date 在区间外更早日期：按绝对天数取模', () {
      // 3/2 起每 3 天 → 3/2, 3/5, 3/8, 3/11 ...
      final occs = expandShifts(
        templates: [tpl(cycle: 3, startDate: '2026-03-02')],
        exceptions: const [],
        from: DateTime(2026, 3, 5),
        to: DateTime(2026, 3, 12),
      );
      expect(
        datesOf(occs),
        <String>['2026-03-05', '2026-03-08', '2026-03-11'],
      );
    });

    test('区间边界：from > to 返回空；单日区间只含当日', () {
      expect(
        expandShifts(
          templates: [tpl(cycle: 1)],
          exceptions: const [],
          from: DateTime(2026, 3, 8),
          to: DateTime(2026, 3, 2),
        ),
        isEmpty,
      );
      final oneDay = expandShifts(
        templates: [tpl(cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 4),
        to: DateTime(2026, 3, 4),
      );
      expect(datesOf(oneDay), <String>['2026-03-04']);
    });

    test('停用模板不生成班次', () {
      final occs = expandShifts(
        templates: [tpl(cycle: 1, active: 0)],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 8),
      );
      expect(occs, isEmpty);
    });

    test('无模板返回空；多个模板按开始时间升序合并', () {
      expect(
        expandShifts(
          templates: const [],
          exceptions: const [],
          from: DateTime(2026, 3, 2),
          to: DateTime(2026, 3, 8),
        ),
        isEmpty,
      );
      final occs = expandShifts(
        templates: [
          tpl(id: 't-night', name: '夜班', start: '22:00', end: '06:00'),
          tpl(id: 't-day', name: '早班', start: '09:00', end: '17:00'),
        ],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 2),
      );
      expect(occs.length, 2);
      expect(occs.map((o) => o.name).toList(), <String>['早班', '夜班']);
      expect(occs[0].start, DateTime(2026, 3, 2, 9, 0));
      expect(occs[1].start, DateTime(2026, 3, 2, 22, 0));
      expect(occs[1].end, DateTime(2026, 3, 3, 6, 0));
    });
  });

  group('expandShifts：跨日与区间边界', () {
    test('end <= start 视为跨日：end 加一天，班次归属起始日', () {
      final occs = expandShifts(
        templates: [tpl(start: '22:00', end: '06:00', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 4),
      );
      expect(
        datesOf(occs),
        <String>['2026-03-02', '2026-03-03', '2026-03-04'],
      );
      for (final o in occs) {
        expect(o.crossDay, isTrue);
        expect(o.start.hour, 22);
        expect(o.end.hour, 6);
        expect(o.end.isAfter(o.start), isTrue);
        // 结束时间落在次日（起始日 + 1 天）
        expect(o.end.difference(o.start), const Duration(hours: 8));
        expect(o.timeLabel, '22:00 – 次日 06:00');
      }
      expect(occs.first.start, DateTime(2026, 3, 2, 22, 0));
      expect(occs.first.end, DateTime(2026, 3, 3, 6, 0));
      expect(occs.last.start, DateTime(2026, 3, 4, 22, 0));
      expect(occs.last.end, DateTime(2026, 3, 5, 6, 0));
    });

    test('跨月开始：3/31 夜班延续到 4/1', () {
      final occs = expandShifts(
        templates: [tpl(start: '22:00', end: '06:00', startDate: '2026-03-31', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 31),
        to: DateTime(2026, 4, 1),
      );
      expect(datesOf(occs), <String>['2026-03-31', '2026-04-01']);
      expect(occs.first.end, DateTime(2026, 4, 1, 6, 0));
      expect(occs.last.end, DateTime(2026, 4, 2, 6, 0));
    });

    test('includeCarryIn 默认 false：只返回起始日落在 from..to 的班次', () {
      final occs = expandShifts(
        templates: [tpl(start: '22:00', end: '06:00', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
      );
      expect(datesOf(occs), <String>['2026-03-03']);
    });

    test('includeCarryIn=true：带上前一天开始并延续到 from 当天的跨日班次', () {
      final occs = expandShifts(
        templates: [tpl(start: '22:00', end: '06:00', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
        includeCarryIn: true,
      );
      expect(datesOf(occs), <String>['2026-03-02', '2026-03-03']);
      expect(occs.first.start, DateTime(2026, 3, 2, 22, 0));
      expect(occs.first.end, DateTime(2026, 3, 3, 6, 0));
      expect(occs.first.coversDay(DateTime(2026, 3, 3)), isTrue);
      expect(occs.last.date, '2026-03-03');
    });

    test('includeCarryIn=true：前一天的当日班次不延续到 from，不应出现', () {
      final occs = expandShifts(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
        includeCarryIn: true,
      );
      expect(datesOf(occs), <String>['2026-03-03']);
    });

    test('includeCarryIn=true 且前一日跨日班在 from 零点前已结束（end == 00:00）→ 不带入', () {
      // 结束时间 00:00 的夜班在前一天 24:00 结束，不覆盖 from 当天
      final occs = expandShifts(
        templates: [tpl(start: '16:00', end: '00:00', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
        includeCarryIn: true,
      );
      expect(datesOf(occs), <String>['2026-03-03']);
      expect(occs.single.end, DateTime(2026, 3, 4, 0, 0));
    });
  });

  group('expandShifts：例外（cancel / override / swap）', () {
    test('cancel：仅取消该模板该日期的班次，不影响其它日期', () {
      final occs = expandShifts(
        templates: [tpl(cycle: 1)],
        exceptions: [ex(date: '2026-03-04', kind: 'cancel')],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 8),
      );
      expect(datesOf(occs), <String>[
        '2026-03-02',
        '2026-03-03',
        '2026-03-05',
        '2026-03-06',
        '2026-03-07',
        '2026-03-08',
      ]);
      expect(occs.any((o) => o.date == '2026-03-04'), isFalse);
    });

    test('override：替换该次 start/end，其它日期保持模板时段', () {
      final occs = expandShifts(
        templates: [tpl(cycle: 1)],
        exceptions: [
          ex(
            id: 'e1',
            date: '2026-03-03',
            kind: 'override',
            start: '10:00',
            end: '12:30',
            note: '上午有事',
          ),
        ],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 4),
      );
      expect(occs.length, 3);
      final changed = occs.firstWhere((o) => o.date == '2026-03-03');
      expect(changed.start, DateTime(2026, 3, 3, 10, 0));
      expect(changed.end, DateTime(2026, 3, 3, 12, 30));
      expect(changed.startTime, '10:00');
      expect(changed.endTime, '12:30');
      expect(changed.crossDay, isFalse);
      expect(changed.timeLabel, '10:00 – 12:30');
      expect(changed.durationMinutes, 150);
      expect(changed.exceptionId, 'e1');
      expect(changed.exceptionKind, 'override');
      expect(changed.isOverride, isTrue);
      expect(changed.isAdjusted, isTrue);
      expect(changed.hasTimeOverride, isTrue);
      expect(changed.note, '上午有事');
      // 名称/颜色/模板归属保持模板
      expect(changed.name, '早班');
      expect(changed.templateId, 't1');
      expect(changed.color, '#2563EB');

      final untouched = occs.firstWhere((o) => o.date == '2026-03-02');
      expect(untouched.start, DateTime(2026, 3, 2, 9, 0));
      expect(untouched.end, DateTime(2026, 3, 2, 17, 0));
      expect(untouched.isAdjusted, isFalse);
      expect(untouched.hasTimeOverride, isFalse);
    });

    test('override 成跨日：22:00 – 02:00 结束落到次日', () {
      final occs = expandShifts(
        templates: [tpl(cycle: 1)],
        exceptions: [
          ex(date: '2026-03-03', kind: 'override', start: '22:00', end: '02:00'),
        ],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
      );
      final o = occs.single;
      expect(o.start, DateTime(2026, 3, 3, 22, 0));
      expect(o.end, DateTime(2026, 3, 4, 2, 0));
      expect(o.crossDay, isTrue);
      expect(o.timeLabel, '22:00 – 次日 02:00');
      expect(o.durationMinutes, 240);
      expect(o.hasTimeOverride, isTrue);
    });

    test('override 兼容旧字段 start_time / end_time', () {
      final legacy = <String, dynamic>{
        'id': 'e7',
        'template_id': 't1',
        'date': '2026-03-03',
        'kind': 'override',
        'start_time': '13:00',
        'end_time': '18:00',
      };
      final occs = expandShifts(
        templates: [tpl(cycle: 1)],
        exceptions: [legacy],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
      );
      final o = occs.single;
      expect(o.start, DateTime(2026, 3, 3, 13, 0));
      expect(o.end, DateTime(2026, 3, 3, 18, 0));
      expect(o.hasTimeOverride, isTrue);
    });

    test('override 时间不完整（只给开始或缺结束）→ 回退模板时段，仅保留例外标记与备注', () {
      final def = tpl(start: '09:00', end: '17:00', cycle: 1);
      final onlyStart = expandShifts(
        templates: [def],
        exceptions: [
          ex(date: '2026-03-03', kind: 'override', start: '10:00', note: '只给了开始'),
        ],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
      ).single;
      expect(onlyStart.start, DateTime(2026, 3, 3, 9, 0));
      expect(onlyStart.end, DateTime(2026, 3, 3, 17, 0));
      expect(onlyStart.hasTimeOverride, isFalse);
      expect(onlyStart.isOverride, isTrue);
      expect(onlyStart.note, '只给了开始');

      final onlyEnd = expandShifts(
        templates: [def],
        exceptions: [
          ex(date: '2026-03-03', kind: 'override', end: '18:00'),
        ],
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
      ).single;
      expect(onlyEnd.start, DateTime(2026, 3, 3, 9, 0));
      expect(onlyEnd.end, DateTime(2026, 3, 3, 17, 0));
      expect(onlyEnd.hasTimeOverride, isFalse);
    });

    test('swap：保留原模板时间并附备注 note', () {
      final occs = expandShifts(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: [
          ex(id: 'e2', date: '2026-03-05', kind: 'swap', note: '与王同事换班'),
        ],
        from: DateTime(2026, 3, 4),
        to: DateTime(2026, 3, 6),
      );
      expect(occs.length, 3);
      final swapped = occs.firstWhere((o) => o.date == '2026-03-05');
      expect(swapped.start, DateTime(2026, 3, 5, 9, 0));
      expect(swapped.end, DateTime(2026, 3, 5, 17, 0));
      expect(swapped.startTime, '09:00');
      expect(swapped.endTime, '17:00');
      expect(swapped.timeLabel, '09:00 – 17:00');
      expect(swapped.note, '与王同事换班');
      expect(swapped.exceptionId, 'e2');
      expect(swapped.exceptionKind, 'swap');
      expect(swapped.isSwap, isTrue);
      expect(swapped.isAdjusted, isTrue);
      expect(swapped.hasTimeOverride, isFalse);
      // 其它天不受影响
      final normal = occs.firstWhere((o) => o.date == '2026-03-04');
      expect(normal.isAdjusted, isFalse);
      expect(normal.note, '');
    });

    test('swap 带替代时段：两端时间有效时替换并标记 hasTimeOverride', () {
      final occ = expandShifts(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: [
          ex(
            date: '2026-03-05',
            kind: 'swap',
            start: '13:00',
            end: '21:00',
            note: '替晚班',
          ),
        ],
        from: DateTime(2026, 3, 5),
        to: DateTime(2026, 3, 5),
      ).single;
      expect(occ.start, DateTime(2026, 3, 5, 13, 0));
      expect(occ.end, DateTime(2026, 3, 5, 21, 0));
      expect(occ.isSwap, isTrue);
      expect(occ.hasTimeOverride, isTrue);
      expect(occ.note, '替晚班');
    });

    test('例外只作用于匹配的模板与日期：其它模板 / 未命中周期日不受影响', () {
      final occs = expandShifts(
        templates: [
          tpl(id: 't1', name: '早班', cycle: 2),
          tpl(id: 't2', name: '晚班', start: '14:00', end: '22:00', cycle: 2),
        ],
        exceptions: [
          // 针对 t1 的 cancel 只影响 t1
          ex(id: 'e1', templateId: 't1', date: '2026-03-02', kind: 'cancel'),
          // 03-03 不在 cycle 2 的命中日上，取消无效果
          ex(id: 'e2', templateId: 't1', date: '2026-03-03', kind: 'cancel'),
          // 不存在的模板
          ex(id: 'e3', templateId: 't-other', date: '2026-03-04', kind: 'cancel'),
        ],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 4),
      );
      // 03-02：t1 被取消，仅剩 t2；03-04：两个模板都命中
      expect(
        occs.map((o) => '${o.date}|${o.templateId}').toList(),
        <String>[
          '2026-03-02|t2',
          '2026-03-04|t1',
          '2026-03-04|t2',
        ],
      );
    });

    test('取消跨日班次后，次日（原本靠 carry-in 显示）也不再出现', () {
      final templates = <Map<String, dynamic>>[
        tpl(start: '22:00', end: '06:00', cycle: 1),
      ];
      final exceptions = <Map<String, dynamic>>[
        ex(id: 'e1', date: '2026-03-02', kind: 'cancel'),
      ];
      final occs = expandShifts(
        templates: templates,
        exceptions: exceptions,
        from: DateTime(2026, 3, 3),
        to: DateTime(2026, 3, 3),
        includeCarryIn: true,
      );
      // 03-02 被取消 → 只有 03-03 自己的夜班
      expect(datesOf(occs), <String>['2026-03-03']);
    });

    test('shiftExceptionsOnDay：按日期返回例外列表', () {
      final exceptions = <Map<String, dynamic>>[
        ex(id: 'e1', date: '2026-03-04', kind: 'cancel'),
        ex(id: 'e2', date: '2026-03-04', kind: 'swap', note: '换班'),
        ex(id: 'e3', date: '2026-03-05', kind: 'override', start: '10:00', end: '11:00'),
        ex(id: 'e4', date: 'bad', kind: 'cancel'),
      ];
      final d4 = shiftExceptionsOnDay(exceptions, DateTime(2026, 3, 4, 15, 0));
      expect(d4.map((e) => e['id']).toList(), <String>['e1', 'e2']);
      final d5 = shiftExceptionsOnDay(exceptions, DateTime(2026, 3, 5));
      expect(d5.map((e) => e['id']).toList(), <String>['e3']);
      expect(shiftExceptionsOnDay(exceptions, DateTime(2026, 3, 6)), isEmpty);
    });
  });

  group('shiftsOnDay 与今日班次卡', () {
    test('shiftsOnDay：包含前一天跨日延续到当天的班次，并按开始时间排序', () {
      final occs = expandShifts(
        templates: [
          tpl(id: 't-night', name: '夜班', start: '22:00', end: '06:00', cycle: 1),
          tpl(id: 't-day', name: '白班', start: '08:00', end: '12:00', cycle: 1),
        ],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 3),
        includeCarryIn: true,
      );
      final d3 = shiftsOnDay(occs, DateTime(2026, 3, 3));
      expect(d3.map((o) => '${o.date}|${o.name}').toList(), <String>[
        '2026-03-02|夜班',
        '2026-03-03|白班',
        '2026-03-03|夜班',
      ]);
      expect(d3.first.start, DateTime(2026, 3, 2, 22, 0));
      expect(d3.first.end, DateTime(2026, 3, 3, 6, 0));
      expect(d3.first.coversDay(DateTime(2026, 3, 3)), isTrue);
      expect(d3.first.coversDay(DateTime(2026, 3, 4)), isFalse);

      final d2 = shiftsOnDay(occs, DateTime(2026, 3, 2));
      expect(d2.map((o) => '${o.date}|${o.name}').toList(), <String>[
        '2026-03-02|白班',
        '2026-03-02|夜班',
      ]);
    });

    test('coversMoment：start <= moment < end（左闭右开）', () {
      final o = expandShifts(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: const [],
        from: DateTime(2026, 3, 2),
        to: DateTime(2026, 3, 2),
      ).single;
      expect(o.coversMoment(DateTime(2026, 3, 2, 8, 59)), isFalse);
      expect(o.coversMoment(DateTime(2026, 3, 2, 9, 0)), isTrue);
      expect(o.coversMoment(DateTime(2026, 3, 2, 16, 59)), isTrue);
      expect(o.coversMoment(DateTime(2026, 3, 2, 17, 0)), isFalse);
    });

    test('进行中：now 落在今日班次时段内 → ongoing 且状态为进行中，next 为下一场', () {
      final templates = <Map<String, dynamic>>[tpl(cycle: 1)];
      final info = buildShiftTodayInfo(
        templates: templates,
        exceptions: const [],
        now: DateTime(2026, 3, 3, 10, 0),
      );
      expect(info.date, DateTime(2026, 3, 3));
      expect(info.todayShifts.length, 1);
      expect(info.ongoing, isNotNull);
      expect(info.ongoing!.date, '2026-03-03');
      expect(info.ongoing!.start, DateTime(2026, 3, 3, 9, 0));
      expect(info.ongoing!.end, DateTime(2026, 3, 3, 17, 0));
      expect(info.hasOngoing, isTrue);
      expect(info.statusLabel, '进行中');
      expect(info.next, isNotNull);
      expect(info.next!.start, DateTime(2026, 3, 4, 9, 0));
      expect(info.next!.date, '2026-03-04');
      expect(info.hasNext, isTrue);
      expect(info.isEmpty, isFalse);
    });

    test('下一个：尚未到开始时间 → 今日班次即为 next，状态为下一班', () {
      final info = buildShiftTodayInfo(
        templates: [tpl(cycle: 1)],
        exceptions: const [],
        now: DateTime(2026, 3, 3, 8, 0),
      );
      expect(info.ongoing, isNull);
      expect(info.hasOngoing, isFalse);
      expect(info.todayShifts.length, 1);
      expect(info.next, isNotNull);
      expect(info.next!.start, DateTime(2026, 3, 3, 9, 0));
      expect(info.next!.coversMoment(DateTime(2026, 3, 3, 8, 0)), isFalse);
      expect(info.statusLabel, '下一班');
    });

    test('班次结束后（now == end / now 晚于 end）→ 非进行中，next 指向下一场', () {
      final atEnd = buildShiftTodayInfo(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: const [],
        now: DateTime(2026, 3, 3, 17, 0),
      );
      expect(atEnd.ongoing, isNull);
      expect(atEnd.next!.start, DateTime(2026, 3, 4, 9, 0));
      expect(atEnd.statusLabel, '下一班');

      final lateNight = buildShiftTodayInfo(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: const [],
        now: DateTime(2026, 3, 3, 23, 0),
      );
      expect(lateNight.ongoing, isNull);
      expect(lateNight.next!.start, DateTime(2026, 3, 4, 9, 0));
    });

    test('跨日夜班：凌晨进行中的是前一天开始的班次；next 是当天 22:00 的班次', () {
      final templates = <Map<String, dynamic>>[
        tpl(name: '夜班', start: '22:00', end: '06:00', cycle: 1),
      ];
      final earlyMorning = buildShiftTodayInfo(
        templates: templates,
        exceptions: const [],
        now: DateTime(2026, 3, 3, 2, 0),
      );
      // 今日覆盖：昨天的夜班（延续到 06:00）+ 今天的夜班（22:00 开始）
      expect(earlyMorning.todayShifts.length, 2);
      expect(earlyMorning.ongoing, isNotNull);
      expect(earlyMorning.ongoing!.date, '2026-03-02');
      expect(earlyMorning.ongoing!.start, DateTime(2026, 3, 2, 22, 0));
      expect(earlyMorning.ongoing!.end, DateTime(2026, 3, 3, 6, 0));
      expect(earlyMorning.ongoing!.crossDay, isTrue);
      expect(earlyMorning.ongoing!.timeLabel, '22:00 – 次日 06:00');
      expect(earlyMorning.hasNext, isTrue);
      expect(earlyMorning.next!.start, DateTime(2026, 3, 3, 22, 0));
      expect(earlyMorning.next!.date, '2026-03-03');
      expect(earlyMorning.statusLabel, '进行中');

      final morning = buildShiftTodayInfo(
        templates: templates,
        exceptions: const [],
        now: DateTime(2026, 3, 3, 10, 0),
      );
      expect(morning.ongoing, isNull);
      expect(morning.todayShifts.length, 2);
      expect(morning.next!.start, DateTime(2026, 3, 3, 22, 0));
      expect(morning.statusLabel, '下一班');
    });

    test('今日无班：空模板，或今天是周期外的休息日但未来有班（下一班）', () {
      final noTemplates = buildShiftTodayInfo(
        templates: const [],
        exceptions: const [],
        now: DateTime(2026, 3, 3, 10, 0),
      );
      expect(noTemplates.todayShifts, isEmpty);
      expect(noTemplates.ongoing, isNull);
      expect(noTemplates.next, isNull);
      expect(noTemplates.isEmpty, isTrue);
      expect(noTemplates.hasOngoing, isFalse);
      expect(noTemplates.hasNext, isFalse);
      expect(noTemplates.statusLabel, '今日无班');

      // 每周一（2026-03-02 起每 7 天）：周二 3/3 无班，下一班 3/9
      final restDay = buildShiftTodayInfo(
        templates: [tpl(cycle: 7, startDate: '2026-03-02')],
        exceptions: const [],
        now: DateTime(2026, 3, 3, 10, 0),
      );
      expect(restDay.todayShifts, isEmpty);
      expect(restDay.ongoing, isNull);
      expect(restDay.next, isNotNull);
      expect(restDay.next!.start, DateTime(2026, 3, 9, 9, 0));
      expect(restDay.next!.date, '2026-03-09');
      expect(restDay.isEmpty, isTrue);
      expect(restDay.statusLabel, '下一班');
    });

    test('今日班次被 cancel → 今日无班；停用模板 → 今日无班', () {
      final canceled = buildShiftTodayInfo(
        templates: [tpl(cycle: 1)],
        exceptions: [ex(date: '2026-03-03', kind: 'cancel')],
        now: DateTime(2026, 3, 3, 10, 0),
      );
      expect(canceled.todayShifts, isEmpty);
      expect(canceled.ongoing, isNull);
      expect(canceled.next!.start, DateTime(2026, 3, 4, 9, 0));
      expect(canceled.statusLabel, '下一班');

      final disabled = buildShiftTodayInfo(
        templates: [tpl(cycle: 1, active: 0)],
        exceptions: const [],
        now: DateTime(2026, 3, 3, 10, 0),
      );
      expect(disabled.todayShifts, isEmpty);
      expect(disabled.next, isNull);
      expect(disabled.statusLabel, '今日无班');
    });

    test('今天调整时间（override）后，进行中/下一班按调整后的时段计算', () {
      final before = buildShiftTodayInfo(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: [
          ex(date: '2026-03-03', kind: 'override', start: '11:00', end: '15:00'),
        ],
        now: DateTime(2026, 3, 3, 10, 0),
      );
      expect(before.ongoing, isNull);
      expect(before.next!.start, DateTime(2026, 3, 3, 11, 0));
      expect(before.statusLabel, '下一班');

      final during = buildShiftTodayInfo(
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1)],
        exceptions: [
          ex(date: '2026-03-03', kind: 'override', start: '11:00', end: '15:00'),
        ],
        now: DateTime(2026, 3, 3, 12, 0),
      );
      expect(during.ongoing, isNotNull);
      expect(during.ongoing!.start, DateTime(2026, 3, 3, 11, 0));
      expect(during.ongoing!.end, DateTime(2026, 3, 3, 15, 0));
      expect(during.ongoing!.isOverride, isTrue);
      expect(during.statusLabel, '进行中');
    });
  });

  group('周视图数据', () {
    test('周一开始的 7 天：anchor 在周中 / 周日都能定位同一周，并标注今天', () {
      final anchorThu = DateTime(2026, 3, 5); // 周四
      final days = buildShiftWeekDays(
        anchor: anchorThu,
        templates: const [],
        exceptions: const [],
        today: DateTime(2026, 3, 5, 14, 30),
      );
      expect(days.length, 7);
      expect(days.map((d) => d.ymd).toList(), <String>[
        '2026-03-02',
        '2026-03-03',
        '2026-03-04',
        '2026-03-05',
        '2026-03-06',
        '2026-03-07',
        '2026-03-08',
      ]);
      expect(days.map((d) => d.weekdayLabel).toList(), <String>[
        '周一',
        '周二',
        '周三',
        '周四',
        '周五',
        '周六',
        '周日',
      ]);
      expect(days.map((d) => d.weekday).toList(), <int>[1, 2, 3, 4, 5, 6, 7]);
      expect(days.first.date, DateTime(2026, 3, 2));
      expect(days.last.date, DateTime(2026, 3, 8));
      expect(days.map((d) => d.isToday).toList(), <bool>[
        false,
        false,
        false,
        true,
        false,
        false,
        false,
      ]);
      expect(days.every((d) => d.shifts.isEmpty && d.isEmpty), isTrue);

      // 周日 anchor → 仍定位到本周一
      final sunday = buildShiftWeekDays(
        anchor: DateTime(2026, 3, 8),
        templates: const [],
        exceptions: const [],
      );
      expect(sunday.first.ymd, '2026-03-02');
      expect(sunday.last.ymd, '2026-03-08');
      // 未传 today 时不标注今天
      expect(sunday.every((d) => d.isToday == false), isTrue);
    });

    test('跨月的周：周一到周日自然跨月连续', () {
      final days = buildShiftWeekDays(
        anchor: DateTime(2026, 4, 1), // 周三
        templates: const [],
        exceptions: const [],
      );
      expect(days.first.ymd, '2026-03-30');
      expect(days.last.ymd, '2026-04-05');
      expect(days.map((d) => d.date.day).toList(), <int>[30, 31, 1, 2, 3, 4, 5]);
    });

    test('每周一班的模板：周视图中只有周一有班', () {
      final days = buildShiftWeekDays(
        anchor: DateTime(2026, 3, 5),
        templates: [tpl(cycle: 7, startDate: '2026-03-02')],
        exceptions: const [],
        today: DateTime(2026, 3, 5),
      );
      expect(days[0].ymd, '2026-03-02');
      expect(days[0].shifts.length, 1);
      expect(days[0].shifts.single.start, DateTime(2026, 3, 2, 9, 0));
      for (var i = 1; i < 7; i++) {
        expect(days[i].shifts, isEmpty, reason: days[i].ymd);
      }
    });

    test('跨日夜班：周内每天都能看到覆盖当天的班次（含周一的 carry-in 来自上周日）', () {
      final days = buildShiftWeekDays(
        anchor: DateTime(2026, 3, 4),
        templates: [tpl(start: '22:00', end: '06:00', cycle: 1, startDate: '2026-03-01')],
        exceptions: const [],
      );
      for (final d in days) {
        // 每天都被前一天 22:00 开始的夜班覆盖到 06:00 + 当天 22:00 自己的夜班
        expect(d.shifts.length, 2, reason: d.ymd);
        expect(d.shifts.first.start, DateTime(d.date.year, d.date.month, d.date.day - 1, 22, 0));
        expect(d.shifts.last.date, d.ymd);
        expect(d.shifts.last.start, DateTime(d.date.year, d.date.month, d.date.day, 22, 0));
      }
      // 周一 03-02：carry-in 来自上周日 03-01（已在 start_date 之后）
      expect(days.first.ymd, '2026-03-02');
      expect(days.first.shifts.first.date, '2026-03-01');
    });

    test('例外在周视图生效：周三 cancel 后只剩 6 天有班', () {
      final days = buildShiftWeekDays(
        anchor: DateTime(2026, 3, 2),
        templates: [tpl(cycle: 1)],
        exceptions: [ex(date: '2026-03-04', kind: 'cancel')],
      );
      final withShifts = days.where((d) => d.shifts.isNotEmpty).toList();
      expect(withShifts.length, 6);
      expect(days[2].ymd, '2026-03-04');
      expect(days[2].shifts, isEmpty);
    });
  });

  group('月视图数据（月历格生成）', () {
    test('2026-03：周日起始需前补 6 天 → 6x7 = 42 格，首格 2/23、末格 4/5', () {
      final cells = buildShiftMonthGrid(
        year: 2026,
        month: 3,
        templates: const [],
        exceptions: const [],
        today: DateTime(2026, 3, 15, 9, 0),
      );
      expect(cells.length, 42);
      expect(cells.length % 7, 0);
      // 周一起始：首格必须是周一
      expect(cells.first.date.weekday, DateTime.monday);
      expect(cells.first.date, DateTime(2026, 2, 23));
      expect(cells.first.ymd, '2026-02-23');
      expect(cells.first.inMonth, isFalse);
      // 第 7 格是 3/1（周日），为当月第一天
      expect(cells[6].date, DateTime(2026, 3, 1));
      expect(cells[6].inMonth, isTrue);
      expect(cells[6].day, 1);
      expect(cells.last.date, DateTime(2026, 4, 5));
      expect(cells.last.inMonth, isFalse);
      expect(cells.where((c) => c.inMonth).length, 31);
      // 今天标注唯一
      final todays = cells.where((c) => c.isToday).toList();
      expect(todays.length, 1);
      expect(todays.single.ymd, '2026-03-15');
      expect(todays.single.day, 15);
      expect(cells.every((c) => c.shifts.isEmpty && c.isEmpty), isTrue);
      // 连续日期无缺口
      for (var i = 1; i < cells.length; i++) {
        expect(
          cells[i].date.difference(cells[i - 1].date),
          const Duration(days: 1),
          reason: 'index $i',
        );
      }
    });

    test('2026-06：1 号是周一 → 5x7 = 35 格，无前补', () {
      final cells = buildShiftMonthGrid(
        year: 2026,
        month: 6,
        templates: const [],
        exceptions: const [],
      );
      expect(cells.length, 35);
      expect(cells.first.date, DateTime(2026, 6, 1));
      expect(cells.first.ymd, '2026-06-01');
      expect(cells.first.date.weekday, DateTime.monday);
      expect(cells.first.inMonth, isTrue);
      expect(cells.last.date, DateTime(2026, 7, 5));
      expect(cells.where((c) => c.inMonth).length, 30);
      expect(cells.every((c) => c.isToday == false), isTrue);
    });

    test('2027-02：1 号是周一且共 28 天 → 恰好 4x7 = 28 格', () {
      final cells = buildShiftMonthGrid(
        year: 2027,
        month: 2,
        templates: const [],
        exceptions: const [],
      );
      expect(cells.length, 28);
      expect(cells.first.date, DateTime(2027, 2, 1));
      expect(cells.last.date, DateTime(2027, 2, 28));
      expect(cells.every((c) => c.inMonth), isTrue);
    });

    test('2026-02：28 天从周日开始 → 前补 6 天共 35 格，覆盖 1/26..3/1', () {
      final cells = buildShiftMonthGrid(
        year: 2026,
        month: 2,
        templates: const [],
        exceptions: const [],
      );
      expect(cells.length, 35);
      expect(cells.first.date, DateTime(2026, 1, 26));
      expect(cells.last.date, DateTime(2026, 3, 1));
      expect(cells.where((c) => c.inMonth).length, 28);
      expect(cells[6].ymd, '2026-02-01');
    });

    test('月历格带每天班次摘要：模板从 3/2 起每天早班', () {
      final cells = buildShiftMonthGrid(
        year: 2026,
        month: 3,
        templates: [tpl(cycle: 1, startDate: '2026-03-02')],
        exceptions: const [],
        today: DateTime(2026, 3, 15),
      );
      var index = 0;
      for (final c in cells) {
        expect(c.date.weekday, index % 7 + 1);
        index++;
      }
      final byYmd = <String, ShiftCalendarDay>{
        for (final c in cells) c.ymd: c,
      };
      // 起始日前（含前月补齐与 3/1）无班
      expect(byYmd['2026-02-23']!.shifts, isEmpty);
      expect(byYmd['2026-03-01']!.shifts, isEmpty);
      // 3/2 起当月每天 1 个早班
      expect(byYmd['2026-03-02']!.shifts.length, 1);
      expect(byYmd['2026-03-02']!.shifts.single.name, '早班');
      expect(byYmd['2026-03-02']!.shifts.single.start, DateTime(2026, 3, 2, 9, 0));
      for (var d = 2; d <= 31; d++) {
        final ymd = '2026-03-${d.toString().padLeft(2, '0')}';
        expect(byYmd[ymd]!.shifts.length, 1, reason: ymd);
      }
      // 后月补齐 4/1..4/5 模板仍生效 → 也有班（数据层保留，展示层可淡化）
      expect(byYmd['2026-04-01']!.inMonth, isFalse);
      expect(byYmd['2026-04-01']!.shifts.length, 1);
      expect(
        cells.where((c) => c.shifts.isNotEmpty).length,
        30 + 5,
      );
    });

    test('月历格摘要：跨日夜班在起始日与次日都出现', () {
      final cells = buildShiftMonthGrid(
        year: 2026,
        month: 3,
        templates: [tpl(start: '22:00', end: '06:00', cycle: 1, startDate: '2026-03-02')],
        exceptions: const [],
      );
      final byYmd = <String, ShiftCalendarDay>{
        for (final c in cells) c.ymd: c,
      };
      // 3/1 是周日起始日前一天，start_date=3/2 所以没有班
      expect(byYmd['2026-03-01']!.shifts, isEmpty);
      // 3/2：只有当晚 22:00 自己的夜班
      expect(byYmd['2026-03-02']!.shifts.length, 1);
      expect(byYmd['2026-03-02']!.shifts.single.date, '2026-03-02');
      // 3/3：昨天夜班（carry-in，06:00 结束）+ 当天夜班
      final d3 = byYmd['2026-03-03']!.shifts;
      expect(d3.length, 2);
      expect(d3.first.date, '2026-03-02');
      expect(d3.first.end, DateTime(2026, 3, 3, 6, 0));
      expect(d3.last.date, '2026-03-03');
      expect(d3.last.start, DateTime(2026, 3, 3, 22, 0));
      // 最后补齐格 4/5：仍能看到 4/4 夜班延续 + 4/5 自己的夜班
      expect(cells.last.ymd, '2026-04-05');
      expect(cells.last.shifts.length, 2);
      expect(cells.last.shifts.first.date, '2026-04-04');
    });

    test('月历格摘要：cancel 生效、swap 备注带出', () {
      final cells = buildShiftMonthGrid(
        year: 2026,
        month: 3,
        templates: [tpl(start: '09:00', end: '17:00', cycle: 1, startDate: '2026-03-02')],
        exceptions: [
          ex(id: 'e1', date: '2026-03-04', kind: 'cancel'),
          ex(id: 'e2', date: '2026-03-05', kind: 'swap', note: '换班'),
        ],
      );
      final byYmd = <String, ShiftCalendarDay>{
        for (final c in cells) c.ymd: c,
      };
      expect(byYmd['2026-03-04']!.shifts, isEmpty);
      final swapped = byYmd['2026-03-05']!.shifts.single;
      expect(swapped.note, '换班');
      expect(swapped.isSwap, isTrue);
      expect(swapped.start, DateTime(2026, 3, 5, 9, 0));
    });

    test('模板为每周班时，月历只在命中 weekday 显示', () {
      final cells = buildShiftMonthGrid(
        year: 2026,
        month: 3,
        templates: [tpl(cycle: 7, startDate: '2026-03-02')],
        exceptions: const [],
      );
      final withShifts = cells.where((c) => c.shifts.isNotEmpty).toList();
      // 3/2, 3/9, 3/16, 3/23, 3/30 及后补 4/6? 4/6 超出格子范围（末格 4/5）→ 共 5 天
      expect(
        withShifts.map((c) => c.ymd).toList(),
        <String>['2026-03-02', '2026-03-09', '2026-03-16', '2026-03-23', '2026-03-30'],
      );
      for (final c in withShifts) {
        expect(c.shifts.single.start.weekday, DateTime.monday);
      }
    });
  });
}
