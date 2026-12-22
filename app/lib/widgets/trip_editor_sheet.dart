// 足迹编辑器（方案 §5：唯一录入路径）。
//
//  ① 搜索城市 → 选中城市后回填只读的「城市」字段（必填）；
//  ② 行程标题（可选，默认城市名）→ 起止日期 → 照片（可选，≤6 张）→ 同行人 / 备注（可选）；
//  ③ 主按钮「保存足迹」→ state.upsertLocalResource('trips', {...})（乐观更新 + 后台 outbox）。
//  v1.7：新增「可见性：家庭可见 / 仅自己」与「同行家人」多选（写 visibility /
//  companion_ids_json；编辑带 rev）。新建时默认可见性读 memberSettings['home_json']
//  的 shareNewTripsByDefault（缺省 / 坏数据 → 家庭可见）。
//
// 「使用当前定位」只保留为搜索框内的快捷填充：把定位到的城市名填进搜索框并回填只读城市字段，
// 不再作为独立录入方式；旧的「地图选点」「选择省份」入口已移除。
//
// 入口：
//   - TravelEditorPage / showTravelEditor：全屏编辑器（TravelPage 的 FAB / 时间轴编辑走这里）；
//   - TripEditorSheet / showTripEditorSheet：旧底部弹层入口，保留签名，内部复用同一表单。

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../data/china_region_tree.dart';
import '../pages/life_planner/trip_import_page.dart';
import '../services/api_client.dart';
import '../services/app_state.dart';
import '../services/location_service.dart';
import '../services/weather_service.dart';
import '../theme/tokens.dart';
import '../utils/china_cities.dart';
import '../utils/footprint.dart';
import '../utils/travel_stats.dart';
import '../utils/trip_scope.dart';
import 'common/common.dart';
import 'common/region_cascade_fields.dart';
import 'place_photo.dart';
import 'place_services.dart';

// ---------------------------------------------------------------------------
// 行程元数据（行程标题 / 同行人）与 notes 的可逆编码
// ---------------------------------------------------------------------------
//
// 服务端 trips 表没有「行程标题」「同行人」字段（只有 city_name / province / country /
// lat / lng / start_date / end_date / notes / photo_urls_json）。
// 这里把两者编码进 notes 的第一行，备注正文原文保留在其后；解码后可逆。
// 旧数据（没有前缀）整段当备注；标题展示时回退到城市名。

/// notes 中承载「行程标题 / 同行人」元数据的行首标记。
const String kTripNotesMetaPrefix = '〔LifeOS足迹〕';

/// `decodeTripNotes` 的结果：标题 / 同行人（可能为空）+ 纯备注正文。
class TripNotesMeta {
  const TripNotesMeta({this.title = '', this.companions = '', this.notes = ''});

  /// 用户填写的行程标题；为空表示使用默认城市名。
  final String title;

  /// 同行人（自由文本）。
  final String companions;

  /// 备注正文（不含元数据行）。
  final String notes;
}

/// 把备注 / 行程标题 / 同行人编码为 trips.notes。
///
/// 标题为空或等于默认城市名、且没有同行人时不写元数据（notes 保持纯正文，兼容旧数据与旧读取方）。
String encodeTripNotes({
  required String notes,
  String title = '',
  String companions = '',
  String cityName = '',
}) {
  final n = notes.trim();
  final t = title.trim();
  final c = companions.trim();
  final def = cityName.trim();
  final isDefaultTitle = t.isEmpty || t == def;
  if (isDefaultTitle && c.isEmpty) return n;
  final meta = <String, String>{};
  if (!isDefaultTitle) meta['title'] = t;
  if (c.isNotEmpty) meta['companions'] = c;
  return '$kTripNotesMetaPrefix${jsonEncode(meta)}\n$n';
}

/// 解码 `encodeTripNotes` 写入的 notes；损坏的元数据整体当普通备注，保证不丢内容。
TripNotesMeta decodeTripNotes(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return const TripNotesMeta();
  if (!s.startsWith(kTripNotesMetaPrefix)) {
    return TripNotesMeta(title: '', companions: '', notes: s);
  }
  final nl = s.indexOf('\n');
  final jsonPart = nl < 0
      ? s.substring(kTripNotesMetaPrefix.length)
      : s.substring(kTripNotesMetaPrefix.length, nl);
  final notes = nl < 0 ? '' : s.substring(nl + 1).trim();
  try {
    final decoded = jsonDecode(jsonPart);
    if (decoded is Map) {
      return TripNotesMeta(
        title: (decoded['title'] ?? '').toString().trim(),
        companions: (decoded['companions'] ?? '').toString().trim(),
        notes: notes,
      );
    }
  } catch (_) {
    // 元数据损坏时整体当普通备注，不丢内容。
  }
  return TripNotesMeta(title: '', companions: '', notes: s);
}

/// 行程卡 / 时间轴展示用的标题：用户填写的标题 → 默认城市名（再兜底「未命名行程」）。
String tripDisplayTitle(Map<String, dynamic> trip) {
  final meta = decodeTripNotes((trip['notes'] ?? '').toString());
  if (meta.title.isNotEmpty) return meta.title;
  final city = tripCityName(trip);
  return city.isEmpty ? '未命名行程' : city;
}

// ---------------------------------------------------------------------------
// 城市名称工具（保持既有导出，footprint_test 直接断言）
// ---------------------------------------------------------------------------

const int _maxPhotos = 6;

/// 城市全称 → 界面用的短名：成都市→成都、甘孜藏族自治州→甘孜。
String shortCityLabel(String full) {
  final name = full.trim();
  if (name.isEmpty) return name;
  final override = kCityShortNameOverrides[name];
  if (override != null) return override;
  return name.replaceAll(RegExp(r'(市|特别行政区|自治州|地区|盟)$'), '');
}

const List<String> _municipalityShort = ['北京', '天津', '上海', '重庆'];

/// 某个省级单位下可选的「城市」列表：直辖市取自身，省直辖县级市取县级节点，
/// 其余取真正的地级市/州/盟；港澳台沿用数据源里的下一级名称。
List<RegionNode> citiesOfProvince(RegionNode province) {
  final provShort = normalizeProvinceName(province.name);
  if (ChinaRegionTree.isMunicipality(province) || _municipalityShort.contains(provShort)) {
    return [RegionNode(province.code, provShort)];
  }
  final out = <RegionNode>[];
  for (final c in province.children) {
    if (ChinaRegionTree.isDirectAdminPseudoCity(c)) {
      out.addAll(c.children);
    } else if (!ChinaRegionTree.isPseudoCity(c)) {
      out.add(c);
    }
  }
  if (out.isEmpty) out.add(RegionNode(province.code, provShort));
  return out;
}

RegionNode? findProvinceNode(String raw) {
  final short = normalizeProvinceName(raw);
  if (short.isEmpty) return null;
  for (final p in ChinaRegionTree.instance.provinces) {
    final ps = normalizeProvinceName(p.name);
    if (ps == short || short.contains(ps) || ps.contains(short)) return p;
  }
  return null;
}

