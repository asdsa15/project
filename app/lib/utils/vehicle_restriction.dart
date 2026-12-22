// LifeOS 路线 B：车辆每周自动限号纯函数工具。
//
// 设计要点：
//  - 直接读取车辆表已有的 `plate_no` 字段（无需改动服务端 SQLite 表结构）；
//  - 中国标准 8 位新能源绿牌自动判定免限行；
//  - 末位为字母时取车牌中最后一位数字（全国主流规则）；
//  - 复用 `workday_override.dart` 的 `resolveWorkday()`：周末与法定节假日自动豁免，调休补班按对应规则提示；
//  - 支持按车牌前缀自动推荐城市规则，也允许用户在卡片上手动切换并保存在本机。

import 'workday_override.dart';

class TrafficCityPreset {
  const TrafficCityPreset({
    required this.id,
    required this.label,
    required this.windowLabel,
    required this.rules,
    this.evExempt = true,
    this.note = '',
  });

  final String id;
  final String label;
  final String windowLabel;
  final Map<int, List<String>> rules;
  final bool evExempt;
  final String note;
}

/// 常见城市尾号限行模板（均为可覆盖参考规则，以当地交管公告为准）。
const List<TrafficCityPreset> kTrafficCityPresets = <TrafficCityPreset>[
  TrafficCityPreset(
    id: 'chengdu',
    label: '成都',
    windowLabel: '07:30-20:00',
    rules: <int, List<String>>{
      1: <String>['1', '6'],
      2: <String>['2', '7'],
      3: <String>['3', '8'],
      4: <String>['4', '9'],
      5: <String>['5', '0'],
    },
    evExempt: true,
    note: '工作日绕城以内（含绕城）',
  ),
  TrafficCityPreset(
    id: 'hangzhou',
    label: '杭州',
    windowLabel: '07:00-09:00 / 16:30-18:30',
    rules: <int, List<String>>{
      1: <String>['1', '9'],
      2: <String>['2', '8'],
      3: <String>['3', '7'],
      4: <String>['4', '6'],
      5: <String>['5', '0'],
    },
    evExempt: true,
    note: '早晚高峰限行（浙A区域牌/绿牌按本地规则）',
  ),
  TrafficCityPreset(
    id: 'xian',
    label: '西安',
    windowLabel: '07:00-20:00',
    rules: <int, List<String>>{
      1: <String>['1', '6'],
      2: <String>['2', '7'],
      3: <String>['3', '8'],
      4: <String>['4', '9'],
      5: <String>['5', '0'],
    },
    evExempt: true,
    note: '工作日常规尾号限行',
  ),
  TrafficCityPreset(
    id: 'beijing',
    label: '北京（示例）',
    windowLabel: '07:00-20:00',
    rules: <int, List<String>>{
      1: <String>['1', '6'],
      2: <String>['2', '7'],
      3: <String>['3', '8'],
      4: <String>['4', '9'],
      5: <String>['5', '0'],
    },
    evExempt: true,
    note: '北京每 13 周轮换，请以北京交管当期公告为准',
  ),
  TrafficCityPreset(
    id: 'none',
    label: '不限行',
    windowLabel: '',
    rules: <int, List<String>>{},
    evExempt: true,
    note: '当前车辆关闭限行提醒',
  ),
];

TrafficCityPreset trafficCityPresetById(String? id) {
  final key = (id ?? '').trim().toLowerCase();
  for (final p in kTrafficCityPresets) {
    if (p.id == key) return p;
  }
  return kTrafficCityPresets.first;
}

/// 规范化车牌：去空白与分隔点，字母大写。
String normalizePlateNo(String raw) =>
    raw.replaceAll(RegExp(r'[\s·•.\-_]+'), '').trim().toUpperCase();

/// 是否中国标准 8 位新能源绿牌。
bool isNewEnergyPlate(String rawPlate) {
  final cleaned = normalizePlateNo(rawPlate);
  if (cleaned.length != 8) return false;
  return RegExp(r'[DF]').hasMatch(cleaned.substring(2));
}

/// 提取车牌中最后一位数字（尾号为字母时按最后一位数字计）。
String? extractPlateLastDigit(String rawPlate) {
  final cleaned = normalizePlateNo(rawPlate);
  if (cleaned.isEmpty) return null;
  final matches = RegExp(r'\d').allMatches(cleaned).toList();
  if (matches.isEmpty) return null;
  return matches.last.group(0);
}

/// 根据车牌前缀自动推荐城市规则；未识别返回 `'none'`（不强行乱报）。
String detectCityPresetFromPlate(String rawPlate) {
  final p = normalizePlateNo(rawPlate);
  if (p.startsWith('川A') || p.startsWith('川G')) return 'chengdu';
  if (p.startsWith('浙A')) return 'hangzhou';
  if (p.startsWith('陕A') || p.startsWith('陕U')) return 'xian';
  if (p.startsWith('京')) return 'beijing';
  return 'none';
}

class VehicleRestrictionStatus {
  const VehicleRestrictionStatus({
    required this.preset,
    required this.plate,
    required this.digit,
    required this.isEv,
    required this.restrictedToday,
    required this.restrictedNow,
    required this.holidayExempt,
    required this.statusLabel,
    required this.detailLabel,
    required this.restrictedWeekdayLabel,
  });

