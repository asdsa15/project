// 默认「自绘省级足迹视图」（v1.9 / 方案 §3.3-2、§3.4、§3.5）。
//
// 设计目标：最好看、最不像地图软件 —— 完全离线自绘中国省级地图：
// - 未点亮省份暖色纸感底色，已点亮省份主题色（terracotta）渐变填色 + 细省界；
// - 城市光点按年份着色，位于 WGS-84 投影位置（与高德 / OpenFreeMap 同一份坐标源）；
// - 年度航线用年份色虚线相连；
// - 双指缩放 / 拖动（InteractiveViewer），顶部统计条：点亮 X 省 · Y 城 · 里程 km · 足迹 %；
// - 点已点亮城市 → onCityTap（页面展开城市故事）；点未点亮省份 → 省份足迹弹层 + 「去点亮」；
// - 无瓦片、无版权角标、无缩放按钮；测试环境 / disableAnimations 时关闭脉冲动画，便于 pumpAndSettle。

import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb, setEquals;
import 'package:flutter/material.dart';

import '../utils/china_geo.dart';
import '../utils/footprint.dart';
import '../utils/travel_stats.dart';
import 'travel_city_marks.dart';

/// 顶部统计条文案：点亮 X 省 · Y 城 · 里程 Z km · 足迹 P%（选了年份时追加「· 2025 年」）。
String formatFootprintStats({
  required int litProvinces,
  required int cities,
  required double mileageKm,
  required int percent,
  int? year,
}) {
  final km = mileageKm <= 0
      ? '0'
      : (mileageKm >= 100 ? mileageKm.round().toString() : mileageKm.toStringAsFixed(1));
  final yearPart = year == null ? '' : ' · $year 年';
  return '点亮 $litProvinces 省 · $cities 城 · 里程 $km km · 足迹 $percent%$yearPart';
}

bool _isFlutterTestEnv() => !kIsWeb && Platform.environment['FLUTTER_TEST'] == 'true';

/// 自绘省级足迹视图（默认底图）。
class TravelFootprintView extends StatefulWidget {
  const TravelFootprintView({
    super.key,
    required this.trips,
    required this.marks,
    this.knownProvinceShortNames = const <String>[],
    this.onCityTap,
    this.onAddTrip,
    this.selectedCityKey,
    this.year,
    this.disableAnimations = false,
    this.initialGeo,
  });

  /// 已按视图 / 年份筛选过的行程。
  final List<Map<String, dynamic>> trips;

  /// 由同一份行程派生的城市标记与年度航线（WGS-84 坐标）。
  final TravelCityMarks marks;

  /// 34 个省级单位简称（与统计口径一致）。
  final List<String> knownProvinceShortNames;

  /// 点击已点亮城市（含省份弹层中的城市 chip）。
  final ValueChanged<TravelCityMark>? onCityTap;

  /// 省份弹层「去点亮」动作（页面打开编辑器）。
  final VoidCallback? onAddTrip;

  /// 当前选中的城市（光点高亮）。
  final String? selectedCityKey;

  /// 当前筛选年份（统计条展示用；null 表示全部年份）。
  final int? year;

  /// 关闭城市光点脉冲（测试环境 / 页面 disableMapAnimations）。
  final bool disableAnimations;

  /// 测试注入底图几何（不传时异步加载 assets/china_provinces.json，带全局缓存）。
  final ChinaGeoData? initialGeo;

  @override
  State<TravelFootprintView> createState() => TravelFootprintViewState();
}

class TravelFootprintViewState extends State<TravelFootprintView> with SingleTickerProviderStateMixin {
  final TransformationController _transform = TransformationController();
  ChinaGeoData? _geo;
  Size? _mapSize;
  AnimationController? _focusCtrl;
  Animation<Matrix4>? _focusAnim;
  bool _legendExpanded = false;

  @override
  void initState() {
    super.initState();
    _geo = widget.initialGeo;
    if (_geo == null) _loadGeo();
  }

