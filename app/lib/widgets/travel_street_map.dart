// 二级街道图：OpenFreeMap 矢量样式 + maplibre_gl（v1.9 / 方案 §3.3-1、§3.4）。
//
// - 样式：OpenFreeMap（免 Key、无请求上限、OSM 数据），浅色 liberty / 暗色 dark；
//   3x 屏矢量渲染清晰锐利，不再有高德 1x 位图瓦片的模糊问题。
// - 坐标：OpenFreeMap 与系统定位同为 **WGS-84**，直接使用 [TravelCityMark.lat/lng]，
//   不做 GCJ-02 纠偏（GCJ 只用于高德兜底层）→「定位落点不因换底图而偏移」。
// - 图层：GeoJsonSource + LineLayer（年度航线虚线）+ CircleLayer（城市光点，年份色）+
//   SymbolLayer（城市中文名，Noto Sans 字体族含 CJK 字形）。
// - 可测试：纯函数 `streetMapStyleUrl` / `buildStreetMapGeoJson` / `streetMapConfig` /
//   `nearestStreetCity` 可在 widget/unit 测试里直接断言；测试环境（FLUTTER_TEST=true）
//   或非 Android/iOS 平台自动降级为占位视图（不初始化 PlatformView）；注入 [mapBuilder]
//   可在测试里截获完整配置（样式 URL / WGS-84 GeoJSON / 相机参数）。

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import '../utils/coord_transform.dart' show gcj02ToWgs84, wgs84ToGcj02;
import '../utils/footprint.dart';
import 'travel_city_marks.dart';

/// OpenFreeMap 浅色矢量样式（liberty）。
const String kOpenFreeMapLibertyStyleUrl = 'https://tiles.openfreemap.org/styles/liberty';

/// OpenFreeMap 暗色矢量样式（dark）。
const String kOpenFreeMapDarkStyleUrl = 'https://tiles.openfreemap.org/styles/dark';

/// OpenFreeMap 简洁浅色样式（positron，备选）。
const String kOpenFreeMapPositronStyleUrl = 'https://tiles.openfreemap.org/styles/positron';

/// 选街道图样式：浅色 → liberty；暗色 → dark。
String streetMapStyleUrl({required bool dark}) =>
    dark ? kOpenFreeMapDarkStyleUrl : kOpenFreeMapLibertyStyleUrl;