String _fmtDate(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 把定位返回的 label（如「简阳市」「成都市」「当前位置」）规整成可展示的城市短名。
String cleanLocatedCityLabel(String raw) {
  var s = raw.trim();
  if (s.isEmpty || s == '当前位置') return s;
  s = s.replaceFirst(RegExp(r'^中国'), '');
  // 取「xx市 / xx州 / xx盟 / xx地区」片段
  final m = RegExp(r'^(.{2,10}?(?:市|自治州|地区|盟))').firstMatch(s);
  if (m != null) s = m.group(1)!;
  return shortCityLabel(s);
}

// ---------------------------------------------------------------------------
// 入口
// ---------------------------------------------------------------------------

/// 全屏足迹编辑器（唯一录入路径）：点亮新城市，或编辑既有足迹。
/// [existing] 非空时为编辑模式。
Future<void> showTravelEditor(
  BuildContext context,
  AppState state, {
  Map<String, dynamic>? existing,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => TravelEditorPage(state: state, existing: existing),
    ),
  );
}

/// 全屏足迹编辑器页面（由 `showTravelEditor` 打开）。
class TravelEditorPage extends StatelessWidget {
  const TravelEditorPage({super.key, required this.state, this.existing});

  final AppState state;

  /// 非空时为编辑模式。
  final Map<String, dynamic>? existing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final editing = existing != null;
    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        backgroundColor: cs.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        title: Text(
          editing ? '编辑足迹' : '点亮城市',
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        actions: editing
            ? null
            : [
                TextButton.icon(
                  key: const ValueKey('travel-editor-import-sms'),
                  onPressed: () {
                    Navigator.of(context).pushReplacement<void, void>(
                      MaterialPageRoute<void>(
                        builder: (_) => TripImportPage(state: state),
                      ),
                    );
                  },
                  icon: const Icon(Icons.sms_outlined, size: 16),
                  label: const Text('短信导入'),
                  style: TextButton.styleFrom(
                    textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                ),
              ],
      ),
      body: SafeArea(
        top: false,
        child: TripEditorForm(state: state, existing: existing),
      ),
    );
  }
}

/// 旧底部弹层入口（保留签名与默认值，内部复用 [TripEditorForm]）。
/// 新代码请走 `showTravelEditor` 全屏页面。
Future<void> showTripEditorSheet(
  BuildContext context,
  AppState state, {
  String initialProvince = '',
  String initialCity = '',
  double? initialLat,
  double? initialLng,
  Map<String, dynamic>? existing,
}) {
  final scheme = Theme.of(context).colorScheme;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    backgroundColor: scheme.surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (_) => TripEditorSheet(
      state: state,
      initialProvince: initialProvince,
      initialCity: initialCity,
      initialLat: initialLat,
      initialLng: initialLng,
      existing: existing,
    ),
  );
}

/// 兼容旧调用方的底部弹层包装；表单内容与全屏编辑器完全一致。
class TripEditorSheet extends StatelessWidget {
  final AppState state;
  final String initialProvince;
  final String initialCity;
  final double? initialLat;
  final double? initialLng;
  final Map<String, dynamic>? existing;

  const TripEditorSheet({
    super.key,
    required this.state,
    this.initialProvince = '',
    this.initialCity = '',
    this.initialLat,
    this.initialLng,
    this.existing,
  });

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final maxHeight = MediaQuery.of(context).size.height * 0.92;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: TripEditorForm(
          state: state,
          existing: existing,
          initialProvince: initialProvince,
          initialCity: initialCity,
          initialLat: initialLat,
          initialLng: initialLng,
          sheetHeader: true,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 共享表单
// ---------------------------------------------------------------------------

/// 足迹表单（全屏编辑器与旧底部弹层共用）。
class TripEditorForm extends StatefulWidget {
  const TripEditorForm({
    super.key,
    required this.state,
    this.existing,
    this.initialProvince = '',
    this.initialCity = '',
    this.initialLat,
    this.initialLng,
    this.sheetHeader = false,
  });

  final AppState state;
  final Map<String, dynamic>? existing;
  final String initialProvince;
  final String initialCity;
  final double? initialLat;
  final double? initialLng;

  /// 为 true 时在表单顶部渲染底部弹层自己的标题区（全屏页面由 AppBar 承担标题）。
  final bool sheetHeader;

  @override
  State<TripEditorForm> createState() => _TripEditorFormState();
}

class _TripEditorFormState extends State<TripEditorForm> {
  final _searchCtrl = TextEditingController();
  final _titleCtrl = TextEditingController();
  final _companionsCtrl = TextEditingController();
  final _noteCtrl = TextEditingController();
  final _picker = ImagePicker();

  RegionNode? _province;
  RegionNode? _city;
  double? _lat;
  double? _lng;
  late DateTime _startDate;
  DateTime? _endDate;
  bool _saving = false;
  bool _cityMissing = false;

  // 城市搜索
  Timer? _debounce;
  PlaceApi? _api;
  int _searchSeq = 0;
  String _query = '';
  List<PlaceCandidate> _results = const [];
  bool _searching = false;
  String? _searchError;
  bool _suppressSearch = false;

  // 定位 / 照片上传
  bool _locating = false;
  List<String> _photos = [];
  bool _uploadingPhoto = false;

  // v1.7 家庭共享：可见性与同行家人（member id 集合）。
  String _visibility = 'family';
  final Set<String> _companionMemberIds = <String>{};

  // v2.0 足迹多状态与交通方式（缺省：游玩 / 其他）。
  String _visitType = kTripVisitTypeDefault;
  String _transportMode = kTripTransportModeDefault;

  bool get _editing => widget.existing != null;

  String? get _myMemberId {
    final id = (widget.state.currentMember?['id'] ?? '').toString().trim();
    return id.isEmpty ? null : id;
  }

  /// 新行程默认是否家庭可见：读 memberSettings['home_json'].shareNewTripsByDefault，
  /// 缺省 true；JSON 坏 / 字段缺失 / 类型异常一律容错为 true。
  bool _shareNewTripsByDefault() {
    final raw = widget.state.memberSettings?['home_json'];
    dynamic v = raw;
    if (v is String) {
      final s = v.trim();
      if (s.isEmpty) return true;
      try {
        v = jsonDecode(s);
      } catch (_) {
        return true;
      }
    }
    if (v is! Map) return true;
    final flag = v['shareNewTripsByDefault'];
    if (flag == null) return true;
    if (flag is bool) return flag;
    if (flag is num) return flag != 0;
    final s = flag.toString().trim().toLowerCase();
    if (s == 'false' || s == '0' || s == 'no') return false;
    return true;
  }

  /// 可作为「同行家人」的候选：家庭成员中排除 owner 自己。
  List<Map<String, dynamic>> get _companionCandidates {
    final me = _myMemberId;
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final m in widget.state.familyMembers) {
      final id = (m['id'] ?? '').toString().trim();
      if (id.isEmpty || id == me || !seen.add(id)) continue;
      out.add(m);
    }
    return out;
  }

  static double? _toDouble(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.trim());
    return null;
  }

  String get _provinceShort {
    if (_province != null) return normalizeProvinceName(_province!.name);
    return '';
  }

  String get _cityLabel => _city == null ? '' : shortCityLabel(_city!.name);

