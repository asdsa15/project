// 足迹 F5 立体视图：纯 Flutter 自绘 3D 正交投影地球（不新增任何依赖）。
//
// - 离线底图：内置粗略大陆轮廓 + DataV.GeoAtlas 中国省界（assets/china_provinces.json），
//   标注「离线示意」；省界/城市坐标与二维地图同一份 WGS-84 数据，不做 GCJ 纠偏。
// - 投影：正交球面投影（中心经度 / 纬度 + 缩放），前半球的点可见（depth > 0）。
// - 交互：单指拖动旋转（纬度 ±80° 夹取，经度归一 -180~180）、双指捏合 / 滚轮缩放
//   （0.9–3.2 夹取）、点城市光点触发 onCityTap、选中城市 / 相机飞越（AnimationController）。
// - 筛选：直接接收页面已按视图 / 年份 / 成员筛选后的 trips 与 marks（与二维同一可见集合）。
// - 降级：仅进入 3D 时创建本组件；主动关闭、内存不足或渲染不可用时由
//   [shouldUseGlobeFallback] 判定回退二维地图（页面保持同一筛选）。

import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb, setEquals;
import 'package:flutter/gestures.dart' show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';

import '../utils/china_geo.dart';
import '../utils/footprint.dart';
import '../utils/travel_stats.dart';
import 'travel_city_marks.dart';

// ---------------------------------------------------------------------------
// 纯函数：投影 / 夹取 / 旋转 / 大圆弧线 / 降级判定
// ---------------------------------------------------------------------------

/// 地球视图最低建议可用内存（MB）；低于或系统提示低内存时回退二维。
const int kGlobeMinMemoryMb = 192;

/// 纬度夹取范围（避免翻转极点）。
const double kGlobeMinLat = -80.0;
const double kGlobeMaxLat = 80.0;

/// 缩放夹取范围。
const double kGlobeMinZoom = 0.9;
const double kGlobeMaxZoom = 3.2;

/// 默认初始视角（中国居中）。
const double kGlobeInitialLat = 32.0;
const double kGlobeInitialLng = 104.0;
const double kGlobeInitialZoom = 1.0;

/// 单个经纬度点在正交球面上的投影结果。
class GlobeProjection {
  const GlobeProjection({
    required this.offset,
    required this.depth,
    required this.unitX,
    required this.unitY,
  });

  /// 屏幕坐标（像素）。
  final Offset offset;

  /// 深度：>0 在正面半球（可见），=0 在边缘，<0 在背面。
  final double depth;

  /// 投影到单位球面的 x / y（用于把背面点压到边缘）。
  final double unitX;
  final double unitY;

  bool get visible => depth > 0;
}

/// 纯函数：正交球面投影。
///
/// 设中心经纬度 (centerLat, centerLng)，点 (lat, lng)：
///   λ = lng - centerLng，φ = lat，φ0 = centerLat
///   x = cosφ·sinλ
///   y = cosφ0·sinφ − sinφ0·cosφ·cosλ
///   z = sinφ0·sinφ + cosφ0·cosφ·cosλ
/// 屏幕坐标 = center + (x, −y) · radius · zoom。
GlobeProjection projectGlobePoint({
  required double lat,
  required double lng,
  required double centerLat,
  required double centerLng,
  required double radius,
  required Offset center,
  double zoom = 1.0,
}) {
  const d2r = math.pi / 180.0;
  if (!lat.isFinite || !lng.isFinite || !centerLat.isFinite || !centerLng.isFinite) {
    return GlobeProjection(offset: center, depth: -1, unitX: 0, unitY: 0);
  }
  final phi = lat * d2r;
  final lam = (lng - centerLng) * d2r;
  final phi0 = centerLat * d2r;
  final cosPhi = math.cos(phi);
  final sinPhi = math.sin(phi);
  final cosPhi0 = math.cos(phi0);
  final sinPhi0 = math.sin(phi0);
  final cosLam = math.cos(lam);
  final x = cosPhi * math.sin(lam);
  final y = cosPhi0 * sinPhi - sinPhi0 * cosPhi * cosLam;
  final z = sinPhi0 * sinPhi + cosPhi0 * cosPhi * cosLam;
  final r = radius * zoom;
  return GlobeProjection(
    offset: Offset(center.dx + x * r, center.dy - y * r),
    depth: z,
    unitX: x,
    unitY: y,
  );
}

/// 经度归一化到 [-180, 180)。
double normalizeGlobeLongitude(double lng) {
  if (!lng.isFinite) return 0;
  var l = lng;
  while (l >= 180) {
    l -= 360;
  }
  while (l < -180) {
    l += 360;
  }
  return l;
}

