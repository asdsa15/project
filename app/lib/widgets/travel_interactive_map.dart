// 足迹地图底图容器（LifeOS v2.5.6 · 地图单引擎定案：MapLibre 唯一引擎，移除 flutter_map）。
//
// 图层架构：
// 1. 默认 `TravelMapStyle.footprint`：新平面层 [TravelFlatMapView]（与球面同色系、
//    主题适配、完全离线；旧米黄自绘图已删除）。
// 2. 二级 `TravelMapStyle.street`：OpenFreeMap 矢量样式 + MapLibre [TravelStreetMap]（WGS-84）。
// 3. 高德兜底 `light` / `dark` / `satellite`：同由 MapLibre 单引擎通过内联 Raster Style JSON
//    加载高德瓦片（GCJ-02 纠偏），彻底消除 flutter_map 双引擎冗余。
// 4. `offline`：离线 Canvas 矢量地图 [TravelMapView]。

import 'dart:convert';

import 'package:flutter/material.dart';

import '../data/china_region_tree.dart' show regionShortName, ChinaRegionTree;
import '../services/app_state.dart';
import '../utils/coord_transform.dart' show wgs84ToGcj02;
import 'travel_city_marks.dart';
import 'travel_flat_map_view.dart';
import 'travel_map_view.dart';
import 'travel_street_map.dart';

export 'travel_city_marks.dart';

/// 底图样式：自绘足迹视图 / 暗夜发光（MapLibre Dark）/ OpenFreeMap 街道图 / 高德矢量（浅 / 暗）/ 卫星图 / 离线。
enum TravelMapStyle { footprint, nightGlow, street, light, dark, satellite, offline }

/// 高德矢量底图模板（供 MapLibre Raster Source 使用）。
const String kAmapVectorUrlTemplate =
    'https://webrd01.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}';

/// 高德卫星影像模板（供 MapLibre Raster Source 使用）。
const String kAmapSatelliteUrlTemplate =
    'https://webst01.is.autonavi.com/appmaptile?style=6&x={x}&y={y}&z={z}';

/// 渲染层坐标转换：只有高德底图（GCJ-02）需要纠偏；
/// 自绘足迹视图 / OpenFreeMap 街道图 / 离线 Canvas（WGS-84）原样返回。
(double, double) travelLayerCoord(TravelMapStyle style, double lat, double lng) {
  if (style.isAmap) return wgs84ToGcj02(lat, lng);
  return (lat, lng);
}

/// 生成供 MapLibre 单引擎加载的高德栅格瓦片内联 JSON Style。
String buildAmapMapLibreStyleJson(TravelMapStyle style) {
  final isSat = style == TravelMapStyle.satellite;
  final tiles = isSat
      ? [
          for (final s in const ['1', '2', '3', '4'])
            'https://webst0$s.is.autonavi.com/appmaptile?style=6&x={x}&y={y}&z={z}',
        ]
      : [
          for (final s in const ['1', '2', '3', '4'])
            'https://webrd0$s.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}',
        ];
  final paint = <String, dynamic>{
    if (style == TravelMapStyle.dark) ...{
      'raster-brightness-max': 0.55,
      'raster-saturation': -0.45,
      'raster-contrast': 0.2,
    },
  };
  return jsonEncode(<String, dynamic>{
    'version': 8,
    'sources': <String, dynamic>{
      'amap-raster': <String, dynamic>{
        'type': 'raster',
        'tiles': tiles,
        'tileSize': 256,
        'maxzoom': 18,
      },
    },
    'layers': <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'amap-raster-layer',
        'type': 'raster',
        'source': 'amap-raster',
        'paint': paint,
      },
    ],
  });
}

extension TravelMapStyleX on TravelMapStyle {
  String get label => switch (this) {
        TravelMapStyle.footprint => '足迹平面图',
        TravelMapStyle.nightGlow => '暗夜发光',
        TravelMapStyle.street => '街道图',
        TravelMapStyle.light || TravelMapStyle.dark => '高德矢量',
        TravelMapStyle.satellite => '卫星图',
        TravelMapStyle.offline => '离线地图',
      };