  /// 搜索框里已有文字但还没选中城市时，用它提示；不改搜索框文本。
  bool get _queryUnpicked =>
      _city == null && _searchCtrl.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    final ex = widget.existing;
    final meta = decodeTripNotes((ex?['notes'] ?? '').toString());
    _titleCtrl.text = meta.title;
    _companionsCtrl.text = meta.companions;
    _noteCtrl.text = meta.notes;

    if (ex != null) {
      _visibility = tripVisibilityOf(ex);
      _companionMemberIds.addAll(parseCompanionIds(ex['companion_ids_json']));
      _visitType = tripVisitTypeOf(ex);
      _transportMode = tripTransportModeOf(ex);
    } else {
      _visibility = _shareNewTripsByDefault() ? 'family' : 'self';
      _visitType = kTripVisitTypeDefault;
      _transportMode = kTripTransportModeDefault;
    }

    final rawProv = (ex?['province'] ?? '').toString().trim().isNotEmpty
        ? (ex!['province'] ?? '').toString()
        : widget.initialProvince;
    _province = findProvinceNode(rawProv);
    if (_province == null && ex != null) {
      _province = findProvinceNode(tripCityName(ex));
    }
    _startDate = parseIsoDate(ex?['start_date']?.toString()) ?? DateTime.now();
    _endDate = parseIsoDate(ex?['end_date']?.toString());
    _lat = _toDouble(ex?['lat']);
    _lng = _toDouble(ex?['lng']);
    if (ex != null) {
      _photos = tripPhotoUrls(ex).toList();
      final cityRaw = tripCityName(ex);
      if (cityRaw.isNotEmpty) {
        _city = RegionNode('existing', cityRaw);
        _searchCtrl.text = shortCityLabel(cityRaw);
      }
    } else if (widget.initialCity.trim().isNotEmpty) {
      final rawCity = widget.initialCity.trim();
      final located = findChinaCity(rawCity, preferProvince: _provinceShort.isEmpty ? null : _provinceShort);
      final short = located?.city.name ?? shortCityLabel(rawCity);
      if (_province == null && located != null) _province = findProvinceNode(located.province);
      _city = RegionNode('preset', short);
      _lat ??= widget.initialLat ?? located?.city.lat;
      _lng ??= widget.initialLng ?? located?.city.lng;
      if (_lat == null || _lng == null) {
        final near = findChinaCity(short, preferProvince: _provinceShort.isEmpty ? null : _provinceShort)?.city;
        _lat ??= near?.lat;
        _lng ??= near?.lng;
      }
      _searchCtrl.text = shortCityLabel(short);
    } else if (widget.initialLat != null && widget.initialLng != null) {
      _lat = widget.initialLat;
      _lng = widget.initialLng;
    }
    _searchCtrl.addListener(_onQueryTextChanged);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _api?.dispose();
    _searchCtrl.dispose();
    _titleCtrl.dispose();
    _companionsCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 地点搜索
  // ---------------------------------------------------------------------------

  void _onQueryTextChanged() {
    if (_suppressSearch) return;
    final q = _searchCtrl.text.trim();
    _debounce?.cancel();
    _searchSeq++;
    // 改了搜索词但还没点选候选：清掉旧选择，避免「看着杭州、保存成成都」。
    final selected = _cityLabel;
    final stale = _city != null &&
        q.isNotEmpty &&
        selected.isNotEmpty &&
        shortCityLabel(q) != selected &&
        cityStem(q) != cityStem(selected);
    if (q.isEmpty) {
      setState(() {
        _query = '';
        _results = const [];
        _searching = false;
        _searchError = null;
      });
      return;
    }
    final local = _localCandidates(q);
    setState(() {
      _query = q;
      _results = local;
      _searching = true;
      _searchError = null;
      if (stale) {
        _city = null;
        _province = null;
        _lat = null;
        _lng = null;
      }
    });
    final seq = _searchSeq;
    // 防抖 380ms 再请求服务端，避免逐字打网络。
    _debounce = Timer(const Duration(milliseconds: 380), () => _remoteSearch(q, seq, local));
  }

  List<PlaceCandidate> _localCandidates(String q) {
    return searchLocalChinaCities(q, limit: 8)
        .map((item) => PlaceCandidate(
              name: item.city.name,
              province: item.province,
              country: '中国',
              lat: item.city.lat,
              lng: item.city.lng,
              featureCode: 'LOCAL',
              source: 'local',
            ))
        .toList();
  }

