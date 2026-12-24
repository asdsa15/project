// 足迹平面层（2026-12-24 重做）：与球面同色系的自绘省级平面图，完全离线。
//
// 选型理由：省界多边形自绘（china_provinces.json）观感可与球面完全统一、
// 无瓦片加载与版权角标、离线可用、性能可控（路径预计算缓存）；MapLibre
// 街道/高德/卫星仍作为二级图层保留在 TravelInteractiveMap 里。
// 旧米黄纸感自绘图（travel_footprint_view.dart）已删除，本文件为其替代。
//
// 视觉：平面层跟随三模板 × 深浅色（TravelFlatPalette），蓝青陆地两档分层、
// 点亮省份暖色渐变发光、城市照片钉/光点、路线弧线；省名按缩放分级 +
// 贪心碰撞避让（utils/travel_flat_labels.dart），密集区不重叠。
// 统计只在底部抽屉出现，本层不放统计条（旧版重复三次且被按钮遮挡）。

import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb, setEquals;
import 'package:flutter/material.dart';

import '../theme/template_style.dart';
import '../utils/china_geo.dart';
import '../utils/footprint.dart';
import '../utils/home_template_prefs.dart';
import '../utils/travel_stats.dart'
    show ProvinceVisitSummary, buildProvinceVisitSummaries, normalizeTripTransportMode;
import '../utils/travel_flat_labels.dart';
import 'travel_city_marks.dart';
import 'travel_visual_palette.dart';

bool _isFlutterTestEnv() => !kIsWeb && Platform.environment['FLUTTER_TEST'] == 'true';

/// 足迹平面层（默认展开层）。
class TravelFlatMapView extends StatefulWidget {
  const TravelFlatMapView({
    super.key,
    required this.trips,
    required this.marks,
    this.knownProvinceShortNames = const <String>[],
    this.onCityTap,
    this.onAddTrip,
    this.selectedCityKey,
    this.disableAnimations = false,
    this.initialGeo,
    this.memberId,
  });

  final List<Map<String, dynamic>> trips;
  final TravelCityMarks marks;
  final List<String> knownProvinceShortNames;
  final ValueChanged<TravelCityMark>? onCityTap;
  final VoidCallback? onAddTrip;
  final String? selectedCityKey;
  final bool disableAnimations;

  /// 测试注入底图几何（不传时异步加载 assets/china_provinces.json，带全局缓存）。
  final ChinaGeoData? initialGeo;
  final String? memberId;

  @override
  State<TravelFlatMapView> createState() => TravelFlatMapViewState();
}

