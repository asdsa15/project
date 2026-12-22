// 家庭足迹地图（1.4.6 升级版）。
//
// 参考成熟旅行足迹产品（高德/马蜂窝「点亮城市 / 足迹地图」、Wanderlog 的 travel map + pinboard）：
// 1. 离线矢量中国地图（Canvas 矢量绘制省界 + 动态省/市标签），支持双指缩放、拖拽、双击放大、
//    +/- 按钮、重置视图与「适配已点亮城市」，放大后露出地级市/热门旅游城市点位；
// 2. 年度时间线筛选：按年份看脚印，点亮省份用按旅程数量与最近一年区分的渐变着色；
// 3. 点省份 → 该省内置城市 chips / 城市选择弹层；点已点亮城市 → 城市足迹与照片弹层
//    （我的旅行记录、上传照片横滑、可点大图、联网代表图 + 来源标注与降级占位）；
// 4. 新增/编辑足迹支持照片与定位（trip_editor_sheet.dart / place_map_picker.dart）。
//
// 地图零 API Key、零网络依赖；只有「联网搜图」会请求自家服务端 /api/place-photo（失败静默占位）。

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/china_cities.dart';
import '../utils/china_geo.dart';
import '../utils/footprint.dart';
import '../utils/travel_labels.dart';
import 'common/common.dart';
import 'map_camera.dart';
import 'place_city_sheet.dart';
import 'place_photo.dart';
import 'place_services.dart';
import 'trip_editor_sheet.dart';

const _kTeal = Color(0xFF0F766E);
const _kInk = Color(0xFF0F172A);

class TravelMapView extends StatefulWidget {
  final List<Map<String, dynamic>> trips;
  final ValueChanged<String>? onTapProvince;
  final ValueChanged<String>? onDeleteTrip;
  final ValueChanged<Map<String, dynamic>>? onEditTrip;
  final VoidCallback? onAddTrip;

  /// 传入后启用 1.4.6 的完整联动：点省份选城市、点城市看照片/足迹弹层、
  /// 添加/编辑预填城市与坐标、行程卡片展示上传照片缩略图。
  /// 不传时保持纯展示 + 回调模式（既有单测/嵌入场景）。
  final AppState? state;

  const TravelMapView({
    super.key,
    required this.trips,
    this.onTapProvince,
    this.onDeleteTrip,
    this.onEditTrip,
    this.onAddTrip,
    this.state,
  });

  @override
  State<TravelMapView> createState() => _TravelMapViewState();
}

class _TravelMapViewState extends State<TravelMapView> {
  ChinaGeoData? _geo;
  bool _geoFailed = false;
  int? _yearFilter;
  String? _selectedProvince;

  @override
  void initState() {
    super.initState();
    widget.state?.addListener(_onStateChanged);
    _loadGeo();
  }

