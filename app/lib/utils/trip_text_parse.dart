// v2.0 行程文本解析（方案 §4.5.4 行程导入 / P4 增强）。
//
// 借鉴 MyTrainTickets / RailLog 的「粘贴 12306 订单短信/邮件/机票文本 → 结构化预览」
// 路线（不登录抓取、不引入外部包）：宽松正则识别车次/航班号、中文或 ISO 日期、
// 出发/到达城市（借助内置城市表 findChinaCity），无法识别的字段给默认值并标记 warnings。
// 纯函数、不访问网络，可单测。

library;

import 'china_cities.dart';

class TripTextCandidate {
  TripTextCandidate({
    required this.title,
    required this.cityName,
    required this.province,
    required this.startDate,
    required this.endDate,
    required this.transportMode,
    required this.visitType,
    required this.notes,
    required this.warnings,
    this.fromCity,
    this.toCity,
  });

  /// 预览标题，如「北京 → 上海」或车次/航班号。
  String title;

  /// 导入足迹使用的城市（默认到达城市，无法识别为 '未知城市'）。
  String cityName;
  String? province;

  /// YYYY-MM-DD。
  String startDate;
  String? endDate;

  /// plane / train / other（与足迹 transport_mode 枚举一致）。
  String transportMode;

  /// travel（默认）/ business（文本含「出差」）等（与足迹 visit_type 枚举一致）。
  String visitType;
  String notes;
  final List<String> warnings;

  /// 出发/到达城市名（展示与编辑用，可为 null）。
  String? fromCity;
  String? toCity;
}

class TripTextParseResult {
  const TripTextParseResult({
    required this.candidates,
    required this.warnings,
  });

  final List<TripTextCandidate> candidates;
  final List<String> warnings;
}

String _two(int v) => v.toString().padLeft(2, '0');
String _ymd(DateTime d) => '${d.year}-${_two(d.month)}-${_two(d.day)}';

class _DateHit {
  const _DateHit(this.date, this.raw);
  final DateTime date;
  final String raw;
}

_DateHit? _extractDate(String text, DateTime now) {
  bool valid(int y, int m, int d) {
    if (y < 1900 || y > 2200 || m < 1 || m > 12 || d < 1 || d > 31) return false;
    final dt = DateTime(y, m, d);
    return dt.year == y && dt.month == m && dt.day == d;
  }

  // 2026年12月25日 / 2026 年 12 月 25 号
  var m = RegExp(r'(\d{4})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]')
      .firstMatch(text);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    if (valid(y, mo, d)) return _DateHit(DateTime(y, mo, d), m.group(0)!);
  }
  // 2026-12-25 / 2026/12/25 / 2026.12.25
  m = RegExp(r'(?<!\d)(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?!\d)').firstMatch(text);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    if (valid(y, mo, d)) return _DateHit(DateTime(y, mo, d), m.group(0)!);
  }
  // 20261225
  m = RegExp(r'(?<!\d)(\d{4})(\d{2})(\d{2})(?!\d)').firstMatch(text);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    if (valid(y, mo, d)) return _DateHit(DateTime(y, mo, d), m.group(0)!);
  }
  // 12月25日 / 12月25号（当年）
  m = RegExp(r'(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]').firstMatch(text);
  if (m != null) {
    final mo = int.parse(m.group(1)!);
    final d = int.parse(m.group(2)!);
    final y = now.year;
    if (valid(y, mo, d)) return _DateHit(DateTime(y, mo, d), m.group(0)!);
  }
  return null;
}

/// 把任意中文串解析成内置城市（尝试去首尾多余字，如「从北京」「上海虹桥」「北京南」）。
LocatedCity? _resolveCity(String raw) {
  var s = raw.trim().replaceAll(RegExp(r'\s+'), '');
  if (s.isEmpty) return null;
  s = s.replaceFirst(RegExp(r'站$'), '');
  if (s.isEmpty) return null;
  final direct = findChinaCity(s);
  if (direct != null) return direct;
  // 去前缀：从北京 / 到上海 / 抵达杭州 …
  for (var start = 1; start <= s.length - 2; start++) {
    final hit = findChinaCity(s.substring(start));
    if (hit != null) return hit;
  }
  // 去后缀：上海的航班 / 北京南 …
  for (var end = s.length - 1; end >= 2; end--) {
    final hit = findChinaCity(s.substring(0, end));
    if (hit != null) return hit;
  }
  return null;
}

