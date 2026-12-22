// 足迹长图（LifeOS v2.0 / 方案 §3.5 F4.2）：离线可用的足迹分享卡片 + PNG 保存预览。
//
// - 纯本地 Widget 渲染（不加载网络图片、不引入 share_plus），用 RepaintBoundary.toImage
//   生成 PNG 后保存到 getApplicationDocumentsDirectory()，弹窗展示预览与保存路径（可复制）；
// - 长图内容：统计（省/城/国家/停留/里程）+ 自绘省份足迹示意 + 城市墙 + 年份；
// - 自绘地图沿用标准投影与 assets/china_provinces.json，并注明「足迹示意」。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/china_geo.dart';
import '../utils/footprint.dart';
import '../utils/travel_stats.dart';
import 'travel_city_marks.dart';

/// 把 RepaintBoundary 渲染成 PNG 并保存到应用文档目录；失败返回 null / 抛出由调用方兜底。
Future<String?> saveTravelShareCardPng(GlobalKey boundaryKey) async {
  final ctx = boundaryKey.currentContext;
  final obj = ctx?.findRenderObject();
  if (obj is! RenderRepaintBoundary) return null;
  final image = await obj.toImage(pixelRatio: 2.0);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) return null;
    final bytes = data.buffer.asUint8List();
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/lifeos_footprint_${DateTime.now().millisecondsSinceEpoch}.png');
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  } finally {
    image.dispose();
  }
}

/// 足迹分享卡片（离线）：统计 + 省份足迹示意 + 城市墙 + 年份。
class TravelShareCard extends StatelessWidget {
  const TravelShareCard({
    super.key,
    required this.trips,
    required this.marks,
    required this.knownProvinceShortNames,
    this.geo,
  });

  final List<Map<String, dynamic>> trips;
  final TravelCityMarks marks;
  final List<String> knownProvinceShortNames;
  final ChinaGeoData? geo;

  @override
  Widget build(BuildContext context) {
    final summary = summarizeTrips(trips, knownProvinceShortNames);
    final stats = computeTravelStats(trips, knownProvinceShortNames: knownProvinceShortNames);
    final mileage = travelMileageKm(marks.routes);
    final km = mileage <= 0 ? '0' : (mileage >= 100 ? mileage.round().toString() : mileage.toStringAsFixed(1));
    final years = stats.years;
    final yearText = years.isEmpty
        ? '还没有年份记录'
        : (years.length == 1 ? '${years.first} 年' : '${years.last} - ${years.first} 年');
    final litProvinces = summary.litProvinces;
    final provinces = buildProvinceVisitSummaries(trips, knownProvinceShortNames: knownProvinceShortNames);

    Widget stat(String value, String label) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(value, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w900, height: 1.1, color: Color(0xFF1F2937))),
            const SizedBox(height: 2),
            Text(label, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: Color(0xFF6B6252))),
          ],
        );

    return Container(
      key: const ValueKey('travel-share-card'),
      width: 320,
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFFCF9F2), Color(0xFFF3ECDF)],
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              const Expanded(
                child: Text(
                  '我的足迹',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, height: 1.15, color: Color(0xFF1F2937)),
                ),
              ),
              Text(
                yearText,
                style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Color(0xFF6B6252)),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '点亮 ${summary.litProvinceCount} 省 · ${summary.cityCount} 城 · ${summary.tripCount} 段行程',
            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: Color(0xFF6B6252)),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                stat('${summary.litProvinceCount}', '省份'),
                stat('${summary.cityCount}', '城市'),
                stat('${stats.countryCount}', '国家'),
                stat('${stats.totalStayDays}', '停留天'),
                stat(km, '里程 km（估算）'),
              ],
            ),
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
              height: 168,
              child: CustomPaint(
                key: const ValueKey('travel-share-mini-map'),
                painter: _ShareMiniMapPainter(
                  geo: geo,
                  litProvinces: litProvinces,
                  provinces: provinces,
                  pins: marks.pins,
                ),
                child: geo == null
                    ? const Center(
                        child: Text('足迹示意', style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8))),
                      )
                    : null,
              ),
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '足迹示意',
            textAlign: TextAlign.right,
            style: TextStyle(fontSize: 9, fontWeight: FontWeight.w600, color: Color(0xFF94A3B8)),
          ),
          const SizedBox(height: 6),
          if (marks.all.isEmpty)
            const Text(
              '还没有点亮的城市',
              style: TextStyle(fontSize: 11.5, color: Color(0xFF6B6252)),
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 5,
              children: [
                for (final c in marks.all.take(18))
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                      color: travelVisitTypeColor(c.dominantVisitType).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${c.name}${c.visitCount > 1 ? ' ×${c.visitCount}' : ''}',
                      style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFF1F2937)),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: 10),
          Text(
            '由 LifeOS 生成 · 仅包含已记录足迹，不含实时位置与精确坐标\n里程/最远为估算（城市中心球面距离）· 底图 DataV.GeoAtlas 离线简化（仅示意）',
            key: const ValueKey('travel-share-estimate-note'),
            style: const TextStyle(fontSize: 9.5, height: 1.4, fontWeight: FontWeight.w600, color: Color(0xFF94A3B8)),
          ),
        ],
      ),
    );
  }
}

class _ShareMiniMapPainter extends CustomPainter {
  const _ShareMiniMapPainter({
    required this.geo,
    required this.litProvinces,
    required this.provinces,
    required this.pins,
  });

