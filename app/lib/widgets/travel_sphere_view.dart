// 足迹球面视图（伪 3D）：平面省界数据正射投影到球面上渲染，
// 球正对中国、中国占主体；展开后才是平面地图层。
//
// 视觉全部由 Theme ColorScheme + HomeTemplateStyle 派生（山水/时间轴/休闲
// 三模板 × 深浅色自动适配），本文件不新增硬编码色值。
// 国外无陆地数据：只呈现海洋底色 + 经纬曲面线作暗背景，不画国外标签。
// 几何纯函数在 utils/sphere_projection.dart（投影/大圆弧/气泡错层布局）。

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;

import '../theme/template_style.dart';
import '../utils/china_geo.dart';
import '../utils/home_template_prefs.dart';
import '../utils/sphere_projection.dart';
import 'travel_city_marks.dart';

/// 默认球心朝向：中国中部。投影放大倍数见 [_kProjectionZoom]。
const double _kDefaultCenterLat = 34.0;
const double _kDefaultCenterLng = 104.0;

/// 拖动旋转的夹取范围：只在国内小幅转动，不转到背面看国外。
const double _kMinCenterLat = 20.0;
const double _kMaxCenterLat = 46.0;
const double _kMinCenterLng = 84.0;
const double _kMaxCenterLng = 126.0;

/// 投影半径 / 球面半径。>1 表示只取球冠放大（伪 3D 平面图渲染成球面），
/// 让中国占球面主体；球冠之外的省界边缘会被球面轮廓裁剪。
const double _kProjectionZoom = 2.35;

/// 气泡 overlay 上限（按优先级取），控制 overlay 数量与排布成本。
const int _kMaxBubbles = 16;

/// 双指缩放超过此倍数触发 onExpand（展开到平面地图层）。
const double _kExpandScale = 1.35;

/// 球面在画布上的几何：球心、球面半径、投影半径。
({Offset center, double radius, double projectionRadius}) _sphereMetrics(
  Size size, {
  required bool detailed,
}) {
  final radius = detailed
      ? math.min(size.width * 0.46, size.height * 0.44)
      : math.min(size.width, size.height) * 0.46;
  final center = detailed
      ? Offset(size.width / 2, size.height * 0.52)
      : Offset(size.width / 2, size.height / 2);
  return (
    center: center,
    radius: radius,
    projectionRadius: radius * _kProjectionZoom,
  );
}

/// 球面配色：全部由 ColorScheme + 模板样式派生，无硬编码色值。
class _SpherePalette {
  const _SpherePalette({
    required this.oceanLight,
    required this.ocean,
    required this.oceanDeep,
    required this.landLit,
    required this.landUnlit,
    required this.border,
    required this.litBorder,
    required this.graticule,
    required this.glow,
    required this.arc,
    required this.dot,
    required this.dotCore,
    required this.rim,
    required this.shadow,
    required this.highlight,
    required this.leader,
    required this.leaderSelected,
  });

  factory _SpherePalette.of(ColorScheme cs, HomeTemplateStyle style) {
    final dark = cs.brightness == Brightness.dark;
    final ocean = dark
        ? Color.lerp(style.blue, cs.surface, 0.72)!
        : Color.lerp(style.blue, cs.surface, 0.42)!;
    return _SpherePalette(
      oceanLight: dark
          ? Color.lerp(ocean, style.blue, 0.5)!
          : Color.lerp(ocean, cs.surface, 0.55)!,
      ocean: ocean,
      oceanDeep: dark
          ? Color.lerp(ocean, cs.scrim, 0.45)!
          : Color.lerp(ocean, style.ink, 0.42)!,
      landLit: Color.lerp(style.accent, style.sun, dark ? 0.3 : 0.35)!,
      landUnlit: Color.lerp(style.hill, ocean, dark ? 0.5 : 0.42)!,
      border: Color.lerp(style.ink, ocean, 0.3)!.withValues(alpha: 0.5),
      litBorder: style.accent.withValues(alpha: dark ? 0.9 : 0.75),
      graticule: style.ink.withValues(alpha: dark ? 0.16 : 0.12),
      glow: style.blue,
      arc: style.hot,
      dot: style.hot,
      dotCore: cs.surface,
      rim: Color.lerp(style.blue, cs.onSurface, 0.25)!,
      shadow: cs.shadow,
      highlight: cs.surface,
      leader: style.ink.withValues(alpha: 0.45),
      leaderSelected: style.accent,
    );
  }

