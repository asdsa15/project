// 足迹（trips）相关的纯函数：省份名称归一、点亮统计、日期区间展示。
// 不依赖 Flutter，方便单元测试；地图与新增/编辑表单共用同一套口径。

import 'dart:math' as math;

import '../data/china_region_tree.dart';

// 把省份全称/简称归一为地图与行政区划树使用的简称：
// 如「四川省」→「四川」、「内蒙古自治区」→「内蒙古」、「北京市」→「北京」。
String normalizeProvinceName(String raw) {
  return raw
      .trim()
      .replaceAll('维吾尔自治区', '')
      .replaceAll('壮族自治区', '')
      .replaceAll('回族自治区', '')
      .replaceAll('特别行政区', '')
      .replaceAll('自治区', '')
      .replaceAll('省', '')
      .replaceAll('市', '')
      .trim();
}

final Map<String, String?> _cityProvinceCache = {};

String _cityStem(String raw) {
  final name = raw.trim();
  if (name.isEmpty) return name;
  final override = kCityShortNameOverrides[name];
  if (override != null) return override;
  return name.replaceAll(RegExp(r'(特别行政区|自治州|自治县|地区|林区|市|盟|区|县)$'), '');
}

/// 用行政区划树把城市名（全称或常用简称）反查到所属省份简称；查不到返回 null。
String? _inferProvinceFromCity(String cityRaw) {
  final city = cityRaw.trim();
  if (city.length < 2) return null;
  if (_cityProvinceCache.containsKey(city)) return _cityProvinceCache[city];
  final stem = _cityStem(city);
  final provinces = ChinaRegionTree.instance.provinces;
  String? result;
  // 1) 直辖市 / 港澳台：省级本身即城市。只比全名或简称本身，不比去掉后缀的词干——
  //    「海南藏族自治州」的短名也是「海南」，但它是青海的地级州。
  for (final p in provinces) {
    final ps = normalizeProvinceName(p.name);
    if (city == p.name || city == ps) {
      result = ps;
      break;
    }
  }
  // 2) 真正的地级节点（市/州/地区/盟）全称或短名匹配；排除「市辖区」「省直辖县级行政区划」等占位节点，
  //    避免把外省的区名（如内蒙古乌海市的海南区）误当成城市。
  if (result == null) {
    outer:
    for (final p in provinces) {
      final ps = normalizeProvinceName(p.name);
      for (final c in p.children) {
        if (ChinaRegionTree.isPseudoCity(c)) continue;
        if (c.name == city || _cityStem(c.name) == stem) {
          result = ps;
          break outer;
        }
      }
    }
  }
  // 3) 省直辖县级市（仙桃、儋州等挂在占位节点下的真实城市）
  if (result == null) {
    outer:
    for (final p in provinces) {
      final ps = normalizeProvinceName(p.name);
      for (final c in p.children) {
        if (!ChinaRegionTree.isPseudoCity(c)) continue;
        for (final n in c.children) {
          if (n.name == city || _cityStem(n.name) == stem) {
            result = ps;
            break outer;
          }
        }
      }
    }
  }
  // 4) 区县：先全称精确匹配，再短名匹配（短名容易重名，放在城市级之后）
  if (result == null) {
    outer:
    for (final p in provinces) {
      for (final c in p.children) {
        for (final n in c.children) {
          if (n.name == city) {
            result = normalizeProvinceName(p.name);
            break outer;
          }
        }
      }
    }
  }
  if (result == null) {
    outer:
    for (final p in provinces) {
      for (final c in p.children) {
        for (final n in c.children) {
          if (n.name.length >= 3 && _cityStem(n.name) == stem) {
            result = normalizeProvinceName(p.name);
            break outer;
          }
        }
      }
    }
  }
  // 5) 以某个城市/区县全称开头（如「成都市锦江区」）
  if (result == null) {
    outer:
    for (final p in provinces) {
      final ps = normalizeProvinceName(p.name);
      for (final child in p.children) {
        for (final n in <RegionNode>[child, ...child.children]) {
          if (n.name.length >= 2 && city.startsWith(n.name)) {
            result = ps;
            break outer;
          }
        }
      }
    }
  }
  _cityProvinceCache[city] = result;
  return result;
}

