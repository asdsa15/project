// 足迹地图底图容器（LifeOS v1.9 / 方案 §3 B4）。
//
// 图层架构（信息层级：默认足迹视图 → 二级街道图 → 国内兜底）：
// 1. **默认 `TravelMapStyle.footprint`**：自绘省级足迹视图 [TravelFootprintView]
//    （省界填色 + 城市光点 + 年度虚线，完全离线、无版权角标 / 缩放按钮）。
// 2. **二级 `TravelMapStyle.street`**：OpenFreeMap 矢量样式 + maplibre_gl 街道图
//    [TravelStreetMap]（WGS-84 直接渲染，不纠偏；3x 屏依然清晰）。
// 3. **高德兜底 `light` / `dark` / `satellite`**：flutter_map + 高德瓦片（GCJ-02 纠偏，
//    只在这一层做 `wgs84ToGcj02`）；保留暗色矩阵、卫星图、瓦片失败自动降级。
// 4. **`offline`**：离线 Canvas 矢量地图 [TravelMapView]（接口不动）。
//
// 坐标口径：`buildTravelCityMarks` 输出 WGS-84 原始坐标（见 travel_city_marks.dart）。
// 渲染层用 `travelLayerCoord(style, lat, lng)` 决定是否纠偏 —— 仅高德图层转 GCJ-02，
// 自绘足迹 / OpenFreeMap / 离线地图全部用 WGS-84，保证「定位落点不因换底图而偏移」。
//
// 交互：右上角只保留「定位全部」+「图层」两个按钮（不再循环切换）；图层切换收进底部
// 图层弹层（足迹视图 / 街道图 / 高德矢量 / 卫星图 / 离线地图）。全页只保留右下角唯一 FAB
// 「点亮城市」，地图上不再重复悬浮「+ 点亮」。

import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:latlong2/latlong.dart';

import '../data/china_region_tree.dart' show regionShortName, ChinaRegionTree;
import '../services/app_state.dart';
import '../utils/coord_transform.dart' show wgs84ToGcj02;
import 'place_services.dart';
import 'travel_city_marks.dart';
import 'travel_footprint_view.dart';
import 'travel_map_view.dart';
import 'travel_street_map.dart';

export 'travel_city_marks.dart';

/// 底图样式：默认自绘足迹视图 / OpenFreeMap 街道图 / 高德矢量（浅 / 暗）/ 卫星图 / 离线。
///
/// 不再使用需 Key 的 CARTO 底图；高德瓦片作为国内中文兜底保留（免 Key）。
enum TravelMapStyle { footprint, street, light, dark, satellite, offline }

/// 高德矢量底图（浅色）。暗色模式复用同一瓦片并叠加 [amapDarkColorFilter]。
const String kAmapVectorUrlTemplate =
    'https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}';

/// 高德卫星影像（可选图层）。
const String kAmapSatelliteUrlTemplate =
    'https://webst0{s}.is.autonavi.com/appmaptile?style=6&x={x}&y={y}&z={z}';

/// 暗色模式：对高德矢量瓦片做低饱和反相，中文地名仍保持清晰。
const ColorFilter amapDarkColorFilter = ColorFilter.matrix(<double>[
  -0.7897, -0.1761, -0.0342, 0, 255,
  -0.0897, -0.8761, -0.0342, 0, 255,
  -0.0897, -0.1761, -0.7342, 0, 255,
  0, 0, 0, 1, 0,
]);

/// 渲染层坐标转换：只有高德底图（GCJ-02）需要纠偏；
/// 自绘足迹视图 / OpenFreeMap 街道图 / 离线 Canvas（WGS-84）原样返回。
(double, double) travelLayerCoord(TravelMapStyle style, double lat, double lng) {
  if (style.isAmap) return wgs84ToGcj02(lat, lng);
  return (lat, lng);
}

extension TravelMapStyleX on TravelMapStyle {
  /// 图层选择器里的完整名称。
  String get label => switch (this) {
        TravelMapStyle.footprint => '足迹视图',
        TravelMapStyle.street => '街道图',
        TravelMapStyle.light || TravelMapStyle.dark => '高德矢量',
        TravelMapStyle.satellite => '卫星图',
        TravelMapStyle.offline => '离线地图',
      };

