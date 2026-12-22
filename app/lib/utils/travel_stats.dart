// 足迹 v2.0 纯函数（方案 §3.5 F1–F3）：出行类型 / 交通方式 / 停留天数 /
// 统计升级 / 年度回顾与「去年今天」/ 城记与时间轴数据派生。
//
// 不依赖 Flutter Widget，便于单元测试；所有新字段对旧数据缺省容错：
// - 缺 visit_type → travel（游玩）；
// - 缺 transport_mode → other（其他）。
// 坐标口径与 travel_city_marks 一致（内置城市表为 WGS-84，行程自带 GPS 亦为 WGS-84）。

import 'footprint.dart';
import 'china_cities.dart';

// ---------------------------------------------------------------------------
// 枚举：出行类型（六态）与交通方式（四态）
// ---------------------------------------------------------------------------

/// 足迹六态：居住 / 工作 / 游玩 / 出差 / 换乘 / 路过（与服务端枚举一致）。
const List<String> kTripVisitTypes = <String>[
  'residence',
  'work',
  'travel',
  'business',
  'transit',
  'pass',
];

/// 交通方式：飞机 / 火车（高铁）/ 自驾 / 其他（与服务端枚举一致）。
const List<String> kTripTransportModes = <String>['plane', 'train', 'car', 'other'];

const String kTripVisitTypeDefault = 'travel';
const String kTripTransportModeDefault = 'other';

String normalizeTripVisitType(dynamic raw) {
  final s = (raw ?? '').toString().trim().toLowerCase();
  return kTripVisitTypes.contains(s) ? s : kTripVisitTypeDefault;
}

String tripVisitTypeOf(Map<String, dynamic> trip) => normalizeTripVisitType(trip['visit_type']);

String visitTypeLabel(String type) => switch (normalizeTripVisitType(type)) {
      'residence' => '居住',
      'work' => '工作',
      'business' => '出差',
      'transit' => '换乘',
      'pass' => '路过',
      _ => '游玩',
    };

String normalizeTripTransportMode(dynamic raw) {
  final s = (raw ?? '').toString().trim().toLowerCase();
  return kTripTransportModes.contains(s) ? s : kTripTransportModeDefault;
}

String tripTransportModeOf(Map<String, dynamic> trip) =>
    normalizeTripTransportMode(trip['transport_mode']);

String transportModeLabel(String mode) => switch (normalizeTripTransportMode(mode)) {
      'plane' => '飞机',
      'train' => '火车',
      'car' => '自驾',
      _ => '其他',
    };

// ---------------------------------------------------------------------------
// 停留天数 / 国家
// ---------------------------------------------------------------------------

/// 单条行程的停留天数：`start_date..end_date` 含首尾；缺 `end_date` 按 1 天；
/// `end_date` 早于 `start_date` 也按 1 天；没有合法开始日期返回 0（不参与停留统计）。
int tripStayDays(Map<String, dynamic> trip) {
  final start = parseIsoDate((trip['start_date'] ?? '').toString());
  if (start == null) return 0;
  final end = parseIsoDate((trip['end_date'] ?? '').toString());
  if (end == null) return 1;
  final a = DateTime.utc(start.year, start.month, start.day);
  final b = DateTime.utc(end.year, end.month, end.day);
  final diff = b.difference(a).inDays;
  return diff < 0 ? 1 : diff + 1;
}

String tripCountryOf(Map<String, dynamic> trip) => (trip['country'] ?? '').toString().trim();

/// 是否外国（country 非空且不是中国 / China / CN）。
bool isForeignCountry(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return false;
  final lower = s.toLowerCase();
  return lower != '中国' &&
      lower != 'china' &&
      lower != 'cn' &&
      lower != '中华人民共和国' &&
      lower != "people's republic of china";
}

// ---------------------------------------------------------------------------
// 行程标题（与 trip_editor_sheet.decodeTripNotes 同一编码，避免纯函数依赖 Flutter）
// ---------------------------------------------------------------------------

const String _kNotesMetaPrefix = '〔LifeOS足迹〕';