class TravelFlatMapViewState extends State<TravelFlatMapView>
    with SingleTickerProviderStateMixin {
  final TransformationController _transform = TransformationController();
  ChinaGeoData? _geo;
  Size? _canvasSize;
  AnimationController? _focusCtrl;
  Animation<Matrix4>? _focusAnim;

  /// 当前缩放（分桶 0.05，避免每帧 setState；驱动省名分级与标记尺寸）。
  double _scale = 1.0;

  @override
  void initState() {
    super.initState();
    _geo = widget.initialGeo;
    if (_geo == null) _loadGeo();
    _transform.addListener(_onTransformChanged);
  }

  Future<void> _loadGeo() async {
    final data = await loadChinaGeoData();
    if (!mounted || _geo != null) return;
    setState(() => _geo = data);
  }

  @override
  void dispose() {
    _transform.removeListener(_onTransformChanged);
    _focusCtrl?.dispose();
    _transform.dispose();
    super.dispose();
  }

  void _onTransformChanged() {
    final s = _transform.value.getMaxScaleOnAxis();
    final bucket = (s * 20).round() / 20;
    if (bucket != _scale && mounted) {
      setState(() => _scale = bucket);
    }
  }

  void _onFocusTick() {
    final anim = _focusAnim;
    if (anim != null) _transform.value = anim.value;
  }

  /// 重置缩放 / 平移（「定位到全部足迹」调用）。
  void resetView() {
    _focusCtrl?.stop();
    _focusAnim = null;
    _transform.value = Matrix4.identity();
  }

  /// 镜头联动：平移到城市并放大到至少 2.2×。
  void focusCity(TravelCityMark city, {bool animate = true}) {
    final size = _canvasSize;
    if (size == null || size.isEmpty || !city.located) return;
    final pos = _project(Offset(city.lng, city.lat), size);
    final curScale = _transform.value.getMaxScaleOnAxis();
    final scale = (curScale < 2.2 ? 2.2 : curScale).clamp(1.0, 6.0).toDouble();
    final tx = size.width / 2 - pos.dx * scale;
    final ty = size.height * 0.42 - pos.dy * scale;
    final target = Matrix4.identity()
      ..translate(tx, ty)
      ..scale(scale);
    _focusCtrl?.stop();
    if (!animate || widget.disableAnimations || _isFlutterTestEnv()) {
      _focusAnim = null;
      _transform.value = target;
      return;
    }
    _focusCtrl ??=
        AnimationController(vsync: this, duration: const Duration(milliseconds: 340));
    _focusAnim = Matrix4Tween(begin: _transform.value.clone(), end: target)
        .animate(CurvedAnimation(parent: _focusCtrl!, curve: Curves.easeOutCubic));
    _focusCtrl!.removeListener(_onFocusTick);
    _focusCtrl!.addListener(_onFocusTick);
    _focusCtrl!.forward(from: 0);
  }

  double get currentScale => _transform.value.getMaxScaleOnAxis();

  /// 地图带：顶部给 AppBar + 切换胶囊/控件留位，底部给抽屉留位，
  /// 中国版图在带内等比居中，背景渐变+经纬网铺满全屏不留白板。
  ({double top, double height}) _band(Size size) {
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 58;
    final bottom = size.height * 0.84;
    return (top: topInset, height: math.max(180.0, bottom - topInset));
  }

  Offset _project(Offset lonLat, Size size) {
    final band = _band(size);
    final p = projectLonLat(lonLat, Size(size.width, band.height), pad: 2);
    return Offset(p.dx, p.dy + band.top);
  }

  void _onCanvasTap(Offset localPos, Size size) {
    final geo = _geo;
    if (geo == null || geo.provinces.isEmpty) return;
    final band = _band(size);
    final prov = hitTestProvince(
      geo,
      Offset(localPos.dx, localPos.dy - band.top),
      Size(size.width, band.height),
      labelTolerance: 18,
    );
    if (prov != null) _showProvinceSheet(prov);
  }

  Future<void> _showProvinceSheet(ChinaProvince prov) async {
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

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: HomeTemplateStore.instance,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final style = HomeTemplateStyle.of(
          HomeTemplateStore.instance.effectiveFor(widget.memberId),
          dark: cs.brightness == Brightness.dark,
        );
        final palette = TravelFlatPalette.of(cs, style);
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
        final provinceSummaries = buildProvinceVisitSummaries(
          widget.trips,
          knownProvinceShortNames: known,
        );

        return LayoutBuilder(
          builder: (context, constraints) {
            final size = constraints.biggest;
            _canvasSize = size;
            final band = _band(size);

            // 省名避让（屏幕坐标碰撞，保证不重叠）。
            final labelCenters = <String, Offset>{};
            final candidates = <FlatLabelCandidate>[];
            if (geo != null) {
              for (final p in geo.provinces) {
                final center = _project(p.labelLonLat, size) +
                    (kProvinceLabelOffset[p.shortName] ?? Offset.zero);
                labelCenters[p.shortName] = center;
                candidates.add(FlatLabelCandidate(
                  shortName: p.shortName,
                  center: center,
                  lit: litProvinces.contains(p.shortName),
                ));
              }
            }
            final visibleLabels = declutterProvinceLabels(candidates, scale: _scale);

            return Stack(
              key: const ValueKey('travel-footprint-view'),
              fit: StackFit.expand,
              children: [
                Positioned.fill(
                  child: InteractiveViewer(
                    key: const ValueKey('travel-footprint-viewer'),
                    transformationController: _transform,
                    minScale: 1.0,
                    maxScale: 6.0,
                    boundaryMargin: const EdgeInsets.all(72),
                    panEnabled: true,
                    scaleEnabled: true,
                    child: SizedBox(
                      width: size.width,
                      height: size.height,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Positioned.fill(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTapUp: (d) => _onCanvasTap(d.localPosition, size),
                              child: RepaintBoundary(
                                child: CustomPaint(
                                  key: const ValueKey('travel-footprint-canvas'),
                                  painter: _FlatMapPainter(
                                    geo: geo,
                                    routes: widget.marks.routes,
                                    litProvinces: litProvinces,
                                    palette: palette,
                                    provinceSummaries: provinceSummaries,
                                    bandTop: band.top,
                                    bandHeight: band.height,
                                    scale: _scale,
                                    visibleLabels: visibleLabels,
                                    labelCenters: labelCenters,
                                  ),
                                  size: size,
                                ),
                              ),
                            ),
                          ),
                          if (geo != null)
                            for (final p in geo.provinces) _provinceTarget(p, size),
                          for (final c in widget.marks.pins)
                            _cityMarker(c, size, palette),
                        ],
                      ),
                    ),
                  ),
                ),
                // 图例小胶囊（左下，抽屉上方；不放统计，避免重复）。
                Positioned(
                  left: 12,
                  bottom: size.height * 0.16 + 14,
                  child: _buildLegend(palette),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildLegend(TravelFlatPalette palette) {
    Widget item(Color color, String text, {bool ring = false}) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: ring ? Colors.transparent : color,
                border: ring ? Border.all(color: color, width: 1.4) : null,
              ),
            ),
            const SizedBox(width: 4),
            Text(
              text,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: palette.panelSubText,
              ),
            ),
          ],
        );
    return Container(
      key: const ValueKey('travel-footprint-legend'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: palette.panelBg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: palette.panelBorder),
        boxShadow: [
          BoxShadow(
            color: palette.shadow.withValues(alpha: 0.10),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          item(palette.landLit, '已点亮'),
          const SizedBox(width: 10),
          item(palette.landB, '未点亮', ring: true),
          const SizedBox(width: 10),
          item(palette.dot, '城市'),
        ],
      ),
    );
  }

  Widget _provinceTarget(ChinaProvince p, Size size) {
    final pos = _project(p.labelLonLat, size);
    return Positioned(
      left: pos.dx - 16,
      top: pos.dy - 16,
      width: 32,
      height: 32,
      child: Semantics(
        button: true,
        label: '${p.fullName}足迹',
        child: GestureDetector(
          key: ValueKey('travel-footprint-province-${p.shortName}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _showProvinceSheet(p),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  Widget _cityMarker(TravelCityMark city, Size size, TravelFlatPalette palette) {
    final pos = _project(Offset(city.lng, city.lat), size);
    final selected = widget.selectedCityKey == city.key;
    // 标记尺寸随缩放反向收敛（屏幕上大致恒定，放大不糊成一团）。
    final k = 1 / math.sqrt(_scale);
    final pin = (city.photos.isNotEmpty ? 30.0 : 16.0) * k;
    final boxW = 72.0 * k;
    final boxH = pin + 28.0 * k;
    return Positioned(
      left: pos.dx - boxW / 2,
      top: pos.dy - pin / 2,
      width: boxW,
      height: boxH,
      child: Semantics(
        button: true,
        label: '${city.name}，去过 ${city.visitCount} 次',
        child: GestureDetector(
          key: ValueKey('travel-footprint-city-${city.key}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => widget.onCityTap?.call(city),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: pin,
                height: pin,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: palette.dot,
                  border: Border.all(
                    color: selected ? palette.dot : palette.dotCore,
                    width: selected ? 2.4 * k : 1.8 * k,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: palette.dot.withValues(alpha: 0.55),
                      blurRadius: 10 * k,
                      spreadRadius: 1.5 * k,
                    ),
                  ],
                ),
                child: city.photos.isEmpty
                    ? Center(
                        child: Container(
                          width: pin * 0.38,
                          height: pin * 0.38,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: palette.dotCore,
                          ),
                        ),
                      )
                    : ClipOval(
                        child: Image.network(
                          city.photos.first,
                          fit: BoxFit.cover,
                          cacheWidth: 90,
                          errorBuilder: (context, error, stackTrace) => Icon(
                            Icons.place,
                            size: pin * 0.6,
                            color: palette.dotCore,
                          ),
                        ),
                      ),
              ),
              SizedBox(height: 3 * k),
              Container(
                constraints: BoxConstraints(maxWidth: boxW),
                padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
                decoration: BoxDecoration(
                  color: palette.panelBg,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: selected ? palette.dot : palette.panelBorder,
                    width: selected ? 1.2 : 0.7,
                  ),
                ),
                child: Text(
                  city.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5 * k,
                    fontWeight: FontWeight.w800,
                    height: 1.15,
                    color: palette.panelText,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 平面图路径缓存：省界/经纬网按画布尺寸预计算，静止不重建。
class _FlatGeometry {
  const _FlatGeometry({
    required this.provincePaths,
    required this.graticule,
    required this.nineDash,
  });

  /// shortName → Path（画布坐标）。
  final Map<String, Path> provincePaths;
  final Path graticule;
  final Path nineDash;

  static final Map<String, _FlatGeometry> _cache = <String, _FlatGeometry>{};

  static _FlatGeometry obtain({
    required ChinaGeoData geo,
    required Size size,
    required double bandTop,
    required double bandHeight,
  }) {
    final key = <Object?>[
      identityHashCode(geo),
      size.width.round(),
      size.height.round(),
      bandTop.round(),
      bandHeight.round(),
    ].join('|');
    final cached = _cache[key];
    if (cached != null) return cached;
    if (_cache.length >= 12) _cache.clear();

    Offset project(Offset lonLat) {
      final p = projectLonLat(lonLat, Size(size.width, bandHeight), pad: 2);
      return Offset(p.dx, p.dy + bandTop);
    }

    Path ringPath(List<Offset> ring) {
      final path = Path();
      if (ring.length < 3) return path;
      final first = project(ring[0]);
      path.moveTo(first.dx, first.dy);
      for (var i = 1; i < ring.length; i++) {
        final p = project(ring[i]);
        path.lineTo(p.dx, p.dy);
      }
      path.close();
      return path;
    }

    final provincePaths = <String, Path>{};
    for (final province in geo.provinces) {
      final path = Path()..fillType = PathFillType.evenOdd;
      for (final poly in province.polys) {
        for (final ring in poly) {
          path.addPath(ringPath(ring), Offset.zero);
        }
      }
      provincePaths[province.shortName] = path;
    }
    // 南海诸岛并入海南呈现。
    final hainan = provincePaths['海南'];
    if (hainan != null) {
      for (final ring in geo.southIslands) {
        hainan.addPath(ringPath(ring), Offset.zero);
      }
    }
    final nineDash = Path();
    for (final ring in geo.nineDash) {
      nineDash.addPath(ringPath(ring), Offset.zero);
    }

    // 经纬网（每 10°），铺满背景带。
    final graticule = Path();
    for (var lng = 80.0; lng <= 130.0; lng += 10) {
      var penDown = false;
      for (var lat = 18.0; lat <= 54.0; lat += 2) {
        final p = project(Offset(lng, lat));
        if (!penDown) {
          graticule.moveTo(p.dx, p.dy);
          penDown = true;
        } else {
          graticule.lineTo(p.dx, p.dy);
        }
      }
    }
    for (var lat = 20.0; lat <= 50.0; lat += 10) {
      var penDown = false;
      for (var lng = 74.0; lng <= 135.0; lng += 2) {
        final p = project(Offset(lng, lat));
        if (!penDown) {
          graticule.moveTo(p.dx, p.dy);
          penDown = true;
        } else {
          graticule.lineTo(p.dx, p.dy);
        }
      }
    }

    final built = _FlatGeometry(
      provincePaths: provincePaths,
      graticule: graticule,
      nineDash: nineDash,
    );
    _cache[key] = built;
    return built;
  }
}

class _FlatMapPainter extends CustomPainter {
  const _FlatMapPainter({
    required this.geo,
    required this.routes,
    required this.litProvinces,
    required this.palette,
    required this.provinceSummaries,
    required this.bandTop,
    required this.bandHeight,
    required this.scale,
    required this.visibleLabels,
    required this.labelCenters,
  });

  final ChinaGeoData? geo;
  final List<TravelRoute> routes;
  final Set<String> litProvinces;
  final TravelFlatPalette palette;
  final Map<String, ProvinceVisitSummary> provinceSummaries;
  final double bandTop;
  final double bandHeight;
  final double scale;
  final Set<String> visibleLabels;
  final Map<String, Offset> labelCenters;

  Offset _project(Offset lonLat, Size size) {
    final p = projectLonLat(lonLat, Size(size.width, bandHeight), pad: 2);
    return Offset(p.dx, p.dy + bandTop);
  }

  @override
  void paint(Canvas canvas, Size size) {
    // 背景渐变铺满全屏（与球面夜空同族，深浅色由 palette 决定）。
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(0, size.height),
          <Color>[palette.backdropTop, palette.backdropBottom],
        ),
    );
    final geo = this.geo;
    if (geo == null) return;
    final geometry = _FlatGeometry.obtain(
      geo: geo,
      size: size,
      bandTop: bandTop,
      bandHeight: bandHeight,
    );

    canvas.drawPath(
      geometry.graticule,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.7 / scale
        ..color = palette.graticule,
    );

    // 省份填色：未点亮两档交替分层；已点亮暖色渐变 + 外发光描边。
    for (var i = 0; i < geo.provinces.length; i++) {
      final province = geo.provinces[i];
      final path = geometry.provincePaths[province.shortName];
      if (path == null) continue;
      final lit = litProvinces.contains(province.shortName);
      if (!lit) {
        canvas.drawPath(
          path,
          Paint()..color = i.isEven ? palette.landA : palette.landB,
        );
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.8 / scale
            ..strokeJoin = StrokeJoin.round
            ..color = palette.border,
        );
        continue;
      }
      final rect = path.getBounds();
      if (rect.isEmpty) continue;
      final summary = provinceSummaries[province.shortName];
      final intensity =
          ((((summary?.visitCount ?? 1) - 1) * 0.18) +
                  (((summary?.stayDays ?? 1) - 1) * 0.035))
              .clamp(0.0, 1.0)
              .toDouble();
      final base = Color.lerp(palette.landLit, palette.landLitDeep, intensity * 0.7)!;
      canvas.drawPath(
        path,
        Paint()
          ..shader = ui.Gradient.linear(
            rect.topLeft,
            rect.bottomRight,
            <Color>[palette.landLitLight, base, palette.landLitDeep],
            const <double>[0.0, 0.55, 1.0],
          ),
      );
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.4 / scale
          ..strokeJoin = StrokeJoin.round
          ..color = palette.landLit.withValues(alpha: 0.30),
      );
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0 / scale
          ..strokeJoin = StrokeJoin.round
          ..color = palette.litBorder,
      );
    }
    canvas.drawPath(
      geometry.nineDash,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8 / scale
        ..color = palette.border,
    );

    // 路线弧线：统一暖色，线型区分交通方式（飞机弧线 / 火车虚线 / 自驾实线）。
    for (final route in routes) {
      if (route.points.length < 2) continue;
      final pts = <Offset>[
        for (final pt in route.points)
          _project(Offset(pt.longitude, pt.latitude), size),
      ];
      for (var i = 1; i < pts.length; i++) {
        _drawRouteSegment(canvas, pts[i - 1], pts[i], route.modeForSegment(i - 1));
      }
    }

    // 省名（已避让集合；字号除以 scale，屏幕上恒定大小）。
    final fontSize = 10 / scale;
    for (final province in geo.provinces) {
      if (!visibleLabels.contains(province.shortName)) continue;
      final center = labelCenters[province.shortName];
      if (center == null) continue;
      final lit = litProvinces.contains(province.shortName);
      final style = TextStyle(
        fontSize: lit ? fontSize * 1.05 : fontSize,
        fontWeight: lit ? FontWeight.w800 : FontWeight.w600,
        height: 1.0,
        color: lit ? palette.labelLit : palette.label,
      );
      final tp = TextPainter(
        text: TextSpan(text: province.shortName, style: style),
        textDirection: TextDirection.ltr,
      )..layout();
      final origin = center - Offset(tp.width / 2, tp.height / 2);
      final halo = TextPainter(
        text: TextSpan(
          text: province.shortName,
          style: TextStyle(
            fontSize: style.fontSize,
            fontWeight: style.fontWeight,
            height: 1.0,
            foreground: Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2.4 / scale
              ..color = palette.labelHalo,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      halo.paint(canvas, origin);
      tp.paint(canvas, origin);
    }
  }

  void _drawRouteSegment(Canvas canvas, Offset a, Offset b, String mode) {
    if ((b - a).distance <= 0.01) return;
    final k = 1 / math.sqrt(scale);
    switch (normalizeTripTransportMode(mode)) {
      case 'plane':
        final mid = (a + b) / 2;
        final d = b - a;
        final dist = d.distance;
        final normal = Offset(-d.dy / dist, d.dx / dist);
        final ctrl = mid + normal * (dist * 0.16);
        final path = Path()
          ..moveTo(a.dx, a.dy)
          ..quadraticBezierTo(ctrl.dx, ctrl.dy, b.dx, b.dy);
        canvas.drawPath(
          path,
          Paint()
            ..color = palette.arc.withValues(alpha: 0.18)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5 * k
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawPath(
          path,
          Paint()
            ..color = palette.arc.withValues(alpha: 0.92)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0 * k
            ..strokeCap = StrokeCap.round,
        );
        break;
      case 'train':
        _drawDashed(
          canvas,
          a,
          b,
          Paint()
            ..color = palette.arc.withValues(alpha: 0.9)
            ..strokeWidth = 2.0 * k
            ..strokeCap = StrokeCap.round,
          dashLen: 7 * k,
          gapLen: 4 * k,
        );
        break;
      case 'car':
        canvas.drawLine(
          a,
          b,
          Paint()
            ..color = palette.arc.withValues(alpha: 0.85)
            ..strokeWidth = 1.5 * k
            ..strokeCap = StrokeCap.round,
        );
        break;
      default:
        _drawDashed(
          canvas,
          a,
          b,
          Paint()
            ..color = palette.arc.withValues(alpha: 0.8)
            ..strokeWidth = 1.6 * k
            ..strokeCap = StrokeCap.round,
          dashLen: 3 * k,
          gapLen: 5 * k,
        );
        break;
    }
  }

  void _drawDashed(
    Canvas canvas,
    Offset a,
    Offset b,
    Paint paint, {
    required double dashLen,
    required double gapLen,
  }) {
    final total = (b - a).distance;
    if (total <= 0.01) return;
    final dir = (b - a) / total;
    var d = 0.0;
    while (d < total) {
      final end = math.min(d + dashLen, total);
      canvas.drawLine(a + dir * d, a + dir * end, paint);
      d = end + gapLen;
    }
  }

  @override
  bool shouldRepaint(covariant _FlatMapPainter oldDelegate) =>
      oldDelegate.geo != geo ||
      oldDelegate.routes != routes ||
      oldDelegate.palette != palette ||
      oldDelegate.provinceSummaries != provinceSummaries ||
      oldDelegate.bandTop != bandTop ||
      oldDelegate.bandHeight != bandHeight ||
      oldDelegate.scale != scale ||
      !setEquals(oldDelegate.litProvinces, litProvinces) ||
      !setEquals(oldDelegate.visibleLabels, visibleLabels);
}