class _StationPair {
  const _StationPair(this.from, this.to, this.fromLabel, this.toLabel);
  final LocatedCity from;
  final LocatedCity to;
  final String fromLabel;
  final String toLabel;
}

_StationPair? _findStationPair(String text) {
  // 1) 「北京南站 ... 上海虹桥站」：文本中显式带「站」的地名，取前两个可解析的。
  final stationTokens = RegExp(r'([\u4e00-\u9fa5]{2,8})站').allMatches(text).toList();
  final resolvedStations = <({String label, LocatedCity city})>[];
  for (final m in stationTokens) {
    final label = m.group(1)!;
    final hit = _resolveCity(label);
    if (hit != null) {
      resolvedStations.add((label: label, city: hit));
      if (resolvedStations.length >= 2) break;
    }
  }
  if (resolvedStations.length >= 2) {
    return _StationPair(
      resolvedStations[0].city,
      resolvedStations[1].city,
      resolvedStations[0].label,
      resolvedStations[1].label,
    );
  }

  // 2) 「北京 → 上海」「从北京到上海」「北京飞往上海」「北京-上海」
  final pairPatterns = <RegExp>[
    RegExp(
      r'([\u4e00-\u9fa5]{2,10})\s*(?:→|->|—|－|至|到|发往|飞往|开往)\s*([\u4e00-\u9fa5]{2,10})',
    ),
    RegExp(r'([\u4e00-\u9fa5]{2,10})\s*[-–]\s*([\u4e00-\u9fa5]{2,10})'),
    RegExp(r'([\u4e00-\u9fa5]{2,10})飞([\u4e00-\u9fa5]{2,10})'),
  ];
  for (final re in pairPatterns) {
    for (final m in re.allMatches(text)) {
      final fromRaw = m.group(1)!;
      final toRaw = m.group(2)!;
      final from = _resolveCity(fromRaw);
      final to = _resolveCity(toRaw);
      if (from != null && to != null) {
        return _StationPair(from, to, fromRaw, toRaw);
      }
    }
  }

  // 3) 只有一个带「站」的地名：至少给出城市。
  if (resolvedStations.isNotEmpty) {
    final only = resolvedStations.first;
    return _StationPair(only.city, only.city, only.label, only.label);
  }
  return null;
}

const List<String> _trainPrefixes = <String>['G', 'D', 'C', 'Z', 'T', 'K', 'Y', 'L'];

List<String> _findTrainNumbers(String text) {
  final out = <String>[];
  final re = RegExp(r'(?<![A-Za-z0-9])([GDCZTKYL]\d{1,4})(?![A-Za-z0-9])');
  for (final m in re.allMatches(text)) {
    final token = m.group(1)!;
    if (_trainPrefixes.contains(token[0]) && !out.contains(token)) {
      out.add(token);
    }
  }
  return out;
}

List<String> _findFlightNumbers(String text) {
  final out = <String>[];
  final re = RegExp(
    r'(?<![A-Za-z0-9])((?:[A-Z]{2}|3U|9C|G5)\d{3,4})(?![A-Za-z0-9])',
  );
  for (final m in re.allMatches(text)) {
    final token = m.group(1)!;
    if (!out.contains(token)) out.add(token);
  }
  return out;
}

