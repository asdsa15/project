import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/sphere_projection.dart';
import 'package:lifeos_app/utils/travel_lru_cache.dart';
import 'package:lifeos_app/widgets/travel_city_marks.dart';
import 'package:lifeos_app/widgets/travel_map_morph.dart';
import 'package:lifeos_app/widgets/travel_sphere_shader.dart';
import 'package:lifeos_app/widgets/travel_sphere_view.dart';

TravelProjectionFrame frame(double t) => TravelProjectionFrame(
  morph: t,
  centerLat: 34,
  centerLng: 104,
  sphereCenterX: 180,
  sphereCenterY: 240,
  projectionRadius: 360,
  flatLeft: 20,
  flatTop: 130,
  flatScale: 4.2,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TravelProjectionFrame', () {
    test('球面端点与既有正射投影严格一致', () {
      final p = projectTravelPoint(30.66, 104.06, frame(0));
      final old = projectOrthographic(
        lat: 30.66,
        lng: 104.06,
        centerLat: 34,
        centerLng: 104,
      );
      expect(p.x, closeTo(180 + old.x * 360, 1e-9));
      expect(p.y, closeTo(240 + old.y * 360, 1e-9));
      expect(p.z, old.z);
      expect(p.visible, old.visible);
    });

    test('平面端点与 china_geo 仿射口径一致，中间帧连续且有限', () {
      const lat = 30.66;
      const lng = 104.06;
      final p = projectTravelPoint(lat, lng, frame(1));
      expect(p.x, closeTo(20 + (lng - 73.2) * 0.82 * 4.2, 1e-9));
      expect(p.y, closeTo(130 + (53.9 - lat) * 4.2, 1e-9));
      expect(p.visible, isTrue);
      final a = projectTravelPoint(lat, lng, frame(0));
      final b = projectTravelPoint(lat, lng, frame(1));
      final mid = projectTravelPoint(lat, lng, frame(0.5));
      expect(mid.x, closeTo((a.x + b.x) / 2, 1e-9));
      expect(mid.y, closeTo((a.y + b.y) / 2, 1e-9));
      for (final t in <double>[0, .1, .25, .5, .75, .9, 1]) {
        final v = projectTravelPoint(lat, lng, frame(t));
        expect(v.x.isFinite && v.y.isFinite && v.z.isFinite, isTrue);
      }
    });
  });

  group('TravelLruCache', () {
    test('容量满只逐出最久未使用项，命中会提升 recency', () {
      final cache = TravelLruCache<int, String>(capacity: 3);
      cache.put(1, 'a');
      cache.put(2, 'b');
      cache.put(3, 'c');
      expect(cache[1], 'a'); // 1 成为最近使用，2 最久未使用。
      cache.put(4, 'd');
      expect(cache.containsKey(2), isFalse);
      expect(cache.containsKey(1), isTrue);
      expect(cache.containsKey(3), isTrue);
      expect(cache.containsKey(4), isTrue);
      expect(cache.length, 3);
      expect(cache.evictions, 1);
      cache.put(5, 'e');
      expect(cache.containsKey(3), isFalse);
      expect(cache.containsKey(1), isTrue, reason: '不能再回到 48 项全清');
    });
  });

  group('纹理映射与降级', () {
    test('全球与中国裁切等距柱状 UV 均正确', () {
      const world = TravelTextureMapping();
      expect(world.uvFor(90, -180), (0.0001, 0.0001));
      final center = world.uvFor(0, 0);
      expect(center.$1, closeTo(.5, 1e-9));
      expect(center.$2, closeTo(.5, 1e-9));
      const china = TravelTextureMapping(
        minLng: 73,
        maxLng: 136,
        minLat: 17,
        maxLat: 54,
      );
      expect(china.valid, isTrue);
      final uv = china.uvFor(54, 73);
      expect(uv.$1, closeTo(.0001, 1e-9));
      expect(uv.$2, closeTo(.0001, 1e-9));
    });

    test('空资产对象始终使用安全降级', () {
      const assets = TravelSphereAssets();
      expect(assets.base, isNull);
      expect(assets.program, isNull);
      expect(assets.canUseShader, isFalse);
    });

    testWidgets('预览底图可加载，首页小球不解码云层', (tester) async {
      final assets = await tester.runAsync(() => loadTravelSphereAssets());
      final mini = await tester.runAsync(
        () => loadTravelSphereAssets(mini: true),
      );
      expect(assets, isNotNull);
      expect(assets!.base, isNotNull);
      expect(assets.cloud, isNotNull);
      expect(assets.mapping.valid, isTrue);
      expect(mini, isNotNull);
      expect(mini!.base, isNotNull);
      expect(mini.cloud, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Fragment Shader 可用合成测试纹理完成一次离屏绘制', (tester) async {
      final error = await tester.runAsync(() async {
        try {
          final program = await ui.FragmentProgram.fromAsset(
            'shaders/travel_sphere.frag',
          );
          final sourceRecorder = ui.PictureRecorder();
          Canvas(sourceRecorder).drawRect(
            const Rect.fromLTWH(0, 0, 4, 4),
            Paint()..color = const Color(0xFF345678),
          );
          final texture = await sourceRecorder.endRecording().toImage(4, 4);
          final assets = TravelSphereAssets(program: program, base: texture);
          final shader = assets.createShader(
            center: const Offset(64, 64),
            radius: 48,
            projectionZoom: 2.1,
            centerLat: 34,
            centerLng: 104,
            opacity: 1,
            detailed: true,
          );
          final recorder = ui.PictureRecorder();
          Canvas(recorder).drawRect(
            const Rect.fromLTWH(0, 0, 128, 128),
            Paint()..shader = shader,
          );
          final image = await recorder.endRecording().toImage(128, 128);
          image.dispose();
          shader.dispose();
          texture.dispose();
          return null;
        } catch (e) {
          return e;
        }
      });
      expect(error, isNull);
      expect(tester.takeException(), isNull);
    });
  });

  group('TravelSphereView 实际绘制', () {
    testWidgets('五个投影位置均无异常，20 城气泡仍不超过 16 个', (tester) async {
      await tester.runAsync(
        () => rootBundle.loadString('assets/china_provinces.json'),
      );
      final marks = TravelCityMarks(
        pins: <TravelCityMark>[
          for (var i = 0; i < 20; i++)
            TravelCityMark(
              key: '四川|城市$i',
              name: '城市$i',
              province: '四川',
              lat: 24 + (i % 5) * 5,
              lng: 88 + (i % 4) * 10,
              located: true,
              trips: const <Map<String, dynamic>>[],
              photos: const <String>[],
            ),
        ],
        unlocated: const <TravelCityMark>[],
        routes: const <TravelRoute>[],
      );
      for (final morph in <double>[0, .25, .5, .75, 1]) {
        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(
              width: 360,
              height: 800,
              child: TravelSphereView(
                marks: marks,
                litProvinces: const <String>{'四川'},
                onCityTap: (_) {},
                disableAnimations: true,
                morphProgress: morph,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull, reason: 'morph=$morph');
      }
      final bubbles = find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.button == true &&
            (widget.properties.label ?? '').contains('，去过 1 次'),
      );
      expect(tester.widgetList(bubbles).length, lessThanOrEqualTo(16));
    });
  });

  group('TravelMapMorph', () {
    Widget build(bool sphere, List<double> samples, {bool disable = false}) =>
        MaterialApp(
          home: TravelMapMorph(
            sphereActive: sphere,
            disableAnimations: disable,
            sphereBuilder: (context, morph) {
              samples.add(morph);
              return const SizedBox.expand(key: ValueKey('morph-sphere'));
            },
            flatBuilder: (context) =>
                const SizedBox.expand(key: ValueKey('morph-flat')),
          ),
        );

    testWidgets('展开与缩回均经过连续中间帧，末端完成控制权交接', (tester) async {
      final samples = <double>[];
      await tester.pumpWidget(build(true, samples));
      expect(find.byKey(const ValueKey('morph-sphere')), findsOneWidget);
      expect(find.byKey(const ValueKey('morph-flat')), findsNothing);

      await tester.pumpWidget(build(false, samples));
      await tester.pump(const Duration(milliseconds: 180));
      expect(samples.last, greaterThan(0));
      expect(samples.last, lessThan(1));
      expect(find.byKey(const ValueKey('travel-map-morph')), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('morph-flat')), findsOneWidget);
      expect(find.byKey(const ValueKey('morph-sphere')), findsNothing);

      await tester.pumpWidget(build(true, samples));
      await tester.pump(const Duration(milliseconds: 180));
      expect(samples.last, greaterThan(0));
      expect(samples.last, lessThan(1));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('morph-sphere')), findsOneWidget);
      expect(find.byKey(const ValueKey('morph-flat')), findsNothing);
      expect(samples.where((v) => v > 0 && v < 1).length, greaterThan(4));
    });
  });
}