  final Color oceanLight;
  final Color ocean;
  final Color oceanDeep;
  final Color landLit;
  final Color landUnlit;
  final Color border;
  final Color litBorder;
  final Color graticule;
  final Color glow;
  final Color arc;
  final Color dot;
  final Color dotCore;
  final Color rim;
  final Color shadow;
  final Color highlight;
  final Color leader;
  final Color leaderSelected;

  @override
  bool operator ==(Object other) =>
      other is _SpherePalette &&
      other.oceanLight == oceanLight &&
      other.ocean == ocean &&
      other.oceanDeep == oceanDeep &&
      other.landLit == landLit &&
      other.landUnlit == landUnlit &&
      other.border == border &&
      other.litBorder == litBorder &&
      other.graticule == graticule &&
      other.glow == glow &&
      other.arc == arc &&
      other.dot == dot &&
      other.dotCore == dotCore &&
      other.rim == rim &&
      other.shadow == shadow &&
      other.highlight == highlight &&
      other.leader == leader &&
      other.leaderSelected == leaderSelected;

  @override
  int get hashCode => Object.hash(
    oceanLight,
    ocean,
    oceanDeep,
    landLit,
    landUnlit,
    border,
    litBorder,
    graticule,
    glow,
    arc,
    dot,
    dotCore,
    rim,
    shadow,
    highlight,
    leader,
    leaderSelected,
  );
}

/// 按旋转角分桶缓存的球面路径（省界/经纬线/弧线），避免每帧重建全部 Path。
/// 桶宽 0.25°：拖动时路径按桶复用，步进约 1px 量级不跳变。
class _SphereGeometry {
  const _SphereGeometry({
    required this.litLand,
    required this.unlitLand,
    required this.borders,
    required this.graticule,
    required this.arcs,
    required this.nineDash,
  });

  final Path litLand;
  final Path unlitLand;
  final Path borders;
  final Path graticule;
  final Path arcs;
  final Path nineDash;

  static const double _bucketDeg = 0.25;
  static final Map<String, _SphereGeometry> _cache =
      <String, _SphereGeometry>{};

  static double bucket(double deg) => (deg / _bucketDeg).round() * _bucketDeg;

  static _SphereGeometry obtain({
    required ChinaGeoData? geo,
    required TravelCityMarks marks,
    required Set<String> litProvinces,
    required double centerLat,
    required double centerLng,
    required Offset center,
    required double projectionRadius,
    required bool detailed,
  }) {
    final lat = bucket(centerLat);
    final lng = bucket(centerLng);
    final litSorted = litProvinces.toList()..sort();
    final key = <Object?>[
      identityHashCode(geo),
      geo?.provinces.length ?? 0,
      Object.hashAll(marks.pins.map((e) => e.key)),
      Object.hashAll(
        marks.routes.map((r) => Object.hash(r.year, r.cityKeys.join(','))),
      ),
      Object.hashAll(litSorted),
      lat,
      lng,
      center.dx.round(),
      center.dy.round(),
      projectionRadius.round(),
      detailed,
    ].join('|');
    final cached = _cache[key];
    if (cached != null) return cached;
    if (_cache.length >= 48) _cache.clear();
    final built = _build(
      geo: geo,
      marks: marks,
      litProvinces: litProvinces,
      centerLat: lat,
      centerLng: lng,
      center: center,
      projectionRadius: projectionRadius,
      detailed: detailed,
    );
    _cache[key] = built;
    return built;
  }