  Future<void> _remoteSearch(String q, int seq, List<PlaceCandidate> local) async {
    final api = _api ??= PlaceApi(widget.state.client);
    PlaceSearchResult res;
    try {
      res = await api.searchPlaces(q, limit: 8);
    } catch (e) {
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _searching = false;
        _searchError = local.isEmpty ? '联网搜索暂不可用，请检查网络后重试' : '联网搜索暂不可用，仅显示本地城市';
      });
      return;
    }
    if (!mounted || seq != _searchSeq) return;
    final merged = <PlaceCandidate>[...local];
    for (final c in res.items) {
      final dup = merged.any((m) =>
          cityStem(m.name) == cityStem(c.name) && (m.lat - c.lat).abs() < 0.08 && (m.lng - c.lng).abs() < 0.08);
      if (!dup) merged.add(c);
    }
    // 本地城市是实心圆点，联网结果（含景点 / 区县）附在后面。
    final localKeys = merged.take(local.length).toList();
    final extras = merged.skip(local.length).toList();
    setState(() {
      _searching = false;
      _results = [...localKeys, ...extras];
      _searchError = _results.isEmpty ? (res.error ?? '没有找到「$q」，换个城市名试试') : null;
    });
  }

  void _applyCandidate(PlaceCandidate c) {
    FocusScope.of(context).unfocus();
    _debounce?.cancel();
    _searchSeq++;
    final provRaw = c.province.trim().isNotEmpty ? c.province : (findChinaCity(c.name)?.province ?? '');
    final provShort = normalizeProvinceName(provRaw);
    final name = shortCityLabel(c.name);
    // 搜索框保留用户输入（定位填入的城市名也在这里），结果列表收起，只读的「城市」字段回填。
    final fillText = _searchCtrl.text.trim().isEmpty ? name : _searchCtrl.text.trim();
    if (_searchCtrl.text != fillText) {
      _suppressSearch = true;
      _searchCtrl.text = fillText;
      _suppressSearch = false;
    }
    setState(() {
      _lat = c.lat;
      _lng = c.lng;
      _province = findProvinceNode(provShort);
      _city = RegionNode('place', name);
      _query = '';
      _results = const [];
      _searching = false;
      _searchError = null;
      _cityMissing = false;
    });
  }

  /// 「使用当前定位」：只做搜索框快捷填充 —— 把定位城市名写回搜索框并回填只读城市字段。
  void _applyLocated({
    required double lat,
    required double lng,
    required String city,
    required String province,
  }) {
    _debounce?.cancel();
    _searchSeq++;
    final name = shortCityLabel(city);
    final prov = normalizeProvinceName(province);
    _suppressSearch = true;
    _searchCtrl.text = name;
    _searchCtrl.selection = TextSelection.collapsed(offset: name.length);
    _suppressSearch = false;
    setState(() {
      _lat = lat;
      _lng = lng;
      _province = findProvinceNode(prov);
      _city = RegionNode('located', name);
      _query = '';
      _results = const [];
      _searching = false;
      _searchError = null;
      _cityMissing = false;
    });
  }

  // ---------------------------------------------------------------------------
  // 定位（搜索框快捷填充）
  // ---------------------------------------------------------------------------

  Future<void> _useCurrentLocation() async {
    if (_locating || _saving) return;
    FocusScope.of(context).unfocus();
    setState(() => _locating = true);
    try {
      final fix = await const LocationService().requestLocation().timeout(const Duration(seconds: 22));
      final lat = fix.latitude;
      final lng = fix.longitude;
      var city = cleanLocatedCityLabel(fix.label);
      var province = '';
      // 反解补全省 / 市 / 区（失败不阻断，用 label + 最近城市兜底）。
      try {
        final rev = await widget.state.client
            .reverseGeocode(latitude: lat, longitude: lng)
            .timeout(const Duration(seconds: 12));
        final rp = (rev['province'] ?? '').toString().trim();
        final rc = (rev['city'] ?? '').toString().trim();
        final rd = (rev['district'] ?? '').toString().trim();
        if (rp.isNotEmpty) province = rp;
        if (rc.isNotEmpty) {
          city = shortCityLabel(rc);
        } else if (rd.isNotEmpty) {
          city = shortCityLabel(rd);
        } else if (province.isNotEmpty) {
          city = normalizeProvinceName(province);
        }
      } catch (_) {
        // 忽略：走下面的兜底逻辑
      }
      if (city.isEmpty || city == '当前位置') {
        final near = nearestChinaCity(lat, lng, maxKm: 120);
        if (near != null) {
          city = shortCityLabel(near.city.name);
          if (province.isEmpty) province = near.province;
        }
      }
      if (province.isEmpty) {
        final near = nearestChinaCity(lat, lng, maxKm: 160);
        if (near != null) province = near.province;
      }
      if (province.isEmpty) {
        final located = findChinaCity(city);
        if (located != null) province = located.province;
      }
      if (!mounted) return;
      if (city.isEmpty || city == '当前位置') {
        _snack('没能识别所在城市，请直接搜索城市名');
        return;
      }
      _applyLocated(lat: lat, lng: lng, city: city, province: province);
      final acc = fix.accuracy == null ? '' : '（精度 ±${fix.accuracy!.toStringAsFixed(0)}m）';
      _snack('已使用当前定位：${shortCityLabel(city)}$acc，已填入搜索框');
    } on LocationException catch (e) {
      if (mounted) _snack(e.userMessage);
    } on TimeoutException {
      if (mounted) _snack('定位超时：请到开阔处重试，或直接搜索城市');
    } catch (_) {
      if (mounted) _snack('定位失败：请直接搜索城市名');
    } finally {
      if (mounted) setState(() => _locating = false);
    }
  }

  // ---------------------------------------------------------------------------
  // 照片
  // ---------------------------------------------------------------------------

  Future<void> _choosePhotoSource() async {
    if (_uploadingPhoto || _photos.length >= _maxPhotos) return;
    FocusScope.of(context).unfocus();
    final cs = Theme.of(context).colorScheme;
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '添加旅行照片',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                ),
              ),
            ),
            ListTile(
              leading: Icon(Icons.photo_library_outlined, color: cs.primary),
              title: const Text('从相册选择'),
              subtitle: const Text('压缩到 1080px 后上传', style: TextStyle(fontSize: 11.5)),
              onTap: () => Navigator.of(ctx).pop(ImageSource.gallery),
            ),
            ListTile(
              leading: Icon(Icons.photo_camera_outlined, color: cs.primary),
              title: const Text('拍照'),
              subtitle: const Text('随手拍下眼前风景', style: TextStyle(fontSize: 11.5)),
              onTap: () => Navigator.of(ctx).pop(ImageSource.camera),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;
    await _addPhoto(source);
  }

  Future<void> _addPhoto(ImageSource source) async {
    if (_uploadingPhoto) return;
    if (_photos.length >= _maxPhotos) {
      _snack('每段旅程最多 $_maxPhotos 张照片');
      return;
    }
    XFile? file;
    try {
      file = await _picker.pickImage(
        source: source,
        maxWidth: 1080,
        maxHeight: 1080,
        imageQuality: 72,
      );
    } catch (e) {
      if (mounted) _snack('打开相册/相机失败：请检查应用权限后重试');
      return;
    }
    if (file == null || !mounted) return;
    setState(() => _uploadingPhoto = true);
    try {
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) throw '图片内容为空';
      final uploaded = await widget.state.client.uploadImage(base64Encode(bytes), mime: 'image/jpeg');
      final url = (uploaded['url'] ?? '').toString().trim();
      if (url.isEmpty) throw '服务端未返回图片地址';
      if (!mounted) return;
      setState(() => _photos = [..._photos, url]);
      _snack('照片已上传（${_photos.length}/$_maxPhotos）');
    } catch (e) {
      if (mounted) _snack('照片上传失败：$e');
    } finally {
      if (mounted) setState(() => _uploadingPhoto = false);
    }
  }

  void _removePhoto(int index) {
    if (_saving || index < 0 || index >= _photos.length) return;
    setState(() => _photos = [..._photos]..removeAt(index));
  }

  // ---------------------------------------------------------------------------
  // 日期 / 保存
  // ---------------------------------------------------------------------------

  /// 省市级联下拉选择：回填省份、城市、坐标并同步搜索框。
  void _applyRegionSelection(AppRegionSelection? sel) {
    if (_saving) return;
    final prov = (sel?.province ?? '').trim();
    final city = (sel?.city ?? '').trim();
    final provNode = findProvinceNode(prov);
    setState(() {
      _province = provNode;
      _cityMissing = false;
      if (city.isEmpty) {
        _city = null;
        _lat = null;
        _lng = null;
        return;
      }
      _city = RegionNode('region', city);
      final located = findChinaCity(city, preferProvince: prov.isEmpty ? null : prov);
      _lat = located?.city.lat;
      _lng = located?.city.lng;
      _suppressSearch = true;
      _searchCtrl.text = city;
      _searchCtrl.selection = TextSelection.collapsed(offset: city.length);
      _suppressSearch = false;
      _query = '';
      _results = const [];
      _searching = false;
      _searchError = null;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    if (_uploadingPhoto) {
      _snack('照片正在上传，请稍候再保存');
      return;
    }
    final cityName = _cityLabel;
    if (cityName.isEmpty) {
      setState(() => _cityMissing = true);
      _snack('请先搜索并选择城市');
      return;
    }
    final province = _provinceShort;
    setState(() {
      _saving = true;
      _cityMissing = false;
    });
    try {
      var lat = _lat;
      var lng = _lng;
      if (lat == null || lng == null) {
        final located = findChinaCity(cityName, preferProvince: province.isEmpty ? null : province);
        if (located != null) {
          lat = located.city.lat;
          lng = located.city.lng;
        } else {
          // 兼容更细的行政区（如县级市 / 区县）：沿用原有 Open-Meteo 地理编码兜底。
          try {
            final geo = await WeatherService.instance.geocode(cityName).timeout(const Duration(seconds: 4));
            if (geo != null) {
              lat = geo.lat;
              lng = geo.lon;
            }
          } catch (_) {
            // 坐标补全失败不阻断保存
          }
        }
      }
      final title = _titleCtrl.text.trim().isEmpty ? cityName : _titleCtrl.text.trim();
      final notes = encodeTripNotes(
        notes: _noteCtrl.text,
        title: title,
        companions: _companionsCtrl.text,
        cityName: cityName,
      );
      final ex = widget.existing;
      final id = (ex?['id'] ?? '').toString().isNotEmpty
          ? ex!['id'].toString()
          : 'trip-${DateTime.now().microsecondsSinceEpoch}';
      // v1.7：统一走 AppState.upsertLocalResource（乐观更新本地列表 + 缓存 + outbox），
      // 不再走 saveTripWithPhotos（那会绕过本地列表直接 syncAll）。
      final row = <String, dynamic>{
        'id': id,
        'city_name': cityName,
        'province': province,
        'start_date': _fmtDate(_startDate),
        'end_date': _endDate == null ? '' : _fmtDate(_endDate!),
        'notes': notes,
        'lat': lat,
        'lng': lng,
        'photo_urls_json': encodePhotoUrls(_photos),
        'visibility': _visibility == 'self' ? 'self' : 'family',
        'companion_ids_json': jsonEncode(
          _visibility == 'family' ? _companionMemberIds.toList(growable: false) : const <String>[],
        ),
        // v2.0 足迹多状态（六态）与航线交通方式（四态）。
        'visit_type': normalizeTripVisitType(_visitType),
        'transport_mode': normalizeTripTransportMode(_transportMode),
        // 编辑已有行程带乐观锁 rev（服务端版本不一致会返回 409 当前行）。
        if (ex != null) 'rev': (ex['rev'] as num?)?.toInt() ?? 1,
      };
      await widget.state.upsertLocalResource('trips', row);
      if (!mounted) return;
      _snack(_editing ? '已更新 $cityName 的足迹' : '已点亮 $cityName${province.isEmpty ? '' : ' · $province'}');
      Navigator.of(context).maybePop();
    } catch (e) {
      if (!mounted) return;
      _snack('保存失败：$e');
      setState(() => _saving = false);
    }
  }

  void _snack(String msg) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 3)));
  }

  // ---- v1.7 同行确认（本人回应邀请 / 隐藏名字 / 退出或重新加入同行）----------

  /// 当前成员在该行程上的有效状态：无行/已软删 → owner 视为 confirmed（owner 天然参与），
  /// 非 owner 视为未参与（''）；其余 offered / declined / confirmed 原样返回。
  String _myParticipationStatus(String tripId, String memberId, {required bool isOwner}) {
    if (tripId.isEmpty || memberId.isEmpty) return '';
    final row = widget.state.tripParticipantRow(tripId, memberId);
    var gone = row == null;
    if (!gone) {
      final del = (row['deleted_at'] ?? '').toString().trim();
      gone = del.isNotEmpty && del != '0' && del != 'null';
    }
    if (gone) return isOwner ? kTripParticipantConfirmed : '';
    return normalizeTripParticipantStatus(row?['status']);
  }

  String _memberNameById(String id) {
    if (id.isEmpty) return '';
    for (final m in widget.state.familyMembers) {
      if ((m['id'] ?? '').toString().trim() == id) {
        return memberDisplayName(m, fallback: '家人');
      }
    }
    return '家人';
  }

  /// 同行确认操作统一入口：等结果（含离线排队 / 4xx 回滚 / 409 冲突刷新）并提示。
  Future<void> _runParticipation(
    Future<TripParticipantWriteResult> Function() action,
    String fallback,
  ) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final res = await action();
      if (!mounted) return;
      final msg = res.message ?? '';
      _snack(msg.isNotEmpty ? msg : (res.ok ? fallback : '操作未完成，请稍后重试'));
    } catch (e) {
      if (mounted) _snack('$fallback失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 编辑已有（非 legacy）家庭行程时显示：回应邀请、隐藏名字、退出/重新加入同行。
  Widget _buildParticipationSection(ColorScheme cs) {
    final ex = widget.existing;
    final me = _myMemberId;
    if (ex == null || me == null) return const SizedBox.shrink();
    final rowId = tripRowId(ex);
    if (rowId.isEmpty || isLegacyTrip(ex)) return const SizedBox.shrink();
    final ownerId = tripOwnerIdOf(ex);
    final isOwner = ownerId == me;
    final status = _myParticipationStatus(rowId, me, isOwner: isOwner);
    if (status.isEmpty) return const SizedBox.shrink();
    final children = <Widget>[];
    if (status == kTripParticipantOffered) {
      final ownerName = _memberNameById(ownerId);
      children.add(Text(
        isOwner ? '你被邀请一起参加这段行程' : '$ownerName 邀请你一起参加这段行程，确认后才会出现在同行人里',
        key: const ValueKey('travel-editor-participation-hint'),
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ));
      children.add(const SizedBox(height: 6));
      children.add(Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          FilledButton(
            key: const ValueKey('travel-editor-accept'),
            onPressed: _saving
                ? null
                : () => _runParticipation(
                      () => widget.state.respondToTripInvitation(rowId, accept: true),
                      '已确认参加',
                    ),
            child: const Text('确认参加'),
          ),
          OutlinedButton(
            key: const ValueKey('travel-editor-decline'),
            onPressed: _saving
                ? null
                : () => _runParticipation(
                      () => widget.state.respondToTripInvitation(rowId, accept: false),
                      '已回复：不参加',
                    ),
            child: const Text('不接受'),
          ),
        ],
      ));
    } else if (status == kTripParticipantDeclined) {
      children.add(Text(
        '你已退出这次同行，行程仍保留在你的足迹里',
        key: const ValueKey('travel-editor-participation-hint'),
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ));
      children.add(Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          key: const ValueKey('travel-editor-rejoin'),
          onPressed: _saving
              ? null
              : () => _runParticipation(
                    () => widget.state.respondToTripInvitation(rowId, accept: true),
                    '重新加入同行',
                  ),
          child: const Text('重新加入同行'),
        ),
      ));
    } else {
      if (!isOwner) {
        final hidden = widget.state.isTripCompanionHidden(rowId);
        children.add(FilterChip(
          key: const ValueKey('travel-editor-hide-me'),
          avatar: Icon(hidden ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 16),
          label: const Text('在同行名单中隐藏我的名字'),
          selected: hidden,
          onSelected: _saving
              ? null
              : (on) => _runParticipation(
                    () => widget.state.setTripCompanionHidden(rowId, on),
                    on ? '已隐藏名字' : '已显示名字',
                  ),
        ));
        children.add(const SizedBox(height: 4));
      }
      children.add(Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          key: const ValueKey('travel-editor-leave'),
          onPressed: _saving
              ? null
              : () => _runParticipation(
                    () => widget.state.leaveTripCompanionship(rowId),
                    isOwner ? '已退出同行，行程仍保留' : '已退出这次同行',
                  ),
          child: Text(isOwner ? '退出同行（保留行程）' : '退出这次同行'),
        ),
      ));
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const _FieldLabel(text: '同行确认', hint: '只有本人确认后，才会被算作同行人'),
          ...children,
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  InputDecoration _inputDecoration(BuildContext context, {required String hint, IconData? prefixIcon}) {
    final cs = Theme.of(context).colorScheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(kRadiusControl),
      borderSide: BorderSide(color: kCardBorder(cs)),
    );
    final focused = OutlineInputBorder(
      borderRadius: BorderRadius.circular(kRadiusControl),
      borderSide: BorderSide(color: cs.primary, width: 1.4),
    );
    return InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
      isDense: true,
      filled: true,
      fillColor: cs.surface,
      prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 38),
      prefixIcon: prefixIcon == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(left: 12, right: 6),
              child: Icon(prefixIcon, size: 19, color: cs.onSurfaceVariant),
            ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
      border: border,
      enabledBorder: border,
      disabledBorder: border,
      focusedBorder: focused,
      errorBorder: border,
      focusedErrorBorder: focused,
      errorStyle: const TextStyle(fontSize: 11.5, height: 1.2),
      errorMaxLines: 2,
    );
  }

  Widget _buildSheetHeader(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _editing ? '编辑足迹' : '点亮足迹',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: cs.onSurface),
                ),
              ),
              if (!_editing)
                TextButton.icon(
                  key: const ValueKey('travel-editor-import-sms'),
                  onPressed: _saving
                      ? null
                      : () {
                          final nav = Navigator.of(context);
                          nav.pop();
                          nav.push<void>(
                            MaterialPageRoute<void>(
                              builder: (_) => TripImportPage(state: widget.state),
                            ),
                          );
                        },
                  icon: const Icon(Icons.sms_outlined, size: 15),
                  label: const Text('短信导入'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            _editing ? '修改后保存，地图与时间轴会同步更新' : '搜索城市、填日期、传照片，保存即点亮',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchField(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return TextField(
      key: const ValueKey('travel-editor-search'),
      controller: _searchCtrl,
      enabled: !_saving,
      textInputAction: TextInputAction.search,
      onSubmitted: (_) {
        final q = _searchCtrl.text.trim();
        if (q.isEmpty) return;
        _debounce?.cancel();
        final seq = ++_searchSeq;
        setState(() {
          _searching = true;
          _searchError = null;
        });
        _remoteSearch(q, seq, _localCandidates(q));
      },
      decoration: _inputDecoration(context, hint: '搜索城市，如成都', prefixIcon: Icons.search_rounded).copyWith(
        suffixIconConstraints: const BoxConstraints(minHeight: 38),
        suffixIcon: Padding(
          padding: const EdgeInsets.only(right: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_searchCtrl.text.isNotEmpty)
                IconButton(
                  key: const ValueKey('travel-editor-search-clear'),
                  tooltip: '清空搜索',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 30, height: 34),
                  padding: EdgeInsets.zero,
                  onPressed: _saving ? null : _searchCtrl.clear,
                  icon: Icon(Icons.close_rounded, size: 18, color: cs.onSurfaceVariant),
                ),
              TextButton.icon(
                key: const ValueKey('travel-editor-locate'),
                onPressed: _locating || _saving ? null : _useCurrentLocation,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                  textStyle: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
                ),
                icon: _locating
                    ? const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.8))
                    : const Icon(Icons.my_location_rounded, size: 14),
                label: Text(_locating ? '定位中' : '使用当前定位'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResultTile(BuildContext context, int index) {
    final cs = Theme.of(context).colorScheme;
    final c = _results[index];
    final name = shortCityLabel(c.name);
    final sub = c.subtitle.trim();
    return InkWell(
      key: ValueKey('travel-editor-result-$index'),
      onTap: _saving ? null : () => _applyCandidate(c),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.08),
                shape: BoxShape.circle,
              ),
              child: Icon(
                c.source == 'local' ? Icons.location_city_rounded : Icons.place_outlined,
                size: 16,
                color: cs.primary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, height: 1.25, fontWeight: FontWeight.w600, color: cs.onSurface),
                  ),
                  if (sub.isNotEmpty) ...[
                    const SizedBox(height: 1),
                    Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, height: 1.25, color: cs.onSurfaceVariant),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(Icons.add_circle_outline_rounded, size: 17, color: cs.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchFeedback(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_results.isNotEmpty) {
      return Container(
        constraints: const BoxConstraints(maxHeight: 228),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(kRadiusControl),
          border: Border.all(color: kCardBorder(cs)),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: ListView.separated(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            itemCount: _results.length,
            separatorBuilder: (_, _) => Divider(height: 1, thickness: 1, color: kCardBorder(cs)),
            itemBuilder: _buildResultTile,
          ),
        ),
      );
    }
    final text = _searching ? '正在搜索「$_query」…' : (_searchError ?? '');
    if (text.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 2, left: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_searching) ...[
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: SizedBox(width: 11, height: 11, child: CircularProgressIndicator(strokeWidth: 1.6, color: cs.primary)),
            ),
            const SizedBox(width: 6),
          ],
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 11.5, height: 1.35, color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final editing = _editing;
    final now = DateTime.now();
    final lastDate = DateTime(now.year + 2, 12, 31);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.sheetHeader) _buildSheetHeader(context),
        _FieldLabel(text: '城市', required: true),
        _buildSearchField(context),
        const SizedBox(height: 6),
        _buildSearchFeedback(context),
        const SizedBox(height: 6),
        AppRegionCascadeField(
          provinceKey: const ValueKey('travel-editor-province'),
          cityKey: const ValueKey('travel-editor-city-dropdown'),
          province: _provinceShort,
          city: _cityLabel,
          enabled: !_saving,
          onChanged: _applyRegionSelection,
        ),
        const SizedBox(height: 6),
        _ReadOnlyField(
          key: const ValueKey('travel-editor-city'),
          icon: Icons.location_city_rounded,
          label: '已选城市（必填）',
          value: _cityLabel.isEmpty
              ? (_queryUnpicked ? '请从上方搜索结果中点选城市' : '还没有选择城市，先在上方搜索或选择省市')
              : '$_cityLabel${_provinceShort.isEmpty ? '' : ' · $_provinceShort'}',
          muted: _cityLabel.isEmpty,
          error: _cityMissing && _cityLabel.isEmpty ? '请先搜索并选择城市' : null,
        ),
        const SizedBox(height: 12),
        const _FieldLabel(text: '行程标题', hint: '选填，默认使用城市名'),
        TextField(
          key: const ValueKey('travel-editor-title'),
          controller: _titleCtrl,
          enabled: !_saving,
          textInputAction: TextInputAction.next,
          maxLength: 40,
          style: const TextStyle(fontSize: 14),
          decoration: _inputDecoration(
            context,
            hint: _cityLabel.isEmpty ? '例如：成都亲子三日' : '不填则默认使用「$_cityLabel」',
            prefixIcon: Icons.edit_outlined,
          ).copyWith(counterText: ''),
        ),
        const SizedBox(height: 12),
        const _FieldLabel(text: '起止日期'),
        Row(
          children: [
            Expanded(
              child: AppDatePickerField(
                key: const ValueKey('travel-editor-start-date'),
                label: '出发日期',
                value: _fmtDate(_startDate),
                clearable: false,
                firstDate: DateTime(1950),
                lastDate: lastDate,
                prefixIcon: Icons.flight_takeoff_rounded,
                onChanged: _saving
                    ? (_) {}
                    : (v) {
                        final d = appParseYmd(v);
                        if (d == null) return;
                        setState(() {
                          _startDate = d;
                          if (_endDate != null && _endDate!.isBefore(d)) {
                            _endDate = null;
                          }
                        });
                      },
              ),
            ),
            const SizedBox(width: kGapItem),
            Expanded(
              child: AppDatePickerField(
                key: const ValueKey('travel-editor-end-date'),
                label: '返程日期',
                value: _endDate == null ? null : _fmtDate(_endDate!),
                hint: '未设置',
                clearable: !_saving,
                firstDate: DateTime(1950),
                lastDate: lastDate,
                prefixIcon: Icons.flight_land_rounded,
                onChanged: _saving
                    ? (_) {}
                    : (v) {
                        if (v == null) {
                          setState(() => _endDate = null);
                          return;
                        }
                        final d = appParseYmd(v);
                        if (d == null) return;
                        setState(() {
                          _endDate = d.isBefore(_startDate) ? _startDate : d;
                        });
                      },
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const _FieldLabel(text: '出行类型', hint: '默认游玩，六态区分足迹颜色'),
        Wrap(
          key: const ValueKey('trip-visit-type'),
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final type in kTripVisitTypes)
              ChoiceChip(
                key: ValueKey('trip-visit-type-$type'),
                label: Text(visitTypeLabel(type)),
                selected: _visitType == type,
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                labelStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                onSelected: _saving ? null : (_) => setState(() => _visitType = type),
              ),
          ],
        ),
        const SizedBox(height: 12),
        const _FieldLabel(text: '交通方式', hint: '用于年度航线样式'),
        Wrap(
          key: const ValueKey('trip-transport-mode'),
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final mode in kTripTransportModes)
              ChoiceChip(
                key: ValueKey('trip-transport-mode-$mode'),
                label: Text(transportModeLabel(mode)),
                selected: _transportMode == mode,
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                labelStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                onSelected: _saving ? null : (_) => setState(() => _transportMode = mode),
              ),
          ],
        ),
        const SizedBox(height: 12),
        const _FieldLabel(text: '可见性', hint: '家庭可见时家人才能看到这段行程'),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            ChoiceChip(
              key: const ValueKey('travel-editor-visibility-family'),
              avatar: const Icon(Icons.family_restroom_outlined, size: 16),
              label: const Text('家庭可见'),
              selected: _visibility == 'family',
              onSelected: _saving ? null : (_) => setState(() => _visibility = 'family'),
            ),
            ChoiceChip(
              key: const ValueKey('travel-editor-visibility-self'),
              avatar: const Icon(Icons.lock_outline, size: 16),
              label: const Text('仅自己'),
              selected: _visibility == 'self',
              onSelected: _saving ? null : (_) => setState(() => _visibility = 'self'),
            ),
          ],
        ),
        if (_visibility == 'family') ...[
          const SizedBox(height: 12),
          const _FieldLabel(text: '同行家人', hint: '选填，会一起计入共同足迹'),
          Builder(builder: (context) {
            final candidates = _companionCandidates;
            if (candidates.isEmpty) {
              return Text(
                '还没有其他家庭成员可以选',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              );
            }
            // 已选中但对方还没确认（participants 行仍是 offered）的家人：只算邀请，不算同行。
            final ex = widget.existing;
            final rowId = ex == null ? '' : tripRowId(ex);
            final pendingNames = <String>[];
            if (rowId.isNotEmpty) {
              for (final m in candidates) {
                final mid = (m['id'] ?? '').toString().trim();
                if (!_companionMemberIds.contains(mid)) continue;
                final r = widget.state.tripParticipantRow(rowId, mid);
                if (r == null) continue;
                final del = (r['deleted_at'] ?? '').toString().trim();
                if (del.isNotEmpty && del != '0' && del != 'null') continue;
                if (normalizeTripParticipantStatus(r['status']) == kTripParticipantOffered) {
                  pendingNames.add(memberDisplayName(m));
                }
              }
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final m in candidates)
                      Builder(builder: (_) {
                        final mid = (m['id'] ?? '').toString().trim();
                        final name = memberDisplayName(m);
                        return FilterChip(
                          key: ValueKey('travel-editor-companion-$mid'),
                          avatar: CircleAvatar(
                            radius: 9,
                            backgroundColor: memberAvatarColor(name),
                            child: Text(
                              name.isEmpty ? '?' : name.characters.first,
                              style: const TextStyle(
                                fontSize: 9,
                                color: Colors.white,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          label: Text(name),
                          selected: _companionMemberIds.contains(mid),
                          onSelected: _saving
                              ? null
                              : (on) => setState(() {
                                    if (on) {
                                      _companionMemberIds.add(mid);
                                    } else {
                                      _companionMemberIds.remove(mid);
                                    }
                                  }),
                        );
                      }),
                  ],
                ),
                if (pendingNames.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '已邀请、等待对方确认：${pendingNames.join('、')}（确认前不计入同行人）',
                      key: const ValueKey('travel-editor-pending-hint'),
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                  ),
              ],
            );
          }),
          _buildParticipationSection(cs),
        ],
        const SizedBox(height: 12),
        const _FieldLabel(text: '照片', hint: '选填，最多 $_maxPhotos 张'),
        _PhotoGrid(
          photos: _photos,
          uploading: _uploadingPhoto,
          client: widget.state.client,
          onAdd: _saving || _uploadingPhoto ? null : _choosePhotoSource,
          onRemove: _saving ? null : _removePhoto,
        ),
        const SizedBox(height: 12),
        const _FieldLabel(text: '同行人', hint: '选填'),
        TextField(
          key: const ValueKey('travel-editor-companions'),
          controller: _companionsCtrl,
          enabled: !_saving,
          textInputAction: TextInputAction.next,
          maxLength: 60,
          style: const TextStyle(fontSize: 14),
          decoration: _inputDecoration(
            context,
            hint: '例如：爸爸、妈妈、小满',
            prefixIcon: Icons.group_outlined,
          ).copyWith(counterText: ''),
        ),
        const SizedBox(height: 12),
        const _FieldLabel(text: '备注', hint: '选填'),
        TextField(
          key: const ValueKey('travel-editor-notes'),
          controller: _noteCtrl,
          enabled: !_saving,
          minLines: 3,
          maxLines: 6,
          maxLength: 500,
          textInputAction: TextInputAction.newline,
          style: const TextStyle(fontSize: 14, height: 1.4),
          decoration: _inputDecoration(context, hint: '途中的小故事、想记住的瞬间').copyWith(counterText: ''),
        ),
        const SizedBox(height: 18),
        SizedBox(
          height: 48,
          child: FilledButton(
            key: const ValueKey('travel-editor-save'),
            onPressed: _saving || _uploadingPhoto ? null : _save,
            style: FilledButton.styleFrom(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(kRadiusControl)),
              textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            child: _saving
                ? const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      SizedBox(width: 8),
                      Text('保存中…'),
                    ],
                  )
                : const Text('保存足迹'),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          editing ? '保存后，这座城市与时间轴里的记录会同步更新。' : '保存后会点亮这座城市，并出现在足迹时间轴里。',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 11.5, height: 1.35, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final body = _buildBody(context);
    if (widget.sheetHeader) {
      // 旧底部弹层：外层已限高，这里只负责滚动。
      return SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + bottomInset),
        child: body,
      );
    }
    return SingleChildScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.fromLTRB(kGapPage + 4, 10, kGapPage + 4, 24 + bottomInset),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: body,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 表单小部件
