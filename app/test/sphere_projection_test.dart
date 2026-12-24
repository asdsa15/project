// 足迹球面纯几何单测：正射投影方向/背面、大圆弧采样、气泡错层布局。
// 只测 utils/sphere_projection.dart 的纯函数，不依赖 widget 树。

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/sphere_projection.dart';

void main() {
  group('projectOrthographic', () {
    test('球心点投影到原点且 z=1', () {
      final p = projectOrthographic(
        lat: 34,
        lng: 104,
        centerLat: 34,
        centerLng: 104,
      );
      expect(p.x, closeTo(0, 1e-9));
      expect(p.y, closeTo(0, 1e-9));
      expect(p.z, closeTo(1, 1e-9));
      expect(p.visible, isTrue);
    });

    test('东西南北方向正确（东 +x、北 -y）', () {
      SpherePoint at(double lat, double lng) => projectOrthographic(
        lat: lat,
        lng: lng,
        centerLat: 34,
        centerLng: 104,
      );
      expect(at(34, 114).x, greaterThan(0)); // 东
      expect(at(34, 94).x, lessThan(0)); // 西
      expect(at(44, 104).y, lessThan(0)); // 北（屏幕向上）
      expect(at(24, 104).y, greaterThan(0)); // 南
      // 同纬度东西对称、同经度南北对称。
      expect(at(34, 114).x, closeTo(-at(34, 94).x, 1e-9));
      expect(at(44, 104).y, closeTo(-at(24, 104).y, 1e-9));
    });

    test('背面点不可见（z<=0）', () {
      final back = projectOrthographic(
        lat: 34,
        lng: -76, // 与球心经度差 180°
        centerLat: 34,
        centerLng: 104,
      );
      expect(back.z, lessThan(0));
      expect(back.visible, isFalse);
      // 90° 外的点在球面边缘，z≈0。
      final limb = projectOrthographic(
        lat: 0,
        lng: 194,
        centerLat: 34,
        centerLng: 104,
      );
      expect(limb.z.abs(), lessThan(0.2));
    });

    test('投影点落在单位球上', () {
      for (final (lat, lng) in <(double, double)>[
        (39.9, 116.4), // 北京
        (31.2, 121.5), // 上海
        (23.1, 113.3), // 广州
        (43.8, 87.6), // 乌鲁木齐
        (18.2, 109.5), // 三亚
      ]) {
        final p = projectOrthographic(
          lat: lat,
          lng: lng,
          centerLat: 34,
          centerLng: 104,
        );
        final norm = p.x * p.x + p.y * p.y + p.z * p.z;
        expect(norm, closeTo(1, 1e-9), reason: '($lat, $lng)');
        expect(p.visible, isTrue, reason: '($lat, $lng) 应在可见半球');
      }
    });
  });

  group('greatCirclePoints', () {
    test('赤道大圆弧中点在正中间', () {
      final points = greatCirclePoints(0, 0, 0, 90);
      expect(points.length, 25);
      expect(points.first, (0.0, 0.0));
      expect(points.last, (0.0, 90.0));
      expect(points[12].$1, closeTo(0, 1e-9));
      expect(points[12].$2, closeTo(45, 1e-9));
    });

    test('北京→上海弧线中点纬度高于两端连线中点（大圆北凸）', () {
      final points = greatCirclePoints(39.9, 116.4, 31.2, 121.5);
      final mid = points[12];
      expect(mid.$1, greaterThan((39.9 + 31.2) / 2));
      expect(mid.$2, inInclusiveRange(116.4, 121.5));
      expect(points.first, (39.9, 116.4));
      expect(points.last, (31.2, 121.5));
    });

    test('同一点与对跖点不崩', () {
      final same = greatCirclePoints(30, 110, 30, 110, segments: 8);
      expect(same.length, 9);
      expect(same.every((p) => p == (30.0, 110.0)), isTrue);
      final antipodal = greatCirclePoints(0, 0, 0, 180, segments: 8);
      expect(antipodal.length, 9);
      expect(antipodal.first.$2, closeTo(0, 1e-9));
    });
  });

  group('layoutSphereLabels', () {
    List<SphereLabelInput> cluster(
      String prefix,
      double cx,
      double cy,
      int count,
      int priorityBase,
    ) {
      return <SphereLabelInput>[
        for (var i = 0; i < count; i++)
          SphereLabelInput(
            id: '$prefix$i',
            anchorX: cx + (i % 4) * 11 - 16,
            anchorY: cy + (i ~/ 4) * 13,
            width: 52,
            height: 24,
            priority: priorityBase - i,
          ),
      ];
    }

    void expectNoOverlapOrOverflow(
      List<SphereLabelInput> inputs,
      List<SphereLabelPlacement> placements,
      double canvasWidth,
      double canvasHeight,
    ) {
      final byId = <String, SphereLabelInput>{
        for (final input in inputs) input.id: input,
      };
      for (var i = 0; i < placements.length; i++) {
        final a = placements[i];
        final ai = byId[a.id]!;
        expect(a.x, greaterThanOrEqualTo(0), reason: a.id);
        expect(a.y, greaterThanOrEqualTo(0), reason: a.id);
        expect(a.x + ai.width, lessThanOrEqualTo(canvasWidth), reason: a.id);
        expect(a.y + ai.height, lessThanOrEqualTo(canvasHeight), reason: a.id);
        expect(a.level, greaterThanOrEqualTo(0), reason: a.id);
        // 气泡必须在锚点上方（向上错层）。
        expect(a.y + ai.height, lessThanOrEqualTo(ai.anchorY), reason: a.id);
        for (var j = i + 1; j < placements.length; j++) {
          final b = placements[j];
          final bi = byId[b.id]!;
          final overlaps =
              a.x < b.x + bi.width &&
              a.x + ai.width > b.x &&
              a.y < b.y + bi.height &&
              a.y + ai.height > b.y;
          expect(overlaps, isFalse, reason: '${a.id} 与 ${b.id} 重叠');
        }
      }
    }

    test('密集区（长三角/珠三角/京津冀）零重叠且不越界', () {
      const canvasWidth = 360.0;
      const canvasHeight = 440.0;
      final inputs = <SphereLabelInput>[
        ...cluster('csj', 250, 210, 8, 100), // 长三角
        ...cluster('zsj', 210, 330, 6, 50), // 珠三角
        ...cluster('jjj', 255, 140, 5, 80), // 京津冀
      ];
      final placements = layoutSphereLabels(
        inputs,
        canvasWidth: canvasWidth,
        canvasHeight: canvasHeight,
      );
      expectNoOverlapOrOverflow(inputs, placements, canvasWidth, canvasHeight);
      // 三个密集区应全部放得下，且出现错层（不止一层高度）。
      expect(placements.length, inputs.length);
      expect(placements.map((p) => p.level).toSet().length, greaterThan(1));
    });

    test('单个标签居中在锚点上方 level 0', () {
      final placements = layoutSphereLabels(
        const <SphereLabelInput>[
          SphereLabelInput(
            id: 'a',
            anchorX: 180,
            anchorY: 200,
            width: 52,
            height: 24,
            priority: 1,
          ),
        ],
        canvasWidth: 360,
        canvasHeight: 440,
      );
      expect(placements.length, 1);
      expect(placements.single.level, 0);
      expect(placements.single.x, closeTo(180 - 26, 1e-9));
      expect(placements.single.y, closeTo(200 - 10 - 24, 1e-9));
    });

    test('放不下时丢弃低优先级，保留高优先级', () {
      // 画布很矮，锚点上方只够一层、横向只够一个。
      final inputs = <SphereLabelInput>[
        for (var i = 0; i < 6; i++)
          SphereLabelInput(
            id: 'c$i',
            anchorX: 60,
            anchorY: 44,
            width: 52,
            height: 24,
            priority: 100 - i,
          ),
      ];
      final placements = layoutSphereLabels(
        inputs,
        canvasWidth: 120,
        canvasHeight: 80,
      );
      expectNoOverlapOrOverflow(inputs, placements, 120, 80);
      expect(placements.map((p) => p.id), contains('c0'));
      expect(placements.length, lessThan(inputs.length));
    });

    test('空输入与非法尺寸安全返回', () {
      expect(
        layoutSphereLabels(
          const <SphereLabelInput>[],
          canvasWidth: 360,
          canvasHeight: 440,
        ),
        isEmpty,
      );
      expect(
        layoutSphereLabels(
          const <SphereLabelInput>[
            SphereLabelInput(
              id: 'big',
              anchorX: 10,
              anchorY: 10,
              width: 999,
              height: 24,
            ),
          ],
          canvasWidth: 360,
          canvasHeight: 440,
        ),
        isEmpty,
      );
    });
  });
}
