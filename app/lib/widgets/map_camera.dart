// 足迹地图的相机/缩放纯逻辑（可单测，不依赖 Widget）。
//
// 坐标体系：
// - 「底图坐标」= 未缩放时 projectLonLat 输出的屏幕像素点（尺寸 = size）。
// - 「屏幕坐标」= 相机变换后落在画布上的像素点。
//   screen = (base - size/2) * scale + size/2 + pan（pan 以 size 为基准的比例 offset）。
// 参考 Google Maps / 高德地图的手势习惯：双指以指间中点为锚缩放、拖拽平移、
// 双击放大一档、缩放后按边界夹紧，永远不允许把地图拖出视口。

import 'dart:math' as math;
import 'dart:ui';

import '../utils/china_geo.dart';

class MapCamera {
  /// 缩放倍数：1 = 完整中国地图，[maxScale] = 最大放大（省级/城市级）。
  final double scale;

  /// 屏幕中心相对底图中心的平移量，单位为屏幕像素（与 baseToScreen 公式一致）。
  final double dx;
  final double dy;

  const MapCamera({this.scale = 1, this.dx = 0, this.dy = 0});

  static const double minScale = 1.0;
  static const double maxScale = 9.0;

  /// 双击放大时的步进倍数。
  static const double doubleTapFactor = 1.8;

  bool get isDefault => (scale - 1).abs() < 1e-6 && dx.abs() < 1e-6 && dy.abs() < 1e-6;

  MapCamera copyWith({double? scale, double? dx, double? dy}) => MapCamera(
        scale: scale ?? this.scale,
        dx: dx ?? this.dx,
        dy: dy ?? this.dy,
      );

  static double clampScale(double value) => value.clamp(minScale, maxScale).toDouble();

  /// 把相机夹紧到有效范围：内容在放大后不能露出底图之外的空白。
  /// [content] 为底图内容矩形（1.0 倍时的像素坐标，通常为 [0,size] 内缩 pad 后的矩形）。
  /// [origin] 为底图坐标系原点偏移（即底图左上角在屏幕 0,0 处的偏移，一般是 (-pad*scaleFactor)）。
  MapCamera clamped(Size size, {Rect? bounds}) {
    final s = clampScale(scale);
    final b = bounds ?? Offset.zero & size;
    // 以屏幕中心为缩放锚点时，底图矩形中心应保持：baseCenter = b.center
    // screen = (base - b.center) * s + screenCenter + pan
    // 要使底图覆盖屏幕：左边界 screen 左 <= 0，右边界 >= size.width。
    final halfW = b.width * s / 2;
    final halfH = b.height * s / 2;
    final cx = size.width / 2 + dx;
    final cy = size.height / 2 + dy;
    double nx;
    double ny;
    if (halfW <= size.width / 2) {
      nx = size.width / 2 - (size.width / 2 + dx); // 居中
      nx = 0;
    } else {
      final minCx = size.width - halfW;
      final maxCx = halfW;
      final clampedCx = cx.clamp(minCx, maxCx).toDouble();
      nx = clampedCx - size.width / 2;
    }
    if (halfH <= size.height / 2) {
      ny = 0;
    } else {
      final minCy = size.height - halfH;
      final maxCy = halfH;
      final clampedCy = cy.clamp(minCy, maxCy).toDouble();
      ny = clampedCy - size.height / 2;
    }
    return MapCamera(scale: s, dx: nx, dy: ny);
  }

  /// 以屏幕上的 [focal] 为锚点缩放（双指 / 滚轮）：锚点下的地理内容保持不动。
  MapCamera zoomAt(Offset focal, double targetScale, Size size, {Rect? bounds}) {
    final s1 = clampScale(scale);
    final s2 = clampScale(targetScale);
    // base = (focal - screenCenter - pan1) / s1 + b.center
    final b = bounds ?? Offset.zero & size;
    final base = (focal - Offset(size.width / 2 + dx, size.height / 2 + dy)) / s1 + b.center;
    // 要求 (base - b.center) * s2 + screenCenter + pan2 = focal
    final pan2 = focal - (base - b.center) * s2 - Offset(size.width / 2, size.height / 2);
    return MapCamera(scale: s2, dx: pan2.dx, dy: pan2.dy).clamped(size, bounds: bounds);
  }

  /// 屏幕像素位移 → 相机平移量（1:1 跟手）。
  MapCamera panByScreen(Offset delta, Size size, {Rect? bounds}) {
    return copyWith(dx: dx + delta.dx, dy: dy + delta.dy).clamped(size, bounds: bounds);
  }

