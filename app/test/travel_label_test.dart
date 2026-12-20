// 足迹地图标签碰撞避让纯函数单测（方案 §5.2 / §5.4）。
//
// 覆盖：不重叠全部保留、重叠隐藏次要、边界相切保留、空列表、优先级为主、
// 越界隐藏、右侧放不下翻到左侧、zoom 阈值常量关系。

import 'package:flutter/widgets.dart' show Offset, Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/travel_labels.dart';

void main() {
  const canvas = Size(300, 200);

  TravelLabelCandidate label(
    String id,
    double x,
    double y, {
    double w = 60,
    double h = 18,
    int priority = 0,
    bool center = false,
  }) {
    return TravelLabelCandidate(
      id: id,
      anchor: Offset(x, y),
      size: Size(w, h),
      priority: priority,
      center: center,
    );
  }

  test('不重叠的标签全部保留', () {
    final kept = pickTravelLabels([
      label('a', 20, 40),
      label('b', 150, 40),
      label('c', 20, 120),
      label('d', 150, 120),
    ], canvas: canvas);
    expect(kept, {'a', 'b', 'c', 'd'});
  });

  test('重叠时隐藏次要标签，主要标签保留', () {
    // a 的框：x 27..87，y 31..49；b 的框：x 37..97，y 36..54，与 a 相交。
    final kept = pickTravelLabels([
      label('a', 20, 40, priority: 0),
      label('b', 30, 45, priority: 1),
      label('far', 180, 40, priority: 2),
    ], canvas: canvas);
    expect(kept, {'a', 'far'});
    expect(kept.contains('b'), isFalse);
  });

  test('边界相切（仅接触不算重叠）的两个标签都保留', () {
    // a 的右边缘在 x=87；b 的锚点 x=80 → 左边缘 = 80 + 7 = 87，正好相切。
    final kept = pickTravelLabels([
      label('a', 20, 40, w: 60, h: 18),
      label('b', 80, 40, w: 40, h: 18),
    ], canvas: canvas);
    expect(kept, {'a', 'b'});
  });

  test('空列表返回空集合，不抛异常', () {
    expect(pickTravelLabels(const <TravelLabelCandidate>[], canvas: canvas), isEmpty);
  });

  test('优先级小的先放置：后输入的高优先级标签保留，先输入的低优先级被隐藏', () {
    // 低优先级（数值 5）先输入，高优先级（数值 0）后输入，二者重叠。
    final kept = pickTravelLabels([
      label('low', 20, 40, priority: 5),
      label('high', 30, 45, priority: 0),
    ], canvas: canvas);
    expect(kept, {'high'});
  });

  test('同优先级按输入先后保留先到者', () {
    final kept = pickTravelLabels([
      label('first', 20, 40, priority: 1),
      label('second', 30, 45, priority: 1),
    ], canvas: canvas);
    expect(kept, {'first'});
  });

  test('超出画布的标签隐藏（横向太宽 / 纵向越界 / 居中标签越界）', () {
    final kept = pickTravelLabels([
      label('wide', 100, 50, w: 200), // 右侧 307 > 298，左侧 -107 < 2 → 放不下
      label('top', 150, 5, w: 40, h: 18), // top = -4 < 2
      label('centered-out', 20, 100, w: 60, h: 18, center: true), // 居中后 x = -10
      label('ok', 150, 150, w: 60, h: 18), // x 157..217，y 141..159，可见
    ], canvas: canvas);
    expect(kept, {'ok'});
  });

  test('城市标签右侧贴边时自动翻到点位左侧', () {
    // 画布宽 300，安全边距 2：点位 x=260 时右侧 267+60=327 放不下，
    // 左侧 = 260 - 7 - 60 = 193，y = 20 - 9 = 11 → 可放下。
    final origin = travelLabelOrigin(label('edge', 260, 20), canvas);
    expect(origin, isNotNull);
    expect(origin!.dx, 260 - 7 - 60);
    expect(origin.dy, 20 - 9);
    final kept = pickTravelLabels([label('edge', 260, 20)], canvas: canvas);
    expect(kept, {'edge'});
  });

  test('城市标签只在放大到阈值后显示（全国视图只显示省份标签）', () {
    expect(kTravelProvinceLabelMinScale, 1.0);
    expect(kTravelCityLabelMinScale, greaterThan(kTravelProvinceLabelMinScale));
    expect(kTravelCityLabelMinScale, 1.6);
  });
}