/// 推断一条足迹所属的省份简称。
///
/// 优先用 `province` 字段；为空时（旧版页面只填了城市名的历史数据）先用行政区划树
/// 把城市名反查到省份，再退回「名称里包含省简称」的匹配。
/// [knownShortNames] 是 34 个省级单位的简称；给出时会把结果对齐到其中最匹配的一个
/// （例如「四川成都」→「四川」）。匹配不到时返回归一后的原文。
String tripProvinceShort(
  Map<String, dynamic> trip, {
  Iterable<String> knownShortNames = const [],
}) {
  final candidates = <String>[
    normalizeProvinceName((trip['province'] ?? '').toString()),
    normalizeProvinceName((trip['city_name'] ?? '').toString()),
  ];
  final known = knownShortNames.where((e) => e.isNotEmpty).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (int i = 0; i < candidates.length; i++) {
    final raw = candidates[i];
    if (raw.isEmpty) continue;
    if (i == 1) {
      // 只有城市名的历史记录：先查行政区划树，避免「海南藏族自治州」被误判成海南省。
      final inferred = _inferProvinceFromCity((trip['city_name'] ?? '').toString());
      if (inferred != null && (known.isEmpty || known.contains(inferred))) return inferred;
    }
    for (final k in known) {
      if (raw == k || raw.contains(k)) return k;
    }
    // 反过来：记录里只写了简称的一部分（如「内蒙」）时也尽量归到标准简称。
    for (final k in known) {
      if (k.contains(raw) && raw.length >= 2) return k;
    }
    return raw;
  }
  return '';
}

/// 一条足迹所属的城市显示名（去空白；为空时退回省份名）。
String tripCityName(Map<String, dynamic> trip) {
  final city = (trip['city_name'] ?? '').toString().trim();
  if (city.isNotEmpty) return city;
  return (trip['province'] ?? '').toString().trim();
}

/// 足迹汇总：点亮省份数 / 城市数 / 记录条数。[litProvinces] 只包含能在
/// [knownShortNames] 中匹配到的省份，保证「N/34」不会超过总数。
class FootprintSummary {
  final Set<String> litProvinces;
  final Set<String> cities;
  final int tripCount;
  final int totalProvinces;

  const FootprintSummary({
    required this.litProvinces,
    required this.cities,
    required this.tripCount,
    required this.totalProvinces,
  });

  int get litProvinceCount => litProvinces.length;
  int get cityCount => cities.length;
  double get ratio => totalProvinces <= 0 ? 0 : litProvinces.length / totalProvinces;
  int get percent => (ratio * 100).round();
  bool isLit(String shortName) => litProvinces.contains(shortName);
}

FootprintSummary summarizeTrips(
  List<Map<String, dynamic>> trips,
  List<String> knownShortNames,
) {
  final known = knownShortNames.toSet();
  final lit = <String>{};
  final cities = <String>{};
  for (final t in trips) {
    final prov = tripProvinceShort(t, knownShortNames: known);
    if (known.contains(prov)) lit.add(prov);
    final city = tripCityName(t);
    // 只统计能落到已知省份里的城市，避免脏数据让「去过的城市」虚高。
    if (city.isNotEmpty && prov.isNotEmpty && (known.isEmpty || known.contains(prov))) {
      cities.add('$prov|$city');
    }
  }
  return FootprintSummary(
    litProvinces: lit,
    cities: cities,
    tripCount: trips.length,
    totalProvinces: known.length,
  );
}

/// 两点间球面大圆距离（公里，haversine 公式）。非法坐标返回 0。
double haversineKm(double lat1, double lng1, double lat2, double lng2) {
  if (!lat1.isFinite || !lng1.isFinite || !lat2.isFinite || !lng2.isFinite) return 0;
  const earthRadiusKm = 6371.0088;
  double rad(double deg) => deg * math.pi / 180.0;
  final dLat = rad(lat2 - lat1);
  final dLng = rad(lng2 - lng1);
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(rad(lat1)) * math.cos(rad(lat2)) * math.sin(dLng / 2) * math.sin(dLng / 2);
  final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  return earthRadiusKm * c;
}

/// 展示用的日期区间：`2026-05-01` + `2026-05-05` → `2026-05-01 – 05-05`；
/// 只有开始日期时只显示一个日期；结束日期为空或与开始相同视为单日。
String formatTripDateRange(String? start, String? end) {
  final s = (start ?? '').trim();
  final e = (end ?? '').trim();
  if (s.isEmpty && e.isEmpty) return '日期未填';
  if (s.isEmpty) return e;
  if (e.isEmpty || e == s) return s;
  if (s.length >= 10 && e.length >= 10 && s.substring(0, 4) == e.substring(0, 4)) {
    return '$s – ${e.substring(5)}';
  }
  return '$s – $e';
}

/// 把 `YYYY-MM-DD` 解析为 DateTime；非法返回 null（不抛异常）。
DateTime? parseIsoDate(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  final d = DateTime.tryParse(s);
  if (d == null) return null;
  return DateTime(d.year, d.month, d.day);
}