  @override
  void didUpdateWidget(covariant TravelMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state?.removeListener(_onStateChanged);
      widget.state?.addListener(_onStateChanged);
    }
  }

  @override
  void dispose() {
    widget.state?.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (mounted) setState(() {});
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _loadGeo() async {
    if (_geo != null) return;
    setState(() => _geoFailed = false);
    try {
      final data = await loadChinaGeoData();
      if (!mounted) return;
      setState(() {
        _geo = data;
        _geoFailed = data.provinces.isEmpty;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _geoFailed = true);
    }
  }

  /// 当前视图范围内的行程：只认调用方传入的 [widget.trips]（调用方已按视图/分人
  /// 口径过滤，如足迹页传入 `deriveTripScope(...).occurredTrips`）。不再回读
  /// `state.trips` 全量，否则统计/时间线/城市弹层会把范围外的行程混进来。
  List<Map<String, dynamic>> get _scopedTrips => widget.trips;

  /// 在 [_scopedTrips] 上叠加当前年度筛选；所选年份已无记录时回退到全部年份，
  /// 与年度时间线高亮的「全部年份」保持一致。
  List<Map<String, dynamic>> _filteredTrips() {
    final allTrips = _scopedTrips;
    final activeYear = (_yearFilter != null &&
            allTrips.any((t) => parseIsoDate((t['start_date'] ?? '').toString())?.year == _yearFilter))
        ? _yearFilter
        : null;
    if (activeYear == null) return allTrips;
    return allTrips
        .where((t) => parseIsoDate((t['start_date'] ?? '').toString())?.year == activeYear)
        .toList();
  }
  List<String> get _knownShortNames => _geo?.shortNames ?? const <String>[];

  // ---------------------------------------------------------------------------
  // 数据聚合（纯计算）
  // ---------------------------------------------------------------------------

  /// 把旅行记录聚合成「已点亮城市」标记：同城多条旅程合并，附带照片与最近出行信息。
  Map<String, _CityAgg> _aggregateCities(List<Map<String, dynamic>> trips) =>
      _aggregateCityTrips(trips, geo: _geo, known: _knownShortNames);

  static bool _isRecentTrip(Map<String, dynamic> trip) {
    final start = parseIsoDate((trip['start_date'] ?? '').toString());
    if (start == null) return false;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final diff = today.difference(start).inDays;
    return diff >= -1 && diff <= 366;
  }

  // ---------------------------------------------------------------------------
  // 交互
  // ---------------------------------------------------------------------------

  Future<void> _openCity(String cityName, String provinceShort, {double? lat, double? lng}) async {
    final state = widget.state;
    if (state == null) return;
    final city = cityName.trim().isEmpty ? provinceShort : cityName.trim();
    if (city.isEmpty) return;
    await showCityFootprintSheet(
      context,
      state: state,
      cityName: city,
      provinceShort: provinceShort,
      knownShortNames: _knownShortNames,
      onChanged: _refresh,
      onAddTrip: () => _openEditor(province: provinceShort, cityName: city, lat: lat, lng: lng),
      onEditTrip: (trip) => _openEditor(existing: trip),
    );
    _refresh();
  }

  Future<void> _openEditor({
    String province = '',
    String cityName = '',
    double? lat,
    double? lng,
    Map<String, dynamic>? existing,
  }) async {
    final state = widget.state;
    if (state == null) {
      widget.onAddTrip?.call();
      return;
    }
    await showTripEditorSheet(
      context,
      state,
      initialProvince: province,
      initialCity: cityName,
      initialLat: lat,
      initialLng: lng,
      existing: existing,
    );
    _refresh();
  }

  Future<void> _handleProvinceTap(String shortName) async {
    // 点省份：地图下方就近展开该省「重点城市 chips」（不弹模态层，方便连续点选 / 双击放大）。
    setState(() => _selectedProvince = shortName);
    if (widget.state == null) {
      // 兼容旧调用方（未传 state）：只用回调，由页面决定后续动作。
      widget.onTapProvince?.call(shortName);
    }
  }

  Future<void> _handleCityTap(_CityAgg city) async {
    if (widget.state == null) return;
    await _openCity(
      city.name,
      city.province,
      lat: city.hasCoords ? city.lat : null,
      lng: city.hasCoords ? city.lon : null,
    );
  }

  Future<void> _openFullMap() async {
    final picked = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => _FullMapPage(
          // 全屏地图只展示当前视图范围（含年度筛选）内的行程，与主视图统计一致。
          trips: _filteredTrips(),
          state: widget.state,
          geo: _geo,
          onCityTap: _handleCityTap,
        ),
      ),
    );
    if (!mounted) return;
    if (picked != null && picked.isNotEmpty) {
      await _handleProvinceTap(picked);
    }
  }

  Future<void> _confirmDelete(Map<String, dynamic> trip) async {
    final city = tripCityName(trip);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除这条足迹？'),
        content: Text('删除「$city」后，地图上的点亮会同步撤销，家庭成员都会看到。'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFDC2626), foregroundColor: Colors.white),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    widget.onDeleteTrip?.call((trip['id'] ?? '').toString());
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已删除「$city」的足迹')));
    _refresh();
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final allTrips = _scopedTrips;
    final known = _knownShortNames;
    final geo = _geo;

    // 年度时间线
    final yearCounts = <int, int>{};
    for (final t in allTrips) {
      final d = parseIsoDate((t['start_date'] ?? '').toString());
      if (d != null) yearCounts[d.year] = (yearCounts[d.year] ?? 0) + 1;
    }
    final years = yearCounts.keys.toList()..sort((a, b) => b.compareTo(a));
    final activeYear = (_yearFilter != null && yearCounts.containsKey(_yearFilter)) ? _yearFilter : null;
    final filtered = _filteredTrips();

    final summary = summarizeTrips(filtered, known);
    final aggs = _aggregateCities(filtered);
    final provinceCounts = <String, int>{};
    final recentProvinces = <String>{};
    for (final t in filtered) {
      final p = tripProvinceShort(t, knownShortNames: known);
      if (p.isEmpty) continue;
      provinceCounts[p] = (provinceCounts[p] ?? 0) + 1;
      if (_isRecentTrip(t)) recentProvinces.add(p);
    }
    final cityList = aggs.values.toList();
    // 「适配已点亮城市」的经纬度点集：优先真实城市点，没有时退回点亮省份中心。
    final fitPoints = <Offset>[
      for (final c in cityList)
        if (c.hasCoords) Offset(c.lon, c.lat),
      if (cityList.every((c) => !c.hasCoords))
        for (final short in summary.litProvinces)
          if (geo?.byShortName(short) != null) geo!.byShortName(short)!.centerLonLat,
    ];

    final showEdit = widget.onEditTrip != null || widget.state != null;
    final canDelete = widget.onDeleteTrip != null || widget.state != null;

    // 首页卡片高度随记录数增长：整块可纵向滚动，避免在小屏 / 记录较多时溢出。
    return SingleChildScrollView(
      physics: const ClampingScrollPhysics(),
      child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部渐变头卡
        Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF0F766E), Color(0xFF0E7490)],
            ),
            borderRadius: BorderRadius.circular(22),
            boxShadow: const [BoxShadow(color: Color(0x330F766E), blurRadius: 18, offset: Offset(0, 6))],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('家庭足迹地图', style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800)),
                        SizedBox(height: 2),
                        Text(
                          '点亮走过的城市，让照片与回忆落在地图上',
                          style: TextStyle(color: Color(0xCCFFFFFF), fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  _HeaderBtn(icon: Icons.add_location_alt_outlined, tooltip: '点亮新城市', onTap: () => _openEditor()),
                  const SizedBox(width: 6),
                  _HeaderBtn(icon: Icons.fullscreen_rounded, tooltip: '全屏看地图', onTap: _openFullMap),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            _StatBlock(value: '${summary.litProvinceCount}', unit: '/${summary.totalProvinces > 0 ? summary.totalProvinces : 34}', label: '点亮省份'),
                            const SizedBox(width: 8),
                            _StatBlock(value: '${summary.cityCount}', unit: '座', label: '去过的城市'),
                            const SizedBox(width: 8),
                            _StatBlock(value: '${summary.tripCount}', unit: '段', label: '旅行记录'),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '已点亮 ${summary.litProvinceCount}/${summary.totalProvinces > 0 ? summary.totalProvinces : 34} 省 · ${summary.cityCount} 座城市',
                          style: const TextStyle(color: Color(0xCCFFFFFF), fontSize: 11.5, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 54,
                    height: 54,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SizedBox(
                          width: 54,
                          height: 54,
                          child: CircularProgressIndicator(
                            value: summary.ratio.clamp(0.0, 1.0),
                            strokeWidth: 5,
                            backgroundColor: Colors.white.withValues(alpha: 0.22),
                            valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFFFDE68A)),
                            strokeCap: StrokeCap.round,
                          ),
                        ),
                        Text(
                          '${summary.percent}%',
                          style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w800),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 地图
        Container(
          height: 250,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFFF1F7F6), Color(0xFFE4F0F5)],
            ),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: const Color(0xFFD5E7E5)),
          ),
          clipBehavior: Clip.antiAlias,
          child: geo != null
              ? _FootprintMapCanvas(
                  geo: geo,
                  cities: cityList,
                  provinceCounts: provinceCounts,
                  recentProvinces: recentProvinces,
                  selectedProvince: _selectedProvince,
                  fitPoints: fitPoints,
                  showInset: true,
                  showControls: true,
                  insetSize: const Size(46, 56),
                  onProvinceTap: _handleProvinceTap,
                  onCityTap: _handleCityTap,
                )
              : Center(
                  child: _geoFailed
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.map_outlined, size: 32, color: Color(0xFF94A3B8)),
                            const SizedBox(height: 6),
                            const Text('地图底图加载失败', style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B))),
                            TextButton(onPressed: _loadGeo, child: const Text('重新加载', style: TextStyle(color: _kTeal))),
                          ],
                        )
                      : const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2.2, color: _kTeal),
                            ),
                            SizedBox(height: 8),
                            Text('正在加载离线中国地图…', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                          ],
                        ),
                ),
        ),

        // 图例
        Padding(
          padding: const EdgeInsets.only(top: 8, left: 2, right: 2),
          child: Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: const [
              _LegendDot(color: Color(0xFF10B981), label: '已点亮'),
              _LegendDot(color: Color(0xFFDCE6EE), label: '未点亮'),
              _LegendDot(color: Color(0xFF0F766E), label: '城市打点'),
              _LegendDot(color: Color(0xFFF59E0B), label: '已点亮城市'),
              Text('双指缩放 / 拖动', style: TextStyle(fontSize: 10.5, color: Color(0xFF94A3B8))),
            ],
          ),
        ),

        // 选中省份的城市 chips
        if (_selectedProvince != null && geo != null)
          _ProvinceChipsPanel(
            province: geo.byShortName(_selectedProvince!),
            aggs: cityList,
            onPick: (city) {
              final short = _selectedProvince ?? '';
              final agg = _aggForCity(cityList, short, city.name);
              if (agg != null) {
                // 已点亮城市：打开地区足迹 / 照片弹层。
                _openCity(city.name, short.isEmpty ? agg.province : short, lat: city.lat, lng: city.lng);
              } else {
                // 未点亮城市：带着城市 / 坐标直接进入「点亮」编辑页。
                _openEditor(province: short, cityName: city.name, lat: city.lat, lng: city.lng);
              }
            },
            onClose: () => setState(() => _selectedProvince = null),
          ),

        const SizedBox(height: 8),
        Text(
          widget.state != null
              ? '点任意省份选城市并点亮；放大后点金色城市标记，查看该地区的足迹与照片。'
              : '点任意省份即可点亮一座城，点已点亮的省份可以继续添加；点城市卡片可编辑。',
          style: const TextStyle(fontSize: 11, color: Color(0xFF64748B), height: 1.4),
        ),
        const SizedBox(height: 12),

        if (allTrips.isEmpty)
          _EmptyFootprintCard(onAdd: () => _openEditor())
        else ...[
          _YearTimeline(
            years: years,
            counts: yearCounts,
            activeYear: activeYear,
            onSelect: (y) => setState(() => _yearFilter = y),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              const Icon(Icons.route_rounded, size: 18, color: _kTeal),
              const SizedBox(width: 5),
              const Text('足迹记录', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: _kInk)),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(color: const Color(0xFFE0F2F1), borderRadius: BorderRadius.circular(8)),
                child: Text('${filtered.length}', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: _kTeal)),
              ),
              if (activeYear != null) ...[
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    '· $activeYear 年',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                  ),
                ),
              ],
              const Spacer(),
              TextButton.icon(
                onPressed: () => _openEditor(province: _selectedProvince ?? ''),
                style: TextButton.styleFrom(
                  foregroundColor: _kTeal,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                icon: const Icon(Icons.add_location_alt_outlined, size: 16),
                label: const Text('点亮新城市', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (filtered.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 18),
              decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(14)),
              child: const Text(
                '这一年还没有足迹记录，切回「全部年份」或点亮新城市',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
              ),
            )
          else
            ..._buildTripGroups(filtered, showEdit: showEdit, canDelete: canDelete),
        ],
      ],
      ),
    );
  }

  _CityAgg? _aggForCity(List<_CityAgg> aggs, String provinceShort, String name) {
    final stem = cityStem(name);
    for (final a in aggs) {
      if ((a.province == provinceShort || provinceShort.isEmpty) && cityStem(a.name) == stem) return a;
    }
    return null;
  }

  List<Widget> _buildTripGroups(List<Map<String, dynamic>> trips, {required bool showEdit, required bool canDelete}) {
    final groups = <String, List<Map<String, dynamic>>>{};
    final keys = <String>[];
    final sorted = [...trips];
    sorted.sort((a, b) {
      final da = parseIsoDate((a['start_date'] ?? '').toString());
      final db = parseIsoDate((b['start_date'] ?? '').toString());
      if (da == null && db == null) return 0;
      if (da == null) return 1;
      if (db == null) return -1;
      return db.compareTo(da);
    });
    for (final t in sorted) {
      final d = parseIsoDate((t['start_date'] ?? '').toString());
      final label = d == null ? '未定日期' : '${d.year} 年';
      if (!groups.containsKey(label)) {
        groups[label] = [];
        keys.add(label);
      }
      groups[label]!.add(t);
    }
    final out = <Widget>[];
    for (final key in keys) {
      final list = groups[key]!;
      out.add(Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 6),
        child: Row(
          children: [
            Container(width: 3, height: 13, decoration: BoxDecoration(color: _kTeal, borderRadius: BorderRadius.circular(2))),
            const SizedBox(width: 6),
            Text(key, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: Color(0xFF334155))),
            const SizedBox(width: 8),
            Text('${list.length} 段旅程', style: const TextStyle(fontSize: 11.5, color: Color(0xFF94A3B8))),
          ],
        ),
      ));
      for (final trip in list) {
        out.add(_TripCard(
          key: ValueKey('trip-${trip['id']}'),
          trip: trip,
          city: tripCityName(trip),
          province: tripProvinceShort(trip, knownShortNames: _knownShortNames),
          dateText: formatTripDateRange((trip['start_date'] ?? '').toString(), (trip['end_date'] ?? '').toString()),
          notes: (trip['notes'] ?? '').toString().trim(),
          state: widget.state,
          showEdit: showEdit,
          showDelete: canDelete,
          onEdit: () => _editTrip(trip),
          onDelete: () => _confirmDelete(trip),
          onTapPhotos: (index) {
            final state = widget.state;
            final urls = tripPhotoUrls(trip);
            if (state == null || urls.isEmpty) return;
            showTripPhotoViewer(
              context,
              urls: urls,
              client: state.client,
              initialIndex: index,
              title: '${tripCityName(trip)} · 旅行照片',
            );
          },
        ));
        out.add(const SizedBox(height: 8));
      }
    }
    return out;
  }

  Future<void> _editTrip(Map<String, dynamic> trip) async {
    if (widget.state != null) {
      await _openEditor(existing: trip);
    } else {
      widget.onEditTrip?.call(trip);
    }
  }
}