  static _SphereGeometry _build({
    required ChinaGeoData? geo,
    required TravelCityMarks marks,
    required Set<String> litProvinces,
    required double centerLat,
    required double centerLng,
    required Offset center,
    required double projectionRadius,
    required bool detailed,
  }) {
    (Offset, double) project(double lat, double lng) {
      final p = projectOrthographic(
        lat: lat,
        lng: lng,
        centerLat: centerLat,
        centerLng: centerLng,
      );
      return (
        Offset(
          center.dx + p.x * projectionRadius,
          center.dy + p.y * projectionRadius,
        ),
        p.z,
      );
    }

    // 把一条经纬度折线（Offset(lon, lat)）投影进 path；长边先细分，
    // 背面点断开子路径。close=true 且整环可见时闭合。
    void addRing(Path path, List<Offset> ring, {required bool close}) {
      if (ring.length < 2) return;
      var penDown = false;
      var allVisible = true;
      Offset? first;
      void visit(double lat, double lng) {
        final (offset, z) = project(lat, lng);
        if (z <= 0.005) {
          penDown = false;
          allVisible = false;
          return;
        }
        if (!penDown) {
          path.moveTo(offset.dx, offset.dy);
          first ??= offset;
          penDown = true;
        } else {
          path.lineTo(offset.dx, offset.dy);
        }
      }

      for (var i = 0; i < ring.length; i++) {
        final a = ring[i];
        final b = ring[(i + 1) % ring.length];
        if (i == ring.length - 1 && !close) {
          visit(a.dy, a.dx);
          break;
        }
        final steps = math.max(
          1,
          (math.max((b.dx - a.dx).abs(), (b.dy - a.dy).abs()) / 3).ceil(),
        );
        for (var s = 0; s < steps; s++) {
          final t = s / steps;
          visit(a.dy + (b.dy - a.dy) * t, a.dx + (b.dx - a.dx) * t);
        }
      }
      if (close && allVisible && first != null) path.close();
    }

    final litLand = Path()..fillType = PathFillType.evenOdd;
    final unlitLand = Path()..fillType = PathFillType.evenOdd;
    final borders = Path();
    final nineDash = Path();
    if (geo != null) {
      for (final province in geo.provinces) {
        final fill = litProvinces.contains(province.shortName)
            ? litLand
            : unlitLand;
        for (final poly in province.polys) {
          for (final ring in poly) {
            addRing(fill, ring, close: true);
            addRing(borders, ring, close: true);
          }
        }
      }
      // 南海诸岛按未点亮陆地呈现；九段线单独描边。
      for (final ring in geo.southIslands) {
        addRing(unlitLand, ring, close: true);
        addRing(borders, ring, close: true);
      }
      for (final ring in geo.nineDash) {
        addRing(nineDash, ring, close: true);
      }
    }

    // 经纬曲面线：每 10°（小球每 20°），采样后裁剪在球内。
    final graticule = Path();
    final step = detailed ? 10.0 : 20.0;
    for (var lat = -70.0; lat <= 80.0; lat += step) {
      addRing(graticule, <Offset>[
        for (var lng = centerLng - 80; lng <= centerLng + 80; lng += 2)
          Offset(lng, lat),
      ], close: false);
    }
    final firstLng = ((centerLng - 80) / step).floor() * step;
    for (var lng = firstLng; lng <= centerLng + 80; lng += step) {
      addRing(graticule, <Offset>[
        for (var lat = -80.0; lat <= 85.0; lat += 2) Offset(lng, lat),
      ], close: false);
    }

    // 城市间弧线：大圆采样后按正弦抬升，离球面越远中段越高。
    final arcs = Path();
    for (final route in marks.routes) {
      for (var i = 1; i < route.points.length; i++) {
        final a = route.points[i - 1];
        final b = route.points[i];
        final distDeg = math.sqrt(
          math.pow(b.latitude - a.latitude, 2) +
              math.pow(
                (b.longitude - a.longitude) *
                    math.cos(a.latitude * math.pi / 180),
                2,
              ),
        );
        final segments = (distDeg / 2).ceil().clamp(8, 32);
        final lift = (distDeg * 0.0022).clamp(0.035, 0.15);
        final points = greatCirclePoints(
          a.latitude,
          a.longitude,
          b.latitude,
          b.longitude,
          segments: segments,
        );
        var penDown = false;
        for (var s = 0; s < points.length; s++) {
          final (lat, lng) = points[s];
          final (offset, z) = project(lat, lng);
          if (z <= 0.005) {
            penDown = false;
            continue;
          }
          final t = s / (points.length - 1);
          final scale = 1 + lift * math.sin(math.pi * t);
          final lifted = center + (offset - center) * scale;
          if (!penDown) {
            arcs.moveTo(lifted.dx, lifted.dy);
            penDown = true;
          } else {
            arcs.lineTo(lifted.dx, lifted.dy);
          }
        }
      }
    }

    return _SphereGeometry(
      litLand: litLand,
      unlitLand: unlitLand,
      borders: borders,
      graticule: graticule,
      arcs: arcs,
      nineDash: nineDash,
    );
  }
}

/// 一个气泡的绘制信息（引线用）：排布结果 + 锚点 + 框尺寸。
class _LabelDraw {
  const _LabelDraw({
    required this.placement,
    required this.anchor,
    required this.width,
    required this.height,
    required this.selected,
  });

