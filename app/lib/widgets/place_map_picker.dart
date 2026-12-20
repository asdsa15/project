// 地图选点（手工兜底）：离线中国地图上缩放/拖拽后点一下，反算经纬度并猜省份，
// 用于没有网络定位 / 逆地理编码失败或想精确指定坐标的场景。

import 'package:flutter/material.dart';

import '../utils/china_cities.dart';
import '../utils/china_geo.dart';
import 'map_camera.dart';

class PickedPlace {
  final double lon;
  final double lat;
  final String provinceShort;
  final String? cityName;

  const PickedPlace({required this.lon, required this.lat, required this.provinceShort, this.cityName});

  String get coordinateLabel => '${lat.toStringAsFixed(4)}, ${lon.toStringAsFixed(4)}';
}

Future<PickedPlace?> showPlaceMapPicker(BuildContext context, {PickedPlace? initial}) {
  return Navigator.of(context).push<PickedPlace>(
    MaterialPageRoute(fullscreenDialog: true, builder: (_) => _PlaceMapPickerPage(initial: initial)),
  );
}

class _PlaceMapPickerPage extends StatefulWidget {
  final PickedPlace? initial;

  const _PlaceMapPickerPage({this.initial});

  @override
  State<_PlaceMapPickerPage> createState() => _PlaceMapPickerPageState();
}

class _PlaceMapPickerPageState extends State<_PlaceMapPickerPage> {
  ChinaGeoData? _geo;
  MapCamera _camera = const MapCamera();
  Size _size = Size.zero;
  Offset? _selectedLonLat;
  String _provinceShort = '';
  String? _cityName;