// -----------------------------------------------------------------------------
// 数据模型
// -----------------------------------------------------------------------------

class _CityAgg {
  final String name;
  final String province;
  final double lon;
  final double lat;

  /// 是否有可靠坐标（内置城市坐标 / 行程自带经纬度）；false 表示按省份中心近似落点。
  final bool hasCoords;
  final List<Map<String, dynamic>> trips = [];
  final List<String> photos = [];

  _CityAgg({
    required this.name,
    required this.province,
    required this.lon,
    required this.lat,
    required this.hasCoords,
  });

  int get count => trips.length;

  bool get recent {
    for (final t in trips) {
      final d = parseIsoDate((t['start_date'] ?? '').toString());
      if (d == null) continue;
      final now = DateTime.now();
      final diff = DateTime(now.year, now.month, now.day).difference(d).inDays;
      if (diff >= -1 && diff <= 366) return true;
    }
    return false;
  }
}

// -----------------------------------------------------------------------------
// 交互地图画布（主视图 / 全屏页复用）
// -----------------------------------------------------------------------------

class _FootprintMapCanvas extends StatefulWidget {
  final ChinaGeoData geo;
  final List<_CityAgg> cities;
  final Map<String, int> provinceCounts;
  final Set<String> recentProvinces;
  final String? selectedProvince;
  final List<Offset> fitPoints;
  final bool showInset;
  final bool showControls;
  final Size insetSize;
  final ValueChanged<String>? onProvinceTap;
  final ValueChanged<_CityAgg>? onCityTap;

  /// 新版「只标注已点亮」模式：未点亮省份/城市不画点不画标签，标签按屏幕坐标贪心避让。
  final bool litOnly;

  /// 新版地图卡：默认全国视图下也能直接点中已点亮城市（不必先放大）。
  final bool cityTapAnyZoom;

  const _FootprintMapCanvas({
    required this.geo,
    required this.cities,
    required this.provinceCounts,
    required this.recentProvinces,
    required this.selectedProvince,
    required this.fitPoints,
    this.onProvinceTap,
    this.onCityTap,
    this.litOnly = false,
    this.cityTapAnyZoom = false,
    this.showInset = true,
    this.showControls = true,
    this.insetSize = const Size(46, 56),
  });

  @override
  State<_FootprintMapCanvas> createState() => _FootprintMapCanvasState();
}

class _FootprintMapCanvasState extends State<_FootprintMapCanvas> {
  MapCamera _camera = const MapCamera();

  // 手势起始状态
  MapCamera _startCamera = const MapCamera();
  Offset _startFocal = Offset.zero;

  // 轻点 / 双击识别（原始指针监听：单击立即响应，双击在 320ms 内放大地图）。
  static const double _tapCityRadius = 18;
  int _pointers = 0;
  Offset? _tapDownPos;
  bool _multiTouch = false;
  Offset? _lastTapPos;
  DateTime? _lastTapAt;

  void _onRawTap(Offset local, Size size) {
    final now = DateTime.now();
    final lastPos = _lastTapPos;
    final lastAt = _lastTapAt;
    final isDouble = lastPos != null &&
        lastAt != null &&
        now.difference(lastAt) < const Duration(milliseconds: 320) &&
        (local - lastPos).distance < 40;
    if (isDouble) {
      _lastTapPos = null;
      _lastTapAt = null;
      final base = _camera.clone();
      _setCamera(base.zoomAt(local, base.scale * MapCamera.doubleTapFactor, size), size);
      return;
    }
    _lastTapPos = local;
    _lastTapAt = now;
    _handleTapUp(local, size);
  }

  void _onPointerDown(PointerDownEvent e) {
    _pointers++;
    if (_pointers == 1) {
      _tapDownPos = e.localPosition;
      _multiTouch = false;
    } else {
      _tapDownPos = null;
      _multiTouch = true;
    }
  }

  void _onPointerMove(PointerMoveEvent e) {
    final down = _tapDownPos;
    if (down != null && (e.localPosition - down).distance > 10) _tapDownPos = null;
  }

  void _onPointerUp(PointerUpEvent e, Size size) {
    if (_pointers > 0) _pointers--;
    final down = _tapDownPos;
    _tapDownPos = null;
    if (down != null && _pointers == 0 && !_multiTouch) {
      _onRawTap(e.localPosition, size);
    }
    if (_pointers == 0) _multiTouch = false;
  }

  void _onPointerCancel(PointerCancelEvent e) {
    if (_pointers > 0) _pointers--;
    _tapDownPos = null;
    if (_pointers == 0) _multiTouch = false;
  }

  void _setCamera(MapCamera c, Size size) {
    final next = c.clamped(size, bounds: Offset.zero & size);
    if (next != _camera) setState(() => _camera = next);
  }

  void _zoomBy(double factor, Size size) {
    _setCamera(_camera.zoomAt(Offset(size.width / 2, size.height / 2), _camera.scale * factor, size), size);
  }

  void _reset() {
    if (_camera.isDefault) return;
    setState(() => _camera = const MapCamera());
  }

  void _fitLit(Size size) {
    if (widget.fitPoints.isEmpty) {
      _reset();
      return;
    }
    final fitted = MapCamera.fit(size, widget.fitPoints, maxScale: 4.2);
    setState(() => _camera = MapCamera(scale: fitted.scale, dx: fitted.dx, dy: fitted.dy).clamped(size, bounds: Offset.zero & size));
  }

  _CityAgg? _hitCity(Offset local, Size size) {
    if (!widget.cityTapAnyZoom && _camera.scale < 1.55) return null;
    _CityAgg? best;
    var bestD = _tapCityRadius;
    for (final agg in widget.cities) {
      if (!agg.hasCoords) continue;
      final p = _camera.lonLatToScreen(agg.lon, agg.lat, size);
      final d = (p - local).distance;
      if (d <= bestD) {
        bestD = d;
        best = agg;
      }
    }
    return best;
  }