String travelTripDisplayTitle(Map<String, dynamic> trip) {
  final raw = (trip['notes'] ?? '').toString().trim();
  if (raw.startsWith(_kNotesMetaPrefix)) {
    final nl = raw.indexOf('\n');
    final jsonPart = nl < 0 ? raw.substring(_kNotesMetaPrefix.length) : raw.substring(_kNotesMetaPrefix.length, nl);
    final m = RegExp(r'"title"\s*:\s*"([^"]*)"').firstMatch(jsonPart);
    if (m != null) {
      final t = m.group(1)!.trim();
      if (t.isNotEmpty) return t;
    }
  }
  final city = tripCityName(trip);
  return city.isEmpty ? '未命名行程' : city;
}

// ---------------------------------------------------------------------------
// 统计（F3）
// ---------------------------------------------------------------------------

class FarthestLeg {
  const FarthestLeg({
    required this.km,
    required this.fromCity,
    required this.toCity,
    required this.year,
  });

  final double km;
  final String fromCity;
  final String toCity;
  final int year;

  bool get hasValue => km > 0;
}

class _LocatedStop {
  _LocatedStop({
    required this.date,
    required this.year,
    required this.city,
    required this.province,
    required this.lat,
    required this.lng,
    required this.order,
  });

  final DateTime? date;
  final int year;
  final String city;
  final String province;
  final double lat;
  final double lng;
  final int order;
}

double? _asDouble(Object? v) {
  if (v == null) return null;
  if (v is num) return v.isFinite ? v.toDouble() : null;
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  final d = double.tryParse(s);
  return (d != null && d.isFinite) ? d : null;
}

bool _validLatLng(double lat, double lng) =>
    lat.isFinite && lng.isFinite && lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180;

double? _tripLat(Map<String, dynamic> trip, String city, String province) {
  final la = _asDouble(trip['lat']);
  final ln = _asDouble(trip['lng']);
  if (la != null && ln != null && _validLatLng(la, ln)) return la;
  final found = findChinaCity(city, preferProvince: province.isEmpty ? null : province);
  if (found != null) return found.city.lat;
  return null;
}

double? _tripLng(Map<String, dynamic> trip, String city, String province) {
  final la = _asDouble(trip['lat']);
  final ln = _asDouble(trip['lng']);
  if (la != null && ln != null && _validLatLng(la, ln)) return ln;
  final found = findChinaCity(city, preferProvince: province.isEmpty ? null : province);
  if (found != null) return found.city.lng;
  return null;
}

String _cityDisplay(Map<String, dynamic> trip) {
  final c = tripCityName(trip).trim();
  return c;
}

/// 把行程里有可靠坐标的节点按年份 + 出发日期排序成连续航线（含行程自带 GPS / 内置城市表）。
List<_LocatedStop> _locatedStops(List<Map<String, dynamic>> trips, List<String> known) {
  final out = <_LocatedStop>[];
  for (var i = 0; i < trips.length; i++) {
    final t = trips[i];
    final prov = tripProvinceShort(t, knownShortNames: known);
    final city = _cityDisplay(t);
    final lat = _tripLat(t, city, prov);
    final lng = _tripLng(t, city, prov);
    if (lat == null || lng == null) continue;
    final date = parseIsoDate((t['start_date'] ?? '').toString());
    out.add(_LocatedStop(
      date: date,
      year: date?.year ?? 0,
      city: city.isEmpty ? prov : city,
      province: prov,
      lat: lat,
      lng: lng,
      order: i,
    ));
  }
  return out;
}

class TravelStats {
  const TravelStats({
    required this.tripCount,
    required this.provinceCount,
    required this.cityCount,
    required this.countryCount,
    required this.totalMileageKm,
    required this.totalStayDays,
    required this.transportModeCounts,
    required this.visitTypeCounts,
    required this.farthestLeg,
    required this.longestStayCity,
    required this.longestStayDays,
    required this.longestStreakDays,
    required this.years,
  });

  static const TravelStats empty = TravelStats(
    tripCount: 0,
    provinceCount: 0,
    cityCount: 0,
    countryCount: 0,
    totalMileageKm: 0,
    totalStayDays: 0,
    transportModeCounts: <String, int>{},
    visitTypeCounts: <String, int>{},
    farthestLeg: FarthestLeg(km: 0, fromCity: '', toCity: '', year: 0),
    longestStayCity: '',
    longestStayDays: 0,
    longestStreakDays: 0,
    years: <int>[],
  );

  final int tripCount;
  final int provinceCount;
  final int cityCount;

