// ignore_for_file: deprecated_member_use
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/china_region_tree.dart';
import '../services/app_state.dart';
import '../services/location_service.dart';

/// 最近选择过的地区在本地保存的 key（仅本文件读写，不改动 AppState 的持久化字段）。
const String kRecentRegionsPrefsKey = 'region_recent_v1';

/// 旧缓存/旧 kChinaRegions 里的英文省名 → 中文短名。
const Map<String, String> kLegacyProvinceNames = {
  'beijing': '北京',
  'tianjin': '天津',
  'shanghai': '上海',
  'chongqing': '重庆',
  'hebei': '河北',
  'shanxi': '山西',
  'inner mongolia': '内蒙古',
  'innermongolia': '内蒙古',
  'neimenggu': '内蒙古',
  'liaoning': '辽宁',
  'jilin': '吉林',
  'heilongjiang': '黑龙江',
  'jiangsu': '江苏',
  'zhejiang': '浙江',
  'anhui': '安徽',
  'fujian': '福建',
  'jiangxi': '江西',
  'shandong': '山东',
  'henan': '河南',
  'hubei': '湖北',
  'hunan': '湖南',
  'guangdong': '广东',
  'guangxi': '广西',
  'hainan': '海南',
  'sichuan': '四川',
  'guizhou': '贵州',
  'yunnan': '云南',
  'tibet': '西藏',
  'xizang': '西藏',
  'shaanxi': '陕西',
  'gansu': '甘肃',
  'qinghai': '青海',
  'ningxia': '宁夏',
  'xinjiang': '新疆',
  'taiwan': '台湾',
  'hong kong': '香港',
  'hongkong': '香港',
  'macau': '澳门',
  'macao': '澳门',
};

/// 旧 kChinaRegions 里的英文 cityQuery → 中文市名（兼容 `Chengdu`、`Xi'an` 等写法）。
const Map<String, String> kLegacyCityQueryNames = {
  'beijing': '北京',
  'shanghai': '上海',
  'guangzhou': '广州',
  'shenzhen': '深圳',
  'hangzhou': '杭州',
  'nanjing': '南京',
  'suzhou': '苏州',
  'chengdu': '成都',
  'chongqing': '重庆',
  'wuhan': '武汉',
  'changsha': '长沙',
  'xian': '西安',
  "xi'an": '西安',
  'zhengzhou': '郑州',
  'jinan': '济南',
  'qingdao': '青岛',
  'tianjin': '天津',
  'xiamen': '厦门',
  'hefei': '合肥',
  'shenyang': '沈阳',
  'harbin': '哈尔滨',
  'kunming': '昆明',
  'nanning': '南宁',
  'haikou': '海口',
  'dalian': '大连',
  'ningbo': '宁波',
  'wuxi': '无锡',
  'foshan': '佛山',
  'dongguan': '东莞',
  'zhuhai': '珠海',
  'fuzhou': '福州',
  'shijiazhuang': '石家庄',
  'taiyuan': '太原',
  'nanchang': '南昌',
  'guiyang': '贵阳',
  'lanzhou': '兰州',
  'urumqi': '乌鲁木齐',
  'hohhot': '呼和浩特',
  'yinchuan': '银川',
  'xining': '西宁',
  'lhasa': '拉萨',
  'changchun': '长春',
};

/// 在行政区划树里匹配到的节点集合。
/// [city] 对直辖市是数据层的“市辖区 / 县”节点，对普通省份是地级市（自治州/地区/盟）。
class RegionMatch {
  const RegionMatch(this.province, this.city, this.district);

  final RegionNode province;
  final RegionNode? city;
  final RegionNode? district;
}

String _labelWithoutParentheses(String label) {
  return label.replaceAll(RegExp(r'[（(][^）)]*[）)]'), '').trim();
}

String _labelPrimary(String label) {
  final base = _labelWithoutParentheses(label);
  final parts = base.split(RegExp(r'[·・•]'));
  return parts.isEmpty ? '' : parts.first.trim();
}

String _labelSecondary(String label) {
  final base = _labelWithoutParentheses(label);
  final parts = base.split(RegExp(r'[·・•]'));
  return parts.length > 1 ? parts.sublist(1).join('·').trim() : '';
}

String _labelParenthesized(String label) {
  final m = RegExp(r'[（(]([^）)]*)[）)]').firstMatch(label);
  return m?.group(1)?.trim() ?? '';
}

