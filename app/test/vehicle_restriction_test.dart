import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/proactive_hints.dart';
import 'package:lifeos_app/utils/vehicle_restriction.dart';

void main() {
  group('车辆每周自动限号·纯函数', () {
    test('提取尾号（含字母结尾取最后一位数字）与新能源绿牌识别', () {
      expect(extractPlateLastDigit('川A·12345'), '5');
      expect(extractPlateLastDigit('川A 88A6B'), '6');
      expect(extractPlateLastDigit('京A·0000A'), '0');
      expect(extractPlateLastDigit(''), isNull);

      expect(isNewEnergyPlate('川AD12345'), isTrue);
      expect(isNewEnergyPlate('川A·F12345'), isTrue);
      expect(isNewEnergyPlate('川A12345'), isFalse);
    });

    test('成都工作日按尾号自动限行，非限行日显示每周限行日', () {
      final car = <String, dynamic>{'id': 'v1', 'name': '家用车', 'plate_no': '川A·12346'};
      // 2026-12-21 周一：成都限 1/6
      final monMorning = evaluateVehicleRestriction(car, DateTime(2026, 12, 21, 9, 0));
      expect(monMorning.preset.id, 'chengdu');
      expect(monMorning.restrictedToday, isTrue);
      expect(monMorning.restrictedNow, isTrue);
      expect(monMorning.shouldAlert, isTrue);
      expect(monMorning.statusLabel, contains('限行中'));
      expect(monMorning.restrictedWeekdayLabel, '每周一限行');

      // 2026-12-22 周二：尾号 6 不限行
      final tue = evaluateVehicleRestriction(car, DateTime(2026, 12, 22, 9, 0));
      expect(tue.restrictedToday, isFalse);
      expect(tue.shouldAlert, isFalse);
      expect(tue.statusLabel, '今日可通行');
    });

    test('8 位新能源绿牌与周末/法定节假日自动豁免', () {
      final ev = <String, dynamic>{'id': 'v2', 'name': '电车', 'plate_no': '川AD12346'};
      final evRes = evaluateVehicleRestriction(ev, DateTime(2026, 12, 21, 9, 0));
      expect(evRes.isEv, isTrue);
      expect(evRes.shouldAlert, isFalse);
      expect(evRes.statusLabel, '新能源免限行');

      final fuel = <String, dynamic>{'id': 'v3', 'name': '油车', 'plate_no': '川A·12344'};
      // 2026-01-01 周四（元旦法定节假日休）
      final holiday = evaluateVehicleRestriction(fuel, DateTime(2026, 1, 1, 9, 0));
      expect(holiday.holidayExempt, isTrue);
      expect(holiday.shouldAlert, isFalse);
      expect(holiday.statusLabel, '今日不限行');

      // 2026-12-26 周六
      final weekend = evaluateVehicleRestriction(fuel, DateTime(2026, 12, 26, 9, 0));
      expect(weekend.holidayExempt, isTrue);
      expect(weekend.shouldAlert, isFalse);
    });

    test('buildProactiveHints 仅在今日受限时输出限行提醒', () {
      final vehicles = <Map<String, dynamic>>[
        {'id': 'v1', 'name': '家用车', 'plate_no': '川A·12346'},
        {'id': 'v2', 'name': '电车', 'plate_no': '川AD12346'},
      ];
      final monHints = buildProactiveHints(
        now: DateTime(2026, 12, 21, 8, 30),
        vehicles: vehicles,
      );
      expect(monHints.where((h) => h.kind == 'vehicle_restriction'), hasLength(1));
      expect(monHints.first.text, contains('今日限行：家用车'));
      expect(monHints.first.actionKey, 'vehicles');

      final tueHints = buildProactiveHints(
        now: DateTime(2026, 12, 22, 8, 30),
        vehicles: vehicles,
      );
      expect(tueHints.where((h) => h.kind == 'vehicle_restriction'), isEmpty);
    });
  });
}