  /// 国家数：country 非空且非中国。
  final int countryCount;
  final double totalMileageKm;
  final int totalStayDays;

  /// 交通方式 → 次数（plane/train/car/other）。
  final Map<String, int> transportModeCounts;

  /// 出行类型 → 次数（residence/work/travel/business/transit/pass）。
  final Map<String, int> visitTypeCounts;
  final FarthestLeg farthestLeg;
  final String longestStayCity;
  final int longestStayDays;

  /// 最长连续出行天数（行程日期区间并集的最大连续覆盖天数）。
  final int longestStreakDays;
  final List<int> years;

  int transportCount(String mode) => transportModeCounts[normalizeTripTransportMode(mode)] ?? 0;

  double transportPercent(String mode) {
    if (tripCount <= 0) return 0;
    return transportCount(mode) / tripCount * 100.0;
  }

  int visitTypeCount(String type) => visitTypeCounts[normalizeTripVisitType(type)] ?? 0;
}

/// 计算总里程与最远一段：按年份把有坐标的行程按出发日期升序串起来，
/// 相邻节点 haversine 累加（与地图年度航线一致）。
({double totalKm, FarthestLeg farthest}) computeMileageAndFarthest(
  List<Map<String, dynamic>> trips,
  List<String> knownShortNames,
) {
  final stops = _locatedStops(trips, knownShortNames);
  final byYear = <int, List<_LocatedStop>>{};
  for (final s in stops) {
    (byYear[s.year] ??= <_LocatedStop>[]).add(s);
  }
  var total = 0.0;
  var farthest = const FarthestLeg(km: 0, fromCity: '', toCity: '', year: 0);
  for (final year in byYear.keys) {
    final list = byYear[year]!..sort((a, b) {
      final da = a.date, db = b.date;
      if (da != null && db != null) {
        final c = da.compareTo(db);
        if (c != 0) return c;
      } else if (da == null && db != null) {
        return 1;
      } else if (da != null && db == null) {
        return -1;
      }
      return a.order.compareTo(b.order);
    });
    for (var i = 1; i < list.length; i++) {
      final a = list[i - 1];
      final b = list[i];
      if (a.lat == b.lat && a.lng == b.lng) continue;
      final km = haversineKm(a.lat, a.lng, b.lat, b.lng);
      total += km;
      if (km > farthest.km) {
        farthest = FarthestLeg(km: km, fromCity: a.city, toCity: b.city, year: year);
      }
    }
  }
  return (totalKm: total, farthest: farthest);
}

/// 最长连续出行天数：把每条行程的 [start, end] 区间合并后取最长连续覆盖。
int computeLongestTripStreakDays(List<Map<String, dynamic>> trips) {
  final intervals = <({int start, int end})>[];
  for (final t in trips) {
    final s = parseIsoDate((t['start_date'] ?? '').toString());
    if (s == null) continue;
    final e = parseIsoDate((t['end_date'] ?? '').toString());
    final startDay = DateTime.utc(s.year, s.month, s.day).millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
    var endDay = startDay;
    if (e != null) {
      final b = DateTime.utc(e.year, e.month, e.day).millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
      if (b >= startDay) endDay = b;
    }
    intervals.add((start: startDay, end: endDay));
  }
  if (intervals.isEmpty) return 0;
  intervals.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : a.end.compareTo(b.end));
  var best = 0;
  var curStart = intervals.first.start;
  var curEnd = intervals.first.end;
  void flush() {
    final len = curEnd - curStart + 1;
    if (len > best) best = len;
  }

  for (var i = 1; i < intervals.length; i++) {
    final it = intervals[i];
    if (it.start <= curEnd + 1) {
      if (it.end > curEnd) curEnd = it.end;
    } else {
      flush();
      curStart = it.start;
      curEnd = it.end;
    }
  }
  flush();
  return best;
}