String _provinceHint(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return '';
  final en = kLegacyProvinceNames[s.toLowerCase()];
  if (en != null) return en;
  return regionShortName(s);
}

String _cityHint(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  s = _labelPrimary(s);
  if (s.isEmpty) return '';
  final en = kLegacyCityQueryNames[s.toLowerCase()];
  if (en != null) return en;
  if (s == '市辖区' || s == '县') return s;
  return cityShortName(s);
}

/// 把 [RegionOption]（可能是旧缓存英文 province / 英文 cityQuery / 旧 label，
/// 也可能带 codes）定位到行政区划树。定位失败返回 null。
RegionMatch? matchRegionOption(RegionOption option, {ChinaRegionTree? tree}) {
  final t = tree ?? ChinaRegionTree.instance;
  final pCode = option.provinceCode.trim();
  final cCode = option.cityCode.trim();
  final dCode = option.districtCode.trim();
  RegionNode? province;
  RegionNode? city;
  RegionNode? district;

  // 1) 代码优先（最准确）。
  if (pCode.isNotEmpty) {
    province = t.provinceByCode(pCode);
    if (province != null) {
      if (cCode.isNotEmpty) city = t.cityByCode(province, cCode);
      if (dCode.isNotEmpty) {
        district = t.districtByCode(province, dCode);
        if (district != null) {
          final parent = t.parentCityOfDistrict(province, district);
          if (parent != null) city = parent;
        }
      }
    }
  }

  // 2) 名称 / label 回退。
  final label = option.label.trim();
  final labelCity = _labelPrimary(label);
  final labelDistrict = _labelSecondary(label);
  final labelProvince = _labelParenthesized(label);

  if (province == null) {
    for (final raw in <String>[option.province, labelProvince, option.cityQuery, labelCity, label]) {
      final hint = _provinceHint(raw);
      if (hint.isEmpty) continue;
      province = t.provinceByShortName(hint);
      if (province != null) break;
    }
  }
  if (province == null) return null;

  if (city == null) {
    final hints = <String>[option.cityQuery, labelCity, option.province]
        .map(_cityHint)
        .where((e) => e.isNotEmpty)
        .toList();
    for (final hint in hints) {
      for (final c in province.children) {
        if (c.name == '市辖区' || c.name == '县') continue;
        if (ChinaRegionTree.isDirectAdminPseudoCity(c)) continue;
        if (c.name == hint || cityShortName(c.name) == hint || regionShortName(c.name) == hint) {
          city = c;
          break;
        }
      }
      if (city != null) break;
    }
  }

  if (district == null) {
    final hints = <String>[option.district, labelDistrict]
        .map((e) => _labelPrimary(e))
        .where((e) => e.isNotEmpty)
        .toList();
    for (final hint in hints) {
      final candidates = <RegionNode>[];
      if (city != null) {
        candidates.addAll(city.children);
      } else {
        for (final c in province.children) {
          candidates.addAll(c.children);
        }
      }
      for (final d in candidates) {
        if (d.name == hint) {
          district = d;
          break;
        }
      }
      if (district != null) break;
    }
  }

  if (district != null) {
    final parent = t.parentCityOfDistrict(province, district);
    if (parent != null) city = parent;
  }
  return RegionMatch(province, city, district);
}

bool _isAmbiguousCityShort(String short, ChinaRegionTree tree) {
  var count = 0;
  for (final p in tree.provinces) {
    if (regionShortName(p.name) == short) count++;
    if (ChinaRegionTree.isMunicipality(p)) continue;
    for (final c in p.children) {
      if (ChinaRegionTree.isPseudoCity(c)) continue;
      if (cityShortName(c.name) == short) {
        count++;
        if (count > 1) return true;
      }
    }
  }
  return count > 1;
}