double clampGlobeLatitude(double lat) {
  if (!lat.isFinite) return 0;
  return lat.clamp(kGlobeMinLat, kGlobeMaxLat).toDouble();
}

double clampGlobeZoom(double zoom) {
  if (!zoom.isFinite) return kGlobeInitialZoom;
  return zoom.clamp(kGlobeMinZoom, kGlobeMaxZoom).toDouble();
}

/// 纯函数：拖动 (dx, dy) 像素后的新相机中心。向右拖 → 中心经度减小（地表随手指右移）。
({double lat, double lng}) rotateGlobeByDrag({
  required double centerLat,
  required double centerLng,
  required double dx,
  required double dy,
  required double radius,
  required double zoom,
}) {
  final r = math.max(1.0, radius * (zoom.isFinite && zoom > 0 ? zoom : 1.0));
  final degPerPx = 180.0 / (math.pi * r);
  return (
    lat: clampGlobeLatitude(centerLat + dy * degPerPx),
    lng: normalizeGlobeLongitude(centerLng - dx * degPerPx),
  );
}

/// 纯函数：大圆（球面 slerp）插值两点之间的经纬度；重合点退化为线性。
({double lat, double lng}) interpolateGreatCircle(
  double lat1,
  double lng1,
  double lat2,
  double lng2,
  double t,
) {
  const d2r = math.pi / 180.0;
  const r2d = 180.0 / math.pi;
  final p1 = lat1 * d2r, l1 = lng1 * d2r;
  final p2 = lat2 * d2r, l2 = lng2 * d2r;
  final x1 = math.cos(p1) * math.cos(l1);
  final y1 = math.cos(p1) * math.sin(l1);
  final z1 = math.sin(p1);
  final x2 = math.cos(p2) * math.cos(l2);
  final y2 = math.cos(p2) * math.sin(l2);
  final z2 = math.sin(p2);
  final dot = (x1 * x2 + y1 * y2 + z1 * z2).clamp(-1.0, 1.0).toDouble();
  final omega = math.acos(dot);
  if (omega.abs() < 1e-6 || math.sin(omega).abs() < 1e-6) {
    return (
      lat: lat1 + (lat2 - lat1) * t,
      lng: lng1 + (lng2 - lng1) * t,
    );
  }
  final a = math.sin((1 - t) * omega) / math.sin(omega);
  final b = math.sin(t * omega) / math.sin(omega);
  final x = a * x1 + b * x2;
  final y = a * y1 + b * y2;
  final z = a * z1 + b * z2;
  final lat = math.atan2(z, math.sqrt(x * x + y * y)) * r2d;
  final lng = math.atan2(y, x) * r2d;
  return (lat: lat, lng: lng);
}

/// 球面上的飞行 / 铁路 / 自驾弧线（源自已筛选行程派生出的年度航线）。
class GlobeArc {
  const GlobeArc({
    required this.year,
    required this.mode,
    required this.points,
    required this.fromKey,
    required this.toKey,
  });

  final int year;

  /// plane / train / car / other。
  final String mode;
  final List<({double lat, double lng})> points;
  final String fromKey;
  final String toKey;
}

/// 纯函数：把 [TravelCityMarks.routes] 展开为带交通方式的大圆弧线。
/// [marks] 必须由已按筛选条件过滤的行程派生（与二维地图同一可见集合）。
List<GlobeArc> buildGlobeArcs(
  TravelCityMarks marks, {
  int samplesPerSegment = 16,
}) {
  final samples = samplesPerSegment < 2 ? 2 : samplesPerSegment;
  final out = <GlobeArc>[];
  for (final route in marks.routes) {
    for (var i = 1; i < route.points.length; i++) {
      final a = route.points[i - 1];
      final b = route.points[i];
      final pts = <({double lat, double lng})>[];
      for (var s = 0; s <= samples; s++) {
        pts.add(interpolateGreatCircle(
          a.latitude,
          a.longitude,
          b.latitude,
          b.longitude,
          s / samples,
        ));
      }
      out.add(GlobeArc(
        year: route.year,
        mode: route.modeForSegment(i - 1),
        points: List<({double lat, double lng})>.unmodifiable(pts),
        fromKey: i - 1 < route.cityKeys.length ? route.cityKeys[i - 1] : '',
        toKey: i < route.cityKeys.length ? route.cityKeys[i] : '',
      ));
    }
  }
  return List<GlobeArc>.unmodifiable(out);
}