/// 纯函数：统计升级（省/城/国家、里程、停留天数、交通方式分布、最远距离、
/// 最长停留城市、连续出行天数）。
TravelStats computeTravelStats(
  List<Map<String, dynamic>> trips, {
  List<String> knownProvinceShortNames = const <String>[],
}) {
  if (trips.isEmpty) return TravelStats.empty;
  final known = knownProvinceShortNames;
  final provinces = <String>{};
  final cities = <String>{};
  final countries = <String>{};
  final transportCounts = <String, int>{for (final m in kTripTransportModes) m: 0};
  final visitCounts = <String, int>{for (final t in kTripVisitTypes) t: 0};
  final stayByCity = <String, ({String city, int days})>{};
  final years = <int>{};
  var totalStay = 0;

  for (final trip in trips) {
    final prov = tripProvinceShort(trip, knownShortNames: known);
    final city = _cityDisplay(trip);
    final provOk = prov.isNotEmpty && (known.isEmpty || known.contains(prov));
    if (provOk) provinces.add(prov);
    if (provOk && city.isNotEmpty) {
      cities.add('$prov|$city');
      final days = tripStayDays(trip);
      final key = '$prov|$city';
      final prev = stayByCity[key];
      stayByCity[key] = (city: city, days: (prev?.days ?? 0) + days);
    }
    final stay = tripStayDays(trip);
    totalStay += stay;
    final country = tripCountryOf(trip);
    if (isForeignCountry(country)) countries.add(country);
    final tm = tripTransportModeOf(trip);
    transportCounts[tm] = (transportCounts[tm] ?? 0) + 1;
    final vt = tripVisitTypeOf(trip);
    visitCounts[vt] = (visitCounts[vt] ?? 0) + 1;
    final y = parseIsoDate((trip['start_date'] ?? '').toString())?.year;
    if (y != null) years.add(y);
  }

  String longestCity = '';
  var longestDays = 0;
  for (final entry in stayByCity.values) {
    if (entry.days > longestDays) {
      longestDays = entry.days;
      longestCity = entry.city;
    }
  }

  final mileage = computeMileageAndFarthest(trips, known);
  final sortedYears = years.toList()..sort((a, b) => b.compareTo(a));

  return TravelStats(
    tripCount: trips.length,
    provinceCount: provinces.length,
    cityCount: cities.length,
    countryCount: countries.length,
    totalMileageKm: mileage.totalKm,
    totalStayDays: totalStay,
    transportModeCounts: Map<String, int>.unmodifiable(transportCounts),
    visitTypeCounts: Map<String, int>.unmodifiable(visitCounts),
    farthestLeg: mileage.farthest,
    longestStayCity: longestCity,
    longestStayDays: longestDays,
    longestStreakDays: computeLongestTripStreakDays(trips),
    years: List<int>.unmodifiable(sortedYears),
  );
}

// ---------------------------------------------------------------------------
// 年度回顾 + 去年今天（F2.2）
// ---------------------------------------------------------------------------

class OnThisDayItem {
  const OnThisDayItem({
    required this.kind,
    required this.title,
    required this.city,
    required this.yearsAgo,
    required this.dateText,
  });

  /// 'trip' 或 'memory'。
  final String kind;
  final String title;
  final String city;
  final int yearsAgo;
  final String dateText;

  String get summary {
    if (kind == 'memory') {
      final t = title.trim();
      return t.isEmpty ? '$yearsAgo 年前的今天记下了一段旅行回忆' : '$yearsAgo 年前的今天：$t';
    }
    final c = city.trim();
    return c.isEmpty ? '$yearsAgo 年前的今天去过「$title」' : '$yearsAgo 年前的今天在$c（$title）';
  }
}

class TravelInsights {
  const TravelInsights({
    required this.year,
    required this.yearTripCount,
    required this.yearProvinceCount,
    required this.yearCityCount,
    required this.yearStayDays,
    required this.yearMileageKm,
    required this.yearFarthest,
    required this.yearLongestStayCity,
    required this.yearLongestStayDays,
    required this.onThisDay,
    required this.overall,
  });

  /// 年度回顾所在年份（now.year）。
  final int year;
  final int yearTripCount;
  final int yearProvinceCount;
  final int yearCityCount;
  final int yearStayDays;
  final double yearMileageKm;
  final FarthestLeg yearFarthest;
  final String yearLongestStayCity;
  final int yearLongestStayDays;

  /// 「去年今天」命中（往年的同日行程 / 回忆），最近的年份在前。
  final List<OnThisDayItem> onThisDay;

  /// 全部（当前筛选）足迹的整体统计。
  final TravelStats overall;

  bool get hasYearTrips => yearTripCount > 0;
}

