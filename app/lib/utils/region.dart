// 地区选项与地区相关的纯函数（不依赖 Flutter，便于单测）。
// [RegionOption] 定义在这里，由 `services/app_state.dart` 继续 export，旧的 import 不受影响。

class RegionOption {
  final String label;
  final String cityQuery;
  final String province;
  final String district;
  final String provinceCode;
  final String cityCode;
  final String districtCode;

  /// 「使用当前定位」得到的真实纬度；手动选地区时为 null。
  final double? lat;

  /// 「使用当前定位」得到的真实经度；手动选地区时为 null。
  final double? lng;

  const RegionOption({
    required this.label,
    required this.cityQuery,
    required this.province,
    this.district = '',
    this.provinceCode = '',
    this.cityCode = '',
    this.districtCode = '',
    this.lat,
    this.lng,
  });

  /// 是否带有可用的真实定位坐标（旧版 1.4.4 的定位地区只有 label + 坐标，省市区字段为空）。
  bool get hasGeo => lat != null && lng != null;
}

/// 把一次定位 / 逆地理编码结果转成 [RegionOption]。
///
/// - [province] / [city] / [district]：服务端归一化后的省 / 市 / 区短名（如 四川 / 成都 / 简阳），
///   原样写入结果（只去掉首尾空白，不裁剪「省 / 市 / 区」后缀）；
/// - [fallbackLabel]：定位服务原生给的地名（如「简阳市」），逆地理编码失败时兜底；
/// - [resolvedLabel]：逆地理编码返回的完整展示名（如「成都·四川·简阳」），仅在省、市都为空时使用。
///
/// label 规则：
///  - city 非空 → `city`，province 非空且与 city 不同时追加 `（province）`，如 `成都（四川）`；
///  - city 空、province 非空 → `province`；
///  - 都空 → `resolvedLabel`，再退回 `fallbackLabel`，都为空时用「当前位置」。
/// cityQuery 规则：city 非空取 city，否则取 province；两者都空时为空串，天气仍按坐标查询。
RegionOption regionFromGeo({
  required double lat,
  required double lng,
  required String fallbackLabel,
  String province = '',
  String city = '',
  String district = '',
  String resolvedLabel = '',
}) {
  final p = province.trim();
  final c = city.trim();
  final d = district.trim();
  final resolved = resolvedLabel.trim();
  final fallback = fallbackLabel.trim();
  final String label;
  if (c.isNotEmpty) {
    label = p.isNotEmpty && p != c ? '$c（$p）' : c;
  } else if (p.isNotEmpty) {
    label = p;
  } else if (resolved.isNotEmpty) {
    label = resolved;
  } else if (fallback.isNotEmpty) {
    label = fallback;
  } else {
    label = '当前位置';
  }
  return RegionOption(
    label: label,
    cityQuery: c.isNotEmpty ? c : p,
    province: p,
    district: d,
    lat: lat,
    lng: lng,
  );
}

/// 当前地区用于「城市级」查询 / 同步的名称：
/// cityQuery 优先（手动选地区为拼音如 Chengdu，定位解析结果为城市名如 成都），
/// 其次省份，最后展示名（旧版仅 label 的定位地区兜底）。
/// 服务端 member_settings.weather_city、定时简报、AI 助手的地区上下文都使用这个值。
String regionWeatherCity(RegionOption r) {
  final city = r.cityQuery.trim();
  if (city.isNotEmpty) return city;
  final province = r.province.trim();
  if (province.isNotEmpty) return province;
  return r.label.trim();
}

/// 服务端简报声明的生成地区 [regionUsed]（`briefing.region_used`，形如
/// `{city, province, district}`）与本地当前地区 [region] 是否「明显不一致」。
///
/// 用于地区同步自愈：旧固件不返回 `region_used` 时返回 false（不猜测、不触发）；
/// 比较时忽略空值、大小写不敏感；本地 cityQuery 或 province 与服务器
/// city / province 任一方向「包含」即算一致（如 `Chengdu` 与 `成都（四川）`、
/// `四川` 与 `四川省`）。district 只作展示，不参与不一致判定。
bool briefingRegionMismatch(RegionOption region, Map<String, dynamic>? regionUsed) {
  if (regionUsed == null || regionUsed.isEmpty) return false;
  String norm(Object? v) => (v ?? '').toString().trim().toLowerCase();
  final localCandidates = <String>[
    norm(region.cityQuery),
    norm(region.province),
  ].where((e) => e.isNotEmpty).toList();
  final remoteCandidates = <String>[
    norm(regionUsed['city']),
    norm(regionUsed['province']),
  ].where((e) => e.isNotEmpty).toList();
  // 任一侧没有可比较的字段：无从判断，不当作不一致。
  if (localCandidates.isEmpty || remoteCandidates.isEmpty) return false;
  for (final l in localCandidates) {
    for (final r in remoteCandidates) {
      if (l.contains(r) || r.contains(l)) return false;
    }
  }
  return true;
}