/// 纯函数：是否回退到二维地图（主动关闭 / 低内存设备 / 内存不足 / 渲染不可用）。
bool shouldUseGlobeFallback({
  required bool globeEnabled,
  bool lowMemoryDevice = false,
  bool renderingAvailable = true,
  int? availableMemoryMb,
}) {
  if (!globeEnabled) return true;
  if (!renderingAvailable) return true;
  if (lowMemoryDevice) return true;
  if (availableMemoryMb != null && availableMemoryMb < kGlobeMinMemoryMb) return true;
  return false;
}

/// 粗略大陆轮廓（仅用于球面示意，不用于地理测量）。
const List<List<({double lat, double lng})>> kGlobeLandRoughShapes = <List<({double lat, double lng})>>[
  <({double lat, double lng})>[
    (lat: 68, lng: 60),
    (lat: 72, lng: 100),
    (lat: 68, lng: 145),
    (lat: 52, lng: 140),
    (lat: 40, lng: 128),
    (lat: 22, lng: 120),
    (lat: 10, lng: 105),
    (lat: 8, lng: 78),
    (lat: 24, lng: 58),
    (lat: 40, lng: 44),
    (lat: 55, lng: 52),
    (lat: 68, lng: 60),
  ],
  <({double lat, double lng})>[
    (lat: 36, lng: -9),
    (lat: 50, lng: -5),
    (lat: 60, lng: 5),
    (lat: 70, lng: 20),
    (lat: 68, lng: 42),
    (lat: 48, lng: 40),
    (lat: 40, lng: 28),
    (lat: 36, lng: 10),
    (lat: 36, lng: -9),
  ],
  <({double lat, double lng})>[
    (lat: 35, lng: -17),
    (lat: 37, lng: 10),
    (lat: 31, lng: 32),
    (lat: 12, lng: 50),
    (lat: -10, lng: 40),
    (lat: -34, lng: 20),
    (lat: -8, lng: 12),
    (lat: 10, lng: -15),
    (lat: 35, lng: -17),
  ],
  <({double lat, double lng})>[
    (lat: 65, lng: -165),
    (lat: 70, lng: -140),
    (lat: 72, lng: -80),
    (lat: 55, lng: -55),
    (lat: 26, lng: -80),
    (lat: 15, lng: -95),
    (lat: 30, lng: -120),
    (lat: 50, lng: -130),
    (lat: 65, lng: -165),
  ],
  <({double lat, double lng})>[
    (lat: 10, lng: -80),
    (lat: 5, lng: -50),
    (lat: -8, lng: -35),
    (lat: -36, lng: -50),
    (lat: -55, lng: -70),
    (lat: -20, lng: -75),
    (lat: 10, lng: -80),
  ],
  <({double lat, double lng})>[
    (lat: -15, lng: 115),
    (lat: -12, lng: 150),
    (lat: -30, lng: 155),
    (lat: -40, lng: 145),
    (lat: -35, lng: 118),
    (lat: -15, lng: 115),
  ],
  <({double lat, double lng})>[
    (lat: -68, lng: -170),
    (lat: -70, lng: -60),
    (lat: -70, lng: 60),
    (lat: -68, lng: 170),
    (lat: -85, lng: 120),
    (lat: -85, lng: -120),
    (lat: -68, lng: -170),
  ],
];

bool _isFlutterTestEnv() => !kIsWeb && Platform.environment['FLUTTER_TEST'] == 'true';

// ---------------------------------------------------------------------------
// 组件
// ---------------------------------------------------------------------------

class TravelGlobeView extends StatefulWidget {
  const TravelGlobeView({
    super.key,
    required this.trips,
    required this.marks,
    this.knownProvinceShortNames = const <String>[],
    this.selectedCityKey,
    this.onCityTap,
    this.onFallbackTo2D,
    this.disableAnimations = false,
    this.initialGeo,
    this.lowMemoryDevice = false,
    this.renderingAvailable = true,
    this.initialCenterLat = kGlobeInitialLat,
    this.initialCenterLng = kGlobeInitialLng,
    this.initialZoom = kGlobeInitialZoom,
  });

  /// 已按视图 / 年份 / 成员筛选后的行程（与二维地图同一可见集合）。
  final List<Map<String, dynamic>> trips;

  /// 由同一份行程派生的城市标记与年度航线（WGS-84）。
  final TravelCityMarks marks;
  final List<String> knownProvinceShortNames;

  /// 当前选中城市（页面联动：点击城市清单 / 时间轴定位时飞越）。
  final String? selectedCityKey;
  final ValueChanged<TravelCityMark>? onCityTap;