  bool get isOffline => this == TravelMapStyle.offline;

  bool get isFootprint => this == TravelMapStyle.footprint;

  bool get isStreet => this == TravelMapStyle.street;

  /// 高德矢量（浅色 / 暗色矩阵），不含卫星图。
  bool get isAmapVector => this == TravelMapStyle.light || this == TravelMapStyle.dark;

  bool get isAmap =>
      this == TravelMapStyle.light ||
      this == TravelMapStyle.dark ||
      this == TravelMapStyle.satellite;

  bool get isDark => this == TravelMapStyle.dark;

  /// 在线瓦片 URL 模板；自绘足迹 / 街道图 / 离线样式为空串（不创建 TileLayer）。
  String get urlTemplate => switch (this) {
        TravelMapStyle.light || TravelMapStyle.dark => kAmapVectorUrlTemplate,
        TravelMapStyle.satellite => kAmapSatelliteUrlTemplate,
        TravelMapStyle.footprint || TravelMapStyle.street || TravelMapStyle.offline => '',
      };

  List<String> get subdomains =>
      isAmap ? const ['1', '2', '3', '4'] : const <String>[];

  /// 高德瓦片不带 `{r}` 高分屏占位（OpenFreeMap 为矢量渲染，不受此限）。
  bool get supportsRetina => false;

  /// 瓦片未加载出来时的底色（也是页面 / 深色底图的兜底背景）。
  Color get backgroundColor => switch (this) {
        TravelMapStyle.footprint => const Color(0xFFF7F2E8),
        TravelMapStyle.street => const Color(0xFFF1F5F9),
        TravelMapStyle.dark => const Color(0xFF0B1220),
        TravelMapStyle.satellite => const Color(0xFF0F172A),
        TravelMapStyle.offline => const Color(0xFFF3F6F8),
        TravelMapStyle.light => const Color(0xFFF3F0EA),
      };

  String get attribution => switch (this) {
        TravelMapStyle.footprint || TravelMapStyle.offline => '',
        TravelMapStyle.street => '© OpenFreeMap · OpenStreetMap',
        _ => '© 高德地图',
      };
}

class _LayerOption {
  const _LayerOption({
    required this.style,
    required this.keyName,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
  });

  final TravelMapStyle style;
  final String keyName;
  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
}

/// 足迹地图（嵌入足迹页全屏背景）：默认自绘足迹视图，可切街道图 / 高德 / 卫星 / 离线。
class TravelInteractiveMap extends StatefulWidget {
  const TravelInteractiveMap({
    super.key,
    required this.state,
    required this.trips,
    this.onCityTap,
    this.onAddTrip,
    this.knownProvinceShortNames = const <String>[],
    this.initialStyle,
    this.onStyleChanged,
    this.tileProvider,
    this.enableTileLayer = true,
    this.tileErrorThreshold = 3,
    this.initialCenter,
    this.initialZoom,
    this.mapController,
    this.disableAnimations = false,
    this.selectedCityKey,
    this.year,
    this.enableStreetNativeMap = true,
    this.streetMapBuilder,
    this.headerLeading,
  });

  final AppState state;

  /// 已按视图 / 年份筛选过的行程（通常是 deriveTripScope(...).occurredTrips）。
  final List<Map<String, dynamic>> trips;

  /// 点击城市（地图已先居中放大到该城市；自绘足迹 / 街道图由页面联动抽屉）。
  final ValueChanged<TravelCityMark>? onCityTap;

  /// 离线降级画布 / 省份弹层「去点亮」的入口。
  final VoidCallback? onAddTrip;

  /// 省份简称表（与统计一致，通常是 kTravelKnownProvinceShortNames）。
  final List<String> knownProvinceShortNames;

  /// 强制初始底图；null 时默认自绘足迹视图 [TravelMapStyle.footprint]。
  final TravelMapStyle? initialStyle;
  final ValueChanged<TravelMapStyle>? onStyleChanged;

  /// 测试 / 离线包可注入的瓦片源；null 用 flutter_map 默认网络瓦片（仅高德图层）。
  final TileProvider? tileProvider;

  /// 关闭在线瓦片层（测试用：只画底图背景 + 航线 + Pin）。
  final bool enableTileLayer;