String _hexColor(Color color) {
  final argb = color.toARGB32();
  final hex = (argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0');
  return '#$hex';
}

/// 街道图配置（纯数据；测试可断言样式 URL、WGS-84 GeoJSON 与初始相机）。
class StreetMapConfig {
  const StreetMapConfig({
    required this.styleUrl,
    required this.dark,
    required this.geoJson,
    required this.pins,
    required this.routes,
    required this.initialTarget,
    required this.initialZoom,
  });

  final String styleUrl;
  final bool dark;

  /// 城市光点 + 年度航线 FeatureCollection（坐标为 WGS-84 原始经纬度）。
  final Map<String, dynamic> geoJson;
  final List<TravelCityMark> pins;
  final List<TravelRoute> routes;
  final LatLng initialTarget;
  final double initialZoom;
}

/// 构造街道图配置（纯函数）。城市城市坐标直接取 WGS-84，不转 GCJ-02。
StreetMapConfig buildStreetMapConfig({
  required TravelCityMarks marks,
  bool dark = false,
}) {
  return StreetMapConfig(
    styleUrl: streetMapStyleUrl(dark: dark),
    dark: dark,
    geoJson: buildStreetMapGeoJson(pins: marks.pins, routes: marks.routes),
    pins: marks.pins,
    routes: marks.routes,
    initialTarget: const LatLng(35.0, 104.0),
    initialZoom: 2.6,
  );
}

/// 把城市光点与年度航线转成 GeoJSON FeatureCollection。
///
/// 坐标顺序为 GeoJSON 标准 `[lng, lat]`；默认 WGS-84 原值，若 [useGcj02] 为 true 则纠偏为 GCJ-02。
Map<String, dynamic> buildStreetMapGeoJson({
  required List<TravelCityMark> pins,
  required List<TravelRoute> routes,
  bool useGcj02 = false,
}) {
  List<double> coord(double lat, double lng) {
    if (!useGcj02) return [lng, lat];
    final g = wgs84ToGcj02(lat, lng);
    return [g.$2, g.$1];
  }

  final features = <Map<String, dynamic>>[];
  for (final r in routes) {
    if (r.points.length < 2) continue;
    features.add(<String, dynamic>{
      'type': 'Feature',
      'properties': <String, dynamic>{
        'kind': 'route',
        'year': r.year,
        'color': _hexColor(travelYearColor(r.year)),
        'transport_mode': r.dominantTransportMode,
      },
      'geometry': <String, dynamic>{
        'type': 'LineString',
        'coordinates': [
          for (final p in r.points) coord(p.latitude, p.longitude),
        ],
      },
    });
  }
  for (final c in pins) {
    features.add(<String, dynamic>{
      'type': 'Feature',
      'properties': <String, dynamic>{
        'kind': 'city',
        'key': c.key,
        'name': c.name,
        'year': latestTripYear(c),
        'color': _hexColor(travelYearColor(latestTripYear(c))),
      },
      'geometry': <String, dynamic>{
        'type': 'Point',
        'coordinates': coord(c.lat, c.lng),
      },
    });
  }
  return <String, dynamic>{'type': 'FeatureCollection', 'features': features};
}

/// 点击街道图：找最近的城市（haversine，超过 [maxKm] 视为没点中返回 null）。
TravelCityMark? nearestStreetCity(
  List<TravelCityMark> pins,
  double lat,
  double lng, {
  double maxKm = 260,
}) {
  TravelCityMark? best;
  var bestKm = maxKm;
  for (final c in pins) {
    if (!c.located) continue;
    final d = haversineKm(lat, lng, c.lat, c.lng);
    if (d <= bestKm) {
      bestKm = d;
      best = c;
    }
  }
  return best;
}

/// 测试注入：用自定义 builder 替换原生 MaplibreMap（可截获 [StreetMapConfig]）。
typedef StreetMapBuilder = Widget Function(BuildContext context, StreetMapConfig config);

bool _isFlutterTestEnv() => !kIsWeb && Platform.environment['FLUTTER_TEST'] == 'true';

bool _isMobilePlatform() => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

/// 街道图（OpenFreeMap 矢量 · WGS-84）。
class TravelStreetMap extends StatefulWidget {
  const TravelStreetMap({
    super.key,
    required this.marks,
    this.dark = false,
    this.onCityTap,
    this.selectedCityKey,
    this.enableNativeMap = true,
    this.mapBuilder,
    this.disableAnimations = false,
    this.customStyleString,
    this.useGcj02 = false,
    this.attributionText = '© OpenFreeMap · OpenStreetMap',
  });

  /// 城市标记 + 年度航线（WGS-84；若 [useGcj02] 为 true 则在渲染时纠偏为 GCJ-02）。
  final TravelCityMarks marks;
  final bool dark;
  final ValueChanged<TravelCityMark>? onCityTap;
  final String? selectedCityKey;

  /// 允许使用原生 MapLibre 平台视图（测试 / 桌面自动降级）。
  final bool enableNativeMap;

  /// 测试注入自定义地图 builder（不传时用原生 MaplibreMap）。
  final StreetMapBuilder? mapBuilder;

  /// 关闭相机动画（测试瞬时移动）。
  final bool disableAnimations;

  /// 可选自定义 MapLibre 样式（URL 或内联 JSON 字符串，例如高德栅格瓦片样式）。
  final String? customStyleString;

  /// 是否对叠加的城市光点与航线做 WGS-84 → GCJ-02 纠偏（高德图层为 true）。
  final bool useGcj02;

  /// 左下角底图归属文案。
  final String attributionText;

  @override
  State<TravelStreetMap> createState() => TravelStreetMapState();
}

class TravelStreetMapState extends State<TravelStreetMap> {
  MapLibreMapController? _controller;
  bool _styleLoaded = false;
  bool _didInitialFit = false;

  bool get _useRealNative =>
      widget.mapBuilder == null && widget.enableNativeMap && _isMobilePlatform() && !_isFlutterTestEnv();

  @override
  void dispose() {
    _controller = null;
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant TravelStreetMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.customStyleString != widget.customStyleString ||
        oldWidget.dark != widget.dark ||
        oldWidget.useGcj02 != widget.useGcj02) {
      _styleLoaded = false;
      _didInitialFit = false;
    }
    if (oldWidget.marks != widget.marks) {
      _pushGeoJson();
    }
    if (oldWidget.selectedCityKey != widget.selectedCityKey) {
      final key = widget.selectedCityKey;
      if (key != null) {
        for (final c in widget.marks.pins) {
          if (c.key == key) {
            _focusCity(c, animate: !widget.disableAnimations);
            break;
          }
        }
      }
    }
  }

  Future<void> _pushGeoJson() async {
    final c = _controller;
    if (c == null || !_styleLoaded) return;
    try {
      await c.setGeoJsonSource(
        'travel-cities-source',
        _citiesGeoJson(widget.marks.pins),
      );
      await c.setGeoJsonSource(
        'travel-routes-source',
        _routesGeoJson(widget.marks.routes),
      );
    } catch (_) {
      // 地图尚未就绪 / 已释放：忽略，不崩。
    }
  }

  Map<String, dynamic> _citiesGeoJson(List<TravelCityMark> pins) {
    return buildStreetMapGeoJson(pins: pins, routes: const [], useGcj02: widget.useGcj02);
  }

  Map<String, dynamic> _routesGeoJson(List<TravelRoute> routes) {
    return buildStreetMapGeoJson(pins: const [], routes: routes, useGcj02: widget.useGcj02);
  }

  LatLng _cityLatLng(TravelCityMark c) {
    if (!widget.useGcj02) return LatLng(c.lat, c.lng);
    final g = wgs84ToGcj02(c.lat, c.lng);
    return LatLng(g.$1, g.$2);
  }

  // ---------------------------------------------------------------------------
  // 原生地图回调
  // ---------------------------------------------------------------------------

  void _onMapCreated(MapLibreMapController controller) {
    _controller = controller;
  }

  Future<void> _onStyleLoaded() async {
    final c = _controller;
    if (c == null || !mounted) return;
    _styleLoaded = true;
    final dark = widget.dark;
    final labelColor = dark ? '#FFFFFF' : '#0F172A';
    final haloColor = dark ? '#0B1220' : '#FFFFFF';
    try {
      // 年度航线：底层柔光 + 上层年份色虚线（MapLibre 发光质感增强）。
      await c.addGeoJsonSource('travel-routes-source', _routesGeoJson(widget.marks.routes));
      await c.addLineLayer(
        'travel-routes-source',
        'travel-routes-glow',
        LineLayerProperties(
          lineColor: ['get', 'color'],
          lineWidth: dark ? 6.5 : 5.0,
          lineOpacity: dark ? 0.28 : 0.16,
          lineBlur: 3.0,
          lineCap: 'round',
          lineJoin: 'round',
        ),
      );
      await c.addLineLayer(
        'travel-routes-source',
        'travel-routes-line',
        LineLayerProperties(
          lineColor: ['get', 'color'],
          lineWidth: 2.5,
          lineOpacity: 0.92,
          lineDasharray: const [3, 2],
          lineCap: 'round',
          lineJoin: 'round',
        ),
      );
      // 城市光点：双层外发光 Halo + 精致白边核心点。
      await c.addGeoJsonSource('travel-cities-source', _citiesGeoJson(widget.marks.pins));
      await c.addCircleLayer(
        'travel-cities-source',
        'travel-cities-outer-glow',
        CircleLayerProperties(
          circleRadius: dark ? 22 : 17,
          circleColor: ['get', 'color'],
          circleOpacity: dark ? 0.22 : 0.14,
          circleBlur: 0.9,
        ),
      );
      await c.addCircleLayer(
        'travel-cities-source',
        'travel-cities-glow',
        CircleLayerProperties(
          circleRadius: dark ? 12 : 10,
          circleColor: ['get', 'color'],
          circleOpacity: dark ? 0.42 : 0.28,
          circleBlur: 0.55,
        ),
      );
      await c.addCircleLayer(
        'travel-cities-source',
        'travel-cities-dot',
        CircleLayerProperties(
          circleRadius: 5.5,
          circleColor: ['get', 'color'],
          circleStrokeColor: '#FFFFFF',
          circleStrokeWidth: 2.2,
        ),
      );
      // 城市中文名（OpenFreeMap 的 Noto Sans 字体族包含 CJK 字形，已用 200 校验）。
      await c.addSymbolLayer(
        'travel-cities-source',
        'travel-cities-label',
        SymbolLayerProperties(
          textField: ['get', 'name'],
          textFont: const ['Noto Sans Regular'],
          textSize: 11.5,
          textColor: labelColor,
          textHaloColor: haloColor,
          textHaloWidth: 1.6,
          textAnchor: 'top',
          textOffset: const [0, 1.1],
          textAllowOverlap: false,
          textMaxWidth: 8,
        ),
      );
    } catch (_) {
      // 图层添加失败（样式不完整等）不影响底图展示。
    }
    if (!_didInitialFit) fitAll();
  }

  void _onMapClick(LatLng latlng) {
    final coord = widget.useGcj02
        ? gcj02ToWgs84(latlng.latitude, latlng.longitude)
        : (latlng.latitude, latlng.longitude);
    final city = nearestStreetCity(widget.marks.pins, coord.$1, coord.$2);
    if (city != null) widget.onCityTap?.call(city);
  }

  // ---------------------------------------------------------------------------
  // 相机
  // ---------------------------------------------------------------------------

  Future<void> _move(CameraUpdate update, {bool animate = true}) async {
    final c = _controller;
    if (c == null) return;
    try {
      if (animate) {
        await c.animateCamera(update, duration: const Duration(milliseconds: 420));
      } else {
        await c.moveCamera(update);
      }
    } catch (_) {
      // 地图已释放 / 未就绪：忽略。
    }
  }

  /// 适配全部已点亮城市（页面「定位到全部足迹」/ 首次样式就绪）。
  void fitAll() {
    final c = _controller;
    if (c == null) return;
    final pins = widget.marks.pins;
    _didInitialFit = true;
    final animate = !widget.disableAnimations;
    if (pins.isEmpty) {
      _move(CameraUpdate.newLatLngZoom(const LatLng(35.0, 104.0), 2.6), animate: animate);
      return;
    }
    if (pins.length == 1) {
      _move(CameraUpdate.newLatLngZoom(_cityLatLng(pins.first), 10.0), animate: animate);
      return;
    }
    final firstPt = _cityLatLng(pins.first);
    var minLat = firstPt.latitude, maxLat = firstPt.latitude;
    var minLng = firstPt.longitude, maxLng = firstPt.longitude;
    for (final p in pins) {
      final pt = _cityLatLng(p);
      if (pt.latitude < minLat) minLat = pt.latitude;
      if (pt.latitude > maxLat) maxLat = pt.latitude;
      if (pt.longitude < minLng) minLng = pt.longitude;
      if (pt.longitude > maxLng) maxLng = pt.longitude;
    }
    final south = (minLat - 1.2).clamp(-85.0, 85.0).toDouble();
    final north = (maxLat + 1.2).clamp(-85.0, 85.0).toDouble();
    final west = (minLng - 1.2).clamp(-180.0, 180.0).toDouble();
    final east = (maxLng + 1.2).clamp(-180.0, 180.0).toDouble();
    _move(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(southwest: LatLng(south, west), northeast: LatLng(north, east)),
        left: 48,
        top: 118,
        right: 48,
        bottom: 156,
      ),
      animate: animate,
    );
  }

  /// 点击城市清单 / 城市光点：相机落到该城市。
  void _focusCity(TravelCityMark city, {bool animate = true}) {
    final c = _controller;
    if (c == null) return;
    final zoom = c.cameraPosition?.zoom ?? 2.6;
    final target = zoom < 9.5 ? 9.5 : zoom;
    _move(CameraUpdate.newLatLngZoom(_cityLatLng(city), target), animate: animate);
  }

  void zoomBy(double delta) {
    final c = _controller;
    if (c == null) return;
    final zoom = c.cameraPosition?.zoom ?? 2.6;
    final target = (zoom + delta).clamp(1.5, 18.0).toDouble();
    _move(CameraUpdate.zoomTo(target), animate: !widget.disableAnimations);
  }

  // ---------------------------------------------------------------------------
  // build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final dark = widget.dark;
    final config = buildStreetMapConfig(marks: widget.marks, dark: dark);
    final showControls = widget.mapBuilder != null || _useRealNative;

    Widget mapArea;
    if (widget.mapBuilder != null) {
      mapArea = widget.mapBuilder!(context, config);
    } else if (_useRealNative) {
      mapArea = MapLibreMap(
        key: ValueKey('travel-street-native-${widget.customStyleString?.hashCode ?? (dark ? 1 : 0)}'),
        styleString: widget.customStyleString ?? config.styleUrl,
        initialCameraPosition: CameraPosition(target: config.initialTarget, zoom: config.initialZoom),
        onMapCreated: _onMapCreated,
        onStyleLoadedCallback: _onStyleLoaded,
        onMapClick: (point, latlng) => _onMapClick(latlng),
        compassEnabled: false,
        logoEnabled: false,
        attributionEnabled: true,
        attributionButtonPosition: AttributionButtonPosition.bottomLeft,
        rotateGesturesEnabled: false,
        tiltGesturesEnabled: false,
        zoomGesturesEnabled: true,
        scrollGesturesEnabled: true,
        doubleClickZoomEnabled: true,
        myLocationEnabled: false,
        minMaxZoomPreference: const MinMaxZoomPreference(1.5, 18.0),
      );
    } else {
      mapArea = _StreetFallback(config: config, dark: dark);
    }

    return Stack(
      key: const ValueKey('travel-street-map'),
      fit: StackFit.expand,
      children: [
        Positioned.fill(child: mapArea),
        if (showControls) ...[
          Positioned(
            left: 12,
            bottom: 150,
            child: IgnorePointer(
              child: Text(
                widget.attributionText,
                key: const ValueKey('travel-street-attribution'),
                style: TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w500,
                  color: (dark ? Colors.white : const Color(0xFF334155)).withValues(alpha: 0.62),
                ),
              ),
            ),
          ),
          Positioned(
            right: 12,
            bottom: 150,
            child: Column(
              children: [
                _StreetZoomButton(
                  buttonKey: const ValueKey('travel-street-zoom-in'),
                  icon: Icons.add_rounded,
                  tooltip: '放大',
                  onTap: () => zoomBy(1),
                ),
                const SizedBox(height: 8),
                _StreetZoomButton(
                  buttonKey: const ValueKey('travel-street-zoom-out'),
                  icon: Icons.remove_rounded,
                  tooltip: '缩小',
                  onTap: () => zoomBy(-1),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _StreetZoomButton extends StatelessWidget {
  const _StreetZoomButton({
    required this.buttonKey,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final Key buttonKey;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: cs.surface.withValues(alpha: 0.94),
        elevation: 2,
        shadowColor: Colors.black.withValues(alpha: 0.22),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: buttonKey,
          onTap: onTap,
          child: SizedBox(
            width: 36,
            height: 36,
            child: Icon(icon, size: 19, color: cs.onSurface),
          ),
        ),
      ),
    );
  }
}

/// 非 Android/iOS 或测试环境的降级占位（不初始化 PlatformView，绝不崩溃）。
/// 展示样式 URL 与已标点数，说明矢量街道图在手机上启用。
class _StreetFallback extends StatelessWidget {
  const _StreetFallback({required this.config, required this.dark});

  final StreetMapConfig config;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ColoredBox(
      key: const ValueKey('travel-street-fallback'),
      color: dark ? const Color(0xFF0B1220) : const Color(0xFFF1F5F9),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.map_outlined, size: 34, color: cs.primary),
              const SizedBox(height: 8),
              Text(
                '矢量街道图',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
              ),
              const SizedBox(height: 4),
              Text(
                'OpenFreeMap 矢量瓦片在手机上清晰显示 · 已标记 ${config.pins.length} 座城市（WGS-84 坐标）',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