  /// 低内存 / 主动关闭：通知页面回退二维地图（保持同一筛选）。
  final VoidCallback? onFallbackTo2D;

  final bool disableAnimations;

  /// 测试注入离线省界几何（不传时异步加载 assets/china_provinces.json）。
  final ChinaGeoData? initialGeo;

  /// 设备内存不足提示（由页面 / 设备侧传入；测试可注入验证降级）。
  final bool lowMemoryDevice;

  /// 渲染能力标记（false 时直接回退二维）。
  final bool renderingAvailable;

  final double initialCenterLat;
  final double initialCenterLng;
  final double initialZoom;

  @override
  State<TravelGlobeView> createState() => TravelGlobeViewState();
}

class TravelGlobeViewState extends State<TravelGlobeView> with SingleTickerProviderStateMixin {
  late double _centerLat;
  late double _centerLng;
  late double _zoom;
  ChinaGeoData? _geo;
  Size _canvasSize = Size.zero;
  late final AnimationController _fly;
  double _flyFromLat = 0;
  double _flyFromLng = 0;
  double _flyFromZoom = 1;
  double _flyToLat = 0;
  double _flyToLng = 0;
  double _flyToZoom = 1;
  double _gestureBaseZoom = 1;
  bool _fallbackNotified = false;

  double get centerLat => _centerLat;
  double get centerLng => _centerLng;
  double get zoom => _zoom;

  bool get _skipAnimation => widget.disableAnimations || _isFlutterTestEnv();

  @override
  void initState() {
    super.initState();
    _centerLat = clampGlobeLatitude(widget.initialCenterLat);
    _centerLng = normalizeGlobeLongitude(widget.initialCenterLng);
    _zoom = clampGlobeZoom(widget.initialZoom);
    _fly = AnimationController(vsync: this, duration: const Duration(milliseconds: 520));
    _fly.addListener(_onFlyTick);
    _fly.addStatusListener((status) {
      if (status == AnimationStatus.completed) {
        _centerLat = _flyToLat;
        _centerLng = _flyToLng;
        _zoom = _flyToZoom;
      }
    });
    _geo = widget.initialGeo;
    if (_geo == null) _loadGeo();
  }

  Future<void> _loadGeo() async {
    final data = await loadChinaGeoData();
    if (!mounted || _geo != null) return;
    setState(() => _geo = data);
  }