  /// 连续多少个瓦片失败后自动降级到离线地图（默认 3，防止边缘单张 404 误降级）。
  final int tileErrorThreshold;

  /// 初始相机（测试用，高德图层）；不传则等地图就绪后自动适配到全部已点亮城市。
  final LatLng? initialCenter;
  final double? initialZoom;

  /// 外部持有的 MapController（高德 flutter_map 图层；城市清单联动用）；null 时内部自建。
  final MapController? mapController;

  /// 关闭聚合气泡 / 适配动画 / 城市光点脉冲，便于 widget 测试。
  final bool disableAnimations;

  /// 当前选中城市（自绘足迹视图高亮 / 街道图相机联动）。
  final String? selectedCityKey;

  /// 当前筛选年份（足迹统计条展示用）。
  final int? year;

  /// 是否允许原生 MapLibre 街道图（测试 / 桌面自动降级）。
  final bool enableStreetNativeMap;

  /// 测试注入街道图 builder（可截获样式 URL / WGS-84 GeoJSON）。
  final StreetMapBuilder? streetMapBuilder;

  /// H6：由页面注入、与地图顶部控件（定位 / 图层）统一排布的前置按钮（足迹页传入
  /// 3D 立体视图开关）。不再由页面各自 Positioned 到同一纵带，避免与离线横幅重叠。
  final Widget? headerLeading;

  @override
  State<TravelInteractiveMap> createState() => _TravelInteractiveMapState();
}

class _TravelInteractiveMapState extends State<TravelInteractiveMap> {
  static const LatLng _chinaCenter = LatLng(35.0, 104.0);
  static const double _chinaZoom = 3.4;

  final MapController _ownController = MapController();
  MapController get _controller => widget.mapController ?? _ownController;

  final GlobalKey<TravelFootprintViewState> _footprintKey = GlobalKey<TravelFootprintViewState>();
  final GlobalKey<TravelStreetMapState> _streetKey = GlobalKey<TravelStreetMapState>();

  late TravelMapStyle _style;
  bool _tileFailed = false;
  int _tileErrorCount = 0;
  bool _mapReady = false;
  late bool _didInitialFit;
  List<String>? _defaultKnown;

  bool get _isDarkTheme => Theme.of(context).brightness == Brightness.dark;

  TravelMapStyle get _amapVectorForTheme =>
      _isDarkTheme ? TravelMapStyle.dark : TravelMapStyle.light;

  bool get _isFlutterTestEnv => !kIsWeb && Platform.environment['FLUTTER_TEST'] == 'true';

  @override
  void initState() {
    super.initState();
    _style = widget.initialStyle ?? TravelMapStyle.footprint;
    _didInitialFit = widget.initialZoom != null;
  }