  final SphereLabelPlacement placement;
  final Offset anchor;
  final double width;
  final double height;
  final bool selected;

  @override
  bool operator ==(Object other) =>
      other is _LabelDraw &&
      other.placement.id == placement.id &&
      other.placement.x == placement.x &&
      other.placement.y == placement.y &&
      other.placement.level == placement.level &&
      other.anchor == anchor &&
      other.width == width &&
      other.height == height &&
      other.selected == selected;

  @override
  int get hashCode => Object.hash(
    placement.id,
    placement.x,
    placement.y,
    placement.level,
    anchor,
    width,
    height,
    selected,
  );
}

class _SpherePainter extends CustomPainter {
  const _SpherePainter({
    required this.geo,
    required this.marks,
    required this.litProvinces,
    required this.centerLat,
    required this.centerLng,
    required this.selectedCityKey,
    required this.palette,
    required this.labels,
    required this.detailed,
  });

  final ChinaGeoData? geo;
  final TravelCityMarks marks;
  final Set<String> litProvinces;
  final double centerLat;
  final double centerLng;
  final String? selectedCityKey;
  final _SpherePalette palette;
  final List<_LabelDraw> labels;

  /// true 为足迹页大球（气泡/引线/细经纬线），false 为首页静态小球。
  final bool detailed;