/// 由树节点生成最终写入 AppState 的 [RegionOption]：
/// - label：成都·双流区 / 北京·朝阳区 / 香港·湾仔区；重名市（吉林、海南州）用 省·市 完整路径；
/// - province：不带后缀的短名（油价服务端按此匹配）；
/// - cityQuery：天气查询名（中文市名去“市”，自治州/地区/盟用常用简称，直辖市为自身，港澳为自身）；
/// - district：区县全称，未选为 ''；codes 为 GB/T 2260 六位码（港澳台为内部数据码）。
RegionOption regionOptionFromNodes(RegionNode province, RegionNode? city, RegionNode? district, {ChinaRegionTree? tree}) {
  final t = tree ?? ChinaRegionTree.instance;
  final provShort = regionShortName(province.name);

  if (ChinaRegionTree.isMunicipality(province)) {
    final d = district;
    final first = province.children.isNotEmpty ? province.children.first : null;
    final effectiveCity = d != null ? (t.parentCityOfDistrict(province, d) ?? first) : first;
    return RegionOption(
      label: d != null ? '$provShort·${d.name}' : provShort,
      cityQuery: provShort,
      province: provShort,
      district: d?.name ?? '',
      provinceCode: province.code,
      cityCode: effectiveCity?.code ?? '',
      districtCode: d?.code ?? '',
    );
  }

  final c = city;
  if (c == null) {
    return RegionOption(
      label: provShort,
      cityQuery: provShort,
      province: provShort,
      district: '',
      provinceCode: province.code,
      cityCode: '',
      districtCode: '',
    );
  }

  if (ChinaRegionTree.isDirectAdminPseudoCity(c)) {
    final d = district;
    return RegionOption(
      label: d != null ? '$provShort·${d.name}' : '$provShort·省直辖县',
      cityQuery: d != null ? directAdminQueryName(d.name) : provShort,
      province: provShort,
      district: d?.name ?? '',
      provinceCode: province.code,
      cityCode: c.code,
      districtCode: d?.code ?? '',
    );
  }

  if (ChinaRegionTree.isSar(province)) {
    final d = district;
    return RegionOption(
      label: d != null ? '$provShort·${d.name}' : '$provShort·${c.name}',
      cityQuery: provShort,
      province: provShort,
      district: d?.name ?? '',
      provinceCode: province.code,
      cityCode: c.code,
      districtCode: d?.code ?? '',
    );
  }

  final short = cityShortName(c.name);
  final ambiguous = _isAmbiguousCityShort(short, t);
  final String label;
  if (district != null) {
    label = ambiguous ? '$provShort·$short·${district.name}' : '$short·${district.name}';
  } else {
    label = ambiguous ? '$provShort·$short' : short;
  }
  return RegionOption(
    label: label,
    cityQuery: short,
    province: provShort,
    district: district?.name ?? '',
    provinceCode: province.code,
    cityCode: c.code,
    districtCode: district?.code ?? '',
  );
}

/// 把旧值（英文 cityQuery、旧 kChinaRegions 条目、缺 codes 的缓存）规范化成树里的完整选择；
/// 树里找不到（纯手填）则原样返回。
RegionOption normalizeRegionOption(RegionOption option, {ChinaRegionTree? tree}) {
  // 「使用当前定位」的地区以真实坐标为准（label 只是地名展示，可能是省/市同名），不折叠成命名的行政区，
  // 否则会丢掉 lat/lng 并被同名城市串用坐标。
  if (option.hasGeo) return option;
  final match = matchRegionOption(option, tree: tree);
  if (match == null) return option;
  return regionOptionFromNodes(match.province, match.city, match.district, tree: tree);
}

/// 手动补录：保留旧的手填能力，输出同样的 [RegionOption]（不带 codes，天气/油价走名称匹配）。
/// 省份、城市都为空时返回 null。
RegionOption? buildManualRegionOption({String province = '', String city = '', String district = ''}) {
  final pRaw = province.trim();
  final cRaw = city.trim();
  final dRaw = district.trim();
  if (pRaw.isEmpty && cRaw.isEmpty) return null;
  final p = pRaw.isEmpty ? '' : regionShortName(pRaw);
  final c = cRaw.isEmpty ? '' : regionShortName(cRaw);
  final query = c.isNotEmpty ? c : p;
  final prov = p.isNotEmpty ? p : c;
  return RegionOption(
    label: dRaw.isNotEmpty ? '$query·$dRaw' : query,
    cityQuery: query,
    province: prov,
    district: dRaw,
  );
}

String _regionKey(RegionOption o) {
  final geo = o.hasGeo ? '@${o.lat!.toStringAsFixed(3)},${o.lng!.toStringAsFixed(3)}' : '';
  return '${o.province}|${o.cityQuery}|${o.district}$geo';
}

Map<String, dynamic> _regionToJson(RegionOption o) => {
      'label': o.label,
      'cityQuery': o.cityQuery,
      'province': o.province,
      'district': o.district,
      'provinceCode': o.provinceCode,
      'cityCode': o.cityCode,
      'districtCode': o.districtCode,
      if (o.hasGeo) 'lat': o.lat,
      if (o.hasGeo) 'lng': o.lng,
    };