bool _rangeCoversMonthDay(Map<String, dynamic> trip, int month, int day) {
  final start = parseIsoDate((trip['start_date'] ?? '').toString());
  if (start == null) return false;
  final rawEnd = parseIsoDate((trip['end_date'] ?? '').toString());
  var end = rawEnd ?? start;
  if (end.isBefore(start)) end = start;
  // 防止脏数据超长区间：最多检查 400 天。
  var cur = DateTime.utc(start.year, start.month, start.day);
  final last = DateTime.utc(end.year, end.month, end.day);
  var guard = 0;
  while (!cur.isAfter(last) && guard < 400) {
    if (cur.month == month && cur.day == day) return true;
    cur = cur.add(const Duration(days: 1));
    guard++;
  }
  return false;
}

String _memoryContent(Map<String, dynamic> m) => (m['content'] ?? '').toString().trim();

bool _isDeletedMemory(Map<String, dynamic> m) {
  final d = m['deleted_at'];
  if (d == null) return false;
  final s = d.toString().trim();
  return s.isNotEmpty && s != '0' && s != 'null';
}

DateTime? _parseDateTime(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  return DateTime.tryParse(s);
}

/// 纯函数：年度回顾（[now] 所在年份去了几省几城、最远一次、停留最久城市）+
/// 「去年今天」（往年同月同日的行程或旅行回忆）。
TravelInsights buildTravelInsights(
  List<Map<String, dynamic>> trips,
  DateTime now, {
  List<String> knownProvinceShortNames = const <String>[],
  List<Map<String, dynamic>> memories = const <Map<String, dynamic>>[],
}) {
  final today = DateTime(now.year, now.month, now.day);
  final yearTrips = <Map<String, dynamic>>[];
  for (final t in trips) {
    final d = parseIsoDate((t['start_date'] ?? '').toString());
    if (d != null && d.year == today.year) yearTrips.add(t);
  }
  final yearStats = computeTravelStats(yearTrips, knownProvinceShortNames: knownProvinceShortNames);
  final overall = computeTravelStats(trips, knownProvinceShortNames: knownProvinceShortNames);

  final onThisDay = <OnThisDayItem>[];
  for (final t in trips) {
    final start = parseIsoDate((t['start_date'] ?? '').toString());
    if (start == null || start.year >= today.year) continue;
    if (!_rangeCoversMonthDay(t, today.month, today.day)) continue;
    final date = '${start.year.toString().padLeft(4, '0')}-${start.month.toString().padLeft(2, '0')}-${start.day.toString().padLeft(2, '0')}';
    onThisDay.add(OnThisDayItem(
      kind: 'trip',
      title: travelTripDisplayTitle(t),
      city: tripCityName(t),
      yearsAgo: today.year - start.year,
      dateText: date,
    ));
  }
  for (final m in memories) {
    if (_isDeletedMemory(m)) continue;
    final created = _parseDateTime((m['created_at'] ?? '').toString());
    if (created == null || created.year >= today.year) continue;
    if (created.month != today.month || created.day != today.day) continue;
    final content = _memoryContent(m);
    if (content.isEmpty) continue;
    onThisDay.add(OnThisDayItem(
      kind: 'memory',
      title: content,
      city: '',
      yearsAgo: today.year - created.year,
      dateText: '${created.year.toString().padLeft(4, '0')}-${created.month.toString().padLeft(2, '0')}-${created.day.toString().padLeft(2, '0')}',
    ));
  }
  onThisDay.sort((a, b) {
    final byYears = a.yearsAgo.compareTo(b.yearsAgo);
    if (byYears != 0) return byYears;
    if (a.kind != b.kind) return a.kind == 'trip' ? -1 : 1;
    return b.dateText.compareTo(a.dateText);
  });

  return TravelInsights(
    year: today.year,
    yearTripCount: yearTrips.length,
    yearProvinceCount: yearStats.provinceCount,
    yearCityCount: yearStats.cityCount,
    yearStayDays: yearStats.totalStayDays,
    yearMileageKm: yearStats.totalMileageKm,
    yearFarthest: yearStats.farthestLeg,
    yearLongestStayCity: yearStats.longestStayCity,
    yearLongestStayDays: yearStats.longestStayDays,
    onThisDay: List<OnThisDayItem>.unmodifiable(onThisDay),
    overall: overall,
  );
}