/// 解析粘贴的 12306 / 航班文本，返回候选行程（含无法识别字段的 warnings）。
TripTextParseResult parseTripText(String text, {DateTime? now}) {
  final ref = now ?? DateTime.now();
  final raw = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
  if (raw.isEmpty) {
    return const TripTextParseResult(
      candidates: <TripTextCandidate>[],
      warnings: <String>['请先粘贴 12306 订单短信/邮件或航班文本'],
    );
  }
  // 以空行分块，每块至少产出一个候选（无空行时整段视为一块）。
  final blocks = raw
      .split(RegExp(r'\n\s*\n'))
      .map((b) => b.trim())
      .where((b) => b.isNotEmpty)
      .toList();
  final candidates = <TripTextCandidate>[];
  final topWarnings = <String>[];

  for (final block in blocks) {
    final flat = block.replaceAll(RegExp(r'[ \t]*\n[ \t]*'), ' ').trim();
    final dateHit = _extractDate(flat, ref);
    final pair = _findStationPair(flat);
    final trains = _findTrainNumbers(flat);
    final flights = trains.isEmpty ? _findFlightNumbers(flat) : <String>[];
    final isBusiness = flat.contains('出差');
    final visitType = isBusiness ? 'business' : 'travel';

    final warnings = <String>[];
    String startDate;
    if (dateHit != null) {
      startDate = _ymd(dateHit.date);
    } else {
      startDate = _ymd(ref);
      warnings.add('未识别到日期，默认使用今天（$startDate）');
    }
    if (pair == null) {
      warnings.add('未识别到出发/到达城市，请手动补充');
    }
    final cityName = pair?.to.city.name ?? '未知城市';
    final province = pair?.to.province;
    final fromCity = pair?.from.city.name;
    final toCity = pair?.to.city.name;
    final cityPart = pair == null
        ? ''
        : (pair.from.city.name == pair.to.city.name
            ? pair.to.city.name
            : '${pair.from.city.name} → ${pair.to.city.name}');
    final stationPart = pair == null
        ? ''
        : (pair.fromLabel == pair.toLabel
            ? '${pair.toLabel}站'
            : '${pair.fromLabel}站 → ${pair.toLabel}站');

    String makeTitle(String fallback) =>
        cityPart.isEmpty ? fallback : '$cityPart · $fallback';

    if (trains.isNotEmpty) {
      for (final no in trains.take(5)) {
        final w = <String>[...warnings];
        final noteParts = <String>[
          '车次 $no',
          if (stationPart.isNotEmpty) stationPart,
          if (dateHit != null) '乘车日期 ${_ymd(dateHit.date)}',
        ];
        candidates.add(
          TripTextCandidate(
            title: makeTitle('车次 $no'),
            cityName: cityName,
            province: province,
            startDate: startDate,
            endDate: null,
            transportMode: 'train',
            visitType: visitType,
            notes: noteParts.join(' · '),
            warnings: w,
            fromCity: fromCity,
            toCity: toCity,
          ),
        );
      }
      continue;
    }
    if (flights.isNotEmpty) {
      for (final no in flights.take(5)) {
        final w = <String>[...warnings];
        final noteParts = <String>[
          '航班 $no',
          if (stationPart.isNotEmpty) stationPart,
          if (dateHit != null) '航班日期 ${_ymd(dateHit.date)}',
        ];
        candidates.add(
          TripTextCandidate(
            title: makeTitle('航班 $no'),
            cityName: cityName,
            province: province,
            startDate: startDate,
            endDate: null,
            transportMode: 'plane',
            visitType: visitType,
            notes: noteParts.join(' · '),
            warnings: w,
            fromCity: fromCity,
            toCity: toCity,
          ),
        );
      }
      continue;
    }
    // 没有车次/航班号：只要有城市或日期，仍给出「其他交通」候选。
    if (pair != null || dateHit != null) {
      final w = <String>[...warnings];
      final noteParts = <String>[
        if (stationPart.isNotEmpty) stationPart,
        if (dateHit != null) '日期 ${_ymd(dateHit.date)}',
        '文本导入',
      ];
      candidates.add(
        TripTextCandidate(
          title: cityPart.isEmpty ? '行程导入' : cityPart,
          cityName: cityName,
          province: province,
          startDate: startDate,
          endDate: null,
          transportMode: 'other',
          visitType: visitType,
          notes: noteParts.join(' · '),
          warnings: w,
          fromCity: fromCity,
          toCity: toCity,
        ),
      );
    } else {
      topWarnings.add('未能从文本中识别出车次/航班/城市：${flat.length > 30 ? '${flat.substring(0, 30)}…' : flat}');
    }
  }

  if (candidates.isEmpty && topWarnings.isEmpty) {
    topWarnings.add('未识别到行程，请检查文本内容');
  }
  return TripTextParseResult(candidates: candidates, warnings: topWarnings);
}