  Future<void> _loadGeo() async {
    final data = await loadChinaGeoData();
    if (!mounted || _geo != null) return;
    setState(() => _geo = data);
  }

  @override
  void dispose() {
    _focusCtrl?.dispose();
    _transform.dispose();
    super.dispose();
  }

  void _onFocusTick() {
    final anim = _focusAnim;
    if (anim != null) _transform.value = anim.value;
  }

  /// 重置缩放 / 平移（页面「定位到全部足迹」在地图视图下调用）。
  void resetView() {
    _focusCtrl?.stop();
    _focusAnim = null;
    _transform.value = Matrix4.identity();
  }

  /// F2 镜头联动：把相机平移到城市并放大到至少 2.2×（WGS-84 投影）。
  /// 只在已布局且城市有可靠坐标时生效；测试 / disableAnimations 时直接跳转。
  void focusCity(TravelCityMark city, {bool animate = true}) {
    final size = _mapSize;
    if (size == null || size.isEmpty || !city.located) return;
    final pos = projectLonLat(Offset(city.lng, city.lat), size);
    final curScale = _transform.value.getMaxScaleOnAxis();
    final scale = (curScale < 2.2 ? 2.2 : curScale).clamp(1.0, 6.0).toDouble();
    final tx = size.width / 2 - pos.dx * scale;
    final ty = size.height / 2 - pos.dy * scale;
    final target = Matrix4.identity()
      ..translate(tx, ty)
      ..scale(scale);
    _focusCtrl?.stop();
    if (!animate || widget.disableAnimations || _isFlutterTestEnv()) {
      _focusAnim = null;
      _transform.value = target;
      return;
    }
    _focusCtrl ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 320));
    _focusAnim = Matrix4Tween(
      begin: _transform.value.clone(),
      end: target,
    ).animate(CurvedAnimation(parent: _focusCtrl!, curve: Curves.easeOutCubic));
    _focusCtrl!.removeListener(_onFocusTick);
    _focusCtrl!.addListener(_onFocusTick);
    _focusCtrl!.forward(from: 0);
  }

  /// 当前缩放倍率（测试 / 页面联动断言镜头是否放大到城市）。
  double get currentScale => _transform.value.getMaxScaleOnAxis();

  bool get _pulse => !widget.disableAnimations && !_isFlutterTestEnv();

  // ---------------------------------------------------------------------------
  // 命中 / 弹层
  // ---------------------------------------------------------------------------

  void _onCanvasTap(Offset localPos, Size mapSize, ChinaGeoData? geo) {
    if (geo == null || geo.provinces.isEmpty) return;
    final prov = hitTestProvince(geo, localPos, mapSize, labelTolerance: 18);
    if (prov != null) _showProvinceSheet(prov);
  }

  Future<void> _showProvinceSheet(ChinaProvince prov) async {
    // F1 省→市下钻：直接复用已聚合的城市标记（含无坐标城市，与统计口径一致），
    // 每城给出次数 / 停留 / 最近到访 / 出行类型 / 交通方式。
    final details = buildProvinceCityDetails(widget.marks, prov.shortName);
    final litCities = details.map((d) => d.mark).toList();
    final isLit = details.isNotEmpty;
    final visitYears = <int>{};
    for (final c in litCities) {
      for (final t in c.trips) {
        final y = parseIsoDate((t['start_date'] ?? '').toString())?.year;
        if (y != null) visitYears.add(y);
      }
    }
    final yearsText = (visitYears.toList()..sort((a, b) => b.compareTo(a))).join('、');
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final maxH = MediaQuery.of(ctx).size.height * 0.72;
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.of(ctx).viewInsets.bottom),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxH < 280 ? 280 : maxH),
              child: SingleChildScrollView(
                child: Column(
                  key: const ValueKey('travel-footprint-province-sheet'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: isLit ? cs.primary : cs.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            isLit ? Icons.auto_awesome_rounded : Icons.explore_outlined,
                            color: isLit ? cs.onPrimary : cs.onSurfaceVariant,
                            size: 21,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '${prov.fullName} · ${isLit ? '已点亮 ${litCities.length} 城' : '尚未点亮'}',
                                key: const ValueKey('travel-footprint-province-title'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cs.onSurface),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                isLit ? '点城市查看它的故事，或继续点亮下一座城。' : '去这里旅行并记录一段行程，就能点亮这个省份。',
                                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (details.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Text(
                            '城市墙 · 按到访次数',
                            key: const ValueKey('travel-footprint-province-city-wall'),
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: cs.onSurface),
                          ),
                          if (yearsText.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '去过的年份：$yearsText',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final d in details)
                            ActionChip(
                              key: ValueKey('travel-footprint-sheet-city-${d.key}'),
                              avatar: Container(
                                width: 10,
                                height: 10,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: travelVisitTypeColor(d.mark.dominantVisitType),
                                ),
                              ),
                              backgroundColor: cs.primary.withValues(alpha: 0.12),
                              labelStyle: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurface),
                              label: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    d.headline,
                                    key: ValueKey('travel-footprint-sheet-city-name-${d.key}'),
                                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurface),
                                  ),
                                  Text(
                                    d.detailLine,
                                    key: ValueKey('travel-footprint-sheet-city-detail-${d.key}'),
                                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                                  ),
                                ],
                              ),
                              onPressed: () {
                                Navigator.of(ctx).pop();
                                widget.onCityTap?.call(d.mark);
                              },
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 10),
                    Text(
                      '$kTravelBasemapSourceNote\n$kTravelCityCoordSourceNote',
                      key: const ValueKey('travel-footprint-source-note'),
                      style: TextStyle(fontSize: 10, height: 1.4, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 10),
                    FilledButton.icon(
                      key: const ValueKey('travel-footprint-province-go'),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        widget.onAddTrip?.call();
                      },
                      icon: const Icon(Icons.add_location_alt_outlined, size: 18),
                      label: Text(isLit ? '继续点亮' : '去点亮'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final geo = _geo;
    final known = widget.knownProvinceShortNames;

    final summary = known.isNotEmpty
        ? summarizeTrips(widget.trips, known)
        : FootprintSummary(
            litProvinces: {
              for (final c in widget.marks.pins)
                if (c.province.isNotEmpty) c.province,
            },
            cities: {
              for (final c in widget.marks.pins) '${c.province}|${c.name}',
            },
            tripCount: widget.trips.length,
            totalProvinces: 34,
          );
    final litProvinces = summary.litProvinces;
    final mileage = travelMileageKm(widget.marks.routes);
    final provinceSummaries = buildProvinceVisitSummaries(
      widget.trips,
      knownProvinceShortNames: known,
    );
    final statsText = formatFootprintStats(
      litProvinces: summary.litProvinceCount,
      cities: summary.cityCount,
      mileageKm: mileage,
      percent: summary.percent,
      year: widget.year,
    );

    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 6;
    final screenH = MediaQuery.sizeOf(context).height;

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final mapTop = topInset + (_legendExpanded ? 98 : 54);
        final bottomReserve = math.max(120.0, screenH * 0.16 + 16);
        var mapW = math.max(120.0, size.width - 16);
        final mapH = math.max(140.0, size.height - mapTop - bottomReserve);
        final mapSize = Size(mapW, mapH);
        _mapSize = mapSize;
        final mapLeft = (size.width - mapW) / 2;

        return Stack(
          key: const ValueKey('travel-footprint-view'),
          fit: StackFit.expand,
          children: [
            // 1) 暖色纸感背景（深色主题自动压暗）。
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: dark
                        ? const [Color(0xFF111923), Color(0xFF0B1118)]
                        : const [Color(0xFFFCF9F2), Color(0xFFF3ECDF)],
                  ),
                ),
              ),
            ),
            // 2) 可缩放 / 平移的地图画布。
            Positioned(
              left: mapLeft,
              top: mapTop,
              width: mapW,
              height: mapH,
              child: ClipRect(
                child: InteractiveViewer(
                  key: const ValueKey('travel-footprint-viewer'),
                  transformationController: _transform,
                  minScale: 1.0,
                  maxScale: 6.0,
                  boundaryMargin: const EdgeInsets.all(56),
                  panEnabled: true,
                  scaleEnabled: true,
                  child: SizedBox(
                    width: mapW,
                    height: mapH,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fill(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapUp: (d) => _onCanvasTap(d.localPosition, mapSize, geo),
                            child: CustomPaint(
                              key: const ValueKey('travel-footprint-canvas'),
                              painter: _FootprintPainter(
                                geo: geo,
                                routes: widget.marks.routes,
                                litProvinces: litProvinces,
                                dark: dark,
                                primary: cs.primary,
                                provinceSummaries: provinceSummaries,
                              ),
                              size: mapSize,
                            ),
                          ),
                        ),
                        // 3) 省份点击区域（透明命中区；文字由 painter 绘制，任意缩放清晰）。
                        if (geo != null)
                          for (final p in geo.provinces) _provinceTarget(p, mapSize),
                        // 4) 城市光点（WGS-84 投影；按年份着色、选中高亮、可脉冲）。
                        for (final c in widget.marks.pins) _cityMarker(c, mapSize, dark),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // 5) 顶部统计条（浮在 AppBar 下方，右侧给图层 / 定位按钮留位）。
            Positioned(
              left: 12,
              right: 68,
              top: topInset,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: dark ? const Color(0xF21E293B) : const Color(0xF7FFFFFF),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: (dark ? Colors.white : const Color(0xFF0F172A)).withValues(alpha: 0.08),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: dark ? 0.28 : 0.08),
                        blurRadius: 14,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      statsText,
                      key: const ValueKey('travel-footprint-stats'),
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        height: 1.2,
                        color: dark ? Colors.white : const Color(0xFF1F2937),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // 5.1) 图例：默认收起为轻量胶囊，点击展开（释放地图上半区留白）。
            Positioned(
              left: 12,
              right: 68,
              top: topInset + 42,
              child: Align(
                alignment: Alignment.centerLeft,
                child: _buildLegend(context, dark),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildLegend(BuildContext context, bool dark) {
    final textColor = dark ? Colors.white : const Color(0xFF1F2937);
    final small = TextStyle(fontSize: 9, fontWeight: FontWeight.w700, height: 1.1, color: textColor);
    Widget stateItem(String type) => Padding(
          padding: const EdgeInsets.only(right: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(shape: BoxShape.circle, color: travelVisitTypeColor(type)),
              ),
              const SizedBox(width: 2.5),
              Text(visitTypeLabel(type), style: small),
            ],
          ),
        );
    Widget modeItem(String mode) => Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              CustomPaint(
                size: const Size(18, 8),
                painter: _LegendLinePainter(mode: mode, color: dark ? Colors.white70 : const Color(0xFF475569)),
              ),
              const SizedBox(width: 2.5),
              Text(transportModeLabel(mode), style: small),
            ],
          ),
        );
    return GestureDetector(
      key: const ValueKey('travel-footprint-legend'),
      onTap: () => setState(() => _legendExpanded = !_legendExpanded),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: EdgeInsets.symmetric(horizontal: _legendExpanded ? 10 : 8, vertical: _legendExpanded ? 6 : 4),
        decoration: BoxDecoration(
          color: dark ? const Color(0xDC1E293B) : const Color(0xEBFFFFFF),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: (dark ? Colors.white : const Color(0xFF0F172A)).withValues(alpha: 0.08)),
          boxShadow: [
            BoxShadow(color: Colors.black.withValues(alpha: dark ? 0.22 : 0.05), blurRadius: 8, offset: const Offset(0, 2)),
          ],
        ),
        child: _legendExpanded
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('图例 · 颜色深浅代表到访频次', style: small),
                      const SizedBox(width: 6),
                      Icon(Icons.expand_less_rounded, size: 13, color: textColor.withValues(alpha: 0.7)),
                    ],
                  ),
                  const SizedBox(height: 4),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [for (final type in kTripVisitTypes) stateItem(type)],
                    ),
                  ),
                  const SizedBox(height: 3),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Text('航线', style: small),
                        ),
                        for (final mode in kTripTransportModes) modeItem(mode),
                      ],
                    ),
                  ),
                ],
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.palette_outlined, size: 12, color: textColor.withValues(alpha: 0.72)),
                  const SizedBox(width: 4),
                  Text('图例', style: small),
                  const SizedBox(width: 2),
                  Icon(Icons.expand_more_rounded, size: 13, color: textColor.withValues(alpha: 0.65)),
                ],
              ),
      ),
    );
  }

  Widget _provinceTarget(ChinaProvince p, Size mapSize) {
    final pos = projectLonLat(p.labelLonLat, mapSize);
    return Positioned(
      left: pos.dx - 16,
      top: pos.dy - 16,
      width: 32,
      height: 32,
      child: GestureDetector(
        key: ValueKey('travel-footprint-province-${p.shortName}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => _showProvinceSheet(p),
        child: const SizedBox.expand(),
      ),
    );
  }

  Widget _cityMarker(TravelCityMark city, Size mapSize, bool dark) {
    final pos = projectLonLat(Offset(city.lng, city.lat), mapSize);
    final color = travelYearColor(latestTripYear(city));
    final selected = widget.selectedCityKey == city.key;
    return Positioned(
      left: pos.dx - 30,
      top: pos.dy - 9,
      width: 60,
      height: 46,
      child: GestureDetector(
        key: ValueKey('travel-footprint-city-${city.key}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.onCityTap?.call(city),
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.topCenter,
          children: [
            Positioned(
              top: 0,
              child: _CityGlowDot(
                color: color,
                selected: selected,
                pulse: _pulse,
                visitCount: city.visitCount,
                stayDays: city.stayDays,
                visitTypeColor: travelVisitTypeColor(city.dominantVisitType),
              ),
            ),
            Positioned(
              top: 18,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 60),
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: dark ? const Color(0xE61E293B) : const Color(0xEFFFFFFF),
                  borderRadius: BorderRadius.circular(999),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.12),
                      blurRadius: 4,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
                child: Text(
                  city.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w800,
                    height: 1.2,
                    color: dark ? Colors.white : const Color(0xFF1F2937),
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

/// 城市光点：年份色核心 + 出行类型色描边/外发光 + 外发光（可选呼吸脉冲）；
/// 光点大小随「到访次数 / 累计停留」变化；测试环境不启动 Ticker。
class _CityGlowDot extends StatefulWidget {
  const _CityGlowDot({
    required this.color,
    required this.selected,
    required this.pulse,
    this.visitCount = 1,
    this.stayDays = 0,
    this.visitTypeColor = const Color(0xFFF59E0B),
  });

  final Color color;
  final bool selected;
  final bool pulse;
  final int visitCount;
  final int stayDays;
  final Color visitTypeColor;

  @override
  State<_CityGlowDot> createState() => _CityGlowDotState();
}

class _CityGlowDotState extends State<_CityGlowDot> with SingleTickerProviderStateMixin {
  AnimationController? _controller;

  @override
  void initState() {
    super.initState();
    if (widget.pulse) _start();
  }

  @override
  void didUpdateWidget(covariant _CityGlowDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pulse && _controller == null) {
      _start();
    } else if (!widget.pulse && _controller != null) {
      _controller!.dispose();
      _controller = null;
    }
  }

  void _start() {
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))..repeat();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  /// 次数 / 停留 → 光点直径：1 次 13dp，每多一次 +1.1dp（最多 +4），
  /// 累计停留 ≥7 天再 +1.5dp；上限 18dp（保持中心不变）。
  double get _dotSize {
    final countBoost = (widget.visitCount - 1).clamp(0, 4) * 1.1;
    final stayBoost = widget.stayDays >= 7 ? 1.5 : 0.0;
    final base = 13.0 + countBoost + stayBoost;
    final selected = widget.selected ? 1.0 : 0.0;
    return (base + selected).clamp(13.0, 18.0).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final size = _dotSize;
    final core = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: widget.color,
        border: Border.all(color: widget.visitTypeColor, width: widget.selected ? 2.2 : 1.8),
        boxShadow: [
          BoxShadow(
            color: widget.visitTypeColor.withValues(alpha: 0.5),
            blurRadius: 8,
            spreadRadius: 1.5,
          ),
        ],
      ),
    );
    final ctrl = _controller;
    if (ctrl == null) {
      return SizedBox(width: 18, height: 18, child: Center(child: core));
    }
    return SizedBox(
      width: 18,
      height: 18,
      child: AnimatedBuilder(
        animation: ctrl,
        builder: (context, child) {
          final t = ctrl.value;
          return Stack(
            alignment: Alignment.center,
            children: [
              Transform.scale(
                scale: 1.0 + t * 1.5,
                child: Container(
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: widget.color.withValues(alpha: (1 - t) * 0.45),
                  ),
                ),
              ),
              child!,
            ],
          );
        },
        child: core,
      ),
    );
  }
}

/// 自绘足迹地图 painter：省界填色 + 年度虚线航线 + 省名标注。
class _FootprintPainter extends CustomPainter {
  _FootprintPainter({
    required this.geo,
    required this.routes,
    required this.litProvinces,
    required this.dark,
    required this.primary,
    this.provinceSummaries = const <String, ProvinceVisitSummary>{},
  });

  final ChinaGeoData? geo;
  final List<TravelRoute> routes;
  final Set<String> litProvinces;
  final bool dark;
  final Color primary;
  final Map<String, ProvinceVisitSummary> provinceSummaries;

  @override
  void paint(Canvas canvas, Size size) {
    final geo = this.geo;
    if (geo == null) return;

    // 1) 省级行政区填色 + 细省界。
    for (var i = 0; i < geo.provinces.length; i++) {
      final p = geo.provinces[i];
      final lit = litProvinces.contains(p.shortName);
      final path = Path()..fillType = PathFillType.evenOdd;
      var hasRing = false;
      for (final poly in p.polys) {
        for (final ring in poly) {
          if (ring.length < 3) continue;
          hasRing = true;
          final first = projectLonLat(ring[0], size);
          path.moveTo(first.dx, first.dy);
          for (var k = 1; k < ring.length; k++) {
            final s = projectLonLat(ring[k], size);
            path.lineTo(s.dx, s.dy);
          }
          path.close();
        }
      }
      if (!hasRing) continue;
      final rect = path.getBounds();
      if (rect.isEmpty) continue;

      final unlitFill = dark
          ? (i.isEven ? const Color(0xFF1A2430) : const Color(0xFF17202B))
          : (i.isEven ? const Color(0xFFF1EADB) : const Color(0xFFEDE4D3));
      // 先铺纸感底色（未点亮 / 已点亮半透明叠加的衬底）。
      canvas.drawPath(path, Paint()..color = unlitFill);

      if (lit) {
        // 已点亮：统一跟随当前主题色（primary）做克制的单色阶热力渐变，避免六色打架。
        final s = provinceSummaries[p.shortName];
        final intensity = (((s?.visitCount ?? 1) - 1) * 0.18 + ((s?.stayDays ?? 1) - 1) * 0.035)
            .clamp(0.0, 1.0)
            .toDouble();
        final base = Color.lerp(
          Color.lerp(primary, dark ? const Color(0xFF0F172A) : Colors.white, dark ? 0.28 : 0.34)!,
          primary,
          0.35 + 0.65 * intensity,
        )!;
        final alpha = 0.78 + 0.22 * intensity;
        final lightTint = Color.lerp(base, Colors.white, dark ? 0.10 : 0.18)!;
        final deepTint = Color.lerp(base, Colors.black, dark ? 0.22 : 0.10)!;
        final fill = Paint()
          ..shader = ui.Gradient.linear(
            rect.topLeft,
            rect.bottomRight,
            [
              lightTint.withValues(alpha: alpha),
              base.withValues(alpha: alpha),
              deepTint.withValues(alpha: alpha),
            ],
            const [0.0, 0.55, 1.0],
          );
        canvas.drawPath(path, fill);
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 3.2
            ..strokeJoin = StrokeJoin.round
            ..color = base.withValues(alpha: dark ? 0.28 : 0.18),
        );
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.9
            ..strokeJoin = StrokeJoin.round
            ..color = Colors.white.withValues(alpha: dark ? 0.45 : 0.72),
        );
      } else {
        // 未点亮：细省界。
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.7
            ..strokeJoin = StrokeJoin.round
            ..color = dark ? const Color(0xFF2C3A4B) : const Color(0xFFD6C9B2),
        );
      }
    }

    // 2) 年度航线：按交通方式区分线型（plane 弧线实线带箭头 / train 虚线 /
    //    car 细实线 / other 细虚线），颜色仍按年份取色。
    for (final r in routes) {
      if (r.points.length < 2) continue;
      final pts = [
        for (final pt in r.points) projectLonLat(Offset(pt.longitude, pt.latitude), size),
      ];
      final color = travelYearColor(r.year);
      for (var i = 1; i < pts.length; i++) {
        _drawRouteSegment(canvas, pts[i - 1], pts[i], r.modeForSegment(i - 1), color);
      }
    }

    // 3) 省名标注（点亮省份白色加粗，未点亮省份暖灰细字）。
    for (final p in geo.provinces) {
      final pos = projectLonLat(p.labelLonLat, size);
      if (pos.dx < -12 || pos.dx > size.width + 12 || pos.dy < -10 || pos.dy > size.height + 10) continue;
      final lit = litProvinces.contains(p.shortName);
      final style = TextStyle(
        fontSize: lit ? 9.2 : 8.4,
        fontWeight: lit ? FontWeight.w800 : FontWeight.w500,
        height: 1.0,
        color: lit
            ? Colors.white.withValues(alpha: 0.96)
            : (dark ? const Color(0x9994A3B8) : const Color(0x996B6252)),
      );
      final tp = TextPainter(
        text: TextSpan(text: p.shortName, style: style),
        textDirection: TextDirection.ltr,
      )..layout();
      final origin = pos - Offset(tp.width / 2, tp.height / 2);
      if (!lit) {
        final halo = TextPainter(
          text: TextSpan(
            text: p.shortName,
            style: TextStyle(
              fontSize: style.fontSize,
              fontWeight: style.fontWeight,
              height: 1.0,
              foreground: Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.8
                ..color = (dark ? const Color(0xFF17202B) : Colors.white).withValues(alpha: 0.7),
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        halo.paint(canvas, origin);
      }
      tp.paint(canvas, origin);
    }
  }

  void _drawRouteSegment(Canvas canvas, Offset a, Offset b, String mode, Color color) {
    if ((b - a).distance <= 0.01) return;
    switch (normalizeTripTransportMode(mode)) {
      case 'plane':
        // 飞机：向上拱起的实线弧线 + 末端箭头。
        final mid = (a + b) / 2;
        final d = b - a;
        final dist = d.distance;
        final normal = Offset(-d.dy / dist, d.dx / dist);
        final ctrl = mid + normal * (dist * 0.18);
        final path = Path()
          ..moveTo(a.dx, a.dy)
          ..quadraticBezierTo(ctrl.dx, ctrl.dy, b.dx, b.dy);
        canvas.drawPath(
          path,
          Paint()
            ..color = color.withValues(alpha: 0.16)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5.0
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawPath(
          path,
          Paint()
            ..color = color.withValues(alpha: 0.92)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.3
            ..strokeCap = StrokeCap.round,
        );
        // 箭头方向取终点切线（b - ctrl）。
        final dirRaw = b - ctrl;
        final dirLen = dirRaw.distance;
        if (dirLen > 0.01) {
          final dir = dirRaw / dirLen;
          final perp = Offset(-dir.dy, dir.dx);
          final base = b - dir * 7.0;
          final arrow = Path()
            ..moveTo(b.dx, b.dy)
            ..lineTo(base.dx + perp.dx * 3.6, base.dy + perp.dy * 3.6)
            ..lineTo(base.dx - perp.dx * 3.6, base.dy - perp.dy * 3.6)
            ..close();
          canvas.drawPath(arrow, Paint()..color = color.withValues(alpha: 0.95));
        }
        break;
      case 'train':
        // 火车 / 高铁：较粗虚线。
        canvas.drawLine(
          a,
          b,
          Paint()
            ..color = color.withValues(alpha: 0.16)
            ..strokeWidth = 5.0
            ..strokeCap = StrokeCap.round,
        );
        _drawDashedPolyline(
          canvas,
          [a, b],
          Paint()
            ..color = color.withValues(alpha: 0.9)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.3
            ..strokeCap = StrokeCap.round,
          dashLen: 7,
          gapLen: 4,
        );
        break;
      case 'car':
        // 自驾：细实线。
        canvas.drawLine(
          a,
          b,
          Paint()
            ..color = color.withValues(alpha: 0.86)
            ..strokeWidth = 1.5
            ..strokeCap = StrokeCap.round,
        );
        break;
      default:
        // 其他：细虚线（短划 + 大间隔）。
        _drawDashedPolyline(
          canvas,
          [a, b],
          Paint()
            ..color = color.withValues(alpha: 0.82)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.8
            ..strokeCap = StrokeCap.round,
          dashLen: 3,
          gapLen: 5,
        );
        break;
    }
  }

  void _drawDashedPolyline(
    Canvas canvas,
    List<Offset> pts,
    Paint paint, {
    double dashLen = 6,
    double gapLen = 4,
  }) {
    for (var i = 1; i < pts.length; i++) {
      final a = pts[i - 1];
      final b = pts[i];
      final total = (b - a).distance;
      if (total <= 0.01) continue;
      final dir = (b - a) / total;
      var d = 0.0;
      while (d < total) {
        final end = math.min(d + dashLen, total);
        canvas.drawLine(a + dir * d, a + dir * end, paint);
        d = end + gapLen;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _FootprintPainter oldDelegate) {
    return oldDelegate.geo != geo ||
        oldDelegate.routes != routes ||
        oldDelegate.dark != dark ||
        oldDelegate.primary != primary ||
        oldDelegate.provinceSummaries != provinceSummaries ||
        !setEquals(oldDelegate.litProvinces, litProvinces);
  }
}

/// 图例里的航线线型示例（与地图绘制保持一致的视觉语言）。
class _LegendLinePainter extends CustomPainter {
  const _LegendLinePainter({required this.mode, required this.color});

  final String mode;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final a = Offset(0, size.height / 2);
    final b = Offset(size.width, size.height / 2);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.8
      ..color = color;
    switch (normalizeTripTransportMode(mode)) {
      case 'plane':
        final path = Path()
          ..moveTo(a.dx, a.dy)
          ..quadraticBezierTo(size.width / 2, 0.5, b.dx, b.dy);
        canvas.drawPath(path, paint..strokeWidth = 2.0);
        break;
      case 'train':
        for (var x = 0.0; x < size.width; x += 5) {
          canvas.drawLine(Offset(x, a.dy), Offset(math.min(x + 3, size.width), b.dy), paint);
        }
        break;
      case 'car':
        canvas.drawLine(a, b, paint..strokeWidth = 1.2);
        break;
      default:
        for (var x = 0.0; x < size.width; x += 5) {
          canvas.drawLine(Offset(x, a.dy), Offset(math.min(x + 1.8, size.width), b.dy), paint);
        }
        break;
    }
  }

  @override
  bool shouldRepaint(covariant _LegendLinePainter oldDelegate) =>
      oldDelegate.mode != mode || oldDelegate.color != color;
}