  final ChinaGeoData? geo;
  final Set<String> litProvinces;
  final Map<String, ProvinceVisitSummary> provinces;
  final List<TravelCityMark> pins;

  @override
  void paint(Canvas canvas, Size size) {
    final g = geo;
    if (g == null) return;
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFFF7F2E8));
    for (var i = 0; i < g.provinces.length; i++) {
      final p = g.provinces[i];
      final path = Path()..fillType = PathFillType.evenOdd;
      var hasRing = false;
      for (final poly in p.polys) {
        for (final ring in poly) {
          if (ring.length < 3) continue;
          hasRing = true;
          final first = projectLonLat(ring[0], size);
          path.moveTo(first.dx, first.dy);
          for (var k = 1; k < ring.length; k++) {
            final s = projectLonLat(ring[k], size);
            path.lineTo(s.dx, s.dy);
          }
          path.close();
        }
      }
      if (!hasRing) continue;
      final lit = litProvinces.contains(p.shortName);
      if (lit) {
        final s = provinces[p.shortName];
        final base = travelVisitTypeColor(s?.dominantType ?? kTripVisitTypeDefault);
        canvas.drawPath(path, Paint()..color = base.withValues(alpha: 0.72));
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.6
            ..color = Colors.white.withValues(alpha: 0.7),
        );
      } else {
        canvas.drawPath(path, Paint()..color = i.isEven ? const Color(0xFFF1EADB) : const Color(0xFFEDE4D3));
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.45
            ..color = const Color(0xFFD6C9B2),
        );
      }
    }
    for (final c in pins) {
      final pos = projectLonLat(Offset(c.lng, c.lat), size);
      final color = travelVisitTypeColor(c.dominantVisitType);
      final r = (3.0 + (c.visitCount - 1).clamp(0, 3) * 0.8).toDouble();
      canvas.drawCircle(pos, r + 1.4, Paint()..color = Colors.white);
      canvas.drawCircle(pos, r, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(covariant _ShareMiniMapPainter oldDelegate) =>
      oldDelegate.geo != geo || oldDelegate.pins != pins || oldDelegate.litProvinces != litProvinces;
}

/// 展示足迹长图预览弹窗：卡片预览 + 「保存长图」+ 保存路径（可复制）。
Future<void> showTravelSharePreview(
  BuildContext context, {
  required List<Map<String, dynamic>> trips,
  required TravelCityMarks marks,
  required List<String> knownProvinceShortNames,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => TravelSharePreviewDialog(
      trips: trips,
      marks: marks,
      knownProvinceShortNames: knownProvinceShortNames,
    ),
  );
}

class TravelSharePreviewDialog extends StatefulWidget {
  const TravelSharePreviewDialog({
    super.key,
    required this.trips,
    required this.marks,
    required this.knownProvinceShortNames,
  });

  final List<Map<String, dynamic>> trips;
  final TravelCityMarks marks;
  final List<String> knownProvinceShortNames;

  @override
  State<TravelSharePreviewDialog> createState() => _TravelSharePreviewDialogState();
}

class _TravelSharePreviewDialogState extends State<TravelSharePreviewDialog> {
  final GlobalKey _boundaryKey = GlobalKey();
  ChinaGeoData? _geo;
  String _savedPath = '';
  String _error = '';
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    loadChinaGeoData().then((data) {
      if (mounted) setState(() => _geo = data);
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = '';
    });
    try {
      final path = await saveTravelShareCardPng(_boundaryKey);
      if (!mounted) return;
      if (path == null || path.isEmpty) {
        setState(() {
          _saving = false;
          _error = '生成长图失败，请稍后重试';
        });
        return;
      }
      setState(() {
        _saving = false;
        _savedPath = path;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '当前设备暂不支持保存长图：$e';
      });
    }
  }

  Future<void> _copyPath() async {
    if (_savedPath.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: _savedPath));
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('已复制保存路径')),
        );
      }
    } catch (_) {
      // 剪贴板不可用时不打断预览。
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Dialog(
      key: const ValueKey('travel-share-preview'),
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 336),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '足迹长图',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cs.onSurface),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('travel-share-close'),
                    tooltip: '关闭',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Center(
                child: RepaintBoundary(
                  key: _boundaryKey,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: TravelShareCard(
                      trips: widget.trips,
                      marks: widget.marks,
                      knownProvinceShortNames: widget.knownProvinceShortNames,
                      geo: _geo,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              if (_savedPath.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '已保存到：$_savedPath',
                    key: const ValueKey('travel-share-path'),
                    style: TextStyle(fontSize: 11.5, height: 1.35, color: cs.onSurface),
                  ),
                ),
              if (_error.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    _error,
                    key: const ValueKey('travel-share-error'),
                    style: TextStyle(fontSize: 11.5, color: cs.error),
                  ),
                ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('travel-share-copy-path'),
                      onPressed: _savedPath.isEmpty ? null : _copyPath,
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 40),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                      ),
                      child: const Text('复制路径'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('travel-share-save'),
                      onPressed: _saving ? null : _save,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 40),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                      ),
                      child: _saving
                          ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Text('保存长图'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '长图仅包含已记录的足迹与统计，不会分享实时位置。',
                style: TextStyle(fontSize: 11, height: 1.35, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