  void _handleTapUp(Offset local, Size size) {
    final city = _hitCity(local, size);
    if (city != null) {
      widget.onCityTap?.call(city);
      return;
    }
    final base = _camera.screenToBase(local, size);
    final province = hitTestProvince(widget.geo, base, size);
    if (province != null) {
      widget.onProvinceTap?.call(province.shortName);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final size = Size(constraints.maxWidth, constraints.maxHeight);
      final geo = widget.geo;
      final bounds = Offset.zero & size;
      return Stack(
        fit: StackFit.expand,
        children: [
          Listener(
            onPointerSignal: (event) {
              if (event is PointerScrollEvent) {
                final factor = event.scrollDelta.dy < 0 ? 1.18 : 1 / 1.18;
                final base = _camera.clone();
                _setCamera(base.zoomAt(event.localPosition, base.scale * factor, size), size);
              }
            },
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: (e) => _onPointerUp(e, size),
            onPointerCancel: _onPointerCancel,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onScaleStart: (d) {
                _startCamera = _camera;
                _startFocal = d.localFocalPoint;
              },
              onScaleUpdate: (d) {
                final s = MapCamera.clampScale(_startCamera.scale * d.scale);
                final zoomed = _startCamera.zoomAt(_startFocal, s, size, bounds: bounds);
                final delta = d.localFocalPoint - _startFocal;
                final zoom = d.scale == 1.0 ? _startCamera : zoomed;
                _setCamera(
                  MapCamera(scale: s, dx: zoom.dx + delta.dx, dy: zoom.dy + delta.dy),
                  size,
                );
              },
              onScaleEnd: (_) => _startCamera = _camera,
              child: CustomPaint(
                painter: _ChinaMapPainter(
                  geo: geo,
                  camera: _camera,
                  cities: widget.cities,
                  provinceCounts: widget.provinceCounts,
                  recentProvinces: widget.recentProvinces,
                  selectedProvince: widget.selectedProvince,
                  litOnly: widget.litOnly,
                ),
                child: const SizedBox.expand(),
              ),
            ),
          ),
          if (widget.showInset)
            Positioned(
              right: 8,
              bottom: 8,
              child: IgnorePointer(
                child: Container(
                  width: widget.insetSize.width,
                  height: widget.insetSize.height,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.82),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: const Color(0xFFCBD5E1), width: 0.6),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: CustomPaint(
                    painter: _SouthSeaInsetPainter(
                      islands: geo.southIslands,
                      nineDash: geo.nineDash,
                      zoomed: _camera.scale > 1.4,
                    ),
                  ),
                ),
              ),
            ),
          if (widget.showControls)
            Positioned(
              top: 8,
              right: 8,
              child: Column(
                children: [
                  _MapRoundBtn(icon: Icons.add_rounded, tooltip: '放大地图', onTap: () => _zoomBy(1.5, size)),
                  const SizedBox(height: 6),
                  _MapRoundBtn(icon: Icons.remove_rounded, tooltip: '缩小地图', onTap: () => _zoomBy(1 / 1.5, size)),
                  const SizedBox(height: 6),
                  _MapRoundBtn(icon: Icons.zoom_out_map_rounded, tooltip: '重置视图', onTap: _reset),
                  const SizedBox(height: 6),
                  _MapRoundBtn(icon: Icons.filter_center_focus_rounded, tooltip: '适配已点亮城市', onTap: () => _fitLit(size)),
                ],
              ),
            ),
          if (_camera.scale > 1.02)
            Positioned(
              left: 8,
              top: 8,
              child: IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.9),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    'x${_camera.scale.toStringAsFixed(1)}',
                    style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: _kTeal),
                  ),
                ),
              ),
            ),
        ],
      );
    });
  }
}

/// 相机的小工具：只读克隆（避免外部直接改状态）。
extension on MapCamera {
  MapCamera clone() => MapCamera(scale: scale, dx: dx, dy: dy);
}

// -----------------------------------------------------------------------------
// 绘制：底图 + 点亮渐变 + 城市点/标签
// -----------------------------------------------------------------------------

class _ChinaMapPainter extends CustomPainter {
  final ChinaGeoData geo;
  final MapCamera camera;
  final List<_CityAgg> cities;
  final Map<String, int> provinceCounts;
  final Set<String> recentProvinces;
  final String? selectedProvince;
  final bool litOnly;

  _ChinaMapPainter({
    required this.geo,
    required this.camera,
    required this.cities,
    required this.provinceCounts,
    required this.recentProvinces,
    required this.selectedProvince,
    this.litOnly = false,
  });

  static const double _pad = 4;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    Offset toScreen(Offset base) => camera.baseToScreen(base, size, bounds: bounds);
    final scale = camera.scale;

    // 可见区域（底图坐标），用于裁剪画布之外的省界绘制。
    final visTopLeft = camera.screenToBase(Offset.zero, size, bounds: bounds);
    final visBottomRight = camera.screenToBase(Offset(size.width, size.height), size, bounds: bounds);
    final visibleBase = Rect.fromPoints(visTopLeft, visBottomRight).inflate(60);