  // 手势开始时的相机与锚点
  MapCamera _gestureStartCamera = const MapCamera();
  Offset _gestureStartFocal = Offset.zero;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final geo = await loadChinaGeoData();
    if (!mounted) return;
    setState(() {
      _geo = geo;
      final init = widget.initial;
      if (init != null && _size != Size.zero) {
        _camera = MapCamera.focus(_size, init.lon, init.lat, scale: 3.4);
        _selectedLonLat = Offset(init.lon, init.lat);
        _provinceShort = init.provinceShort;
        _cityName = init.cityName;
      }
    });
  }

  void _selectAt(Offset localInMainMap) {
    final base = _camera.screenToBase(localInMainMap, _size);
    final lonLat = _camera.baseToLonLat(base, _size);
    final province = _geo == null ? null : provinceAtLonLat(_geo!, lonLat);
    final nearest = nearestChinaCity(lonLat.dy, lonLat.dx, maxKm: 30);
    setState(() {
      _selectedLonLat = lonLat;
      _provinceShort = province?.shortName ?? _provinceShort;
      _cityName = nearest?.city.name;
    });
  }

  void _selectFromCity(LocatedCity item) {
    setState(() {
      _selectedLonLat = Offset(item.city.lng, item.city.lat);
      _provinceShort = item.province;
      _cityName = item.city.name;
      if (_size != Size.zero) {
        _camera = MapCamera.focus(_size, item.city.lng, item.city.lat, scale: 4.0);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final canConfirm = _selectedLonLat != null;
    return Scaffold(
      backgroundColor: const Color(0xFFF1F7F6),
      appBar: AppBar(
        title: const Text('地图选点', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        backgroundColor: const Color(0xFFF1F7F6),
        surfaceTintColor: Colors.transparent,
        actions: [
          TextButton(
            onPressed: canConfirm
                ? () {
                    final ll = _selectedLonLat!;
                    Navigator.of(context).pop(PickedPlace(
                      lon: ll.dx,
                      lat: ll.dy,
                      provinceShort: _provinceShort,
                      cityName: _cityName,
                    ));
                  }
                : null,
            child: const Text('使用此位置', style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: Container(
                  color: const Color(0xFFEAF4F4),
                  child: LayoutBuilder(builder: (context, constraints) {
                    final size = Size(constraints.maxWidth, constraints.maxHeight);
                    // 首帧拿到尺寸后，如果有初始坐标则聚焦过去
                    if (_size != size) {
                      _size = size;
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (!mounted) return;
                        final init = widget.initial;
                        if (init != null && _selectedLonLat == null) {
                          setState(() {
                            _camera = MapCamera.focus(size, init.lon, init.lat, scale: 3.4);
                            _selectedLonLat = Offset(init.lon, init.lat);
                            _provinceShort = init.provinceShort;
                            _cityName = init.cityName;
                          });
                        }
                      });
                    }
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (d) => _selectAt(d.localPosition),
                      onDoubleTapDown: (d) {
                        _camera = _camera.zoomAt(
                          d.localPosition,
                          _camera.scale * MapCamera.doubleTapFactor > MapCamera.maxScale
                              ? MapCamera.maxScale
                              : _camera.scale * MapCamera.doubleTapFactor,
                          size,
                        );
                      },
                      onDoubleTap: () => setState(() {}),
                      onScaleStart: (d) {
                        _gestureStartCamera = _camera;
                        _gestureStartFocal = d.localFocalPoint;
                      },
                      onScaleUpdate: (d) {
                        final s = MapCamera.clampScale(_gestureStartCamera.scale * d.scale);
                        final zoomed = _gestureStartCamera.zoomAt(_gestureStartFocal, s, size);
                        // 平移与缩放合成：以起始焦距为锚缩放，再叠加焦点位移
                        final delta = d.localFocalPoint - _gestureStartFocal;
                        final zoom = d.scale == 1.0 ? _gestureStartCamera : zoomed;
                        final next = MapCamera(
                          scale: s,
                          dx: zoom.dx + delta.dx,
                          dy: zoom.dy + delta.dy,
                        ).clamped(size);
                        setState(() => _camera = next);
                      },
                      onScaleEnd: (_) => _gestureStartCamera = _camera,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (_geo == null)
                            const Center(child: CircularProgressIndicator(color: Color(0xFF0F766E)))
                          else
                            CustomPaint(
                              painter: _PickerPainter(
                                geo: _geo!,
                                camera: _camera,
                                selected: _selectedLonLat,
                              ),
                            ),
                          if (_geo != null)
                            Positioned(
                              left: 10,
                              top: 10,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.9),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  'x${_camera.scale.toStringAsFixed(1)} · 拖动/双指缩放，点地图选位置',
                                  style: const TextStyle(fontSize: 11, color: Color(0xFF475569)),
                                ),
                              ),
                            ),
                          Positioned(
                            right: 8,
                            bottom: 8,
                            child: Column(
                              children: [
                                _PickerRoundBtn(
                                  icon: Icons.add_rounded,
                                  tooltip: '放大',
                                  onTap: () => setState(() => _camera = _camera.zoomAt(
                                        Offset(size.width / 2, size.height / 2),
                                        _camera.scale * 1.5,
                                        size,
                                      )),
                                ),
                                const SizedBox(height: 6),
                                _PickerRoundBtn(
                                  icon: Icons.remove_rounded,
                                  tooltip: '缩小',
                                  onTap: () => setState(() => _camera = _camera.zoomAt(
                                        Offset(size.width / 2, size.height / 2),
                                        _camera.scale / 1.5,
                                        size,
                                      )),
                                ),
                                const SizedBox(height: 6),
                                _PickerRoundBtn(
                                  icon: Icons.zoom_out_map_rounded,
                                  tooltip: '回到全国',
                                  onTap: () => setState(() => _camera = const MapCamera()),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ),
              ),
            ),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
              boxShadow: [BoxShadow(color: Color(0x1A0F172A), blurRadius: 16, offset: Offset(0, -4))],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.place_rounded, size: 18, color: Color(0xFF0F766E)),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        _selectedLonLat == null
                            ? '在地图上点一下，选择旅行地点'
                            : '已选：${_provinceShort.isEmpty ? '未知省份' : _provinceShort}${_cityName == null ? '' : ' · $_cityName'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Color(0xFF0F172A)),
                      ),
                    ),
                  ],
                ),
                if (_selectedLonLat != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 3, left: 22),
                    child: Text(
                      '纬度 ${_selectedLonLat!.dy.toStringAsFixed(4)}，经度 ${_selectedLonLat!.dx.toStringAsFixed(4)}（WGS84 近似）',
                      style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                    ),
                  ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 34,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      // 热门城市快捷选择（离线，便于快速落到已知城市）
                      for (final item in allChinaCities.where((e) => e.city.hot).take(26))
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ActionChip(
                            visualDensity: VisualDensity.compact,
                            backgroundColor: (_cityName == item.city.name) ? const Color(0xFF0F766E) : const Color(0xFFF1F5F9),
                            side: BorderSide.none,
                            padding: const EdgeInsets.symmetric(horizontal: 2),
                            label: Text(
                              item.city.name,
                              style: TextStyle(
                                fontSize: 12,
                                color: (_cityName == item.city.name) ? Colors.white : const Color(0xFF334155),
                              ),
                            ),
                            onPressed: () => _selectFromCity(item),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PickerRoundBtn extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _PickerRoundBtn({required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.94),
        shape: const CircleBorder(),
        elevation: 1.5,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 34, height: 34, child: Icon(icon, size: 19, color: const Color(0xFF0F766E))),
        ),
      ),
    );
  }
}