  @override
  void didUpdateWidget(covariant TravelInteractiveMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.initialStyle;
    if (oldWidget.initialStyle != next && next != null && next != _style) {
      _style = next;
      _tileFailed = false;
      _tileErrorCount = 0;
    }
    if (oldWidget.initialZoom != widget.initialZoom) {
      _didInitialFit = widget.initialZoom != null;
    }
    // F2 镜头联动：页面选中城市（城市清单 / 时间轴定位 / 地图点选）变化时，
    // 自绘足迹视图平移放大到该城；高德图层居中到 GCJ-02 坐标；街道图在自身内部处理。
    if (oldWidget.selectedCityKey != widget.selectedCityKey) {
      final key = widget.selectedCityKey;
      if (key != null) {
        // 延后到帧后执行：移动相机 / 设 InteractiveViewer 变换会触发子组件 setState，
        // 不能在父级 build 流程中同步做。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusSelectedCity(key);
        });
      }
    }
  }

  void _focusSelectedCity(String key) {
    TravelCityMark? city;
    for (final c in buildTravelCityMarks(trips: widget.trips, knownProvinceShortNames: _knownNames).pins) {
      if (c.key == key) {
        city = c;
        break;
      }
    }
    if (city == null) return;
    if (_style.isFootprint) {
      _footprintKey.currentState?.focusCity(city, animate: !widget.disableAnimations);
    } else if (_style.isAmap && _mapReady) {
      try {
        final z = _controller.camera.zoom;
        _controller.move(_amapLatLng(city), z < 9.5 ? 9.5 : z);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    if (widget.mapController == null) _ownController.dispose();
    super.dispose();
  }

  List<String> get _knownNames =>
      widget.knownProvinceShortNames.isNotEmpty
          ? widget.knownProvinceShortNames
          : (_defaultKnown ??= List<String>.unmodifiable(
              ChinaRegionTree.instance.provinces.map((p) => regionShortName(p.name)),
            ));

  // ---------------------------------------------------------------------------
  // 相机（高德 flutter_map 图层；自绘 / 街道图各自处理）
  // ---------------------------------------------------------------------------

  /// 高德图层坐标：WGS-84 → GCJ-02（只用于高德底图）。
  LatLng _amapLatLng(TravelCityMark c) {
    final g = travelLayerCoord(TravelMapStyle.light, c.lat, c.lng);
    return LatLng(g.$1, g.$2);
  }

  void _handleMapReady() {
    _mapReady = true;
    if (_didInitialFit || widget.initialZoom != null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_didInitialFit) _fitAll();
    });
  }

  /// 定位到全部已点亮城市（足迹视图重置缩放 / 街道图 fitBounds / 高德 fitCamera）。
  void _fitAll() {
    if (_style.isFootprint) {
      _footprintKey.currentState?.resetView();
      return;
    }
    if (_style.isStreet) {
      _streetKey.currentState?.fitAll();
      return;
    }
    if (!_mapReady) return;
    final pins = buildTravelCityMarks(trips: widget.trips, knownProvinceShortNames: _knownNames).pins;
    try {
      if (pins.isEmpty) {
        _controller.move(_chinaCenter, _chinaZoom);
        return;
      }
      _didInitialFit = true;
      if (pins.length == 1) {
        _controller.move(_amapLatLng(pins.first), 10.0);
        return;
      }
      _controller.fitCamera(CameraFit.coordinates(
        coordinates: [for (final c in pins) _amapLatLng(c)],
        padding: const EdgeInsets.fromLTRB(56, 110, 72, 150),
        minZoom: 2.2,
        maxZoom: 10.0,
      ));
    } catch (_) {
      // 地图尚未挂载 / 已释放：忽略，不崩。
    }
  }

  /// 高德 Pin 点击：先让相机居中并放大到该城市（GCJ-02），再通知页面。
  void _handlePinTap(TravelCityMark city) {
    try {
      final z = _controller.camera.zoom;
      _controller.move(_amapLatLng(city), z < 9.5 ? 9.5 : z);
    } catch (_) {}
    widget.onCityTap?.call(city);
  }

  // ---------------------------------------------------------------------------
  // 图层切换 / 瓦片失败降级
  // ---------------------------------------------------------------------------

  void _setStyle(TravelMapStyle next) {
    if (next != _style) {
      final wasAmap = _style.isAmap;
      setState(() {
        _style = next;
        _tileFailed = false;
        _tileErrorCount = 0;
        if (next.isAmap && !wasAmap) {
          _mapReady = false;
          _didInitialFit = widget.initialZoom != null;
        }
      });
    }
    widget.onStyleChanged?.call(next);
  }

  Future<void> _showLayerSheet() async {
    final amapVector = _amapVectorForTheme;
    final options = <_LayerOption>[
      _LayerOption(
        style: TravelMapStyle.footprint,
        keyName: 'travel-layer-footprint',
        icon: Icons.auto_awesome_mosaic_outlined,
        title: '足迹视图',
        subtitle: '默认 · 省级填色 + 城市光点，完全离线',
        selected: _style.isFootprint,
      ),
      _LayerOption(
        style: TravelMapStyle.street,
        keyName: 'travel-layer-street',
        icon: Icons.signpost_outlined,
        title: '街道图',
        subtitle: 'OpenFreeMap 矢量 · 缩放依然清晰',
        selected: _style.isStreet,
      ),
      _LayerOption(
        style: amapVector,
        keyName: 'travel-layer-amap',
        icon: Icons.map_outlined,
        title: '高德矢量',
        subtitle: '中文地名 · 国内兜底',
        selected: _style.isAmapVector,
      ),
      _LayerOption(
        style: TravelMapStyle.satellite,
        keyName: 'travel-layer-satellite',
        icon: Icons.satellite_alt_outlined,
        title: '卫星图',
        subtitle: '高德影像',
        selected: _style == TravelMapStyle.satellite,
      ),
      _LayerOption(
        style: TravelMapStyle.offline,
        keyName: 'travel-layer-offline',
        icon: Icons.cloud_off_rounded,
        title: '离线地图',
        subtitle: '不消耗流量',
        selected: _style.isOffline,
      ),
    ];
    final picked = await showModalBottomSheet<TravelMapStyle>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: Column(
              key: const ValueKey('travel-layer-sheet'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                  child: Text(
                    '选择图层',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cs.onSurface),
                  ),
                ),
                for (final o in options)
                  ListTile(
                    key: ValueKey(o.keyName),
                    dense: true,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                    leading: Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: o.selected ? cs.primary : cs.surfaceContainerHighest.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(o.icon, size: 20, color: o.selected ? cs.onPrimary : cs.onSurfaceVariant),
                    ),
                    title: Text(
                      o.title,
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: cs.onSurface),
                    ),
                    subtitle: Text(
                      o.subtitle,
                      style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                    ),
                    trailing: o.selected ? Icon(Icons.check_circle_rounded, color: cs.primary, size: 22) : null,
                    onTap: () => Navigator.of(ctx).pop(o.style),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && mounted) _setStyle(picked);
  }

  void _retryOnline() {
    final next = _isDarkTheme ? TravelMapStyle.dark : TravelMapStyle.light;
    setState(() {
      _tileFailed = false;
      _tileErrorCount = 0;
      if (_style.isOffline) _style = next;
      _mapReady = false;
      _didInitialFit = widget.initialZoom != null;
    });
    widget.onStyleChanged?.call(_style);
  }

  /// flutter_map 的瓦片错误回调：绝不向上抛；连续失败达到阈值后降级到离线地图。
  void _onTileError(TileImage tile, Object error, StackTrace? stackTrace) {
    _tileErrorCount += 1;
    if (!mounted || _tileFailed || _style.isOffline || !_style.isAmap) return;
    if (_tileErrorCount < widget.tileErrorThreshold) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _tileFailed) return;
      setState(() => _tileFailed = true);
    });
  }

  // ---------------------------------------------------------------------------
  // 高德图层
  // ---------------------------------------------------------------------------

  List<Polyline<Object>> _buildRoutePolylines(List<TravelRoute> routes) {
    // 每段按交通方式区分线型（与自绘足迹视图一致）：飞机实线 / 火车虚线 / 自驾细实线 / 其他短虚线。
    LatLng gcj(LatLng p) => LatLng(
          travelLayerCoord(TravelMapStyle.light, p.latitude, p.longitude).$1,
          travelLayerCoord(TravelMapStyle.light, p.latitude, p.longitude).$2,
        );
    final out = <Polyline<Object>>[];
    for (final r in routes) {
      if (r.points.length < 2) continue;
      final color = travelYearColor(r.year).withValues(alpha: 0.78);
      for (var i = 1; i < r.points.length; i++) {
        final mode = r.modeForSegment(i - 1);
        final StrokePattern pattern = switch (mode) {
          'plane' => const StrokePattern.solid(),
          'train' => StrokePattern.dashed(segments: const <double>[8, 6]),
          'car' => const StrokePattern.solid(),
          _ => StrokePattern.dashed(segments: const <double>[4, 6]),
        };
        out.add(Polyline<Object>(
          points: [gcj(r.points[i - 1]), gcj(r.points[i])],
          strokeWidth: mode == 'car' ? 1.8 : (mode == 'other' ? 2.0 : 2.6),
          color: color,
          pattern: pattern,
        ));
      }
    }
    return out;
  }

  MarkerClusterLayerOptions _clusterOptions(List<TravelCityMark> pins) {
    final byKey = <String, TravelCityMark>{
      for (final c in pins) 'travel-marker-${c.key}': c,
    };
    final markers = <Marker>[
      for (final c in pins)
        Marker(
          key: ValueKey('travel-marker-${c.key}'),
          // 高德底图（GCJ-02）位置的 Pin。
          point: _amapLatLng(c),
          width: 84,
          height: 84,
          alignment: Alignment.topCenter,
          child: _CityPin(key: ValueKey('travel-pin-${c.key}'), city: c, state: widget.state),
        ),
    ];
    return MarkerClusterLayerOptions(
      markers: markers,
      maxClusterRadius: 64,
      size: const Size(56, 56),
      disableClusteringAtZoom: 9,
      zoomToBoundsOnClick: true,
      spiderfyCluster: false,
      centerMarkerOnClick: false,
      showPolygon: false,
      animationsOptions: widget.disableAnimations
          ? const AnimationsOptions(
              zoom: Duration.zero,
              fitBound: Duration.zero,
              centerMarker: Duration.zero,
              spiderfy: Duration.zero,
            )
          : const AnimationsOptions(),
      builder: (context, markers) => _ClusterBubble(count: markers.length),
      onMarkerTap: (marker) {
        final k = marker.key;
        if (k is ValueKey<String>) {
          final city = byKey[k.value];
          if (city != null) _handlePinTap(city);
        }
      },
    );
  }

  Widget _buildAmapFlutterMap(BuildContext context, TravelCityMarks marks) {
    final dark = _style.isDark;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // 测试环境（flutter test 会设置 FLUTTER_TEST=true）绝不联网：未显式注入 tileProvider 时
    // 直接不挂在线瓦片层，只画底图背景 + 航线 + Pin。
    final showTiles = widget.enableTileLayer &&
        !_style.isOffline &&
        _style.isAmap &&
        !(_isFlutterTestEnv && widget.tileProvider == null);
    return FlutterMap(
      key: const ValueKey('travel-flutter-map'),
      mapController: _controller,
      options: MapOptions(
        initialCenter: widget.initialCenter ?? _chinaCenter,
        initialZoom: widget.initialZoom ?? _chinaZoom,
        minZoom: 2.2,
        maxZoom: 18.0,
        backgroundColor: _style.backgroundColor,
        interactionOptions: const InteractionOptions(flags: InteractiveFlag.all),
        onMapReady: _handleMapReady,
      ),
      children: [
        if (showTiles)
          _maybeDarkTiles(
            dark,
            TileLayer(
              key: ValueKey('travel-tile-layer-${_style.name}'),
              urlTemplate: _style.urlTemplate,
              subdomains: _style.subdomains,
              tileProvider: widget.tileProvider,
              userAgentPackageName: 'com.lifeos.app',
              maxNativeZoom: 19,
              retinaMode: _style.supportsRetina && dpr >= 2,
              errorTileCallback: _onTileError,
            ),
          ),
        PolylineLayer<Object>(
          key: const ValueKey('travel-routes-layer'),
          polylines: _buildRoutePolylines(marks.routes),
        ),
        MarkerClusterLayerWidget(
          key: const ValueKey('travel-cluster-layer'),
          options: _clusterOptions(marks.pins),
        ),
        if (!_style.isOffline)
          SimpleAttributionLayer(
            alignment: const Alignment(-1.0, 0.52),
            backgroundColor: Colors.transparent,
            foregroundColor: dark ? Colors.white70 : const Color(0xFF64748B),
            builder: (context) => Text(
              _style.attribution,
              style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600),
            ),
          ),
      ],
    );
  }

  /// 暗色模式：复用高德矢量瓦片，叠加低饱和反相矩阵（无额外暗色瓦片源）。
  Widget _maybeDarkTiles(bool dark, Widget tiles) {
    if (!dark) return tiles;
    return ColorFiltered(
      key: const ValueKey('travel-tile-dark-filter'),
      colorFilter: amapDarkColorFilter,
      child: tiles,
    );
  }

  // ---------------------------------------------------------------------------
  // build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final darkTheme = _isDarkTheme;
    final marks = buildTravelCityMarks(trips: widget.trips, knownProvinceShortNames: _knownNames);
    final showingOffline = _style.isOffline || (_style.isAmap && _tileFailed);

    // 高德图层：首次拿到城市后自动适配一次相机（例如从空态保存第一趟行程回来）。
    if (_style.isAmap && _mapReady && !_didInitialFit && widget.initialZoom == null && marks.pins.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_didInitialFit) _fitAll();
      });
    }

    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 6;

    final Widget content;
    if (_style.isFootprint) {
      content = TravelFootprintView(
        key: _footprintKey,
        trips: widget.trips,
        marks: marks,
        knownProvinceShortNames: _knownNames,
        onCityTap: widget.onCityTap,
        onAddTrip: widget.onAddTrip,
        selectedCityKey: widget.selectedCityKey,
        year: widget.year,
        disableAnimations: widget.disableAnimations,
      );
    } else if (_style.isStreet) {
      content = TravelStreetMap(
        key: _streetKey,
        marks: marks,
        dark: darkTheme,
        onCityTap: widget.onCityTap,
        selectedCityKey: widget.selectedCityKey,
        enableNativeMap: widget.enableStreetNativeMap,
        mapBuilder: widget.streetMapBuilder,
        disableAnimations: widget.disableAnimations,
      );
    } else {
      content = _buildAmapFlutterMap(context, marks);
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(child: content),
        if (showingOffline && !_style.isFootprint && !_style.isStreet)
          Positioned.fill(
            child: TravelMapView(
              key: const ValueKey('travel-offline-map'),
              trips: widget.trips,
              state: widget.state,
              onAddTrip: widget.onAddTrip,
            ),
          ),
        if (marks.pins.isEmpty && !showingOffline)
          Positioned(
            left: 24,
            right: 24,
            top: topInset + (_style.isFootprint ? 62 : 64),
            child: IgnorePointer(
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  decoration: BoxDecoration(
                    color: cs.surface.withValues(alpha: 0.92),
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: [
                      BoxShadow(color: Colors.black.withValues(alpha: 0.08), blurRadius: 14, offset: const Offset(0, 4)),
                    ],
                  ),
                  child: Text(
                    '地图上还没有足迹\n点亮城市后会在这里发光',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, height: 1.45, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          ),
        // H6：离线横幅与右侧按钮（含页面注入的 3D 开关）由同一层统一排布：
        // 宽屏横幅在左、按钮在右；窄屏按钮一行、横幅换到下一行，互不遮挡。
        Positioned(
          left: 12,
          right: 12,
          top: topInset,
          child: _buildTopOverlay(showingOffline: showingOffline),
        ),
      ],
    );
  }

  /// H6 顶部控件统一排布（唯一位置来源，页面不再复制绝对定位）。
  Widget _buildTopOverlay({required bool showingOffline}) {
    final buttons = <Widget>[
      if (widget.headerLeading != null) widget.headerLeading!,
      _MapControlButton(
        buttonKey: const ValueKey('travel-locate-all'),
        icon: Icons.my_location_rounded,
        tooltip: _style.isFootprint ? '重置足迹视图' : '定位到全部足迹',
        onTap: _fitAll,
      ),
      _MapControlButton(
        buttonKey: const ValueKey('travel-map-style'),
        icon: Icons.layers_outlined,
        tooltip: '图层（当前：${showingOffline ? '离线地图' : _style.label}）',
        onTap: _showLayerSheet,
      ),
    ];
    Widget buttonRow() => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < buttons.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              buttons[i],
            ],
          ],
        );
    if (!showingOffline) {
      // heightFactor: 1 → 只占按钮自身高度，空余区域不拦截地图手势。
      return Align(
        alignment: Alignment.topRight,
        heightFactor: 1,
        child: buttonRow(),
      );
    }
    final banner = _OfflineBanner(
      key: const ValueKey('travel-offline-banner'),
      auto: _tileFailed,
      onRetry: _retryOnline,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        // 宽屏：横幅占剩余宽度、按钮同排靠右；窄屏（<=400）：按钮一行，横幅换到下一行
        // 独占整行宽度（文案不被挤成省略号，重试按钮完整可点）。
        const narrowBreakpoint = 400.0;
        if (constraints.maxWidth > narrowBreakpoint) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: banner),
              const SizedBox(width: 8),
              buttonRow(),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(alignment: Alignment.centerRight, child: buttonRow()),
            const SizedBox(height: 8),
            banner,
          ],
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// 小部件
// ---------------------------------------------------------------------------