    // 1) 省级行政区
    for (var i = 0; i < geo.provinces.length; i++) {
      final p = geo.provinces[i];
      final count = provinceCounts[p.shortName] ?? 0;
      if (count == 0 && !_provinceIntersectsBase(p, visibleBase, size)) continue;
      final path = Path()..fillType = PathFillType.evenOdd;
      for (final poly in p.polys) {
        for (final ring in poly) {
          if (ring.length < 3) continue;
          final first = toScreen(projectLonLat(ring[0], size, pad: _pad));
          path.moveTo(first.dx, first.dy);
          for (var k = 1; k < ring.length; k++) {
            final s = toScreen(projectLonLat(ring[k], size, pad: _pad));
            path.lineTo(s.dx, s.dy);
          }
          path.close();
        }
      }
      final rect = path.getBounds();
      if (rect.isEmpty) continue;

      Paint fill;
      if (count > 0) {
        final recent = recentProvinces.contains(p.shortName);
        final List<Color> colors;
        if (count >= 3) {
          colors = recent ? const [Color(0xFF0B5E57), Color(0xFF0F766E)] : const [Color(0xFF0F766E), Color(0xFF14917F)];
        } else if (count == 2) {
          colors = recent ? const [Color(0xFF0D9488), Color(0xFF10B981)] : const [Color(0xFF14B8A6), Color(0xFF2DD4BF)];
        } else {
          colors = recent ? const [Color(0xFF10B981), Color(0xFF34D399)] : const [Color(0xFF5EEAD4), Color(0xFF99F6E4)];
        }
        fill = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: colors,
          ).createShader(rect);
        // 点亮省份外发光
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 3.0
            ..color = const Color(0x2E0F766E)
            ..strokeJoin = StrokeJoin.round,
        );
      } else {
        fill = Paint()
          ..color = p.shortName == selectedProvince
              ? const Color(0xFFCFFAFE)
              : (i.isEven ? const Color(0xFFE4EEF3) : const Color(0xFFECF3F7));
      }
      canvas.drawPath(path, fill);
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = (0.7 * math.sqrt(scale)).clamp(0.7, 1.5).toDouble()
          ..color = count > 0 ? const Color(0xFF0F766E).withValues(alpha: 0.55) : const Color(0xFFFFFFFF)
          ..strokeJoin = StrokeJoin.round,
      );
    }

    if (litOnly) {
      // 新版足迹地图卡：底图只保留省界与深浅底色，不画未点亮省份/城市的点与标签。
      _paintLitOnly(canvas, size, toScreen, scale);
      return;
    }

    // 2) 省级标签（动态字号；放大后只画可见区域内的）
    for (final p in geo.provinces) {
      final pos = toScreen(projectLonLat(p.labelLonLat, size, pad: _pad));
      if (pos.dx < -24 || pos.dx > size.width + 24 || pos.dy < -16 || pos.dy > size.height + 16) continue;
      final lit = (provinceCounts[p.shortName] ?? 0) > 0;
      final fontSize = scale < 2 ? 8.5 : (scale < 4 ? 10.0 : 11.5);
      final style = TextStyle(
        fontSize: fontSize,
        fontWeight: lit ? FontWeight.w800 : FontWeight.w500,
        color: lit ? Colors.white : const Color(0xFF64748B),
        height: 1.0,
      );
      final tp = TextPainter(text: TextSpan(text: p.shortName, style: style), textDirection: TextDirection.ltr)..layout();
      final origin = pos - Offset(tp.width / 2, tp.height / 2);
      if (!lit) {
        final halo = TextPainter(
          text: TextSpan(
            text: p.shortName,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w500,
              height: 1.0,
              foreground: Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = 2.2
                ..color = Colors.white.withValues(alpha: 0.82),
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        halo.paint(canvas, origin);
      }
      tp.paint(canvas, origin);
    }

    // 3) 城市点：非点亮城市（按缩放级别逐步露出）→ 点亮的金色城市标记
    final aggByKey = <String, _CityAgg>{};
    for (final a in cities) {
      aggByKey['${a.province}|${cityStem(a.name)}'] = a;
    }
    final builtinKeys = <String>{};
    final placedLabels = <Rect>[];
    final screenBounds = Rect.fromLTWH(-20, -20, size.width + 40, size.height + 40);

    // 3a) 内置城市中的未点亮城市
    final plain = <LocatedCity>[];
    final hot = <LocatedCity>[];
    final capitals = <LocatedCity>[];
    for (final item in allChinaCities) {
      final c = item.city;
      final key = '${item.province}|${cityStem(c.name)}';
      builtinKeys.add(key);
      if (aggByKey.containsKey(key)) continue;
      if (!cityDotVisibleAt(c, scale, lit: false)) continue;
      if (c.capital) {
        capitals.add(item);
      } else if (c.hot) {
        hot.add(item);
      } else {
        plain.add(item);
      }
    }

    void drawPlain(List<LocatedCity> list, {required bool labelNow}) {
      for (final item in list) {
        final c = item.city;
        final pos = toScreen(projectLonLat(Offset(c.lng, c.lat), size, pad: _pad));
        if (!screenBounds.contains(pos)) continue;
        final r = c.capital ? 2.3 : (c.hot ? 1.9 : 1.55);
        final dotColor = c.hot ? const Color(0xFF0E7490) : const Color(0xFF0F766E);
        canvas.drawCircle(pos, r + 1.0, Paint()..color = Colors.white.withValues(alpha: 0.92));
        canvas.drawCircle(pos, r, Paint()..color = dotColor.withValues(alpha: c.capital ? 0.9 : (c.hot ? 0.72 : 0.55)));
        if (labelNow && (c.capital || c.hot || scale >= 2.9)) {
          _drawCityLabel(
            canvas,
            size,
            pos,
            c.name,
            lit: false,
            strong: c.capital,
            scale: scale,
            placed: placedLabels,
          );
        }
      }
    }

    drawPlain(plain, labelNow: false);
    drawPlain(hot, labelNow: hot.isNotEmpty && cityLabelVisibleAt(hot.first.city, scale, lit: false));
    drawPlain(capitals, labelNow: scale >= 1.7);

    // 3b) 已点亮城市（金色标记 + 白色描边 + 光晕；放大后带标签）
    // 先画没有可靠坐标的近似落点（省中心）
    for (final a in cities) {
      if (a.hasCoords) continue;
      final key = '${a.province}|${cityStem(a.name)}';
      if (builtinKeys.contains(key)) continue;
      final pos = toScreen(projectLonLat(Offset(a.lon, a.lat), size, pad: _pad));
      if (!screenBounds.contains(pos)) continue;
      canvas.drawCircle(pos, 5.5, Paint()..color = Colors.white);
      canvas.drawCircle(
        pos,
        4.4,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..color = const Color(0xFFF59E0B),
      );
      if (scale >= 1.55) {
        _drawCityLabel(canvas, size, pos, a.name, lit: true, strong: true, scale: scale, placed: placedLabels);
      }
    }

    for (final item in allChinaCities) {
      final c = item.city;
      final key = '${item.province}|${cityStem(c.name)}';
      final agg = aggByKey[key];
      if (agg == null) continue;
      final pos = toScreen(projectLonLat(Offset(c.lng, c.lat), size, pad: _pad));
      if (!screenBounds.contains(pos)) continue;
      final r = (scale >= 2.6 ? 4.6 : 3.5) + (agg.count > 1 ? 0.5 : 0.0);
      // 光晕（最近一年去过 → 更亮更大）
      canvas.drawCircle(pos, r + (agg.recent ? 6.0 : 4.0), Paint()..color = const Color(0x40F59E0B));
      canvas.drawCircle(pos, r + 1.6, Paint()..color = Colors.white);
      canvas.drawCircle(
        pos,
        r,
        Paint()
          ..shader = const RadialGradient(
            colors: [Color(0xFFFFE9A8), Color(0xFFF59E0B)],
            stops: [0.0, 1.0],
          ).createShader(Rect.fromCircle(center: pos, radius: r)),
      );
      // 多段旅程：内圈高光点
      if (agg.count > 1) {
        canvas.drawCircle(pos, 1.4, Paint()..color = const Color(0xFFFFFBEB));
      }
      if (cityLabelVisibleAt(c, scale, lit: true)) {
        _drawCityLabel(
          canvas,
          size,
          pos,
          agg.count > 1 ? '${agg.name} ×${agg.count}' : agg.name,
          lit: true,
          strong: true,
          scale: scale,
          placed: placedLabels,
        );
      }
    }
  }

  /// 新版「只标注已点亮」路径：金色城市点 + 屏幕坐标贪心避让的省份/城市标签。
  void _paintLitOnly(Canvas canvas, Size size, Offset Function(Offset) toScreen, double scale) {
    final bounds = Rect.fromLTWH(-20, -20, size.width + 40, size.height + 40);
    final showCityLabels = scale >= kTravelCityLabelMinScale - 1e-9;
    final showProvinceLabels = scale >= kTravelProvinceLabelMinScale - 1e-9;
    final labelItems = <_LitLabel>[];

    // 1) 已点亮城市：金色标记（沿用旧版视觉语言），城市标签候选优先级最高。
    for (final a in cities) {
      final key = '${a.province}|${cityStem(a.name)}';
      final pos = toScreen(projectLonLat(Offset(a.lon, a.lat), size, pad: _pad));
      if (!bounds.contains(pos)) continue;
      final r = (scale >= 2.6 ? 4.6 : 3.5) + (a.count > 1 ? 0.5 : 0.0);
      canvas.drawCircle(pos, r + (a.recent ? 6.0 : 4.0), Paint()..color = const Color(0x40F59E0B));
      canvas.drawCircle(pos, r + 1.6, Paint()..color = Colors.white);
      canvas.drawCircle(
        pos,
        r,
        Paint()
          ..shader = const RadialGradient(
            colors: [Color(0xFFFFE9A8), Color(0xFFF59E0B)],
            stops: [0.0, 1.0],
          ).createShader(Rect.fromCircle(center: pos, radius: r)),
      );
      if (a.count > 1) canvas.drawCircle(pos, 1.4, Paint()..color = const Color(0xFFFFFBEB));
      if (!showCityLabels) continue;
      final tp = _litCityLabelPainter(a.count > 1 ? '${a.name} ×${a.count}' : a.name, scale);
      labelItems.add(
        _LitLabel(
          painter: tp,
          isCity: true,
          candidate: TravelLabelCandidate(
            id: 'city:$key',
            anchor: pos,
            size: Size(tp.width + 4, tp.height + 3),
            priority: 0,
          ),
        ),
      );
    }

    // 2) 只有已点亮省份才有标签候选（未点亮省份保持纯底图）。
    if (showProvinceLabels) {
      for (final p in geo.provinces) {
        if ((provinceCounts[p.shortName] ?? 0) <= 0) continue;
        final pos = toScreen(projectLonLat(p.labelLonLat, size, pad: _pad));
        if (pos.dx < -24 || pos.dx > size.width + 24 || pos.dy < -16 || pos.dy > size.height + 16) continue;
        final tp = _litProvinceLabelPainter(p.shortName, scale);
        labelItems.add(
          _LitLabel(
            painter: tp,
            isCity: false,
            candidate: TravelLabelCandidate(
              id: 'province:${p.shortName}',
              anchor: pos,
              size: Size(tp.width + 2, tp.height + 2),
              priority: 1,
              center: true,
            ),
          ),
        );
      }
    }

    final kept = pickTravelLabels(
      [for (final l in labelItems) l.candidate],
      canvas: size,
      gap: _kLitLabelGap,
      margin: _kLitLabelMargin,
      spacing: _kLitLabelSpacing,
    );
    // 3) 省份白字在下，城市金边胶囊在上，避免被省份名压住。
    for (final cityPass in const [false, true]) {
      for (final l in labelItems) {
        if (l.isCity != cityPass || !kept.contains(l.candidate.id)) continue;
        final origin = travelLabelOrigin(l.candidate, size, gap: _kLitLabelGap, margin: _kLitLabelMargin);
        if (origin == null) continue;
        if (l.isCity) {
          final rr = RRect.fromRectAndRadius(
            Rect.fromLTWH(origin.dx, origin.dy, l.candidate.size.width, l.candidate.size.height),
            const Radius.circular(4.5),
          );
          canvas.drawRRect(rr, Paint()..color = Colors.white.withValues(alpha: 0.95));
          canvas.drawRRect(
            rr,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 0.9
              ..color = const Color(0xFFFCD34D),
          );
          l.painter.paint(canvas, origin + const Offset(2, 1.5));
        } else {
          l.painter.paint(canvas, origin + const Offset(1, 1));
        }
      }
    }
  }

  static const double _kLitLabelGap = 7;
  static const double _kLitLabelMargin = 1.5;
  static const double _kLitLabelSpacing = 0.5;

  TextPainter _litCityLabelPainter(String text, double scale) {
    final style = TextStyle(
      fontSize: scale >= 3 ? 11.5 : 10.5,
      fontWeight: FontWeight.w800,
      color: const Color(0xFF78350F),
      height: 1.05,
    );
    return TextPainter(text: TextSpan(text: text, style: style), textDirection: TextDirection.ltr)..layout();
  }

  TextPainter _litProvinceLabelPainter(String text, double scale) {
    final style = TextStyle(
      fontSize: scale < 2 ? 8.5 : (scale < 4 ? 10.0 : 11.5),
      fontWeight: FontWeight.w800,
      color: Colors.white,
      height: 1.0,
      shadows: const [Shadow(color: Color(0x8C0F766E), blurRadius: 2.4)],
    );
    return TextPainter(text: TextSpan(text: text, style: style), textDirection: TextDirection.ltr)..layout();
  }

  bool _provinceIntersectsBase(ChinaProvince p, Rect visibleBase, Size size) {
    for (final poly in p.polys) {
      if (poly.isEmpty) continue;
      final outer = poly.first;
      Rect? r;
      for (final pt in outer) {
        final b = projectLonLat(pt, size, pad: _pad);
        r = r == null ? Rect.fromPoints(b, b) : r.expandToInclude(Rect.fromPoints(b, b));
        if (r.overlaps(visibleBase)) return true;
      }
    }
    return false;
  }

  void _drawCityLabel(
    Canvas canvas,
    Size size,
    Offset pos,
    String text, {
    required bool lit,
    required bool strong,
    required double scale,
    required List<Rect> placed,
  }) {
    final fontSize = lit ? (scale >= 3 ? 11.5 : 10.5) : (scale >= 2.8 ? 10.0 : 9.0);
    final style = TextStyle(
      fontSize: fontSize,
      fontWeight: lit ? FontWeight.w800 : (strong ? FontWeight.w700 : FontWeight.w500),
      color: lit ? const Color(0xFF78350F) : const Color(0xFF334155),
      height: 1.05,
    );
    final tp = TextPainter(text: TextSpan(text: text, style: style), textDirection: TextDirection.ltr)..layout();
    var origin = pos + Offset(7, -tp.height / 2);
    // 右侧放不下时尝试放左侧
    if (origin.dx + tp.width > size.width - 3) {
      origin = pos + Offset(-7 - tp.width, -tp.height / 2);
    }
    if (origin.dx < 2 || origin.dy < 1 || origin.dy + tp.height > size.height - 1) return;
    final rect = Rect.fromLTWH(origin.dx - 2, origin.dy - 1.5, tp.width + 4, tp.height + 3);
    // 点亮城市标签优先，不因与未点亮标签重叠而丢弃
    for (final r in placed) {
      if (r.overlaps(rect)) return;
    }
    placed.add(rect);
    if (lit) {
      final rr = RRect.fromRectAndRadius(rect.inflate(1.2), const Radius.circular(4.5));
      canvas.drawRRect(rr, Paint()..color = Colors.white.withValues(alpha: 0.95));
      canvas.drawRRect(
        rr,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.9
          ..color = const Color(0xFFFCD34D),
      );
    } else {
      final halo = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w500,
            height: 1.05,
            foreground: Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2.4
              ..color = Colors.white.withValues(alpha: 0.9),
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      halo.paint(canvas, origin);
    }
    tp.paint(canvas, origin);
  }

  @override
  bool shouldRepaint(covariant _ChinaMapPainter oldDelegate) {
    if (oldDelegate.litOnly != litOnly) return true;
    if (oldDelegate.camera != camera || oldDelegate.geo != geo || oldDelegate.selectedProvince != selectedProvince) {
      return true;
    }
    if (!identical(oldDelegate.cities, cities)) return true;
    if (oldDelegate.provinceCounts.length != provinceCounts.length) return true;
    for (final e in provinceCounts.entries) {
      if (oldDelegate.provinceCounts[e.key] != e.value) return true;
    }
    if (oldDelegate.recentProvinces.length != recentProvinces.length) return true;
    for (final p in recentProvinces) {
      if (!oldDelegate.recentProvinces.contains(p)) return true;
    }
    return false;
  }
}