// ---------------------------------------------------------------------------

class _FieldLabel extends StatelessWidget {
  const _FieldLabel({required this.text, this.hint, this.required = false});

  final String text;
  final String? hint;
  final bool required;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(left: 2, top: 2, bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text(
            text,
            style: TextStyle(fontSize: 12.5, height: 1.2, fontWeight: FontWeight.w700, color: cs.onSurface),
          ),
          if (required)
            Padding(
              padding: const EdgeInsets.only(left: 3),
              child: Text(
                '*',
                style: TextStyle(fontSize: 12.5, height: 1.2, fontWeight: FontWeight.w700, color: cs.error),
              ),
            ),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Text(
                hint!,
                style: TextStyle(fontSize: 11, height: 1.2, color: cs.onSurfaceVariant),
              ),
            ),
        ],
      ),
    );
  }
}

/// 只读回填字段：城市（必填）用。
class _ReadOnlyField extends StatelessWidget {
  const _ReadOnlyField({
    super.key,
    required this.label,
    required this.value,
    this.icon,
    this.muted = false,
    this.error,
  });

  final String label;
  final String value;
  final IconData? icon;
  final bool muted;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final borderColor = error != null ? kDanger : kCardBorder(cs);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          constraints: const BoxConstraints(minHeight: 46),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: muted ? cs.onSurface.withValues(alpha: 0.03) : cs.primary.withValues(alpha: 0.05),
            borderRadius: BorderRadius.circular(kRadiusControl),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 18, color: muted ? cs.onSurfaceVariant : cs.primary),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.2,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.25,
                        fontWeight: muted ? FontWeight.w500 : FontWeight.w700,
                        color: muted ? cs.onSurfaceVariant : cs.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
              if (!muted)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Icon(Icons.check_circle_rounded, size: 17, color: cs.primary),
                ),
            ],
          ),
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 3),
            child: Text(error!, style: const TextStyle(fontSize: 11.5, color: kDanger)),
          ),
      ],
    );
  }
}