RegionOption? _regionFromJson(dynamic raw) {
  if (raw is! Map) return null;
  final label = raw['label'];
  final city = raw['cityQuery'];
  final province = raw['province'];
  if (label is! String || city is! String || province is! String) return null;
  final rawLat = raw['lat'];
  final rawLng = raw['lng'];
  final lat = rawLat is num ? rawLat.toDouble() : null;
  final lng = rawLng is num ? rawLng.toDouble() : null;
  final hasGeo = lat != null &&
      lng != null &&
      lat.isFinite &&
      lng.isFinite &&
      lat >= -90 &&
      lat <= 90 &&
      lng >= -180 &&
      lng <= 180;
  return RegionOption(
    label: label,
    cityQuery: city,
    province: province,
    district: raw['district'] is String ? raw['district'] as String : '',
    provinceCode: raw['provinceCode'] is String ? raw['provinceCode'] as String : '',
    cityCode: raw['cityCode'] is String ? raw['cityCode'] as String : '',
    districtCode: raw['districtCode'] is String ? raw['districtCode'] as String : '',
    lat: hasGeo ? lat : null,
    lng: hasGeo ? lng : null,
  );
}

/// 打开省市区三级联动选择面板；用户取消返回 null（不改动原选择），确认返回新的 [RegionOption]。
Future<RegionOption?> showRegionPickerSheet(BuildContext context, RegionOption current) {
  return showModalBottomSheet<RegionOption>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    clipBehavior: Clip.antiAlias,
    builder: (_) => RegionPickerSheet(current: current),
  );
}

class _SearchHit {
  const _SearchHit({required this.province, this.city, this.district, required this.path, required this.level});

  final RegionNode province;
  final RegionNode? city;
  final RegionNode? district;
  final String path;
  final String level;
}

class _DistrictEntry {
  const _DistrictEntry(this.city, this.district);

  final RegionNode city;
  final RegionNode district;
}

class RegionPickerSheet extends StatefulWidget {
  const RegionPickerSheet({super.key, required this.current});

  final RegionOption current;

  @override
  State<RegionPickerSheet> createState() => _RegionPickerSheetState();
}

class _RegionPickerSheetState extends State<RegionPickerSheet> {
  static const int _maxQuickRegions = 12;
  static const int _maxSearchHits = 50;

  final ChinaRegionTree _tree = ChinaRegionTree.instance;
  final TextEditingController _searchCtrl = TextEditingController();

  RegionNode? _province;
  RegionNode? _city;
  RegionNode? _district;
  String _searchText = '';
  List<RegionOption> _recent = [];
  bool _locating = false;
  String? _locationError;

  @override
  void initState() {
    super.initState();
    _applyCurrentSelection();
    _loadRecent();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _applyCurrentSelection() {
    final match = matchRegionOption(widget.current, tree: _tree);
    if (match == null) return;
    _province = match.province;
    _city = match.city;
    _district = match.district;
    if (ChinaRegionTree.isMunicipality(match.province) && _city == null && match.province.children.isNotEmpty) {
      _city = match.province.children.first;
    }
  }

  Future<void> _loadRecent() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(kRecentRegionsPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final loaded = <RegionOption>[];
      for (final item in decoded) {
        final parsed = _regionFromJson(item);
        if (parsed != null) loaded.add(parsed);
      }
      if (!mounted) return;
      setState(() {
        _recent = loaded;
      });
    } catch (_) {
      // 本地最近记录损坏时忽略，不影响常规选择。
    }
  }