class _MapControlButton extends StatelessWidget {
  const _MapControlButton({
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
        color: cs.surface.withValues(alpha: 0.96),
        elevation: 3,
        shadowColor: Colors.black.withValues(alpha: 0.28),
        shape: CircleBorder(side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5))),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: buttonKey,
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(icon, size: 21, color: cs.onSurface),
          ),
        ),
      ),
    );
  }
}

class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner({super.key, required this.auto, required this.onRetry});

  final bool auto;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surface.withValues(alpha: 0.96),
      elevation: 2,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 15, color: cs.onSurfaceVariant),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                auto ? '底图连不上，已切离线地图' : '离线地图',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.onSurface),
              ),
            ),
            const SizedBox(width: 4),
            TextButton(
              key: const ValueKey('travel-map-retry'),
              onPressed: onRetry,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                visualDensity: VisualDensity.compact,
                textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
              ),
              child: const Text('重试在线底图'),
            ),
          ],
        ),
      ),
    );
  }
}

class _ClusterBubble extends StatelessWidget {
  const _ClusterBubble({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        key: ValueKey('travel-cluster-$count'),
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        padding: const EdgeInsets.symmetric(horizontal: 11),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color.lerp(cs.primary, Colors.white, 0.14)!, cs.primary, Color.lerp(cs.primary, Colors.black, 0.2)!],
          ),
          border: Border.all(color: Colors.white, width: 3),
          boxShadow: [BoxShadow(color: cs.primary.withValues(alpha: 0.35), blurRadius: 12, offset: const Offset(0, 4))],
        ),
        child: Text(
          '$count',
          style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w900, height: 1.05),
        ),
      ),
    );
  }
}