/// 照片区：空态 3 个占位 tile（首格「添加照片」）；有照片后展示缩略图 + 追加 tile（≤6 张）。
class _PhotoGrid extends StatelessWidget {
  const _PhotoGrid({
    required this.photos,
    required this.uploading,
    required this.client,
    this.onAdd,
    this.onRemove,
  });

  final List<String> photos;
  final bool uploading;
  final LifeOsApiClient client;
  final VoidCallback? onAdd;
  final void Function(int index)? onRemove;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = kGapItem;
        final tile = math.min((constraints.maxWidth - gap * 2) / 3, 116.0);
        final tiles = <Widget>[];
        if (photos.isEmpty) {
          tiles.add(_PhotoAddTile(size: tile, onTap: onAdd, first: true));
          tiles.add(_PhotoPlaceholderTile(size: tile, icon: Icons.photo_outlined));
          tiles.add(_PhotoPlaceholderTile(size: tile, icon: Icons.photo_outlined));
        } else {
          for (var i = 0; i < photos.length; i++) {
            tiles.add(_PhotoThumb(
              key: ValueKey('travel-editor-photo-$i'),
              url: photos[i],
              client: client,
              size: tile,
              onRemove: onRemove == null ? null : () => onRemove!(i),
            ));
          }
          if (photos.length < _maxPhotos) {
            tiles.add(
              uploading
                  ? _PhotoPlaceholderTile(size: tile, icon: Icons.hourglass_top_rounded, label: '上传中…')
                  : _PhotoAddTile(size: tile, onTap: onAdd),
            );
          }
        }
        return Wrap(spacing: gap, runSpacing: gap, children: tiles);
      },
    );
  }
}

