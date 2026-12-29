// 足迹球面视图的纯几何层：正射投影、大圆弧采样、城市气泡错层布局。
//
// 只依赖 dart:math，不 import Flutter，方便独立单测与复用。
// 坐标口径与 travel_city_marks.dart 一致：经纬度均为 WGS-84，单位为度。

import 'dart:math' as math;

/// 球面 → 平面的统一投影帧。所有坐标均为逻辑像素，经纬度单位为度。
/// 平面端点使用与 china_geo.projectLonLat(pad: 2) 相同的仿射参数。
class TravelProjectionFrame {
  const TravelProjectionFrame({
    required this.morph,
    required this.centerLat,
    required this.centerLng,
    required this.sphereCenterX,
    required this.sphereCenterY,
    required this.projectionRadius,
    required this.flatLeft,
    required this.flatTop,
    required this.flatScale,
    this.flatLonK = 0.82,
    this.flatMinLon = 73.2,
    this.flatMaxLat = 53.9,
  });

  final double morph;
  final double centerLat;
  final double centerLng;
  final double sphereCenterX;
  final double sphereCenterY;
  final double projectionRadius;
  final double flatLeft;
  final double flatTop;
  final double flatScale;
  final double flatLonK;
  final double flatMinLon;
  final double flatMaxLat;
}

class TravelProjectedPoint {
  const TravelProjectedPoint(this.x, this.y, this.z, this.visible);

  final double x;
  final double y;
  final double z;
  final bool visible;
}

/// 同一批经纬点连续从正射球冠过渡到平面，不在两套 Widget 几何间跳变。
/// [frame.morph] 已由调用方做缓动；0 与 1 分别严格落在两个既有端点。
TravelProjectedPoint projectTravelPoint(
  double lat,
  double lng,
  TravelProjectionFrame frame,
) {
  final sphere = projectOrthographic(
    lat: lat,
    lng: lng,
    centerLat: frame.centerLat,
    centerLng: frame.centerLng,
  );
  final sx = frame.sphereCenterX + sphere.x * frame.projectionRadius;
  final sy = frame.sphereCenterY + sphere.y * frame.projectionRadius;
  final t = frame.morph.clamp(0.0, 1.0).toDouble();
  if (t == 0) {
    return TravelProjectedPoint(sx, sy, sphere.z, sphere.visible);
  }
  final fx =
      frame.flatLeft +
      (lng - frame.flatMinLon) * frame.flatLonK * frame.flatScale;
  final fy = frame.flatTop + (frame.flatMaxLat - lat) * frame.flatScale;
  if (t == 1) {
    return TravelProjectedPoint(fx, fy, 1, true);
  }
  // 中国全在可见半球；对国外背面点随展开逐步解禁，避免突然整块出现。
  final visible = sphere.visible || t >= 0.72;
  return TravelProjectedPoint(
    sx + (fx - sx) * t,
    sy + (fy - sy) * t,
    sphere.z + (1 - sphere.z) * t,
    visible,
  );
}

const double _deg2rad = math.pi / 180.0;
const double _rad2deg = 180.0 / math.pi;

/// 单位球面上的正射投影结果。
///
/// [x] 向右、[y] 向下（屏幕坐标方向），均为单位球半径的倍数；
/// [z] 朝向观察者，`z > 0` 为可见半球，`z <= 0` 在背面不应绘制。
class SpherePoint {
  const SpherePoint(this.x, this.y, this.z);

  final double x;
  final double y;
  final double z;

  bool get visible => z > 0;
}

/// 把 ([lat], [lng]) 正射投影到以 ([centerLat], [centerLng]) 为球心朝向的
/// 单位球上。球心点投影为 (0, 0, 1)；东为 +x，北为 -y（屏幕向上）。
SpherePoint projectOrthographic({
  required double lat,
  required double lng,
  required double centerLat,
  required double centerLng,
}) {
  final phi = lat * _deg2rad;
  final phi0 = centerLat * _deg2rad;
  final dLambda = (lng - centerLng) * _deg2rad;
  final cosPhi = math.cos(phi);
  final x = cosPhi * math.sin(dLambda);
  // 标准正射投影 y 向上为正，这里取负转换成屏幕向下的 y。
  final y =
      -(math.cos(phi0) * math.sin(phi) -
          math.sin(phi0) * cosPhi * math.cos(dLambda));
  final z =
      math.sin(phi0) * math.sin(phi) +
      math.cos(phi0) * cosPhi * math.cos(dLambda);
  return SpherePoint(x, y, z);
}