  /// 当前缩放下「底图坐标 → 屏幕坐标」。
  Offset baseToScreen(Offset base, Size size, {Rect? bounds}) {
    final b = bounds ?? Offset.zero & size;
    return (base - b.center) * scale + Offset(size.width / 2 + dx, size.height / 2 + dy);
  }

  /// 当前缩放下「屏幕坐标 → 底图坐标」。
  Offset screenToBase(Offset screen, Size size, {Rect? bounds}) {
    final b = bounds ?? Offset.zero & size;
    return (screen - Offset(size.width / 2 + dx, size.height / 2 + dy)) / scale + b.center;
  }

  /// 底图坐标（1.0 倍像素）→ 经纬度（与 [projectLonLat] 互逆）。
  Offset baseToLonLat(Offset base, Size size, {double pad = 4}) {
    final content = chinaMapContentRect(size, pad: pad);
    final nx = ((base.dx - content.left) / content.width).clamp(0.0, 1.0);
    final ny = ((base.dy - content.top) / content.height).clamp(0.0, 1.0);
    return Offset(
      kChinaMapMinLon + nx * (kChinaMapMaxLon - kChinaMapMinLon),
      kChinaMapMaxLat - ny * (kChinaMapMaxLat - kChinaMapMinLat),
    );
  }

  /// 经纬度 → 屏幕坐标（当前相机下）。
  Offset lonLatToScreen(double lon, double lat, Size size, {double pad = 4, Rect? bounds}) {
    final base = projectLonLat(Offset(lon, lat), size, pad: pad);
    return baseToScreen(base, size, bounds: bounds);
  }

  /// 计算相机使经度/纬度点集适配到视口内（用于「适配已点亮城市」/聚焦城市），
  /// [maxScale] 可限制最大自动放大倍数，避免只有一个城市时放得过大。
  static MapCamera fit(
    Size size,
    Iterable<Offset> lonLats, {
    double pad = 4,
    double maxScale = 4.2,
    double margin = 1.25,
  }) {
    final content = chinaMapContentRect(size, pad: pad);
    if (lonLats.isEmpty) return const MapCamera();
    var minX = double.infinity, minY = double.infinity;
    var maxX = -double.infinity, maxY = -double.infinity;
    for (final lonLat in lonLats) {
      final p = projectLonLat(lonLat, size, pad: pad);
      minX = math.min(minX, p.dx);
      minY = math.min(minY, p.dy);
      maxX = math.max(maxX, p.dx);
      maxY = math.max(maxY, p.dy);
    }
    final spanW = math.max(maxX - minX, 1e-3) * margin;
    final spanH = math.max(maxY - minY, 1e-3) * margin;
    var s = math.min(content.width / spanW, content.height / spanH);
    s = clampScale(s).clamp(minScale, maxScale).toDouble();
    if (s <= 1.05) return const MapCamera();
    final centerBase = Offset((minX + maxX) / 2, (minY + maxY) / 2);
    // 以底图矩形中心 b.center 为参考：screenCenter = (centerBase - b.center) * s + screenCenter + pan
    final pan = -(centerBase - content.center) * s;
    return MapCamera(scale: s, dx: pan.dx, dy: pan.dy).clamped(size, bounds: content);
  }

  /// 让某个经纬度点落在屏幕 [target]（默认为中心略偏上，给底部弹层留位置）。
  static MapCamera focus(
    Size size,
    double lon,
    double lat, {
    double scale = 3.2,
    Offset? target,
    double pad = 4,
  }) {
    final content = chinaMapContentRect(size, pad: pad);
    final s = clampScale(scale);
    final base = projectLonLat(Offset(lon, lat), size, pad: pad);
    final t = target ?? Offset(size.width / 2, size.height * 0.42);
    final pan = t - (base - content.center) * s - Offset(size.width / 2, size.height / 2);
    return MapCamera(scale: s, dx: pan.dx, dy: pan.dy).clamped(size, bounds: content);
  }

  @override
  bool operator ==(Object other) =>
      other is MapCamera && other.scale == scale && other.dx == dx && other.dy == dy;

  @override
  int get hashCode => Object.hash(scale, dx, dy);

  @override
  String toString() => 'MapCamera(scale: ${scale.toStringAsFixed(2)}, dx: ${dx.toStringAsFixed(1)}, dy: ${dy.toStringAsFixed(1)})';
}