  bool get isOffline => this == TravelMapStyle.offline;
  bool get isFootprint => this == TravelMapStyle.footprint;
  bool get isNightGlow => this == TravelMapStyle.nightGlow;
  bool get isStreet => this == TravelMapStyle.street;
  bool get isAmapVector => this == TravelMapStyle.light || this == TravelMapStyle.dark;
  bool get isAmap =>
      this == TravelMapStyle.light ||
      this == TravelMapStyle.dark ||
      this == TravelMapStyle.satellite;
  bool get isDark => this == TravelMapStyle.dark || this == TravelMapStyle.nightGlow;

  Color get backgroundColor => switch (this) {
        TravelMapStyle.footprint => const Color(0xFF0C1C30),
        TravelMapStyle.nightGlow => const Color(0xFF090F1C),
        TravelMapStyle.street => const Color(0xFFF1F5F9),
        TravelMapStyle.dark => const Color(0xFF0B1220),
        TravelMapStyle.satellite => const Color(0xFF0F172A),
        TravelMapStyle.offline => const Color(0xFFF3F6F8),
        TravelMapStyle.light => const Color(0xFFF3F0EA),
      };

  String get attribution => switch (this) {
        TravelMapStyle.footprint || TravelMapStyle.offline => '',
        TravelMapStyle.street || TravelMapStyle.nightGlow => '© OpenFreeMap · OpenStreetMap',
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

/// 足迹地图容器（MapLibre 单引擎 + 离线足迹/Canvas 兜底）。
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
    this.enableTileLayer = true,
    this.disableAnimations = false,
    this.selectedCityKey,
    this.year,
    this.enableStreetNativeMap = true,
    this.streetMapBuilder,
    this.headerLeading,
  });

  final AppState state;
  final List<Map<String, dynamic>> trips;
  final ValueChanged<TravelCityMark>? onCityTap;
  final VoidCallback? onAddTrip;
  final List<String> knownProvinceShortNames;
  final TravelMapStyle? initialStyle;
  final ValueChanged<TravelMapStyle>? onStyleChanged;
  final bool enableTileLayer;
  final bool disableAnimations;
  final String? selectedCityKey;
  final int? year;
  final bool enableStreetNativeMap;
  final StreetMapBuilder? streetMapBuilder;
  final Widget? headerLeading;

  @override
  State<TravelInteractiveMap> createState() => _TravelInteractiveMapState();
}

class _TravelInteractiveMapState extends State<TravelInteractiveMap> {
  final GlobalKey<TravelFlatMapViewState> _footprintKey = GlobalKey<TravelFlatMapViewState>();
  final GlobalKey<TravelStreetMapState> _streetKey = GlobalKey<TravelStreetMapState>();

  late TravelMapStyle _style;
  List<String>? _defaultKnown;

  bool get _isDarkTheme => Theme.of(context).brightness == Brightness.dark;

  TravelMapStyle get _amapVectorForTheme =>
      _isDarkTheme ? TravelMapStyle.dark : TravelMapStyle.light;