/// 南海诸岛 / 九段线小插图（离线示意）。
class _SouthSeaInsetPainter extends CustomPainter {
  final List<List<Offset>> islands;
  final List<List<Offset>> nineDash;
  final bool zoomed;

  _SouthSeaInsetPainter({required this.islands, required this.nineDash, this.zoomed = false});

  @override
  void paint(Canvas canvas, Size size) {
    if (islands.isEmpty && nineDash.isEmpty) return;
    // 插图地理范围
    const minLon = 104.5, maxLon = 124.5, minLat = 2.5, maxLat = 24.5;
    final plot = Rect.fromLTWH(4, 4, size.width - 8, size.height - 8);
    Offset project(Offset lonLat) {
      final x = plot.left + (lonLat.dx - minLon) / (maxLon - minLon) * plot.width;
      final y = plot.bottom - (lonLat.dy - minLat) / (maxLat - minLat) * plot.height;
      return Offset(x.clamp(plot.left, plot.right), y.clamp(plot.top, plot.bottom));
    }

    final land = Paint()..color = const Color(0xFF7DD3C7);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9
      ..color = const Color(0xFF0F766E)
      ..strokeCap = StrokeCap.round;
    // 九段线（细长多边形）
    for (final seg in nineDash) {
      if (seg.length >= 2) {
        final p = seg.first;
        final q = seg[seg.length ~/ 2];
        canvas.drawLine(project(p), project(q), line..strokeWidth = 1.2);
      }
    }
    // 岛礁
    for (final ring in islands) {
      if (ring.isEmpty) continue;
      final path = Path();
      for (var i = 0; i < ring.length; i++) {
        final p = project(ring[i]);
        if (i == 0) {
          path.moveTo(p.dx, p.dy);
        } else {
          path.lineTo(p.dx, p.dy);
        }
      }
      path.close();
      canvas.drawPath(path, land);
      canvas.drawPath(path, line..strokeWidth = 0.4);
    }
    // 标注
    final tp = TextPainter(
      text: const TextSpan(
        text: '南海诸岛',
        style: TextStyle(fontSize: 6.2, color: Color(0xFF0F766E), fontWeight: FontWeight.w600, height: 1.0),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(4, size.height - tp.height - 3));
  }

  @override
  bool shouldRepaint(covariant _SouthSeaInsetPainter oldDelegate) =>
      oldDelegate.islands != islands || oldDelegate.nineDash != nineDash || oldDelegate.zoomed != zoomed;
}

// -----------------------------------------------------------------------------
// 小部件
// -----------------------------------------------------------------------------

class _HeaderBtn extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _HeaderBtn({required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.16),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 36, height: 36, child: Icon(icon, color: Colors.white, size: 19)),
        ),
      ),
    );
  }
}

class _MapRoundBtn extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _MapRoundBtn({required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.94),
        shape: const CircleBorder(),
        elevation: 1.5,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 32, height: 32, child: Icon(icon, size: 18, color: _kTeal)),
        ),
      ),
    );
  }
}

class _StatBlock extends StatelessWidget {
  final String value;
  final String unit;
  final String label;

  const _StatBlock({required this.value, required this.unit, required this.label});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(value, style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w800, height: 1.0)),
            const SizedBox(width: 1),
            Text(unit, style: const TextStyle(color: Color(0xCCFFFFFF), fontSize: 10.5, fontWeight: FontWeight.w600)),
          ],
        ),
        const SizedBox(height: 3),
        Text(label, style: const TextStyle(color: Color(0xCCFFFFFF), fontSize: 10.5)),
      ],
    );
  }
}

class _LegendDot extends StatelessWidget {
  final Color color;
  final String label;

  const _LegendDot({required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 0.6)),
        ),
        const SizedBox(width: 4),
        Text(label, style: const TextStyle(fontSize: 10.5, color: Color(0xFF64748B))),
      ],
    );
  }
}

class _EmptyFootprintCard extends StatelessWidget {
  final VoidCallback onAdd;