/// 经纬度 → 单位球三维向量（x 东、y 北、z 出球面方向的右手系，仅内部用）。
(double, double, double) _toVector(double lat, double lng) {
  final phi = lat * _deg2rad;
  final lambda = lng * _deg2rad;
  final cosPhi = math.cos(phi);
  return (cosPhi * math.cos(lambda), cosPhi * math.sin(lambda), math.sin(phi));
}

(double, double) _toLatLng(double x, double y, double z) {
  final lat = math.asin(z.clamp(-1.0, 1.0)) * _rad2deg;
  var lng = math.atan2(y, x) * _rad2deg;
  // 归一到 (-180, 180]。
  while (lng <= -180.0) {
    lng += 360.0;
  }
  while (lng > 180.0) {
    lng -= 360.0;
  }
  return (lat, lng);
}

/// 两点间大圆弧的 slerp 采样，返回 `segments + 1` 个 (lat, lng)，
/// 首尾即两端点。两点重合时返回重复点；近对跖点走任意一条大圆。
List<(double, double)> greatCirclePoints(
  double lat1,
  double lng1,
  double lat2,
  double lng2, {
  int segments = 24,
}) {
  final n = segments < 1 ? 1 : segments;
  final a = _toVector(lat1, lng1);
  final b = _toVector(lat2, lng2);
  final dot = (a.$1 * b.$1 + a.$2 * b.$2 + a.$3 * b.$3).clamp(-1.0, 1.0);
  final angle = math.acos(dot);
  if (angle < 1e-9) {
    return List<(double, double)>.filled(n + 1, (lat1, lng1));
  }
  final sinAngle = math.sin(angle);
  final points = <(double, double)>[];
  if (sinAngle.abs() < 1e-9) {
    // 对跖点：slerp 分母为 0，改用与 a 垂直的任意单位向量做圆周插值。
    var px = -a.$2;
    var py = a.$1;
    var pz = 0.0;
    var len = math.sqrt(px * px + py * py + pz * pz);
    if (len < 1e-9) {
      px = 0.0;
      py = -a.$3;
      pz = a.$2;
      len = math.sqrt(px * px + py * py + pz * pz);
    }
    px /= len;
    py /= len;
    pz /= len;
    for (var i = 0; i <= n; i++) {
      final t = i / n;
      final ca = math.cos(angle * t);
      final sa = math.sin(angle * t);
      points.add(
        _toLatLng(
          a.$1 * ca + px * sa,
          a.$2 * ca + py * sa,
          a.$3 * ca + pz * sa,
        ),
      );
    }
    return points;
  }
  for (var i = 0; i <= n; i++) {
    final t = i / n;
    final wa = math.sin((1 - t) * angle) / sinAngle;
    final wb = math.sin(t * angle) / sinAngle;
    points.add(
      _toLatLng(
        a.$1 * wa + b.$1 * wb,
        a.$2 * wa + b.$2 * wb,
        a.$3 * wa + b.$3 * wb,
      ),
    );
  }
  // 首尾钉回输入值，避免浮点误差让端点与城市光点错位。
  points[0] = (lat1, lng1);
  points[n] = (lat2, lng2);
  return points;
}

/// 一个待排布的城市气泡：[anchorX]/[anchorY] 为城市光点在画布上的像素坐标，
/// [width]/[height] 为气泡框尺寸，[priority] 越大越优先保留。
class SphereLabelInput {
  const SphereLabelInput({
    required this.id,
    required this.anchorX,
    required this.anchorY,
    required this.width,
    required this.height,
    this.priority = 0,
  });

  final String id;
  final double anchorX;
  final double anchorY;
  final double width;
  final double height;
  final int priority;
}

/// 气泡排布结果：[x]/[y] 为标签框左上角像素坐标；
/// [level] 为向上错开的层数（0 = 紧贴锚点上方，越大越高）。
class SphereLabelPlacement {
  const SphereLabelPlacement({
    required this.id,
    required this.x,
    required this.y,
    required this.level,
  });

  final String id;
  final double x;
  final double y;
  final int level;
}