  @override
  void paint(Canvas canvas, Size size) {
    final metrics = _sphereMetrics(size, detailed: detailed);
    final center = metrics.center;
    final radius = metrics.radius;
    if (radius <= 0) return;
    final sphereRect = Rect.fromCircle(center: center, radius: radius);
    final geometry = _SphereGeometry.obtain(
      geo: geo,
      marks: marks,
      litProvinces: litProvinces,
      centerLat: centerLat,
      centerLng: centerLng,
      center: center,
      projectionRadius: metrics.projectionRadius,
      detailed: detailed,
    );

    // 大气边缘辉光：外圈径向渐变光晕（不用高斯模糊）。
    final glowRect = Rect.fromCircle(center: center, radius: radius * 1.16);
    canvas.drawCircle(
      center,
      radius * 1.16,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            Colors.transparent,
            Colors.transparent,
            palette.glow.withValues(alpha: 0.30),
            palette.glow.withValues(alpha: 0.10),
            Colors.transparent,
          ],
          stops: const <double>[0.0, 0.80, 0.875, 0.94, 1.0],
        ).createShader(glowRect),
    );

    // 海洋底色：光源偏左上的径向明暗渐变。
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.38, -0.42),
          radius: 1.18,
          colors: <Color>[palette.oceanLight, palette.ocean, palette.oceanDeep],
          stops: const <double>[0.0, 0.52, 1.0],
        ).createShader(sphereRect),
    );

    canvas.save();
    canvas.clipPath(Path()..addOval(sphereRect));

    // 经纬曲面线（国外只有海洋 + 经纬线作暗背景）。
    canvas.drawPath(
      geometry.graticule,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = detailed ? 0.7 : 0.5
        ..color = palette.graticule,
    );
    // 陆地：未点亮暗色、已点亮高亮填色，省界线叠加。
    canvas.drawPath(geometry.unlitLand, Paint()..color = palette.landUnlit);
    canvas.drawPath(geometry.litLand, Paint()..color = palette.landLit);
    canvas.drawPath(
      geometry.borders,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = detailed ? 0.7 : 0.45
        ..color = palette.border,
    );
    canvas.drawPath(
      geometry.litLand,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = detailed ? 0.9 : 0.6
        ..color = palette.litBorder,
    );
    canvas.drawPath(
      geometry.nineDash,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = detailed ? 0.8 : 0.5
        ..color = palette.border,
    );
    // 城市间弧线：宽幅低透明辉光 + 细亮线。
    if (detailed) {
      canvas.drawPath(
        geometry.arcs,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.2
          ..strokeCap = StrokeCap.round
          ..color = palette.arc.withValues(alpha: 0.16),
      );
    }
    canvas.drawPath(
      geometry.arcs,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = detailed ? 1.4 : 0.8
        ..strokeCap = StrokeCap.round
        ..color = palette.arc.withValues(alpha: 0.85),
    );

    // 晨昏交界：背光侧（右下）线性渐变压暗。
    canvas.drawRect(
      sphereRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Colors.transparent,
            Colors.transparent,
            palette.shadow.withValues(alpha: 0.34),
          ],
          stops: const <double>[0.0, 0.52, 1.0],
        ).createShader(sphereRect),
    );
    // 左上镜面高光。
    final highlightCenter = center + Offset(-radius * 0.36, -radius * 0.42);
    final highlightRect = Rect.fromCircle(
      center: highlightCenter,
      radius: radius * 0.55,
    );
    canvas.drawCircle(
      highlightCenter,
      radius * 0.55,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            palette.highlight.withValues(alpha: 0.20),
            Colors.transparent,
          ],
        ).createShader(highlightRect),
    );
    // 边缘暗角：径向渐变向轮廓压暗，强化球面体积。
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            Colors.transparent,
            Colors.transparent,
            palette.shadow.withValues(alpha: 0.30),
          ],
          stops: const <double>[0.0, 0.68, 1.0],
        ).createShader(sphereRect),
    );

    _paintCityDots(canvas, center, metrics.projectionRadius);
    canvas.restore();

    // 球外轮廓细环 + 左上受光弧。
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = detailed ? 1.1 : 0.8
        ..color = palette.rim.withValues(alpha: 0.55),
    );
    canvas.drawArc(
      sphereRect.deflate(1.2),
      math.pi * 0.95,
      math.pi * 0.6,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = detailed ? 1.4 : 0.9
        ..strokeCap = StrokeCap.round
        ..color = palette.highlight.withValues(alpha: 0.45),
    );

    // 气泡引线：光点 → 气泡底边（气泡本体是 overlay widget，画在其下）。
    for (final label in labels) {
      final p = label.placement;
      final footX = label.anchor.dx.clamp(p.x + 9, p.x + label.width - 9);
      final foot = Offset(footX, p.y + label.height);
      canvas.drawLine(
        label.anchor,
        foot,
        Paint()
          ..strokeWidth = label.selected ? 1.2 : 0.8
          ..color = label.selected ? palette.leaderSelected : palette.leader,
      );
      canvas.drawCircle(
        label.anchor,
        1.6,
        Paint()
          ..color = label.selected ? palette.leaderSelected : palette.leader,
      );
    }
  }

  void _paintCityDots(Canvas canvas, Offset center, double projectionRadius) {
    final dotScale = detailed ? 1.0 : 0.55;
    for (final city in marks.pins) {
      final p = projectOrthographic(
        lat: city.lat,
        lng: city.lng,
        centerLat: centerLat,
        centerLng: centerLng,
      );
      if (!p.visible) continue; // 背面城市不画
      final offset = Offset(
        center.dx + p.x * projectionRadius,
        center.dy + p.y * projectionRadius,
      );
      final core = (2.6 + math.min(city.visitCount, 5) * 0.35) * dotScale;
      // 光晕用同心低透明圆叠加，不用每帧高斯模糊。
      canvas.drawCircle(
        offset,
        core * 3.0,
        Paint()..color = palette.dot.withValues(alpha: 0.10),
      );
      canvas.drawCircle(
        offset,
        core * 1.9,
        Paint()..color = palette.dot.withValues(alpha: 0.18),
      );
      canvas.drawCircle(offset, core, Paint()..color = palette.dot);
      canvas.drawCircle(
        offset,
        core * 0.45,
        Paint()..color = palette.dotCore.withValues(alpha: 0.9),
      );
      if (detailed && city.key == selectedCityKey) {
        canvas.drawCircle(
          offset,
          core * 2.1,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6
            ..color = palette.leaderSelected,
        );
        canvas.drawCircle(
          offset,
          core * 3.1,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.9
            ..color = palette.leaderSelected.withValues(alpha: 0.4),
        );
      }
    }
  }

  @override
  bool shouldRepaint(_SpherePainter oldDelegate) =>
      oldDelegate.geo != geo ||
      oldDelegate.marks != marks ||
      !setEquals(oldDelegate.litProvinces, litProvinces) ||
      oldDelegate.centerLat != centerLat ||
      oldDelegate.centerLng != centerLng ||
      oldDelegate.selectedCityKey != selectedCityKey ||
      oldDelegate.palette != palette ||
      !listEquals(oldDelegate.labels, labels) ||
      oldDelegate.detailed != detailed;
}

