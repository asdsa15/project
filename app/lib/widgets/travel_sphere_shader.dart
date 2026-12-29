import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

const String kTravelNightTextureAsset = 'assets/travel/china_night_4096.jpg';
const String kTravelNightMiniTextureAsset =
    'assets/travel/china_night_1024.jpg';
const String kTravelCloudTextureAsset = 'assets/travel/clouds_2048.jpg';
const String kTravelStarTextureAsset = 'assets/travel/stars_night.jpg';

class TravelTextureMapping {
  const TravelTextureMapping({
    this.minLng = -180,
    this.maxLng = 180,
    this.minLat = -90,
    this.maxLat = 90,
  });

  final double minLng;
  final double maxLng;
  final double minLat;
  final double maxLat;

  static Future<TravelTextureMapping> load() async {
    try {
      final raw = await rootBundle.loadString(
        'assets/travel/sphere_texture_manifest.json',
      );
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final projection = (map['projection'] ?? '').toString();
      if (projection != 'equirectangular') return const TravelTextureMapping();
      double value(String key, double fallback) =>
          (map[key] as num?)?.toDouble() ?? fallback;
      final result = TravelTextureMapping(
        minLng: value('minLng', -180),
        maxLng: value('maxLng', 180),
        minLat: value('minLat', -90),
        maxLat: value('maxLat', 90),
      );
      return result.valid ? result : const TravelTextureMapping();
    } catch (_) {
      return const TravelTextureMapping();
    }
  }

  bool get valid =>
      minLng.isFinite &&
      maxLng.isFinite &&
      minLat.isFinite &&
      maxLat.isFinite &&
      maxLng > minLng &&
      maxLat > minLat &&
      minLng >= -180 &&
      maxLng <= 180 &&
      minLat >= -90 &&
      maxLat <= 90;

  /// 与 fragment shader 共用同一经纬度到 UV 的定义，便于无 GPU 单测。
  (double, double) uvFor(double lat, double lng) {
    final u = ((lng - minLng) / (maxLng - minLng)).clamp(0.0001, 0.9999);
    final v = ((maxLat - lat) / (maxLat - minLat)).clamp(0.0001, 0.9999);
    return (u.toDouble(), v.toDouble());
  }
}

class TravelSphereAssets {
  const TravelSphereAssets({
    this.program,
    this.base,
    this.cloud,
    this.star,
    this.mapping = const TravelTextureMapping(),
  });

  final ui.FragmentProgram? program;
  final ui.Image? base;
  final ui.Image? cloud;
  final ui.Image? star;
  final TravelTextureMapping mapping;

  bool get canUseShader => program != null && base != null;

  ui.FragmentShader createShader({
    required ui.Offset center,
    required double radius,
    required double projectionZoom,
    required double centerLat,
    required double centerLng,
    required double opacity,
    required bool detailed,
  }) {
    final shader = program!.fragmentShader();
    var i = 0;
    void f(double value) => shader.setFloat(i++, value);
    f(center.dx);
    f(center.dy);
    f(radius);
    f(projectionZoom);
    f(centerLat * math.pi / 180);
    f(centerLng * math.pi / 180);
    f(centerLng * math.pi / 180 * 0.06 / (2 * math.pi));
    f(opacity.clamp(0.0, 1.0).toDouble());
    f(mapping.minLng * math.pi / 180);
    f(mapping.maxLng * math.pi / 180);
    f(mapping.minLat * math.pi / 180);
    f(mapping.maxLat * math.pi / 180);
    f(-0.45);
    f(0.55);
    f(0.75);
    f(detailed ? 0.15 : 0.0);
    f(cloud == null || !detailed ? 0 : 1);
    f(detailed ? 1 : 0);
    f(0);
    f(0);
    shader.setImageSampler(0, base!);
    shader.setImageSampler(1, cloud ?? base!);
    return shader;
  }
}

Future<ui.Image?> _decodeAsset(String path) async {
  try {
    final ByteData data = await rootBundle.load(path);
    final Uint8List bytes = data.buffer.asUint8List();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    return frame.image;
  } catch (_) {
    return null;
  }
}

Future<Set<String>> _availableAssetPaths() async {
  try {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    return manifest.listAssets().toSet();
  } catch (_) {
    return <String>{};
  }
}

/// 资产按分辨率级别共享加载；任何失败都返回可用的降级对象，不阻断页面。
Future<TravelSphereAssets> loadTravelSphereAssets({bool mini = false}) async {
  final available = await _availableAssetPaths();
  final basePath = mini
      ? kTravelNightMiniTextureAsset
      : kTravelNightTextureAsset;
  final base = available.contains(basePath)
      ? await _decodeAsset(basePath)
      : null;
  final cloud = !mini && available.contains(kTravelCloudTextureAsset)
      ? await _decodeAsset(kTravelCloudTextureAsset)
      : null;
  final star = !mini && available.contains(kTravelStarTextureAsset)
      ? await _decodeAsset(kTravelStarTextureAsset)
      : null;
  final mapping =
      available.contains('assets/travel/sphere_texture_manifest.json')
      ? await TravelTextureMapping.load()
      : const TravelTextureMapping();
  ui.FragmentProgram? program;
  if (base != null) {
    try {
      program = await ui.FragmentProgram.fromAsset(
        'shaders/travel_sphere.frag',
      );
    } catch (_) {
      program = null;
    }
  }
  return TravelSphereAssets(
    program: program,
    base: base,
    cloud: cloud,
    star: star,
    mapping: mapping,
  );
}
