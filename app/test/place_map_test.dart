import 'dart:ui' show Offset, Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/widgets/map_camera.dart';
import 'package:lifeos_app/utils/china_geo.dart';

/// 地图交互状态纯逻辑：缩放范围、锚点缩放、拖拽夹紧、适配已点亮城市、经纬度互逆。
void main() {
  const size = Size(360, 280);

  test('缩放范围夹紧在 [1, 9]', () {
    expect(MapCamera.clampScale(0.2), MapCamera.minScale);
    expect(MapCamera.clampScale(1.4), 1.4);
    expect(MapCamera.clampScale(99), MapCamera.maxScale);
    final zoomed = const MapCamera().zoomAt(const Offset(180, 140), 99, size);
    expect(zoomed.scale, MapCamera.maxScale);
    final shrunk = const MapCamera().zoomAt(const Offset(180, 140), 0.1, size);
    expect(shrunk.scale, MapCamera.minScale);
    expect(shrunk.isDefault, isTrue);
  });

  test('默认相机在 1x 不可被拖动（全图始终居中）', () {
    final moved = const MapCamera().panByScreen(const Offset(80, -40), size);
    expect(moved.isDefault, isTrue);
  });

  test('放大后以指间锚点缩放：锚点下的底图坐标保持不动', () {
    const cam = MapCamera(scale: 2.5, dx: -40, dy: 20);
    const focal = Offset(230, 90);
    final before = cam.screenToBase(focal, size);
    final after = cam.zoomAt(focal, 4.0, size, bounds: Offset.zero & size);
    expect(after.scale, 4.0);
    final afterBase = after.screenToBase(focal, size);
    // 夹紧边界可能带来微小偏移；此处锚点位于图内，误差应 < 0.5px
    expect((afterBase - before).distance, lessThan(0.5));
  });

  test('拖拽跟手：放大后位移 1:1 映射到屏幕，并夹紧到边界内', () {
    final cam = const MapCamera().zoomAt(const Offset(180, 140), 3.0, size);
    final panned = cam.panByScreen(const Offset(24, -18), size);
    expect(panned.dx, closeTo(cam.dx + 24, 1e-6));
    expect(panned.dy, closeTo(cam.dy - 18, 1e-6));
    // 往一个方向猛拖：不能把地图拖出视口
    final far = cam.panByScreen(const Offset(99999, 99999), size);
    final farBase = far.screenToBase(Offset.zero, size);
    expect(farBase.dx, greaterThanOrEqualTo(-1e-6));
    expect(farBase.dy, greaterThanOrEqualTo(-1e-6));
    // 猛拖到最右：地图左缘贴住视口左缘，不会拖出空白；右下角的底图坐标 = 视口宽 / 缩放
    final topLeftBase = far.screenToBase(Offset.zero, size);
    final bottomRightBase = far.screenToBase(Offset(size.width, size.height), size);
    expect(topLeftBase.dx, closeTo(0, 1e-6));
    expect(topLeftBase.dy, closeTo(0, 1e-6));
    expect(bottomRightBase.dx, closeTo(size.width / far.scale, 1e-6));
    expect(bottomRightBase.dy, closeTo(size.height / far.scale, 1e-6));
    // 反向猛拖到最左：地图右缘贴住视口右缘
    final other = cam.panByScreen(const Offset(-99999, -99999), size);
    final otherBottomRight = other.screenToBase(Offset(size.width, size.height), size);
    expect(otherBottomRight.dx, closeTo(size.width, 1e-6));
    expect(otherBottomRight.dy, closeTo(size.height, 1e-6));
  });

  test('baseToScreen / screenToBase 互逆', () {
    const cam = MapCamera(scale: 3.2, dx: 12, dy: -8);
    const base = Offset(130, 200);
    final screen = cam.baseToScreen(base, size);
    final back = cam.screenToBase(screen, size);
    expect((back - base).distance, lessThan(1e-6));
  });

  test('fit：无点亮回默认；单城市放大但有上限；多城市把点集框进视口', () {
    expect(MapCamera.fit(size, const []).isDefault, isTrue);
    final single = MapCamera.fit(size, const [Offset(104.06, 30.66)]);
    expect(single.scale, greaterThan(1.3));
    expect(single.scale, lessThanOrEqualTo(4.2));
    final chengdu = single.lonLatToScreen(104.06, 30.66, size);
    expect(chengdu.dx, inInclusiveRange(0, size.width));
    expect(chengdu.dy, inInclusiveRange(0, size.height));

    final points = const [Offset(104.06, 30.66), Offset(120.16, 30.25), Offset(116.40, 39.90), Offset(121.47, 31.23)];
    final multi = MapCamera.fit(size, points);
    expect(multi.scale, greaterThan(1.05));
    expect(multi.scale, lessThanOrEqualTo(4.2));
    for (final p in points) {
      final s = multi.lonLatToScreen(p.dx, p.dy, size);
      expect(s.dx, inInclusiveRange(-0.5, size.width + 0.5), reason: '$p 超出视口: $s');
      expect(s.dy, inInclusiveRange(-0.5, size.height + 0.5), reason: '$p 超出视口: $s');
    }
  });

  test('focus：把城市放到目标屏幕位置附近', () {
    final cam = MapCamera.focus(size, 104.06, 30.66, scale: 4.0);
    expect(cam.scale, 4.0);
    final p = cam.lonLatToScreen(104.06, 30.66, size);
    // 默认目标为水平居中、纵向 42%
    expect(p.dx, closeTo(size.width / 2, 1.5));
    expect(p.dy, closeTo(size.height * 0.42, 1.5));
  });

  test('经纬度投影：projectLonLat ↔ baseToLonLat 互逆；内容矩形在视口内', () {
    final content = chinaMapContentRect(size, pad: 4);
    expect(content.left, greaterThanOrEqualTo(0));
    expect(content.top, greaterThanOrEqualTo(0));
    expect(content.right, lessThanOrEqualTo(size.width + 1e-6));
    expect(content.bottom, lessThanOrEqualTo(size.height + 1e-6));

    for (final lonLat in const [Offset(104.06, 30.66), Offset(120.16, 30.25), Offset(116.40, 39.90), Offset(87.62, 43.83)]) {
      final base = projectLonLat(lonLat, size, pad: 4);
      const cam = MapCamera();
      final back = cam.baseToLonLat(base, size, pad: 4);
      expect((back - lonLat).distance, lessThan(0.01), reason: '$lonLat → $base → $back');
    }
  });

  test('地图内容矩形（chinaMapContentRect）等比居中', () {
    final a = chinaMapContentRect(const Size(360, 280), pad: 0);
    final b = chinaMapContentRect(const Size(720, 560), pad: 0);
    expect(b.width / a.width, closeTo(2.0, 1e-6));
    expect(b.height / a.height, closeTo(2.0, 1e-6));
    expect(a.center.dx, closeTo(180, 1e-6));
    expect(a.center.dy, closeTo(140, 1e-6));
  });
}
