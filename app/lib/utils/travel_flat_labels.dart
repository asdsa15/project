// 平面足迹图省名标签分级与避让（纯逻辑，可单测）。
//
// 问题：34 个省名在全国视图下华东/华北必然重叠压字。
// 解法两层：
// 1) 按缩放分级显隐——大省常显，中省放大一档出现，京津沪港澳等小省
//    放大两档才出现；已点亮省份提前一档（用户最关心自己点亮的）。
// 2) 贪心碰撞剔除——按优先级（点亮 > 大省 > 中省 > 小省）逐个放入，
//    与已放标签矩形相交的跳过，保证任意缩放下不重叠。

import 'dart:ui' show Offset, Rect;

/// 省名显隐档位：0 常显（大省），1 放大 ≥1.35×，2 放大 ≥2.1×（小省/直辖市）。
const Map<String, int> kProvinceLabelTier = <String, int>{
  '新疆': 0, '西藏': 0, '内蒙古': 0, '青海': 0, '四川': 0, '云南': 0,
  '黑龙江': 0, '甘肃': 0, '广西': 0, '湖南': 0, '湖北': 0, '陕西': 0,
  '山西': 0, '河南': 0, '河北': 0, '山东': 0, '辽宁': 0, '吉林': 0,
  '安徽': 0, '江西': 0, '福建': 0, '广东': 0, '贵州': 0, '重庆': 0,
  '江苏': 1, '浙江': 1, '宁夏': 1, '海南': 1, '台湾': 1,
  '北京': 2, '天津': 2, '上海': 2, '香港': 2, '澳门': 2,
};

/// 密集区标签锚点微调（画布坐标偏移，单位 px，未缩放坐标系）。
/// 只动最挤的几处，其余靠碰撞剔除兜底。
const Map<String, Offset> kProvinceLabelOffset = <String, Offset>{
  '北京': Offset(-7, -9),
  '天津': Offset(11, 3),
  '河北': Offset(-15, 7),
  '山东': Offset(9, 11),
  '江苏': Offset(13, -5),
  '上海': Offset(15, 7),
  '浙江': Offset(11, 13),
  '安徽': Offset(-13, 5),
  '广东': Offset(-9, 9),
  '香港': Offset(11, 11),
  '澳门': Offset(-11, 13),
  '海南': Offset(0, 11),
  '台湾': Offset(13, 0),
  '重庆': Offset(9, 11),
  '贵州': Offset(-9, 13),
  '宁夏': Offset(-11, -3),
  '陕西': Offset(-7, 9),
  '山西': Offset(9, -7),
};

/// 当前缩放下某省名是否达到显隐档位（已点亮提前一档）。
bool provinceLabelTierVisible(String shortName, double scale, {required bool lit}) {
  final tier = kProvinceLabelTier[shortName] ?? 1;
  final effective = lit && tier > 0 ? tier - 1 : tier;
  return switch (effective) {
    0 => true,
    1 => scale >= 1.35,
    _ => scale >= 2.1,
  };
}

/// 一个待排布的省名标签（画布未缩放坐标）。
class FlatLabelCandidate {
  const FlatLabelCandidate({
    required this.shortName,
    required this.center,
    required this.lit,
  });

  final String shortName;

  /// 标签中心（已含微调偏移，画布坐标）。
  final Offset center;
  final bool lit;

  int get tier => kProvinceLabelTier[shortName] ?? 1;

  /// 优先级：点亮最先，其次档位低（大省）先。
  int get priority => (lit ? 0 : 100) + tier * 10;
}

/// 贪心避让：返回实际绘制的省名集合（保证矩形两两不交，留 [padding] 间距）。
///
/// [scale] 为当前缩放倍率；标签在屏幕上的尺寸恒定（绘制时字号除以 scale），
/// 碰撞判断换算到屏幕坐标：中心 × scale，宽高用屏幕像素。
Set<String> declutterProvinceLabels(
  List<FlatLabelCandidate> candidates, {
  required double scale,
  double fontSize = 10,
  double padding = 2,
}) {
  final sorted = [...candidates]
    ..sort((a, b) {
      final byPriority = a.priority.compareTo(b.priority);
      return byPriority != 0
          ? byPriority
          : a.shortName.compareTo(b.shortName);
    });
  final placed = <Rect>[];
  final visible = <String>{};
  for (final c in sorted) {
    if (!provinceLabelTierVisible(c.shortName, scale, lit: c.lit)) continue;
    // 中文标签宽 ≈ 字数 × 字号，高 ≈ 字号 × 1.15（屏幕像素）。
    final w = c.shortName.runes.length * fontSize + padding * 2;
    final h = fontSize * 1.15 + padding * 2;
    final rect = Rect.fromCenter(
      center: Offset(c.center.dx * scale, c.center.dy * scale),
      width: w,
      height: h,
    );
    var collides = false;
    for (final r in placed) {
      if (rect.overlaps(r)) {
        collides = true;
        break;
      }
    }
    if (collides) continue;
    placed.add(rect);
    visible.add(c.shortName);
  }
  return visible;
}