  @override
  void didUpdateWidget(covariant TravelGlobeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialGeo != widget.initialGeo && widget.initialGeo != null) {
      _geo = widget.initialGeo;
    }
    if (oldWidget.selectedCityKey != widget.selectedCityKey && widget.selectedCityKey != null) {
      for (final c in widget.marks.all) {
        if (c.key == widget.selectedCityKey && c.located) {
          focusCity(c, animate: !_skipAnimation);
          break;
        }
      }
    }
  }

  @override
  void dispose() {
    _fly.removeListener(_onFlyTick);
    _fly.dispose();
    super.dispose();
  }

  void _onFlyTick() {
    if (!mounted) return;
    final t = Curves.easeOutCubic.transform(_fly.value);
    setState(() {
      _centerLat = clampGlobeLatitude(_flyFromLat + (_flyToLat - _flyFromLat) * t);
      // 经度走最短路径（不超过 ±180）。
      var dLng = _flyToLng - _flyFromLng;
      while (dLng > 180) {
        dLng -= 360;
      }
      while (dLng < -180) {
        dLng += 360;
      }
      _centerLng = normalizeGlobeLongitude(_flyFromLng + dLng * t);
      _zoom = clampGlobeZoom(_flyFromZoom + (_flyToZoom - _flyFromZoom) * t);
    });
  }

  /// 相机飞越到城市（页面点击时间轴 / 城市清单联动调用）。
  void focusCity(TravelCityMark city, {bool animate = true}) {
    if (!city.located) return;
    flyTo(city.lat, city.lng, zoom: math.max(_zoom, 1.8), animate: animate);
  }

  /// 相机飞越到指定经纬度与缩放。
  void flyTo(double lat, double lng, {double? zoom, bool animate = true}) {
    final targetLat = clampGlobeLatitude(lat);
    final targetLng = normalizeGlobeLongitude(lng);
    final targetZoom = clampGlobeZoom(zoom ?? _zoom);
    if (!animate || _skipAnimation || _canvasSize.isEmpty) {
      _fly.stop();
      setState(() {
        _centerLat = targetLat;
        _centerLng = targetLng;
        _zoom = targetZoom;
      });
      return;
    }
    _flyFromLat = _centerLat;
    _flyFromLng = _centerLng;
    _flyFromZoom = _zoom;
    _flyToLat = targetLat;
    _flyToLng = targetLng;
    _flyToZoom = targetZoom;
    _fly.forward(from: 0);
  }

  void resetView() {
    flyTo(widget.initialCenterLat, widget.initialCenterLng, zoom: widget.initialZoom, animate: false);
  }

  // ---------------------------------------------------------------------------
  // 手势
  // ---------------------------------------------------------------------------

  void _onScaleStart(ScaleStartDetails details) {
    _fly.stop();
    _gestureBaseZoom = _zoom;
  }

  void _onScaleUpdate(ScaleUpdateDetails details, Size size) {
    final radius = _radiusFor(size);
    if (details.pointerCount >= 2) {
      final nextZoom = clampGlobeZoom(_gestureBaseZoom * details.scale);
      if (nextZoom != _zoom) setState(() => _zoom = nextZoom);
      return;
    }
    final delta = details.focalPointDelta;
    if (delta == Offset.zero) return;
    final rot = rotateGlobeByDrag(
      centerLat: _centerLat,
      centerLng: _centerLng,
      dx: delta.dx,
      dy: delta.dy,
      radius: radius,
      zoom: _zoom,
    );
    setState(() {
      _centerLat = rot.lat;
      _centerLng = rot.lng;
    });
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final factor = math.exp(-event.scrollDelta.dy / 360.0);
    setState(() => _zoom = clampGlobeZoom(_zoom * factor));
  }

  double _radiusFor(Size size) => math.min(size.width, size.height) * 0.42;

  Offset _centerFor(Size size) => Offset(size.width / 2, size.height / 2);

  TravelCityMark? _hitTestCity(Offset local, Size size) {
    final radius = _radiusFor(size);
    final center = _centerFor(size);
    TravelCityMark? best;
    var bestDist = 24.0;
    for (final c in widget.marks.pins) {
      final p = projectGlobePoint(
        lat: c.lat,
        lng: c.lng,
        centerLat: _centerLat,
        centerLng: _centerLng,
        radius: radius,
        center: center,
        zoom: _zoom,
      );
      if (p.depth <= 0.02) continue;
      final d = (p.offset - local).distance;
      if (d <= bestDist) {
        bestDist = d;
        best = c;
      }
    }
    return best;
  }

  void _onTapUp(TapUpDetails details, Size size) {
    final city = _hitTestCity(details.localPosition, size);
    if (city != null) widget.onCityTap?.call(city);
  }

  // ---------------------------------------------------------------------------
  // build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (shouldUseGlobeFallback(
      globeEnabled: true,
      lowMemoryDevice: widget.lowMemoryDevice,
      renderingAvailable: widget.renderingAvailable,
    )) {
      if (!_fallbackNotified) {
        _fallbackNotified = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onFallbackTo2D?.call();
        });
      }
      return const SizedBox.shrink(key: ValueKey('travel-globe-fallback-placeholder'));
    }
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final summary = summarizeTrips(widget.trips, widget.knownProvinceShortNames);
    final provinceSummaries = buildProvinceVisitSummaries(
      widget.trips,
      knownProvinceShortNames: widget.knownProvinceShortNames,
    );
    final arcs = buildGlobeArcs(widget.marks);
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 6;

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        _canvasSize = size;
        return Stack(
          key: const ValueKey('travel-globe-view'),
          fit: StackFit.expand,
          children: [
            Listener(
              onPointerSignal: _onPointerSignal,
              child: GestureDetector(
                key: const ValueKey('travel-globe-gesture'),
                behavior: HitTestBehavior.opaque,
                onScaleStart: _onScaleStart,
                onScaleUpdate: (d) => _onScaleUpdate(d, size),
                onTapUp: (d) => _onTapUp(d, size),
                onDoubleTap: () => resetView(),
                child: CustomPaint(
                  key: const ValueKey('travel-globe-canvas'),
                  painter: _GlobePainter(
                    geo: _geo,
                    marks: widget.marks,
                    arcs: arcs,
                    centerLat: _centerLat,
                    centerLng: _centerLng,
                    zoom: _zoom,
                    dark: dark,
                    primary: cs.primary,
                    litProvinces: summary.litProvinces,
                    provinceSummaries: provinceSummaries,
                    selectedCityKey: widget.selectedCityKey,
                  ),
                  size: size,
                ),
              ),
            ),
            Positioned(
              left: 12,
              right: 68,
              top: topInset,
              child: IgnorePointer(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    key: const ValueKey('travel-globe-stats'),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    decoration: BoxDecoration(
                      color: dark ? const Color(0xF21E293B) : const Color(0xF7FFFFFF),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '3D 地球 · 点亮 ${summary.litProvinceCount} 省 · ${summary.cityCount} 城 · 共 ${arcs.length} 段航线（离线示意）',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: dark ? Colors.white : const Color(0xFF1F2937),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              left: 12,
              bottom: 12,
              child: Container(
                key: const ValueKey('travel-globe-hint'),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: dark ? const Color(0xCC1E293B) : const Color(0xD9FFFFFF),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '拖动旋转 · 双指/滚轮缩放 · 点城市看故事',
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: dark ? Colors.white : const Color(0xFF1F2937)),
                ),
              ),
            ),
            Positioned(
              right: 12,
              top: topInset + 148,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _GlobeButton(
                    buttonKey: const ValueKey('travel-globe-reset'),
                    icon: Icons.center_focus_strong_rounded,
                    tooltip: '重置视角',
                    onTap: resetView,
                  ),
                  const SizedBox(width: 8),
                  _GlobeButton(
                    buttonKey: const ValueKey('travel-globe-fallback'),
                    icon: Icons.map_outlined,
                    tooltip: '返回二维地图',
                    onTap: () => widget.onFallbackTo2D?.call(),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _GlobeButton extends StatelessWidget {
  const _GlobeButton({required this.buttonKey, required this.icon, required this.tooltip, required this.onTap});

  final Key buttonKey;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: cs.surface.withValues(alpha: 0.96),
        elevation: 3,
        shape: CircleBorder(side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5))),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: buttonKey,
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 40, height: 40, child: Icon(icon, size: 19, color: cs.onSurface)),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 绘制
// ---------------------------------------------------------------------------

class _GlobePainter extends CustomPainter {
  _GlobePainter({
    required this.geo,
    required this.marks,
    required this.arcs,
    required this.centerLat,
    required this.centerLng,
    required this.zoom,
    required this.dark,
    required this.primary,
    required this.litProvinces,
    required this.provinceSummaries,
    required this.selectedCityKey,
  });

  final ChinaGeoData? geo;
  final TravelCityMarks marks;
  final List<GlobeArc> arcs;
  final double centerLat;
  final double centerLng;
  final double zoom;
  final bool dark;
  final Color primary;
  final Set<String> litProvinces;
  final Map<String, ProvinceVisitSummary> provinceSummaries;
  final String? selectedCityKey;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = math.min(size.width, size.height) * 0.42;
    final center = Offset(size.width / 2, size.height / 2);
    final r = radius * zoom;
    final sphereRect = Rect.fromCircle(center: center, radius: r);

    // 光晕 + 球体。
    canvas.drawCircle(center, r * 1.08, Paint()..color = primary.withValues(alpha: dark ? 0.18 : 0.12));
    final spherePaint = Paint()
      ..shader = ui.Gradient.radial(
        center - Offset(r * 0.32, r * 0.36),
        r * 1.7,
        dark
            ? const <Color>[Color(0xFF1D4ED8), Color(0xFF0F2A5C), Color(0xFF060D1A)]
            : const <Color>[Color(0xFFBFDBFE), Color(0xFF60A5FA), Color(0xFF1D4ED8)],
        const <double>[0.0, 0.55, 1.0],
      );
    canvas.drawCircle(center, r, spherePaint);

    canvas.save();
    canvas.clipPath(Path()..addOval(sphereRect));

    _drawGraticule(canvas, radius, center);
    _drawLandShapes(canvas, radius, center, r);
    _drawChina(canvas, radius, center, r);
    _drawArcs(canvas, radius, center);

    canvas.restore();

    // 球体边缘高光。
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..color = (dark ? Colors.white : Colors.white).withValues(alpha: dark ? 0.28 : 0.55),
    );

    _drawCities(canvas, size, radius, center);
  }

  GlobeProjection _project(double lat, double lng, double radius, Offset center) => projectGlobePoint(
        lat: lat,
        lng: lng,
        centerLat: centerLat,
        centerLng: centerLng,
        radius: radius,
        center: center,
        zoom: zoom,
      );

  /// 背面点压到球体边缘，保证多边形 / 折线不穿到球外。
  Offset _limbClamped(GlobeProjection p, double r, Offset center) {
    if (p.depth > 0) return p.offset;
    final len = math.sqrt(p.unitX * p.unitX + p.unitY * p.unitY);
    if (len < 1e-6) return center;
    return Offset(center.dx + p.unitX / len * r, center.dy - p.unitY / len * r);
  }

  void _drawGraticule(Canvas canvas, double radius, Offset center) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7
      ..color = Colors.white.withValues(alpha: dark ? 0.12 : 0.28);
    for (var lat = -60; lat <= 60; lat += 30) {
      Path? path;
      for (var lng = centerLng - 180; lng <= centerLng + 180; lng += 4) {
        final p = _project(lat.toDouble(), lng.toDouble(), radius, center);
        if (p.depth <= 0) {
          path = null;
          continue;
        }
        if (path == null) {
          path = Path()..moveTo(p.offset.dx, p.offset.dy);
        } else {
          path.lineTo(p.offset.dx, p.offset.dy);
        }
      }
      if (path != null) canvas.drawPath(path, paint);
    }
    for (var lng = 0; lng < 360; lng += 30) {
      Path? path;
      for (var lat = -80; lat <= 80; lat += 4) {
        final p = _project(lat.toDouble(), lng.toDouble(), radius, center);
        if (p.depth <= 0) {
          path = null;
          continue;
        }
        if (path == null) {
          path = Path()..moveTo(p.offset.dx, p.offset.dy);
        } else {
          path.lineTo(p.offset.dx, p.offset.dy);
        }
      }
      if (path != null) canvas.drawPath(path, paint);
    }
  }

  void _drawLandShapes(Canvas canvas, double radius, Offset center, double r) {
    final fill = Paint()..color = (dark ? const Color(0xFF334155) : const Color(0xFFF1F5F9)).withValues(alpha: 0.92);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8
      ..color = (dark ? const Color(0xFF64748B) : const Color(0xFF94A3B8)).withValues(alpha: 0.8);
    for (final shape in kGlobeLandRoughShapes) {
      if (shape.isEmpty) continue;
      // 先在形状边上插值加密，避免跨越地平线时轮廓失真。
      final pts = <Offset>[];
      var visibleAny = false;
      for (var i = 0; i < shape.length; i++) {
        final a = shape[i];
        final b = shape[(i + 1) % shape.length];
        for (var s = 0; s < 6; s++) {
          final t = s / 6;
          final lat = a.lat + (b.lat - a.lat) * t;
          final lng = a.lng + (b.lng - a.lng) * t;
          final p = _project(lat, lng, radius, center);
          if (p.depth > 0) visibleAny = true;
          pts.add(_limbClamped(p, r, center));
        }
      }
      if (!visibleAny || pts.length < 3) continue;
      final path = Path()..moveTo(pts.first.dx, pts.first.dy);
      for (var i = 1; i < pts.length; i++) {
        path.lineTo(pts[i].dx, pts[i].dy);
      }
      path.close();
      canvas.drawPath(path, fill);
      canvas.drawPath(path, stroke);
    }
  }

  void _drawChina(Canvas canvas, double radius, Offset center, double r) {
    final g = geo;
    if (g == null) return;
    for (final prov in g.provinces) {
      final lit = litProvinces.contains(prov.shortName);
      final path = Path()..fillType = PathFillType.evenOdd;
      var hasRing = false;
      for (final poly in prov.polys) {
        for (final ring in poly) {
          if (ring.length < 3) continue;
          hasRing = true;
          var started = false;
          for (final pt in ring) {
            final p = _project(pt.dy, pt.dx, radius, center);
            if (p.depth <= 0) {
              started = false;
              continue;
            }
            if (!started) {
              path.moveTo(p.offset.dx, p.offset.dy);
              started = true;
            } else {
              path.lineTo(p.offset.dx, p.offset.dy);
            }
          }
        }
      }
      if (!hasRing) continue;
      // 多边形跨地平线时路径可能不闭合：这里用简化描边为主，填色只给点亮省。
      if (lit) {
        final s = provinceSummaries[prov.shortName];
        final base = s == null ? primary : travelVisitTypeColor(s.dominantType);
        canvas.drawPath(path, Paint()..color = base.withValues(alpha: 0.72));
      }
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = lit ? 1.1 : 0.6
          ..color = lit ? Colors.white.withValues(alpha: 0.85) : (dark ? const Color(0xFF94A3B8) : const Color(0xFF64748B)).withValues(alpha: 0.65),
      );
    }
  }

  void _drawArcs(Canvas canvas, double radius, Offset center) {
    for (final arc in arcs) {
      final color = travelYearColor(arc.year);
      Offset? prev;
      var prevVisible = false;
      for (final pt in arc.points) {
        final p = _project(pt.lat, pt.lng, radius, center);
        final visible = p.depth > 0;
        if (prev != null && prevVisible && visible) {
          _drawArcSegment(canvas, prev, p.offset, arc.mode, color);
        }
        prev = p.offset;
        prevVisible = visible;
      }
    }
  }

  void _drawArcSegment(Canvas canvas, Offset a, Offset b, String mode, Color color) {
    if ((b - a).distance <= 0.01) return;
    switch (normalizeTripTransportMode(mode)) {
      case 'plane':
        canvas.drawLine(
          a,
          b,
          Paint()
            ..color = color.withValues(alpha: 0.22)
            ..strokeWidth = 4.6
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawLine(
          a,
          b,
          Paint()
            ..color = color.withValues(alpha: 0.95)
            ..strokeWidth = 1.9
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawCircle(b, 2.2, Paint()..color = color);
        break;
      case 'train':
        _drawDashed(canvas, a, b, Paint()
          ..color = color.withValues(alpha: 0.9)
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round, dash: 5, gap: 3);
        break;
      case 'car':
        canvas.drawLine(
          a,
          b,
          Paint()
            ..color = color.withValues(alpha: 0.85)
            ..strokeWidth = 1.2
            ..strokeCap = StrokeCap.round,
        );
        break;
      default:
        _drawDashed(canvas, a, b, Paint()
          ..color = color.withValues(alpha: 0.8)
          ..strokeWidth = 1.5
          ..strokeCap = StrokeCap.round, dash: 2, gap: 4);
        break;
    }
  }

  void _drawDashed(Canvas canvas, Offset a, Offset b, Paint paint, {double dash = 5, double gap = 3}) {
    final total = (b - a).distance;
    if (total <= 0.01) return;
    final dir = (b - a) / total;
    var d = 0.0;
    while (d < total) {
      final end = math.min(d + dash, total);
      canvas.drawLine(a + dir * d, a + dir * end, paint);
      d = end + gap;
    }
  }

  void _drawCities(Canvas canvas, Size size, double radius, Offset center) {
    for (final c in marks.pins) {
      final p = _project(c.lat, c.lng, radius, center);
      if (p.depth <= 0.02) continue;
      final yearColor = travelYearColor(latestTripYear(c));
      final typeColor = travelVisitTypeColor(c.dominantVisitType);
      final selected = selectedCityKey == c.key;
      final r = (4.6 + (c.visitCount - 1).clamp(0, 4) * 0.9 + (selected ? 1.6 : 0.0)).clamp(4.6, 9.0).toDouble();
      if (selected) {
        canvas.drawCircle(p.offset, r + 6, Paint()..color = Colors.white.withValues(alpha: 0.25));
        canvas.drawCircle(
          p.offset,
          r + 5,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = Colors.white.withValues(alpha: 0.95),
        );
      }
      canvas.drawCircle(p.offset, r + 1.6, Paint()..color = const Color(0xCCFFFFFF));
      canvas.drawCircle(p.offset, r, Paint()..color = yearColor);
      canvas.drawCircle(
        p.offset,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..color = typeColor,
      );
      // 城市名胶囊。
      final tp = TextPainter(
        text: TextSpan(
          text: c.name,
          style: TextStyle(
            fontSize: 9.5,
            fontWeight: FontWeight.w800,
            height: 1.1,
            color: dark ? Colors.white : const Color(0xFF1F2937),
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: 64);
      final labelRect = Rect.fromLTWH(p.offset.dx - tp.width / 2 - 5, p.offset.dy + r + 4, tp.width + 10, tp.height + 4);
      canvas.drawRRect(
        RRect.fromRectAndRadius(labelRect, const Radius.circular(999)),
        Paint()..color = (dark ? const Color(0xE61E293B) : const Color(0xEFFFFFFF)),
      );
      tp.paint(canvas, Offset(labelRect.left + 5, labelRect.top + 2));
    }
  }

  @override
  bool shouldRepaint(covariant _GlobePainter oldDelegate) {
    return oldDelegate.geo != geo ||
        oldDelegate.marks != marks ||
        oldDelegate.arcs != arcs ||
        oldDelegate.centerLat != centerLat ||
        oldDelegate.centerLng != centerLng ||
        oldDelegate.zoom != zoom ||
        oldDelegate.dark != dark ||
        oldDelegate.primary != primary ||
        oldDelegate.selectedCityKey != selectedCityKey ||
        oldDelegate.provinceSummaries != provinceSummaries ||
        !setEquals(oldDelegate.litProvinces, litProvinces);
  }
}