class _CityPin extends StatelessWidget {
  const _CityPin({super.key, required this.city, required this.state});

  final TravelCityMark city;
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final photo = city.photos.isNotEmpty ? city.photos.first : '';
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      mainAxisAlignment: MainAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 2.5),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.24), blurRadius: 8, offset: const Offset(0, 3))],
          ),
          clipBehavior: Clip.antiAlias,
          child: photo.isEmpty
              ? const _WarmLandmark()
              : _PinPhoto(url: photo, state: state),
        ),
        CustomPaint(size: const Size(12, 5), painter: _PinTailPainter(color: Colors.white)),
        Container(
          constraints: const BoxConstraints(maxWidth: 82),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xF01E293B) : const Color(0xF2FFFFFF),
            borderRadius: BorderRadius.circular(999),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.14), blurRadius: 4, offset: const Offset(0, 1))],
          ),
          child: Text(
            city.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, height: 1.25, color: isDark ? Colors.white : const Color(0xFF1F2937)),
          ),
        ),
      ],
    );
  }
}

/// 暖色地标气泡：没有照片（或缩略图加载失败）时的默认城市 Pin。
class _WarmLandmark extends StatelessWidget {
  const _WarmLandmark();

  @override
  Widget build(BuildContext context) {
    return const DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFFFE8CC), Color(0xFFFFC58F)],
        ),
      ),
      child: Center(
        child: Icon(Icons.landscape_rounded, size: 24, color: Color(0xFFB45309)),
      ),
    );
  }
}

class _PinPhoto extends StatelessWidget {
  const _PinPhoto({required this.url, required this.state});

  final String url;
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final client = state.client;
    final resolved = resolvePlaceImageUrl(client, url);
    if (resolved.isEmpty) return const _WarmLandmark();
    return Image.network(
      resolved,
      fit: BoxFit.cover,
      width: 46,
      height: 46,
      // v2.1 P1-B §8 D：按显示尺寸解码，避免 46px 头像位解码整张原图。
      cacheWidth: (46 * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1080).toInt(),
      headers: placeImageHeaders(client, resolved),
      gaplessPlayback: true,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded || frame != null) return child;
        return const _WarmLandmark();
      },
      errorBuilder: (context, error, stackTrace) => const _WarmLandmark(),
    );
  }
}

class _PinTailPainter extends CustomPainter {
  const _PinTailPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final path = ui.Path()
      ..moveTo(size.width / 2 - 5, 0)
      ..lineTo(size.width / 2 + 5, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _PinTailPainter oldDelegate) => oldDelegate.color != color;
}