  @override
  void initState() {
    super.initState();
    _style = widget.initialStyle ?? TravelMapStyle.footprint;
    // 时间轴「定位」从球面切到平面时 selectedCityKey 已预置，首帧后聚焦。
    final key = widget.selectedCityKey;
    if (key != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusSelectedCity(key);
      });
    }
  }

  @override
  void didUpdateWidget(covariant TravelInteractiveMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.initialStyle;
    if (oldWidget.initialStyle != next && next != null && next != _style) {
      _style = next;
    }
    if (oldWidget.selectedCityKey != widget.selectedCityKey) {
      final key = widget.selectedCityKey;
      if (key != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusSelectedCity(key);
        });
      }
    }
  }

  void _focusSelectedCity(String key) {
    if (!_style.isFootprint) return;
    for (final c in buildTravelCityMarks(trips: widget.trips, knownProvinceShortNames: _knownNames).pins) {
      if (c.key == key) {
        _footprintKey.currentState?.focusCity(c, animate: !widget.disableAnimations);
        break;
      }
    }
  }

  List<String> get _knownNames =>
      widget.knownProvinceShortNames.isNotEmpty
          ? widget.knownProvinceShortNames
          : (_defaultKnown ??= List<String>.unmodifiable(
              ChinaRegionTree.instance.provinces.map((p) => regionShortName(p.name)),
            ));

  void _fitAll() {
    if (_style.isFootprint) {
      _footprintKey.currentState?.resetView();
      return;
    }
    if (!_style.isOffline) {
      _streetKey.currentState?.fitAll();
    }
  }

  void _setStyle(TravelMapStyle next) {
    if (next != _style) {
      setState(() => _style = next);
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
        title: '足迹平面图',
        subtitle: '与球面同色系 · 省级填色 + 照片钉，完全离线',
        selected: _style.isFootprint,
      ),
      _LayerOption(
        style: TravelMapStyle.nightGlow,
        keyName: 'travel-layer-night-glow',
        icon: Icons.nights_stay_outlined,
        title: '暗夜发光',
        subtitle: 'MapLibre 深邃暗夜矢量 + 双层城市柔光与发光航线',
        selected: _style.isNightGlow,
      ),
      _LayerOption(
        style: TravelMapStyle.street,
        keyName: 'travel-layer-street',
        icon: Icons.signpost_outlined,
        title: '街道图',
        subtitle: 'MapLibre + OpenFreeMap 矢量 · 缩放依然清晰',
        selected: _style.isStreet,
      ),
      _LayerOption(
        style: amapVector,
        keyName: 'travel-layer-amap',
        icon: Icons.map_outlined,
        title: '高德矢量',
        subtitle: 'MapLibre 单引擎加载 · 中文地名国内兜底',
        selected: _style.isAmapVector,
      ),
      _LayerOption(
        style: TravelMapStyle.satellite,
        keyName: 'travel-layer-satellite',
        icon: Icons.satellite_alt_outlined,
        title: '卫星图',
        subtitle: 'MapLibre 单引擎加载 · 高德影像',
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
          child: SingleChildScrollView(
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
    _setStyle(TravelMapStyle.street);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final darkTheme = _isDarkTheme;
    final marks = buildTravelCityMarks(trips: widget.trips, knownProvinceShortNames: _knownNames);
    final showingOffline = _style.isOffline;
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 6;

    final Widget content;
    if (_style.isFootprint) {
      content = TravelFlatMapView(
        key: _footprintKey,
        trips: widget.trips,
        marks: marks,
        knownProvinceShortNames: _knownNames,
        onCityTap: widget.onCityTap,
        onAddTrip: widget.onAddTrip,
        selectedCityKey: widget.selectedCityKey,
        disableAnimations: widget.disableAnimations,
        memberId: widget.state.currentMember?['id']?.toString(),
      );
    } else if (_style.isOffline) {
      content = TravelMapView(
        key: const ValueKey('travel-offline-map'),
        trips: widget.trips,
        state: widget.state,
        onAddTrip: widget.onAddTrip,
      );
    } else {
      final isAmap = _style.isAmap;
      final useDark = _style.isNightGlow
          ? true
          : (_style.isStreet ? darkTheme : (_style.isDark || _style == TravelMapStyle.satellite));
      content = TravelStreetMap(
        key: _streetKey,
        marks: marks,
        dark: useDark,
        onCityTap: widget.onCityTap,
        selectedCityKey: widget.selectedCityKey,
        enableNativeMap: widget.enableStreetNativeMap && widget.enableTileLayer,
        mapBuilder: widget.streetMapBuilder,
        disableAnimations: widget.disableAnimations,
        customStyleString: isAmap ? buildAmapMapLibreStyleJson(_style) : null,
        useGcj02: isAmap,
        attributionText: _style.attribution,
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(child: content),
        if (marks.pins.isEmpty && !showingOffline)
          Positioned(
            left: 24,
            right: 24,
            top: topInset + 58,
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
        Positioned(
          left: 12,
          right: 12,
          // 球面/平面切换胶囊在 topInset 行右侧，控件下移一行避免遮挡。
          top: topInset + 50,
          child: _buildTopOverlay(showingOffline: showingOffline),
        ),
      ],
    );
  }

  Widget _buildTopOverlay({required bool showingOffline}) {
    final buttons = <Widget>[
      if (widget.headerLeading != null) widget.headerLeading!,
      _MapControlButton(
        buttonKey: const ValueKey('travel-locate-all'),
        icon: Icons.my_location_rounded,
        tooltip: _style.isFootprint ? '重置平面图' : '定位到全部足迹',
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
      return Align(
        alignment: Alignment.topRight,
        heightFactor: 1,
        child: buttonRow(),
      );
    }
    final banner = _OfflineBanner(
      key: const ValueKey('travel-offline-banner'),
      auto: false,
      onRetry: _retryOnline,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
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
            width: 38,
            height: 38,
            child: Icon(icon, size: 19, color: cs.onSurface),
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