// ---------------------------------------------------------------------------
// 时间轴（F2.3）：按日期倒序的行程 + 旅行回忆
// ---------------------------------------------------------------------------

class TravelTimelineItem {
  const TravelTimelineItem({
    required this.id,
    required this.kind,
    required this.date,
    this.trip,
    this.memory,
  });

  final String id;

  /// 'trip' 或 'memory'。
  final String kind;
  final DateTime? date;
  final Map<String, dynamic>? trip;
  final Map<String, dynamic>? memory;
}

/// 纯函数：把行程与回忆合成按日期倒序的时间轴（无日期的旧记录排最后）。
List<TravelTimelineItem> buildTravelTimeline(
  List<Map<String, dynamic>> trips,
  List<Map<String, dynamic>> memories,
) {
  final items = <TravelTimelineItem>[];
  for (final t in trips) {
    final id = (t['id'] ?? '').toString();
    final date = parseIsoDate((t['start_date'] ?? '').toString());
    items.add(TravelTimelineItem(
      id: 'trip:$id',
      kind: 'trip',
      date: date,
      trip: t,
    ));
  }
  for (final m in memories) {
    if (_isDeletedMemory(m)) continue;
    final content = _memoryContent(m);
    if (content.isEmpty) continue;
    final created = _parseDateTime((m['created_at'] ?? '').toString());
    final date = created == null ? null : DateTime(created.year, created.month, created.day);
    items.add(TravelTimelineItem(
      id: 'memory:${(m['id'] ?? '').toString()}',
      kind: 'memory',
      date: date,
      memory: m,
    ));
  }
  items.sort((a, b) {
    final da = a.date, db = b.date;
    if (da != null && db != null) {
      final c = db.compareTo(da);
      if (c != 0) return c;
    } else if (da == null && db != null) {
      return 1;
    } else if (da != null && db == null) {
      return -1;
    }
    // 同一天：行程在前，回忆在后；再按 id 稳定排序。
    if (a.kind != b.kind) return a.kind == 'trip' ? -1 : 1;
    return a.id.compareTo(b.id);
  });
  return List<TravelTimelineItem>.unmodifiable(items);
}

// ---------------------------------------------------------------------------
// 省级到访摘要（自绘地图省份填色深浅 / 状态用）
// ---------------------------------------------------------------------------

class ProvinceVisitSummary {
  const ProvinceVisitSummary({
    required this.visitCount,
    required this.stayDays,
    required this.typeCounts,
    required this.dominantType,
  });

  final int visitCount;
  final int stayDays;
  final Map<String, int> typeCounts;

  /// 出现次数最多的出行类型（并列时按 kTripVisitTypes 顺序稳定取先者）。
  final String dominantType;
}

/// 纯函数：按省份统计到访次数 / 累计停留 / 各出行类型次数。
Map<String, ProvinceVisitSummary> buildProvinceVisitSummaries(
  List<Map<String, dynamic>> trips, {
  List<String> knownProvinceShortNames = const <String>[],
}) {
  final counts = <String, int>{};
  final stay = <String, int>{};
  final types = <String, Map<String, int>>{};
  for (final trip in trips) {
    final prov = tripProvinceShort(trip, knownShortNames: knownProvinceShortNames);
    if (prov.isEmpty) continue;
    counts[prov] = (counts[prov] ?? 0) + 1;
    stay[prov] = (stay[prov] ?? 0) + tripStayDays(trip);
    final vt = tripVisitTypeOf(trip);
    final map = types[prov] ??= <String, int>{};
    map[vt] = (map[vt] ?? 0) + 1;
  }
  final out = <String, ProvinceVisitSummary>{};
  for (final prov in counts.keys) {
    final typeCounts = types[prov] ?? const <String, int>{};
    String dominant = kTripVisitTypeDefault;
    var best = -1;
    for (final type in kTripVisitTypes) {
      final c = typeCounts[type] ?? 0;
      if (c > best) {
        best = c;
        dominant = type;
      }
    }
    out[prov] = ProvinceVisitSummary(
      visitCount: counts[prov] ?? 0,
      stayDays: stay[prov] ?? 0,
      typeCounts: Map<String, int>.unmodifiable(typeCounts),
      dominantType: dominant,
    );
  }
  return Map<String, ProvinceVisitSummary>.unmodifiable(out);
}