/// 贪心错层排布城市气泡。
///
/// 按 [SphereLabelInput.priority] 从高到低逐个放置；每个气泡在锚点上方
/// 逐层（level 0、1、2…）尝试居中与左右偏移的候选位置，取离锚点
/// 「代价」最小且与已放气泡零重叠、不越出画布的位置。放不下的低优先级
/// 气泡直接丢弃（不出现在结果中），保证输出两两不重叠。
///
/// 密集区（长三角 / 珠三角 / 京津冀）靠逐层抬高 + 贴着已放气泡边缘
/// 左右排开来消化：候选 x 包含已放气泡的左右边缘，同一层可并排多个。
List<SphereLabelPlacement> layoutSphereLabels(
  List<SphereLabelInput> inputs, {
  required double canvasWidth,
  required double canvasHeight,
}) {
  const gapAboveAnchor = 10.0; // level 0 气泡底边与锚点的距离
  const levelGap = 6.0; // 相邻层之间的垂直间隙
  const boxGap = 3.0; // 气泡之间的最小间隙（重叠判定按此扩张）
  const maxLevel = 16;

  if (canvasWidth <= 0 || canvasHeight <= 0 || inputs.isEmpty) {
    return const <SphereLabelPlacement>[];
  }

  final sorted =
      inputs
          .where(
            (e) =>
                e.width > 0 &&
                e.height > 0 &&
                e.width <= canvasWidth &&
                e.height <= canvasHeight &&
                e.anchorX.isFinite &&
                e.anchorY.isFinite,
          )
          .toList()
        ..sort((a, b) {
          final byPriority = b.priority.compareTo(a.priority);
          if (byPriority != 0) return byPriority;
          final byY = a.anchorY.compareTo(b.anchorY);
          if (byY != 0) return byY;
          return a.id.compareTo(b.id);
        });

  // 已放置的框：(x, y, width, height)。
  final placed = <(double, double, double, double)>[];
  final result = <SphereLabelPlacement>[];

  bool overlaps(double x, double y, double w, double h) {
    for (final p in placed) {
      if (x < p.$1 + p.$3 + boxGap &&
          x + w + boxGap > p.$1 &&
          y < p.$2 + p.$4 + boxGap &&
          y + h + boxGap > p.$2) {
        return true;
      }
    }
    return false;
  }

  for (final input in sorted) {
    final w = input.width;
    final h = input.height;
    final idealX = input.anchorX - w / 2;

    // 收集全部 (代价, level, x, y) 候选，代价小者优先尝试。
    final candidates = <(double, int, double, double)>[];
    for (var level = 0; level <= maxLevel; level++) {
      final y = input.anchorY - gapAboveAnchor - h - level * (h + levelGap);
      if (y < 0) break;
      if (y + h > canvasHeight) continue;
      final xs = <double>{
        idealX,
        idealX - w * 0.5,
        idealX + w * 0.5,
        idealX - w,
        idealX + w,
        idealX - w * 1.5,
        idealX + w * 1.5,
        input.anchorX + 8,
        input.anchorX - 8 - w,
        0,
        canvasWidth - w,
      };
      // 贴着同层已放气泡的左右边缘排开，密集区同一层能并排多个。
      for (final p in placed) {
        if (y < p.$2 + p.$4 + boxGap && y + h + boxGap > p.$2) {
          xs.add(p.$1 + p.$3 + boxGap);
          xs.add(p.$1 - boxGap - w);
        }
      }
      final vertical = gapAboveAnchor + level * (h + levelGap);
      final seen = <int>{};
      for (final rawX in xs) {
        final x = rawX.clamp(0.0, canvasWidth - w);
        if (!seen.add((x * 2).round())) continue;
        final dx = (x + w / 2 - input.anchorX).abs();
        // 横移太远引线会横穿画面，宁可再抬高一层或丢弃。
        if (dx > math.max(96.0, w * 1.9)) continue;
        // 纵向错层比横向偏移便宜：优先抬高一层，其次左右让位。
        final cost = vertical + dx * 1.2 + level * 2;
        candidates.add((cost, level, x, y));
      }
    }
    candidates.sort((a, b) => a.$1.compareTo(b.$1));

    for (final c in candidates) {
      if (!overlaps(c.$3, c.$4, w, h)) {
        placed.add((c.$3, c.$4, w, h));
        result.add(
          SphereLabelPlacement(id: input.id, x: c.$3, y: c.$4, level: c.$2),
        );
        break;
      }
    }
    // 无候选可用：丢弃该气泡（城市光点仍在，可点选）。
  }
  return result;
}