  Future<void> _remember(RegionOption option) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = <RegionOption>[];
      final raw = prefs.getString(kRecentRegionsPrefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            final parsed = _regionFromJson(item);
            if (parsed != null) existing.add(parsed);
          }
        }
      }
      final key = _regionKey(option);
      final merged = <RegionOption>[option, ...existing.where((e) => _regionKey(e) != key)];
      final trimmed = merged.take(_maxQuickRegions).map(_regionToJson).toList();
      await prefs.setString(kRecentRegionsPrefsKey, jsonEncode(trimmed));
    } catch (_) {
      // 最近记录只是便利功能，写入失败不阻断切换地区。
    }
  }

  Future<void> _finish(RegionOption option) async {
    await _remember(option);
    if (!mounted) return;
    Navigator.of(context).pop(option);
  }

  /// 「使用当前定位」：运行时申请定位权限 → 取真实坐标与地名 → 直接带着 lat/lng 返回给调用方，
  /// 由调用方 `state.selectRegion(next)` 持久化；失败时在入口下方内联展示中文原因（不关闭面板）。
  Future<void> _useCurrentLocation() async {
    if (_locating) return;
    setState(() {
      _locating = true;
      _locationError = null;
    });
    try {
      final fix = await const LocationService().requestLocation();
      final option = RegionOption(
        label: fix.label.trim().isEmpty ? '当前位置' : fix.label.trim(),
        cityQuery: '',
        province: '',
        district: '',
        lat: fix.latitude,
        lng: fix.longitude,
      );
      await _remember(option);
      if (!mounted) return;
      Navigator.of(context).pop(option);
    } on LocationException catch (e) {
      if (!mounted) return;
      setState(() {
        _locating = false;
        _locationError = e.userMessage;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _locating = false;
        _locationError = '定位失败，请稍后重试';
      });
    }
  }

  RegionOption? get _pendingRegion {
    final p = _province;
    if (p == null) return null;
    if (ChinaRegionTree.isMunicipality(p)) {
      return regionOptionFromNodes(p, _city, _district, tree: _tree);
    }
    final c = _city;
    if (c == null) return null;
    if (ChinaRegionTree.isDirectAdminPseudoCity(c) && _district == null) return null;
    return regionOptionFromNodes(p, c, _district, tree: _tree);
  }

  List<RegionOption> _quickRegions() {
    final list = <RegionOption>[];
    final seen = <String>{};
    void add(RegionOption option) {
      final key = _regionKey(option);
      if (seen.add(key)) list.add(option);
    }

    add(normalizeRegionOption(widget.current, tree: _tree));
    for (final r in _recent) {
      add(normalizeRegionOption(r, tree: _tree));
    }
    for (final r in kChinaRegions) {
      add(normalizeRegionOption(r, tree: _tree));
    }
    return list.take(_maxQuickRegions).toList();
  }

  void _selectProvince(RegionNode province) {
    if (_province?.code == province.code) return;
    setState(() {
      _province = province;
      _city = null;
      _district = null;
      if (ChinaRegionTree.isMunicipality(province) && province.children.isNotEmpty) {
        _city = province.children.first;
      }
    });
  }

  void _selectCity(RegionNode city) {
    if (_city?.code == city.code) return;
    setState(() {
      _city = city;
      _district = null;
    });
  }

  void _selectDistrict(RegionNode? city, RegionNode? district) {
    setState(() {
      final p = _province;
      _district = district;
      if (district == null) {
        if (p != null && ChinaRegionTree.isMunicipality(p)) {
          _city = p.children.isNotEmpty ? p.children.first : null;
        }
        return;
      }
      if (p != null && ChinaRegionTree.isMunicipality(p)) {
        _city = city ?? _tree.parentCityOfDistrict(p, district);
      }
    });
  }

  void _applySearchHit(_SearchHit hit) {
    final p = hit.province;
    setState(() {
      _province = p;
      if (ChinaRegionTree.isMunicipality(p)) {
        _district = hit.district;
        if (hit.district != null) {
          _city = hit.city ?? _tree.parentCityOfDistrict(p, hit.district!);
        } else {
          _city = p.children.isNotEmpty ? p.children.first : null;
        }
      } else if (hit.city == null) {
        _city = null;
        _district = null;
      } else {
        _city = hit.city;
        _district = hit.district;
      }
    });
    _searchCtrl.clear();
    setState(() {
      _searchText = '';
    });
  }

  List<_SearchHit> _collectSearchHits(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    final hits = <_SearchHit>[];
    if (hits.length >= _maxSearchHits) return hits;

    // 省级命中优先。
    for (final p in _tree.provinces) {
      if (p.name.toLowerCase().contains(q) || regionShortName(p.name).toLowerCase().contains(q)) {
        hits.add(_SearchHit(province: p, path: p.name, level: '省'));
        if (hits.length >= _maxSearchHits) return hits;
      }
    }
    // 市级命中。
    for (final p in _tree.provinces) {
      final isMuni = ChinaRegionTree.isMunicipality(p);
      for (final c in p.children) {
        if (isMuni) continue; // 直辖市的“市辖区 / 县”不是真实市名
        if (ChinaRegionTree.isDirectAdminPseudoCity(c)) continue;
        if (c.name.toLowerCase().contains(q) || cityShortName(c.name).toLowerCase().contains(q)) {
          hits.add(_SearchHit(
            province: p,
            city: c,
            path: '${regionShortName(p.name)} · ${c.name}',
            level: isMuni ? '市' : (ChinaRegionTree.isSar(p) ? '片区' : '市'),
          ));
          if (hits.length >= _maxSearchHits) return hits;
        }
      }
    }
    // 区县命中。
    for (final p in _tree.provinces) {
      final isMuni = ChinaRegionTree.isMunicipality(p);
      for (final c in p.children) {
        for (final d in c.children) {
          if (d.name.toLowerCase().contains(q)) {
            hits.add(_SearchHit(
              province: p,
              city: isMuni ? null : c,
              district: d,
              path: isMuni ? '${p.name} · ${d.name}' : '${regionShortName(p.name)} · ${c.name} · ${d.name}',
              level: '区县',
            ));
            if (hits.length >= _maxSearchHits) return hits;
          }
        }
      }
    }
    return hits;
  }

  Future<void> _openManualDialog() async {
    final RegionOption? prefill = matchRegionOption(widget.current, tree: _tree) == null ? widget.current : null;
    final result = await showDialog<RegionOption>(
      context: context,
      builder: (_) => _ManualRegionDialog(prefill: prefill),
    );
    if (result == null || !mounted) return;
    await _finish(result);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final maxHeight = math.max(240.0, mq.size.height - mq.viewInsets.bottom - mq.padding.top);
    final sheetHeight = math.min(mq.size.height * 0.90, maxHeight);
    final pending = _pendingRegion;

    return SizedBox(
      height: sheetHeight,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(cs, pending),
          _buildLocationEntry(cs),
          _buildQuickSection(cs),
          _buildSearchField(cs),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: _searchText.isEmpty ? _buildCascader(cs) : _buildSearchResults(cs),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _openManualDialog,
                icon: const Icon(Icons.edit_location_alt_outlined, size: 18),
                label: const Text('列表里找不到？手动补录'),
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  tapTargetSize: MaterialTapTargetSize.padded,
                ),
              ),
            ),
          ),
          _buildFooter(cs, pending),
        ],
      ),
    );
  }

  Widget _buildHeader(ColorScheme cs, RegionOption? pending) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('选择地区', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: cs.onSurface)),
                  const SizedBox(height: 2),
                  Text(
                    '当前：${widget.current.label}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }

  /// 面板顶部的一行入口：使用当前定位（真实坐标 → 实时天气）。
  Widget _buildLocationEntry(ColorScheme cs) {
    final canTap = !_locating;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Material(
            color: cs.primaryContainer.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(12),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: canTap ? _useCurrentLocation : null,
              borderRadius: BorderRadius.circular(12),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      if (_locating)
                        SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2.2, color: cs.primary),
                        )
                      else
                        Icon(Icons.my_location, size: 20, color: cs.primary),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _locating ? '正在定位…' : '使用当前定位（实时天气）',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: cs.onPrimaryContainer,
                          ),
                        ),
                      ),
                      if (!_locating)
                        Icon(Icons.chevron_right, size: 20, color: cs.onPrimaryContainer.withValues(alpha: 0.8)),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_locationError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 4, right: 4),
              child: Text(
                _locationError!,
                style: TextStyle(fontSize: 12.5, height: 1.4, color: cs.error),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildQuickSection(ColorScheme cs) {
    final quick = _quickRegions();
    if (quick.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 0, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Text('最近与常用', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
          ),
          const SizedBox(height: 2),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(right: 16),
            child: Row(
              children: [
                for (var i = 0; i < quick.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ActionChip(
                      avatar: Icon(i <= _recent.length ? Icons.history : Icons.location_city_outlined, size: 16, color: cs.primary),
                      label: Text(quick[i].label),
                      labelStyle: TextStyle(fontSize: 13.5, color: cs.onSurface),
                      onPressed: () => _finish(quick[i]),
                      tooltip: '直接切换到 ${quick[i].label}',
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchField(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      child: TextField(
        controller: _searchCtrl,
        textInputAction: TextInputAction.search,
        onChanged: (value) => setState(() => _searchText = value.trim()),
        onSubmitted: (_) {
          final hits = _collectSearchHits(_searchText);
          if (hits.isNotEmpty) _applySearchHit(hits.first);
        },
        style: const TextStyle(fontSize: 15),
        decoration: InputDecoration(
          hintText: '搜索省 / 市 / 区县，如：双流',
          hintStyle: TextStyle(fontSize: 14, color: cs.onSurfaceVariant.withValues(alpha: 0.75)),
          prefixIcon: Icon(Icons.search, size: 21, color: cs.onSurfaceVariant),
          suffixIcon: _searchText.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空搜索',
                  icon: const Icon(Icons.cancel_outlined, size: 20),
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() => _searchText = '');
                  },
                ),
          isDense: true,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        ),
      ),
    );
  }

  Widget _buildCascader(ColorScheme cs) {
    final p = _province;
    final isMuni = p != null && ChinaRegionTree.isMunicipality(p);
    final columns = <Widget>[
      Expanded(child: _buildColumn(cs, header: '省份', items: _provinceItems(cs))),
      if (!isMuni) ...[_columnDivider(cs), Expanded(child: _buildColumn(cs, header: '城市', items: _cityItems(cs)))],
      _columnDivider(cs),
      Expanded(child: _buildColumn(cs, header: '区县', items: _districtItems(cs))),
    ];
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(14),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: columns),
    );
  }

  Widget _columnDivider(ColorScheme cs) {
    return Container(width: 1, color: cs.outlineVariant.withValues(alpha: 0.5));
  }

  Widget _buildColumn(ColorScheme cs, {required String header, required List<Widget> items}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
          child: Text(
            header,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant, letterSpacing: 0.6),
          ),
        ),
        Expanded(
          child: items.isEmpty
              ? _emptyColumnHint(cs, header == '城市' ? '请先选择省份' : '请先选择城市')
              : ListView(padding: EdgeInsets.zero, children: items),
        ),
      ],
    );
  }

  Widget _emptyColumnHint(ColorScheme cs, String text) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Text(text, textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant.withValues(alpha: 0.8), height: 1.35)),
      ),
    );
  }

  Widget _pickerItem(ColorScheme cs, {required String label, required bool selected, required VoidCallback onTap, bool muted = false}) {
    return InkWell(
      onTap: onTap,
      child: Container(
        width: double.infinity,
        constraints: const BoxConstraints(minHeight: 48),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 11),
        color: selected ? cs.primaryContainer : Colors.transparent,
        alignment: Alignment.center,
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 14.5,
            height: 1.25,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
            color: selected ? cs.onPrimaryContainer : (muted ? cs.onSurfaceVariant : cs.onSurface),
          ),
        ),
      ),
    );
  }

  List<Widget> _provinceItems(ColorScheme cs) {
    return [
      for (final p in _tree.provinces)
        _pickerItem(cs, label: regionShortName(p.name), selected: _province?.code == p.code, onTap: () => _selectProvince(p)),
    ];
  }

  List<Widget> _cityItems(ColorScheme cs) {
    final p = _province;
    if (p == null || ChinaRegionTree.isMunicipality(p)) return const [];
    final items = <Widget>[];
    for (final c in p.children) {
      final String label;
      if (ChinaRegionTree.isDirectAdminPseudoCity(c)) {
        label = c.name.startsWith('自治区') ? '自治区直辖县' : '省直辖县';
      } else if (ChinaRegionTree.isSar(p)) {
        label = c.name;
      } else {
        label = cityShortName(c.name);
      }
      items.add(_pickerItem(cs, label: label, selected: _city?.code == c.code, onTap: () => _selectCity(c)));
    }
    return items;
  }

  List<Widget> _districtItems(ColorScheme cs) {
    final p = _province;
    if (p == null) return const [];
    final isMuni = ChinaRegionTree.isMunicipality(p);
    final entries = <_DistrictEntry>[];
    if (isMuni) {
      for (final c in p.children) {
        for (final d in c.children) {
          entries.add(_DistrictEntry(c, d));
        }
      }
    } else {
      final c = _city;
      if (c == null) return const [];
      for (final d in c.children) {
        entries.add(_DistrictEntry(c, d));
      }
    }
    final city = _city;
    final requireDistrict = !isMuni && city != null && ChinaRegionTree.isDirectAdminPseudoCity(city);
    final items = <Widget>[];
    if (!requireDistrict) {
      items.add(_pickerItem(
        cs,
        label: '暂不选，仅到市',
        selected: _district == null,
        muted: true,
        onTap: () => _selectDistrict(null, null),
      ));
    }
    for (final e in entries) {
      items.add(_pickerItem(
        cs,
        label: e.district.name,
        selected: _district?.code == e.district.code,
        onTap: () => _selectDistrict(isMuni ? e.city : null, e.district),
      ));
    }
    return items;
  }

  Widget _buildSearchResults(ColorScheme cs) {
    final hits = _collectSearchHits(_searchText);
    if (hits.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            '没有找到“$_searchText”相关的地名\n试试只输入市名或区县名，如：成都、双流',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, height: 1.6, color: cs.onSurfaceVariant),
          ),
        ),
      );
    }
    final truncated = hits.length >= _maxSearchHits;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6, left: 2, right: 2),
          child: Text(
            truncated ? '匹配结果较多，仅显示前 ${hits.length} 条；点击结果定位，或输入更具体的地名' : '点击结果定位到对应地区（共 ${hits.length} 条）',
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: EdgeInsets.zero,
            itemCount: hits.length,
            separatorBuilder: (_, _) => Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.35)),
            itemBuilder: (_, index) {
              final hit = hits[index];
              return InkWell(
                onTap: () => _applySearchHit(hit),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 48),
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
                  child: Row(
                    children: [
                      Icon(Icons.place_outlined, size: 19, color: cs.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(hit.path, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: cs.onSurface, height: 1.3)),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(color: cs.surfaceContainerHighest, borderRadius: BorderRadius.circular(6)),
                        child: Text(hit.level, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildFooter(ColorScheme cs, RegionOption? pending) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45))),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('已选', style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
                const SizedBox(height: 2),
                Text(
                  pending?.label ?? '请先选择省份',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: pending == null ? cs.onSurfaceVariant : cs.onSurface, height: 1.25),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: () => Navigator.of(context).pop(),
            style: OutlinedButton.styleFrom(minimumSize: const Size(64, 48), padding: const EdgeInsets.symmetric(horizontal: 14)),
            child: const Text('取消'),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: pending == null ? null : () => _finish(pending),
            style: FilledButton.styleFrom(minimumSize: const Size(64, 48), padding: const EdgeInsets.symmetric(horizontal: 16)),
            child: const Text('确认'),
          ),
        ],
      ),
    );
  }
}