class _PhotoAddTile extends StatelessWidget {
  const _PhotoAddTile({required this.size, this.onTap, this.first = false});

  final double size;
  final VoidCallback? onTap;

  /// 空态首格：更高、带「添加照片」文案；追加格更紧凑。
  final bool first;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _DashedRRectPainter(
          color: enabled ? cs.primary.withValues(alpha: 0.55) : kCardBorder(cs),
          radius: kRadiusControl,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: first ? const ValueKey('travel-editor-add-photo') : null,
            onTap: onTap,
            borderRadius: BorderRadius.circular(kRadiusControl),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.add_a_photo_outlined,
                    size: first ? 22 : 20,
                    color: enabled ? cs.primary : cs.onSurfaceVariant,
                  ),
                  const SizedBox(height: 5),
                  Text(
                    first ? '添加照片' : '添加',
                    style: TextStyle(
                      fontSize: first ? 12 : 11.5,
                      fontWeight: FontWeight.w600,
                      color: enabled ? cs.primary : cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PhotoPlaceholderTile extends StatelessWidget {
  const _PhotoPlaceholderTile({required this.size, required this.icon, this.label});

  final double size;
  final IconData icon;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.02),
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      child: CustomPaint(
        painter: _DashedRRectPainter(color: kCardBorder(cs), radius: kRadiusControl),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 20, color: cs.onSurfaceVariant.withValues(alpha: 0.4)),
              if (label != null) ...[
                const SizedBox(height: 4),
                Text(label!, style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PhotoThumb extends StatelessWidget {
  const _PhotoThumb({
    super.key,
    required this.url,
    required this.client,
    required this.size,
    this.onRemove,
  });

  final String url;
  final LifeOsApiClient client;
  final double size;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(kRadiusControl),
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(
          fit: StackFit.expand,
          children: [
            PlaceImage(url: url, client: client, fit: BoxFit.cover),
            if (onRemove != null)
              Positioned(
                top: 3,
                right: 3,
                child: Material(
                  color: Colors.black.withValues(alpha: 0.55),
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: onRemove,
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close_rounded, size: 14, color: Colors.white),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter({required this.color, this.radius = kRadiusControl});

  final Color color;
  final double radius;

  static const double _dash = 5;
  static const double _gap = 4;
  static const double _strokeWidth = 1.2;

  @override
  void paint(Canvas canvas, Size size) {
    const inset = _strokeWidth / 2;
    final rect = Rect.fromLTRB(inset, inset, size.width - inset, size.height - inset);
    final path = Path()..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(radius)));
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = _strokeWidth
      ..strokeCap = StrokeCap.round
      ..color = color;
    for (final metric in path.computeMetrics()) {
      var d = 0.0;
      while (d < metric.length) {
        final next = math.min(d + _dash, metric.length);
        canvas.drawPath(metric.extractPath(d, next), paint);
        d = next + _gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedRRectPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}