/// 足迹页球面层：伪 3D 球正对中国，城市光点 + 悬浮气泡（错层排布），
/// 拖动小幅旋转（夹在国内范围）、松手惯性衰减，双指缩放展开到平面层。
class TravelSphereView extends StatefulWidget {
  const TravelSphereView({
    super.key,
    required this.marks,
    required this.litProvinces,
    this.selectedCityKey,
    required this.onCityTap,
    this.onExpand,
    this.disableAnimations = false,
    this.memberId,
  });

  final TravelCityMarks marks;

  /// 已点亮省份简称集合（如 {'广东', '四川'}）。
  final Set<String> litProvinces;
  final String? selectedCityKey;
  final void Function(TravelCityMark) onCityTap;

  /// 双指缩放超过约 1.35 倍时触发一次（展开到平面地图层）。
  final VoidCallback? onExpand;
  final bool disableAnimations;
  final String? memberId;

  @override
  State<TravelSphereView> createState() => _TravelSphereViewState();
}

class _TravelSphereViewState extends State<TravelSphereView>
    with SingleTickerProviderStateMixin {
  double _centerLat = _kDefaultCenterLat;
  double _centerLng = _kDefaultCenterLng;
  ChinaGeoData? _geo;

  late final Ticker _ticker = createTicker(_onInertiaTick);
  Duration _lastTick = Duration.zero;
  double _velocityLat = 0; // 度/秒
  double _velocityLng = 0;
  DateTime? _lastMoveAt;
  bool _expandFired = false;

  /// 最近一次 build 的城市光点位置，供点按命中（气泡之外的光点可点）。
  List<(TravelCityMark, Offset)> _anchors = const <(TravelCityMark, Offset)>[];

  bool get _animationsDisabled =>
      widget.disableAnimations || MediaQuery.disableAnimationsOf(context);

  @override
  void initState() {
    super.initState();
    // geo 异步加载，加载前只画球体底色/经纬线/光点，不报错。
    loadChinaGeoData().then((data) {
      if (mounted) setState(() => _geo = data);
    });
  }

  @override
  void didUpdateWidget(TravelSphereView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.disableAnimations && _ticker.isActive) _ticker.stop();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _onScaleStart(ScaleStartDetails details) {
    if (_ticker.isActive) _ticker.stop();
    _velocityLat = 0;
    _velocityLng = 0;
    _lastMoveAt = null;
    _expandFired = false;
  }

  void _onScaleUpdate(ScaleUpdateDetails details, double projectionRadius) {
    if (!_expandFired && details.scale > _kExpandScale) {
      _expandFired = true;
      widget.onExpand?.call();
    }
    if (details.pointerCount != 1 || projectionRadius <= 0) return;
    final delta = details.focalPointDelta;
    if (delta == Offset.zero) return;
    // 拖动方向与陆地移动方向一致：右拖陆地右移（球心经度减小），
    // 下拖陆地南移（球心纬度增大）。
    final degPerPx = 180 / math.pi / projectionRadius;
    final dLat = delta.dy * degPerPx;
    final dLng = -delta.dx * degPerPx;
    final now = DateTime.now();
    final last = _lastMoveAt;
    if (last != null) {
      final dt = now.difference(last).inMicroseconds / 1e6;
      if (dt > 0.001 && dt < 0.1) {
        _velocityLat = _velocityLat * 0.65 + (dLat / dt) * 0.35;
        _velocityLng = _velocityLng * 0.65 + (dLng / dt) * 0.35;
      }
    }
    _lastMoveAt = now;
    setState(() {
      _centerLat = (_centerLat + dLat).clamp(_kMinCenterLat, _kMaxCenterLat);
      _centerLng = (_centerLng + dLng).clamp(_kMinCenterLng, _kMaxCenterLng);
    });
  }

  void _onScaleEnd(ScaleEndDetails details) {
    if (_animationsDisabled) return;
    // 按住停顿后松手不甩动：最后一次移动太久远则速度作废。
    final last = _lastMoveAt;
    if (last == null ||
        DateTime.now().difference(last) > const Duration(milliseconds: 120)) {
      return;
    }
    _velocityLat = _velocityLat.clamp(-60.0, 60.0);
    _velocityLng = _velocityLng.clamp(-60.0, 60.0);
    final speed = math.sqrt(
      _velocityLat * _velocityLat + _velocityLng * _velocityLng,
    );
    if (speed < 4) return; // 度/秒太小不启动惯性
    _lastTick = Duration.zero;
    if (!_ticker.isActive) _ticker.start();
  }

  void _onInertiaTick(Duration elapsed) {
    if (_lastTick == Duration.zero) {
      _lastTick = elapsed;
      return;
    }
    final dt = (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (dt <= 0) return;
    final nextLat = (_centerLat + _velocityLat * dt).clamp(
      _kMinCenterLat,
      _kMaxCenterLat,
    );
    final nextLng = (_centerLng + _velocityLng * dt).clamp(
      _kMinCenterLng,
      _kMaxCenterLng,
    );
    if (nextLat == _kMinCenterLat || nextLat == _kMaxCenterLat) {
      _velocityLat = 0;
    }
    if (nextLng == _kMinCenterLng || nextLng == _kMaxCenterLng) {
      _velocityLng = 0;
    }
    final decay = math.exp(-2.8 * dt);
    _velocityLat *= decay;
    _velocityLng *= decay;
    setState(() {
      _centerLat = nextLat;
      _centerLng = nextLng;
    });
    if (_velocityLat.abs() < 1.5 && _velocityLng.abs() < 1.5) {
      _ticker.stop();
    }
  }

  void _onTapUp(TapUpDetails details) {
    TravelCityMark? best;
    var bestDistance = 24.0;
    for (final (city, anchor) in _anchors) {
      final distance = (anchor - details.localPosition).distance;
      if (distance < bestDistance) {
        bestDistance = distance;
        best = city;
      }
    }
    if (best != null) widget.onCityTap(best);
  }

  int _priorityOf(TravelCityMark city) {
    if (city.key == widget.selectedCityKey) return 1000000;
    return city.visitCount * 1000 +
        city.stayDays * 10 +
        city.photos.length * 50;
  }

  double _bubbleWidth(TravelCityMark city) {
    final photoWidth = city.photos.isEmpty ? 0.0 : 24.0;
    return (18 + photoWidth + city.name.runes.length * 13.0).clamp(46.0, 118.0);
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
        final palette = _SpherePalette.of(cs, style);
        return LayoutBuilder(
          builder: (context, constraints) {
            final size = Size(
              constraints.hasBoundedWidth ? constraints.maxWidth : 320,
              constraints.hasBoundedHeight ? constraints.maxHeight : 320,
            );
            final metrics = _sphereMetrics(size, detailed: true);
            // 与路径缓存同一分桶，气泡锚点和省界不相对漂移。
            final centerLat = _SphereGeometry.bucket(_centerLat);
            final centerLng = _SphereGeometry.bucket(_centerLng);

            final anchors = <(TravelCityMark, Offset)>[];
            final labelInputs = <SphereLabelInput>[];
            final cityById = <String, TravelCityMark>{};
            final anchorById = <String, Offset>{};
            final visibleCities = <TravelCityMark>[];
            for (final city in widget.marks.pins) {
              final p = projectOrthographic(
                lat: city.lat,
                lng: city.lng,
                centerLat: centerLat,
                centerLng: centerLng,
              );
              if (!p.visible) continue; // 背面城市不画、不出气泡
              final anchor = Offset(
                metrics.center.dx + p.x * metrics.projectionRadius,
                metrics.center.dy + p.y * metrics.projectionRadius,
              );
              if ((anchor - metrics.center).distance > metrics.radius) {
                continue; // 球冠之外（国外远点）不进球面层
              }
              anchors.add((city, anchor));
              visibleCities.add(city);
            }
            _anchors = anchors;
            visibleCities.sort(
              (a, b) => _priorityOf(b).compareTo(_priorityOf(a)),
            );
            const bubbleHeight = 26.0;
            for (final city in visibleCities.take(_kMaxBubbles)) {
              final anchor = anchors.firstWhere((e) => e.$1.key == city.key).$2;
              cityById[city.key] = city;
              anchorById[city.key] = anchor;
              labelInputs.add(
                SphereLabelInput(
                  id: city.key,
                  anchorX: anchor.dx,
                  anchorY: anchor.dy,
                  width: _bubbleWidth(city),
                  height: bubbleHeight,
                  priority: _priorityOf(city),
                ),
              );
            }
            final placements = layoutSphereLabels(
              labelInputs,
              canvasWidth: size.width,
              canvasHeight: size.height,
            );
            final inputById = <String, SphereLabelInput>{
              for (final input in labelInputs) input.id: input,
            };
            final labelDraws = <_LabelDraw>[
              for (final placement in placements)
                _LabelDraw(
                  placement: placement,
                  anchor: anchorById[placement.id]!,
                  width: inputById[placement.id]!.width,
                  height: bubbleHeight,
                  selected: placement.id == widget.selectedCityKey,
                ),
            ];

            return Semantics(
              explicitChildNodes: true,
              label:
                  '足迹球面图，已点亮 ${widget.litProvinces.length} 省、${widget.marks.pins.length} 城',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onScaleStart: _onScaleStart,
                onScaleUpdate: (details) =>
                    _onScaleUpdate(details, metrics.projectionRadius),
                onScaleEnd: _onScaleEnd,
                onTapUp: _onTapUp,
                child: Stack(
                  children: <Widget>[
                    RepaintBoundary(
                      child: CustomPaint(
                        size: size,
                        painter: _SpherePainter(
                          geo: _geo,
                          marks: widget.marks,
                          litProvinces: widget.litProvinces,
                          centerLat: centerLat,
                          centerLng: centerLng,
                          selectedCityKey: widget.selectedCityKey,
                          palette: palette,
                          labels: labelDraws,
                          detailed: true,
                        ),
                      ),
                    ),
                    for (final placement in placements)
                      Positioned(
                        left: placement.x,
                        top: placement.y,
                        width: inputById[placement.id]!.width,
                        height: bubbleHeight,
                        child: _CityBubble(
                          city: cityById[placement.id]!,
                          selected: placement.id == widget.selectedCityKey,
                          cs: cs,
                          style: style,
                          onTap: () =>
                              widget.onCityTap(cityById[placement.id]!),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 城市名悬浮气泡：胶囊 + 可选照片小圆形缩略图。
class _CityBubble extends StatelessWidget {
  const _CityBubble({
    required this.city,
    required this.selected,
    required this.cs,
    required this.style,
    required this.onTap,
  });

  final TravelCityMark city;
  final bool selected;
  final ColorScheme cs;
  final HomeTemplateStyle style;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '${city.name}，去过 ${city.visitCount} 次',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: selected
                ? style.accentSoft.withValues(alpha: 0.96)
                : cs.surface.withValues(alpha: 0.94),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: selected ? style.accent : cs.outlineVariant,
              width: selected ? 1.4 : 0.8,
            ),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: cs.shadow.withValues(alpha: 0.12),
                blurRadius: 6,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              if (city.photos.isNotEmpty) ...<Widget>[
                ClipOval(
                  child: Image.network(
                    city.photos.first,
                    width: 18,
                    height: 18,
                    fit: BoxFit.cover,
                    cacheWidth: 54, // 降采样，避免大图进小缩略图
                    errorBuilder: (context, error, stackTrace) => Container(
                      width: 18,
                      height: 18,
                      color: style.accentSoft,
                      child: Icon(Icons.place, size: 12, color: style.accent),
                    ),
                  ),
                ),
                const SizedBox(width: 5),
              ],
              Flexible(
                child: Text(
                  city.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: style.ink,
                    height: 1.1,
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

/// 首页卡静态小球：不可交互、无动画、不出气泡，只呈现球面 + 点亮省份 + 光点。
class TravelSphereMini extends StatelessWidget {
  const TravelSphereMini({
    super.key,
    required this.marks,
    required this.litProvinces,
    this.size = 44,
    this.memberId,
  });

  final TravelCityMarks marks;
  final Set<String> litProvinces;
  final double size;
  final String? memberId;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: HomeTemplateStore.instance,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final style = HomeTemplateStyle.of(
          HomeTemplateStore.instance.effectiveFor(memberId),
          dark: cs.brightness == Brightness.dark,
        );
        return IgnorePointer(
          child: RepaintBoundary(
            child: FutureBuilder<ChinaGeoData>(
              future: _miniGeoFuture,
              builder: (context, snapshot) => CustomPaint(
                size: Size.square(size),
                painter: _SpherePainter(
                  geo: snapshot.data,
                  marks: marks,
                  litProvinces: litProvinces,
                  centerLat: _kDefaultCenterLat,
                  centerLng: _kDefaultCenterLng,
                  selectedCityKey: null,
                  palette: _SpherePalette.of(cs, style),
                  labels: const <_LabelDraw>[],
                  detailed: false,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 小球共用的 geo 加载 future（loadChinaGeoData 内部已有缓存且不抛异常，
/// 加载完成前 geo 为 null，只画球体底色）。
final Future<ChinaGeoData> _miniGeoFuture = loadChinaGeoData();