  const _EmptyFootprintCard({required this.onAdd});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: const [BoxShadow(color: Color(0x0A0F172A), blurRadius: 14, offset: Offset(0, 4))],
      ),
      child: Column(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFFCCFBF1), Color(0xFFE0F2FE)],
              ),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.add_location_alt_rounded, color: _kTeal, size: 27),
          ),
          const SizedBox(height: 10),
          const Text('还没点亮第一座城市', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: _kInk)),
          const SizedBox(height: 4),
          const Text(
            '添加一段旅行：可以用当前定位、搜索城市/景点，或在地图上点选位置；\n上传照片后会在地图上联动展示。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B), height: 1.5),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: onAdd,
            style: FilledButton.styleFrom(
              backgroundColor: _kTeal,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            icon: const Icon(Icons.add_location_alt_rounded, size: 18),
            label: const Text('点亮第一座城市', style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }
}

class _YearTimeline extends StatelessWidget {
  final List<int> years;
  final Map<int, int> counts;
  final int? activeYear;
  final ValueChanged<int?> onSelect;

  const _YearTimeline({required this.years, required this.counts, required this.activeYear, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    if (years.isEmpty) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
        children: [
          const Icon(Icons.timeline_rounded, size: 16, color: _kTeal),
          const SizedBox(width: 6),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _yearPill('全部年份', null),
                  for (final y in years) ...[
                    const SizedBox(width: 6),
                    _yearPill('$y年 · ${counts[y] ?? 0}', y),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _yearPill(String label, int? year) {
    final selected = activeYear == year;
    return Material(
      color: selected ? _kTeal : const Color(0xFFF1F5F9),
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: () => onSelect(year),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
              color: selected ? Colors.white : const Color(0xFF475569),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProvinceChipsPanel extends StatelessWidget {
  final ChinaProvince? province;
  final List<_CityAgg> aggs;
  final ValueChanged<CityInfo> onPick;
  final VoidCallback onClose;

  const _ProvinceChipsPanel({required this.province, required this.aggs, required this.onPick, required this.onClose});

  @override
  Widget build(BuildContext context) {
    final short = province?.shortName ?? '';
    final cities = chinaCitiesForProvince(short);
    if (cities.isEmpty) return const SizedBox.shrink();
    final litStems = <String>{
      for (final a in aggs)
        if (a.province == short) cityStem(a.name),
    };
    final sorted = [...cities];
    sorted.sort((a, b) {
      int rank(CityInfo c) {
        final lit = litStems.contains(cityStem(c.name)) ? 0 : 100;
        final cap = c.capital ? 0 : 10;
        final hot = c.hot ? 0 : 5;
        return lit + cap + hot;
      }

      return rank(a).compareTo(rank(b));
    });
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 4, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFD5E7E5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.location_city_rounded, size: 15, color: _kTeal),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '${province?.fullName ?? short} · ${cities.length} 座城市${litStems.isEmpty ? '' : ' · 已点亮 ${litStems.length}'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: _kInk),
                ),
              ),
              InkWell(
                onTap: onClose,
                borderRadius: BorderRadius.circular(8),
                child: const Padding(
                  padding: EdgeInsets.all(3),
                  child: Icon(Icons.close_rounded, size: 15, color: Color(0xFF64748B)),
                ),
              ),
              const SizedBox(width: 4),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 30,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: sorted.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (context, i) {
                final c = sorted[i];
                final lit = litStems.contains(cityStem(c.name));
                return Material(
                  color: lit ? const Color(0xFFFFF7E6) : (c.hot ? const Color(0xFFE0F7F4) : const Color(0xFFF1F5F9)),
                  borderRadius: BorderRadius.circular(9),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(9),
                    onTap: () => onPick(c),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: lit
                              ? const Color(0xFFFBBF24)
                              : (c.hot ? const Color(0xFF5EEAD4) : const Color(0xFFE2E8F0)),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            lit ? Icons.auto_awesome_rounded : Icons.place_outlined,
                            size: 12,
                            color: lit ? const Color(0xFFF59E0B) : (c.hot ? _kTeal : const Color(0xFF64748B)),
                          ),
                          const SizedBox(width: 3),
                          Text(
                            c.name,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: lit ? FontWeight.w800 : FontWeight.w600,
                              color: lit ? const Color(0xFF92400E) : const Color(0xFF334155),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniIconBtn extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _MiniIconBtn({required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 17, color: const Color(0xFF64748B)),
        ),
      ),
    );
  }
}

class _TripCard extends StatelessWidget {
  final Map<String, dynamic> trip;
  final String city;
  final String province;
  final String dateText;
  final String notes;
  final AppState? state;
  final bool showEdit;
  final bool showDelete;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final void Function(int index) onTapPhotos;

  const _TripCard({
    super.key,
    required this.trip,
    required this.city,
    required this.province,
    required this.dateText,
    required this.notes,
    required this.state,
    required this.showEdit,
    required this.showDelete,
    required this.onEdit,
    required this.onDelete,
    required this.onTapPhotos,
  });

  @override
  Widget build(BuildContext context) {
    final urls = tripPhotoUrls(trip);
    final client = state?.client;
    final hasThumb = client != null && urls.isNotEmpty;
    final active = trip['active'] == true || trip['active'] == 1;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: const [BoxShadow(color: Color(0x0A0F172A), blurRadius: 14, offset: Offset(0, 4))],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (client != null) ...[
            GestureDetector(
              onTap: hasThumb ? () => onTapPhotos(0) : null,
              child: hasThumb
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: SizedBox(
                        width: 54,
                        height: 54,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            PlaceImage(url: urls.first, client: client),
                            if (urls.length > 1)
                              Positioned(
                                right: 3,
                                bottom: 3,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withValues(alpha: 0.55),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    '+${urls.length - 1}',
                                    style: const TextStyle(fontSize: 8.5, color: Colors.white, fontWeight: FontWeight.w700, height: 1.1),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    )
                  : Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: const Color(0xFFE0F7F4),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(Icons.place_rounded, color: _kTeal, size: 21),
                    ),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        city,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: _kInk),
                      ),
                    ),
                    if (province.isNotEmpty) ...[
                      const SizedBox(width: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(color: const Color(0xFFE0F2F1), borderRadius: BorderRadius.circular(6)),
                        child: Text(province, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: _kTeal)),
                      ),
                    ],
                    if (active) ...[
                      const SizedBox(width: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(color: const Color(0xFFD1FAE5), borderRadius: BorderRadius.circular(6)),
                        child: const Text('进行中', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Color(0xFF047857))),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    const Icon(Icons.calendar_month_outlined, size: 12, color: Color(0xFF94A3B8)),
                    const SizedBox(width: 3),
                    Flexible(
                      child: Text(
                        dateText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: Color(0xFF64748B)),
                      ),
                    ),
                    if (urls.isNotEmpty && client != null) ...[
                      const SizedBox(width: 8),
                      const Icon(Icons.photo_library_outlined, size: 12, color: Color(0xFF94A3B8)),
                      const SizedBox(width: 2),
                      Text('${urls.length} 张', style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                    ],
                  ],
                ),
                if (notes.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Text(
                    notes,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12.5, color: Color(0xFF475569), height: 1.42),
                  ),
                ],
              ],
            ),
          ),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showEdit) _MiniIconBtn(icon: Icons.edit_outlined, tooltip: '编辑', onTap: onEdit),
              if (showDelete) _MiniIconBtn(icon: Icons.delete_outline_rounded, tooltip: '删除', onTap: onDelete),
            ],
          ),
        ],
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// 全屏地图页
// -----------------------------------------------------------------------------

class _FullMapPage extends StatefulWidget {
  final List<Map<String, dynamic>> trips;
  final AppState? state;
  final ChinaGeoData? geo;
  final ValueChanged<_CityAgg>? onCityTap;

  const _FullMapPage({required this.trips, this.state, this.geo, this.onCityTap});

  @override
  State<_FullMapPage> createState() => _FullMapPageState();
}

class _FullMapPageState extends State<_FullMapPage> {
  ChinaGeoData? _geo;

  @override
  void initState() {
    super.initState();
    _geo = widget.geo;
    if (_geo == null) _load();
  }

  Future<void> _load() async {
    final data = await loadChinaGeoData();
    if (!mounted) return;
    setState(() => _geo = data);
  }