class _ManualRegionDialog extends StatefulWidget {
  const _ManualRegionDialog({this.prefill});

  final RegionOption? prefill;

  @override
  State<_ManualRegionDialog> createState() => _ManualRegionDialogState();
}

class _ManualRegionDialogState extends State<_ManualRegionDialog> {
  late final TextEditingController _provinceCtrl;
  late final TextEditingController _cityCtrl;
  late final TextEditingController _districtCtrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    final prefill = widget.prefill;
    String province = '';
    String city = '';
    if (prefill != null) {
      province = prefill.province;
      city = prefill.cityQuery;
      // 旧缓存的英文省名尽量换回中文显示。
      province = _provinceHint(province);
      city = kLegacyCityQueryNames[city.toLowerCase()] ?? city;
    }
    _provinceCtrl = TextEditingController(text: province);
    _cityCtrl = TextEditingController(text: city);
    _districtCtrl = TextEditingController(text: prefill?.district ?? '');
  }

  @override
  void dispose() {
    _provinceCtrl.dispose();
    _cityCtrl.dispose();
    _districtCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final result = buildManualRegionOption(
      province: _provinceCtrl.text,
      city: _cityCtrl.text,
      district: _districtCtrl.text,
    );
    if (result == null) {
      setState(() => _error = '请至少填写省份或城市');
      return;
    }
    Navigator.of(context).pop(result);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final outline = OutlineInputBorder(borderRadius: BorderRadius.circular(10));
    return AlertDialog(
      title: const Text('手动补录地区'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '适用于列表里找不到的开发区、乡镇等；填写后将直接使用你输入的名称。',
              style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _provinceCtrl,
              textInputAction: TextInputAction.next,
              style: const TextStyle(fontSize: 15),
              decoration: InputDecoration(labelText: '省份 / 自治区 / 直辖市', hintText: '如 四川', border: outline, isDense: true),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _cityCtrl,
              textInputAction: TextInputAction.next,
              style: const TextStyle(fontSize: 15),
              decoration: InputDecoration(labelText: '城市', hintText: '如 成都', border: outline, isDense: true),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _districtCtrl,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              style: const TextStyle(fontSize: 15),
              decoration: InputDecoration(labelText: '区 / 县（可选）', hintText: '如 高新区', border: outline, isDense: true),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(fontSize: 12.5, color: cs.error)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: _submit, child: const Text('使用该地区')),
      ],
    );
  }
}