class _PickerPainter extends CustomPainter {
  final ChinaGeoData geo;
  final MapCamera camera;
  final Offset? selected;

  _PickerPainter({required this.geo, required this.camera, required this.selected});

  static const double _pad = 4;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    Offset toScreen(Offset lonLat) {
      final base = projectLonLat(lonLat, size, pad: _pad);
      return camera.baseToScreen(base, size, bounds: bounds);
    }

    final fill = Paint()..style = PaintingStyle.fill;
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7
      ..color = const Color(0xFF94A3B8);
    final provinces = geo.provinces;
    final hit = selected == null ? null : provinceAtLonLat(geo, selected!);
    for (var i = 0; i < provinces.length; i++) {
      final p = provinces[i];
      final path = Path()..fillType = PathFillType.evenOdd;
      for (final poly in p.polys) {
        for (var r = 0; r < poly.length; r++) {
          final ring = poly[r];
          if (ring.length < 3) continue;
          final first = toScreen(ring[0]);
          path.moveTo(first.dx, first.dy);
          for (var k = 1; k < ring.length; k++) {
            final pt = toScreen(ring[k]);
            path.lineTo(pt.dx, pt.dy);
          }
          path.close();
        }
      }
      final isHit = hit != null && hit.shortName == p.shortName;
      fill.color = isHit
          ? const Color(0xFF99F6E4)
          : (i.isEven ? const Color(0xFFDDEFF0) : const Color(0xFFE9F4F2));
      canvas.drawPath(path, fill);
      canvas.drawPath(path, line);
      // 省级标签（放大后才显示）
      if (camera.scale >= 1.35) {
        final c = toScreen(p.labelLonLat);
        final tp = TextPainter(
          text: TextSpan(
            text: p.shortName,
            style: TextStyle(
              fontSize: camera.scale >= 2.4 ? 11 : 9.5,
              fontWeight: FontWeight.w600,
              color: const Color(0xFF475569).withValues(alpha: camera.scale >= 2 ? 0.9 : 0.7),
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
      }
    }

    // 城市点
    for (final item in allChinaCities) {
      final c = item.city;
      final visible = camera.scale >= (c.capital ? 1.0 : (c.hot ? 1.5 : 2.3));
      if (!visible) continue;
      final pt = toScreen(Offset(c.lng, c.lat));
      final r = c.capital ? 2.6 : (c.hot ? 2.0 : 1.6);
      canvas.drawCircle(pt, r + 1.0, Paint()..color = Colors.white);
      canvas.drawCircle(pt, r, Paint()..color = const Color(0xFF0F766E).withValues(alpha: c.capital ? 0.9 : 0.65));
      final showLabel = camera.scale >= (c.capital ? 1.7 : (c.hot ? 2.3 : 3.0));
      if (showLabel) {
        final tp = TextPainter(
          text: TextSpan(
            text: c.name,
            style: TextStyle(
              fontSize: camera.scale >= 3 ? 10.5 : 9,
              color: const Color(0xFF0F172A).withValues(alpha: 0.82),
              fontWeight: c.capital ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, pt + const Offset(4, -5));
      }
    }

    // 选中标记
    if (selected != null) {
      final pt = toScreen(selected!);
      canvas.drawCircle(pt, 12, Paint()..color = const Color(0x330F766E));
      canvas.drawCircle(pt, 7, Paint()..color = Colors.white);
      canvas.drawCircle(pt, 5, Paint()..color = const Color(0xFFEF4444));
      canvas.drawLine(pt, pt + const Offset(0, 16), Paint()..color = const Color(0xFFEF4444)..strokeWidth = 2);
    }
  }

  @override
  bool shouldRepaint(covariant _PickerPainter oldDelegate) =>
      oldDelegate.camera != camera || oldDelegate.selected != selected || oldDelegate.geo != geo;
}