  @override
  Widget build(BuildContext context) {
    final geo = _geo;
    final trips = widget.trips;
    final known = geo?.shortNames ?? const <String>[];
    final summary = summarizeTrips(trips, known);
    final provinceCounts = <String, int>{};
    final recentProvinces = <String>{};
    for (final t in trips) {
      final p = tripProvinceShort(t, knownShortNames: known);
      if (p.isEmpty) continue;
      provinceCounts[p] = (provinceCounts[p] ?? 0) + 1;
      final d = parseIsoDate((t['start_date'] ?? '').toString());
      if (d != null) {
        final now = DateTime.now();
        final diff = DateTime(now.year, now.month, now.day).difference(d).inDays;
        if (diff >= -1 && diff <= 366) recentProvinces.add(p);
      }
    }
    // 与主视图一致的聚合（用于金色城市标记）
    final aggs = _aggregateForFullMap(trips, geo, known);
    final fitPoints = <Offset>[
      for (final a in aggs.values)
        if (a.hasCoords) Offset(a.lon, a.lat),
    ];
    return Scaffold(
      backgroundColor: const Color(0xFFF1F7F6),
      appBar: AppBar(
        title: const Text('家庭足迹地图', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        backgroundColor: const Color(0xFFF1F7F6),
        surfaceTintColor: Colors.transparent,
      ),
      body: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '已点亮 ${summary.litProvinceCount} / ${summary.totalProvinces > 0 ? summary.totalProvinces : 34} 个省级单位 · ${summary.percent}%',
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155)),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xFFF1F7F6), Color(0xFFE4F0F5)],
                    ),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: const Color(0xFFD5E7E5)),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: geo == null
                      ? const Center(child: CircularProgressIndicator(color: _kTeal))
                      : _FootprintMapCanvas(
                          geo: geo,
                          cities: aggs.values.toList(),
                          provinceCounts: provinceCounts,
                          recentProvinces: recentProvinces,
                          selectedProvince: null,
                          fitPoints: fitPoints,
                          showInset: true,
                          showControls: true,
                          insetSize: const Size(64, 78),
                          onProvinceTap: (short) => Navigator.of(context).pop(short),
                          onCityTap: (city) => widget.onCityTap?.call(city),
                        ),
                ),
              ),
              const SizedBox(height: 8),
              const Row(
                children: [
                  Expanded(
                    child: Text(
                      '点任意省份即可返回并点亮一座城',
                      style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                    ),
                  ),
                  Text('双指缩放 · 双击放大 · 拖动看小城', style: TextStyle(fontSize: 10.5, color: Color(0xFF94A3B8))),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 全屏页用的聚合（与 [_TravelMapViewState._aggregateCities] 同口径，独立函数以便页面自持）。
Map<String, _CityAgg> _aggregateForFullMap(
  List<Map<String, dynamic>> trips,
  ChinaGeoData? geo,
  List<String> known,
) =>
    _aggregateCityTrips(trips, geo: geo, known: known);

/// 把旅行记录聚合成「已点亮城市」标记（新版足迹地图卡与旧版地图共用同一口径）。
///
/// 同城多条旅程合并；城市名优先匹配内置城市库拿可靠坐标，否则使用行程自带的合理经纬度，
/// 再不行才退回省份中心近似落点（`hasCoords == false`）。
Map<String, _CityAgg> _aggregateCityTrips(
  List<Map<String, dynamic>> trips, {
  required ChinaGeoData? geo,
  required List<String> known,
}) {
  final byKey = <String, _CityAgg>{};
  for (final trip in trips) {
    final prov = tripProvinceShort(trip, knownShortNames: known);
    final rawCity = (trip['city_name'] ?? '').toString().trim();
    final cityLabel = rawCity.isNotEmpty ? rawCity : prov;
    if (cityLabel.isEmpty) continue;
    final lat = _numOrNull(trip['lat']);
    final lng = _numOrNull(trip['lng']);
    final located = findChinaCity(cityLabel, preferProvince: prov.isEmpty ? null : prov);
    double lon;
    double latOut;
    bool hasCoords;
    String displayName;
    String aggProvince;
    if (located != null) {
      displayName = located.city.name;
      aggProvince = located.province;
      lon = located.city.lng;
      latOut = located.city.lat;
      hasCoords = true;
    } else if (lat != null && lng != null && lat >= 3.0 && lat <= 55.0 && lng >= 72.0 && lng <= 136.5) {
      displayName = cityLabel;
      aggProvince = prov;
      lon = lng;
      latOut = lat;
      hasCoords = true;
    } else {
      final pc = geo?.byShortName(prov);
      if (pc == null) continue;
      displayName = cityLabel;
      aggProvince = prov;
      lon = pc.centerLonLat.dx;
      latOut = pc.centerLonLat.dy;
      hasCoords = false;
    }
    final key = '$aggProvince|${cityStem(displayName)}';
    final agg = byKey.putIfAbsent(
      key,
      () => _CityAgg(name: displayName, province: aggProvince, lon: lon, lat: latOut, hasCoords: hasCoords),
    );
    agg.trips.add(trip);
    for (final u in tripPhotoUrls(trip)) {
      if (!agg.photos.contains(u)) agg.photos.add(u);
    }
  }
  return byKey;
}

double? _numOrNull(dynamic v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim());
  return null;
}

/// 行程开始日期是否落在最近一年内（用于点亮省份的「最近去过」高亮）。
bool _isTripInRecentYear(Map<String, dynamic> trip) {
  final d = parseIsoDate((trip['start_date'] ?? '').toString());
  if (d == null) return false;
  final now = DateTime.now();
  final diff = DateTime(now.year, now.month, now.day).difference(d).inDays;
  return diff >= -1 && diff <= 366;
}

/// 已点亮标签的绘制数据：TextPainter + 纯几何候选。
class _LitLabel {
  const _LitLabel({required this.painter, required this.candidate, required this.isCity});

  final TextPainter painter;
  final TravelLabelCandidate candidate;
  final bool isCity;
}

// -----------------------------------------------------------------------------
// 新版足迹地图卡（TravelPage 使用）：只标注已点亮省份/城市
// -----------------------------------------------------------------------------

/// 已点亮城市点击回调：城市名、所属省份简称、该城市下的全部行程。
typedef TravelCityTapCallback = void Function(
  String cityName,
  String provinceShort,
  List<Map<String, dynamic>> cityTrips,
);

/// 足迹地图卡：放在统计条与按年时间轴之间。
///
/// - 只绘制并标注「已点亮」的省份与城市；未点亮的地方不画点、不画标签；
/// - 默认视图显示已点亮省份名，放大地图到 [kTravelCityLabelMinScale] 后显示已点亮城市名，
///   标签位置由 [pickTravelLabels] 在屏幕坐标上贪心避让；
/// - 右上角 `?` 打开操作说明（不再把「双指缩放/拖动」常驻在图下方）；
/// - 点击已点亮城市（无需先放大）→ [onCityTap]，由页面弹出底部 sheet。
class TravelMapCard extends StatefulWidget {
  const TravelMapCard({
    super.key,
    required this.trips,
    this.onCityTap,
    this.height = 240,
  });

  final List<Map<String, dynamic>> trips;
  final TravelCityTapCallback? onCityTap;
  final double height;

  @override
  State<TravelMapCard> createState() => _TravelMapCardState();
}

class _TravelMapCardState extends State<TravelMapCard> {
  ChinaGeoData? _geo;
  bool _geoFailed = false;

  @override
  void initState() {
    super.initState();
    _loadGeo();
  }

  Future<void> _loadGeo() async {
    try {
      final data = await loadChinaGeoData();
      if (!mounted) return;
      setState(() => _geo = data);
    } catch (_) {
      if (!mounted) return;
      setState(() => _geoFailed = true);
    }
  }

  void _reload() {
    setState(() => _geoFailed = false);
    _loadGeo();
  }

  Future<void> _showHelp() {
    final rows = <(IconData, String)>[
      (Icons.gesture_rounded, '双指缩放、拖动平移，双击地图可快速放大。'),
      (Icons.add_circle_outline_rounded, '右上角 + / - 逐级缩放，准星按钮自动适配已点亮城市。'),
      (Icons.touch_app_rounded, '放大后显示城市名；点击金色城市，可查看该城市的足迹与照片。'),
    ];
    return showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: const Text('地图怎么看'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final r in rows)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(r.$1, size: 18, color: cs.primary),
                      const SizedBox(width: 8),
                      Expanded(child: Text(r.$2, style: const TextStyle(fontSize: 13, height: 1.45))),
                    ],
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('知道了')),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final geo = _geo;
    final known = geo?.shortNames ?? const <String>[];
    final trips = widget.trips;
    final aggs = _aggregateCityTrips(trips, geo: geo, known: known).values.toList(growable: false);
    final provinceCounts = <String, int>{};
    final recentProvinces = <String>{};
    for (final trip in trips) {
      final prov = tripProvinceShort(trip, knownShortNames: known);
      if (prov.isEmpty) continue;
      provinceCounts[prov] = (provinceCounts[prov] ?? 0) + 1;
      if (_isTripInRecentYear(trip)) recentProvinces.add(prov);
    }
    final fitPoints = <Offset>[
      for (final a in aggs)
        if (a.hasCoords) Offset(a.lon, a.lat),
    ];

    return AppCard(
      padding: const EdgeInsets.fromLTRB(kGapCard + 2, kGapItem, kGapCard + 2, kGapCard),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.public_rounded, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '足迹地图',
                  style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: cs.onSurface),
                ),
              ),
              if (provinceCounts.isNotEmpty)
                Text(
                  '${provinceCounts.length} 省 · ${aggs.length} 城',
                  style: text.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              IconButton(
                key: const ValueKey('travel-map-help'),
                tooltip: '地图操作说明',
                onPressed: _showHelp,
                icon: const Icon(Icons.help_outline_rounded),
                iconSize: 20,
                style: IconButton.styleFrom(
                  foregroundColor: cs.onSurfaceVariant,
                  minimumSize: const Size(34, 34),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(kRadiusControl),
            child: Container(
              height: widget.height,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFFF1F7F6), Color(0xFFE4F0F5)],
                ),
                borderRadius: BorderRadius.circular(kRadiusControl),
                border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
              ),
              child: geo != null
                  ? _FootprintMapCanvas(
                      geo: geo,
                      cities: aggs,
                      provinceCounts: provinceCounts,
                      recentProvinces: recentProvinces,
                      selectedProvince: null,
                      fitPoints: fitPoints,
                      litOnly: true,
                      cityTapAnyZoom: true,
                      insetSize: const Size(42, 52),
                      onCityTap: (agg) => widget.onCityTap?.call(
                        agg.name,
                        agg.province,
                        List<Map<String, dynamic>>.unmodifiable(agg.trips),
                      ),
                    )
                  : _geoFailed
                      ? _MapGeoError(onRetry: _reload)
                      : const Center(
                          child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
                        ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MapGeoError extends StatelessWidget {
  const _MapGeoError({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.map_outlined, size: 28, color: cs.onSurfaceVariant),
          const SizedBox(height: 4),
          Text('地图底图加载失败', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          TextButton(onPressed: onRetry, child: const Text('重新加载')),
        ],
      ),
    );
  }
}
