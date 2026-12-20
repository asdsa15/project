// 足迹地图标签的纯几何布局：不依赖 Flutter Widget，可在纯 Dart 单测中验证。
//
// 设计目标：
// 1. 城市标签在放大地图（>= [kTravelCityLabelMinScale]）后才出现，省份标签在默认视图即显示；
//    标签候选只来自「已点亮」的省份与城市——未点亮的地方既不画点也不画标签。
// 2. 标签位置完全由「屏幕坐标」计算：城市标签贴在点位右侧（放不下自动翻到左侧），
//    省份标签以省内标签锚点居中；完全超出画布则隐藏。
// 3. 贪心碰撞避让：按 priority 升序（同优先级按输入先后）逐个尝试放置，
//    与已保留标签相交的后来者隐藏，先到者保留——城市优先于省份，避免“省份大字压住城市胶囊”。

import 'dart:ui';

/// 省份名称标签的最小可见缩放级别（默认全国视图 1.0× 即显示已点亮省份）。
const double kTravelProvinceLabelMinScale = 1.0;

/// 城市名称标签的最小可见缩放级别（放大到约 1.6× 后才显示已点亮城市名）。
const double kTravelCityLabelMinScale = 1.6;

/// 一个待放置的标签候选（纯几何描述）。
class TravelLabelCandidate {
  const TravelLabelCandidate({
    required this.id,
    required this.anchor,
    required this.size,
    this.priority = 0,
    this.center = false,
  });

  /// 唯一标识（例如 `city:四川|成都` / `province:四川`），用于回传保留结果。
  final String id;

  /// 屏幕坐标锚点：点位坐标（城市）或省内标签锚点（省份）。
  final Offset anchor;

  /// 标签外框尺寸（含内边距），单位像素。
  final Size size;

  /// 优先级，数值越小越先放置（越不容易被碰撞隐藏）。
  final int priority;

  /// 是否以 [anchor] 为中心放置；false 时默认放 [anchor] 右侧，右侧放不下翻到左侧。
  final bool center;
}

/// 计算单个标签框在画布上的左上角坐标；完全放不下（越界）时返回 null。
///
/// [gap] 是城市标签与点位之间的水平间距；[margin] 是画布内安全边距。
Offset? travelLabelOrigin(
  TravelLabelCandidate c,
  Size canvas, {
  double gap = 7,
  double margin = 2,
}) {
  final w = c.size.width;
  final h = c.size.height;
  bool fits(double x, double y) =>
      x >= margin && y >= margin && x + w <= canvas.width - margin && y + h <= canvas.height - margin;

  if (c.center) {
    final x = c.anchor.dx - w / 2;
    final y = c.anchor.dy - h / 2;
    return fits(x, y) ? Offset(x, y) : null;
  }
  final top = c.anchor.dy - h / 2;
  final right = c.anchor.dx + gap;
  if (fits(right, top)) return Offset(right, top);
  final left = c.anchor.dx - gap - w;
  if (fits(left, top)) return Offset(left, top);
  return null;
}

/// 屏幕坐标贪心碰撞避让（纯函数）。
///
/// 输入候选按 [TravelLabelCandidate.priority] 升序处理（相同优先级保持输入先后），
/// 逐个计算标签框；越界者丢弃，与已保留标签重叠者隐藏，否则保留。
/// 两个标签只有边缘相切（`Rect.overlaps == false`）不算碰撞。
/// [spacing] 为标签之间的额外呼吸间距（0 表示仅严格重叠才隐藏）。
/// 返回被保留的标签 id 集合（按放置顺序）。
Set<String> pickTravelLabels(
  List<TravelLabelCandidate> candidates, {
  required Size canvas,
  double gap = 7,
  double margin = 2,
  double spacing = 0,
}) {
  final order = List<int>.generate(candidates.length, (i) => i);
  // List.sort is not guaranteed stable for equal keys, so tie-break on input index explicitly.
  order.sort((a, b) {
    final p = candidates[a].priority.compareTo(candidates[b].priority);
    return p != 0 ? p : a.compareTo(b);
  });

  final kept = <String>{};
  final placed = <Rect>[];
  for (final index in order) {
    final c = candidates[index];
    final origin = travelLabelOrigin(c, canvas, gap: gap, margin: margin);
    if (origin == null) continue;
    final rect = Rect.fromLTWH(origin.dx, origin.dy, c.size.width, c.size.height);
    final probe = spacing > 0 ? rect.inflate(spacing) : rect;
    var collides = false;
    for (final r in placed) {
      if (r.overlaps(probe)) {
        collides = true;
        break;
      }
    }
    if (collides) continue;
    placed.add(probe);
    kept.add(c.id);
  }
  return kept;
}