  final TrafficCityPreset preset;
  final String plate;
  final String? digit;
  final bool isEv;
  final bool restrictedToday;
  final bool restrictedNow;
  final bool holidayExempt;
  final String statusLabel;
  final String detailLabel;
  final String restrictedWeekdayLabel;

  /// 仅当今天确实受限且未启用豁免时为 true。
  bool get shouldAlert => restrictedToday && !holidayExempt && !isEv;
}

/// 计算某辆车在指定时刻的限行状态。
VehicleRestrictionStatus evaluateVehicleRestriction(
  Map<String, dynamic> vehicle,
  DateTime now, {
  String? presetOverride,
  Map<String, bool>? holidayWorkdayOverrides,
}) {
  final plate = (vehicle['plate_no'] ?? '').toString().trim();
  final resolvedId = (presetOverride != null && presetOverride.trim().isNotEmpty)
      ? presetOverride.trim()
      : detectCityPresetFromPlate(plate);
  final preset = trafficCityPresetById(resolvedId);
  final ev = isNewEnergyPlate(plate);
  final digit = extractPlateLastDigit(plate);

  if (plate.isEmpty) {
    return VehicleRestrictionStatus(
      preset: preset,
      plate: '',
      digit: null,
      isEv: false,
      restrictedToday: false,
      restrictedNow: false,
      holidayExempt: false,
      statusLabel: '未填车牌',
      detailLabel: '填写车牌后自动判定限号',
      restrictedWeekdayLabel: '',
    );
  }

  if (preset.id == 'none' || preset.rules.isEmpty) {
    return VehicleRestrictionStatus(
      preset: preset,
      plate: plate,
      digit: digit,
      isEv: ev,
      restrictedToday: false,
      restrictedNow: false,
      holidayExempt: false,
      statusLabel: ev ? '新能源免限行' : '未启用限行',
      detailLabel: ev ? '8 位绿牌自动豁免' : '点击可选择城市规则',
      restrictedWeekdayLabel: '',
    );
  }

  if (ev && preset.evExempt) {
    return VehicleRestrictionStatus(
      preset: preset,
      plate: plate,
      digit: digit,
      isEv: true,
      restrictedToday: false,
      restrictedNow: false,
      holidayExempt: false,
      statusLabel: '新能源免限行',
      detailLabel: '${preset.label} · 绿牌自动豁免',
      restrictedWeekdayLabel: '',
    );
  }

  // 计算该尾号通常每周限哪一天（如「每周三」）。
  const wdNames = <String>['一', '二', '三', '四', '五', '六', '日'];
  final hitDays = <String>[];
  if (digit != null) {
    final keys = preset.rules.keys.toList()..sort();
    for (final k in keys) {
      if (preset.rules[k]!.contains(digit)) {
        hitDays.add('周${wdNames[(k - 1).clamp(0, 6)]}');
      }
    }
  }
  final weekdayLabel = hitDays.isEmpty ? '' : '每${hitDays.join('/')}限行';

  final workday = resolveWorkday(now, holidayWorkdayOverrides: holidayWorkdayOverrides);
  final matchesDigit = digit != null && (preset.rules[now.weekday]?.contains(digit) ?? false);

  if (!workday.isWorkday) {
    return VehicleRestrictionStatus(
      preset: preset,
      plate: plate,
      digit: digit,
      isEv: ev,
      restrictedToday: false,
      restrictedNow: false,
      holidayExempt: true,
      statusLabel: '今日不限行',
      detailLabel: '${preset.label} ·${workday.reason}${weekdayLabel.isEmpty ? '' : ' · $weekdayLabel'}',
      restrictedWeekdayLabel: weekdayLabel,
    );
  }

  if (!matchesDigit) {
    return VehicleRestrictionStatus(
      preset: preset,
      plate: plate,
      digit: digit,
      isEv: ev,
      restrictedToday: false,
      restrictedNow: false,
      holidayExempt: false,
      statusLabel: '今日可通行',
      detailLabel: '${preset.label} · 尾号 ${digit ?? '-'}${weekdayLabel.isEmpty ? '' : '（$weekdayLabel）'}',
      restrictedWeekdayLabel: weekdayLabel,
    );
  }

  // 匹配到当日限行规则
  final curMin = now.hour * 60 + now.minute;
  final inWindow = _isWithinAnyWindow(preset.windowLabel, curMin);
  return VehicleRestrictionStatus(
    preset: preset,
    plate: plate,
    digit: digit,
    isEv: ev,
    restrictedToday: true,
    restrictedNow: inWindow,
    holidayExempt: false,
    statusLabel: inWindow ? '限行中 · 尾号 $digit' : '今日限行 · 尾号 $digit',
    detailLabel: '${preset.label} ·${preset.windowLabel}${preset.note.isEmpty ? '' : '（${preset.note}）'}',
    restrictedWeekdayLabel: weekdayLabel,
  );
}

bool _isWithinAnyWindow(String windowSpec, int curMin) {
  if (windowSpec.trim().isEmpty) return false;
  final matches = RegExp(r'(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})').allMatches(windowSpec);
  for (final m in matches) {
    final start = int.parse(m.group(1)!) * 60 + int.parse(m.group(2)!);
    final end = int.parse(m.group(3)!) * 60 + int.parse(m.group(4)!);
    if (curMin >= start && curMin < end) return true;
  }
  return false;
}
