// 城市足迹/照片弹层：点击地图上已点亮或任意城市后从底部弹出。
// 内容：城市名 + 省份 + 点亮状态 → 我的旅行记录（日期/备注/上传照片横滑，可点开大图）
// → 代表图片（联网搜图，带来源标注与降级占位）→ 添加/编辑足迹入口。

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../utils/china_cities.dart';
import '../utils/footprint.dart';
import 'place_photo.dart';
import 'place_services.dart';

const _kTeal = Color(0xFF0F766E);
const _kInk = Color(0xFF0F172A);

/// 在 [state.trips] 中找出属于某个城市的旅行记录（兼容旧数据：省份缺失时按城市名推断）。
List<Map<String, dynamic>> tripsForCity(
  List<Map<String, dynamic>> trips, {
  required String cityName,
  required String provinceShort,
  Iterable<String> knownShortNames = const {},
}) {
  final targetStem = cityStem(cityName);
  final targetProvince = normalizeProvinceName(provinceShort);
  final out = <Map<String, dynamic>>[];
  for (final trip in trips) {
    final name = tripCityName(trip);
    if (name.isEmpty) continue;
    final sameName = name == cityName || cityStem(name) == targetStem;
    if (!sameName) continue;
    final p = tripProvinceShort(trip, knownShortNames: knownShortNames);
    if (targetProvince.isNotEmpty && p.isNotEmpty && p != targetProvince) continue;
    out.add(trip);
  }
  // 最近出行的排前面
  out.sort((a, b) {
    final da = parseIsoDate((a['start_date'] ?? '').toString());
    final db = parseIsoDate((b['start_date'] ?? '').toString());
    if (da == null && db == null) return 0;
    if (da == null) return 1;
    if (db == null) return -1;
    return db.compareTo(da);
  });
  return out;
}

Future<void> showCityFootprintSheet(
  BuildContext context, {
  required AppState state,
  required String cityName,
  String provinceShort = '',
  Iterable<String> knownShortNames = const {},
  VoidCallback? onChanged,
  Future<void> Function()? onAddTrip,
  Future<void> Function(Map<String, dynamic> trip)? onEditTrip,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    barrierColor: const Color(0x660F172A),
    builder: (sheetContext) {
      final maxH = MediaQuery.of(sheetContext).size.height * 0.86;
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: CityFootprintSheet(
          state: state,
          cityName: cityName,
          provinceShort: provinceShort,
          knownShortNames: knownShortNames,
          onChanged: onChanged,
          onAddTrip: onAddTrip,
          onEditTrip: onEditTrip,
        ),
      );
    },
  );
}

class CityFootprintSheet extends StatefulWidget {
  final AppState state;
  final String cityName;
  final String provinceShort;
  final Iterable<String> knownShortNames;
  final VoidCallback? onChanged;
  final Future<void> Function()? onAddTrip;
  final Future<void> Function(Map<String, dynamic> trip)? onEditTrip;

  const CityFootprintSheet({
    super.key,
    required this.state,
    required this.cityName,
    this.provinceShort = '',
    this.knownShortNames = const {},
    this.onChanged,
    this.onAddTrip,
    this.onEditTrip,
  });

  @override
  State<CityFootprintSheet> createState() => _CityFootprintSheetState();
}

class _CityFootprintSheetState extends State<CityFootprintSheet> {
  bool _busy = false;

  Future<void> _add() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onAddTrip?.call();
    } finally {
      if (mounted) setState(() => _busy = false);
      widget.onChanged?.call();
    }
  }

  Future<void> _edit(Map<String, dynamic> trip) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onEditTrip?.call(trip);
    } finally {
      if (mounted) setState(() => _busy = false);
      widget.onChanged?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final trips = tripsForCity(
      widget.state.trips,
      cityName: widget.cityName,
      provinceShort: widget.provinceShort,
      knownShortNames: widget.knownShortNames,
    );
    final lit = trips.isNotEmpty;
    final uploads = <String>[];
    for (final t in trips) {
      for (final u in tripPhotoUrls(t)) {
        if (!uploads.contains(u)) uploads.add(u);
      }
    }
    final provinceLabel = widget.provinceShort.isEmpty ? '未知省份' : widget.provinceShort;
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFFF8FAFC),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 拖动手柄
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 2),
            child: Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(color: const Color(0xFFCBD5E1), borderRadius: BorderRadius.circular(2)),
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 标题行
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: lit
                                ? const [Color(0xFF0F766E), Color(0xFF14B8A6)]
                                : const [Color(0xFF94A3B8), Color(0xFFCBD5E1)],
                          ),
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Icon(lit ? Icons.place_rounded : Icons.add_location_alt_outlined, color: Colors.white, size: 23),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    widget.cityName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: _kInk),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFE2E8F0),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    provinceLabel,
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Color(0xFF475569)),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: lit ? const Color(0xFFD1FAE5) : const Color(0xFFF1F5F9),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    lit ? '已点亮 · ${trips.length} 段旅程' : '未点亮 · 还没有足迹',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: lit ? const Color(0xFF047857) : const Color(0xFF64748B),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.close_rounded, color: Color(0xFF475569)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),

                  // 我的旅行记录
                  _SectionTitle(
                    icon: Icons.luggage_outlined,
                    title: '我的旅行记录',
                    trailing: lit ? '${trips.length} 段' : null,
                  ),
                  const SizedBox(height: 8),
                  if (trips.isEmpty)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Column(
                        children: [
                          const Icon(Icons.flag_outlined, color: Color(0xFF94A3B8), size: 28),
                          const SizedBox(height: 6),
                          Text(
                            '还没有在这里留下足迹，添加一条就会在地图上点亮 ${widget.cityName}',
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 12.5, color: Color(0xFF64748B), height: 1.45),
                          ),
                          const SizedBox(height: 10),
                          FilledButton.icon(
                            onPressed: _busy ? null : _add,
                            style: FilledButton.styleFrom(
                              backgroundColor: _kTeal,
                              foregroundColor: Colors.white,
                              visualDensity: VisualDensity.compact,
                            ),
                            icon: const Icon(Icons.add_location_alt_rounded, size: 17),
                            label: const Text('添加足迹', style: TextStyle(fontWeight: FontWeight.w700)),
                          ),
                        ],
                      ),
                    )
                  else
                    for (final trip in trips) ...[
                      _TripRecordCard(
                        trip: trip,
                        state: widget.state,
                        onEdit: _busy ? null : () => _edit(trip),
                        onViewPhoto: (index) {
                          final urls = tripPhotoUrls(trip);
                          if (urls.isEmpty) return;
                          showTripPhotoViewer(
                            context,
                            urls: urls,
                            client: widget.state.client,
                            initialIndex: index,
                            title: '${tripCityName(trip)} · 旅行照片',
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                    ],

                  // 上传照片集合（横滑）
                  if (uploads.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    _SectionTitle(icon: Icons.photo_library_outlined, title: '你上传的旅行照片', trailing: '${uploads.length} 张'),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 86,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: uploads.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (context, i) {
                          return GestureDetector(
                            onTap: () => showTripPhotoViewer(
                              context,
                              urls: uploads,
                              client: widget.state.client,
                              initialIndex: i,
                              title: '${widget.cityName} · 旅行照片',
                            ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: SizedBox(
                                width: 86,
                                height: 86,
                                child: PlaceImage(url: uploads[i], client: widget.state.client),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],

                  const SizedBox(height: 14),
                  _SectionTitle(
                    icon: Icons.auto_awesome_outlined,
                    title: '城市代表图',
                    trailing: '联网搜图',
                  ),
                  const SizedBox(height: 8),
                  PlacePhotoCard(
                    client: widget.state.client,
                    name: widget.cityName,
                    province: widget.provinceShort,
                    height: 172,
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    '代表图来自公开站点搜索结果，版权归原作者及来源站点所有，仅作城市氛围展示；你的上传照片始终优先显示。',
                    style: TextStyle(fontSize: 10.5, color: Color(0xFF94A3B8), height: 1.4),
                  ),
                  const SizedBox(height: 14),

                  // 底部操作
                  Row(
                    children: [
                      Expanded(
                        child: lit
                            ? OutlinedButton.icon(
                                onPressed: _busy ? null : _add,
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: _kTeal,
                                  side: const BorderSide(color: Color(0xFF99F6E4)),
                                  padding: const EdgeInsets.symmetric(vertical: 11),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                ),
                                icon: const Icon(Icons.add_location_alt_outlined, size: 18),
                                label: Text('再添加一次${widget.cityName}足迹', style: const TextStyle(fontWeight: FontWeight.w700)),
                              )
                            : FilledButton.icon(
                                onPressed: _busy ? null : _add,
                                style: FilledButton.styleFrom(
                                  backgroundColor: _kTeal,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(vertical: 11),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                ),
                                icon: const Icon(Icons.add_location_alt_rounded, size: 18),
                                label: const Text('点亮这里 · 添加足迹', style: TextStyle(fontWeight: FontWeight.w700)),
                              ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? trailing;

  const _SectionTitle({required this.icon, required this.title, this.trailing});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: _kTeal),
        const SizedBox(width: 5),
        Text(title, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: _kInk)),
        const Spacer(),
        if (trailing != null)
          Text(trailing!, style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B), fontWeight: FontWeight.w500)),
      ],
    );
  }
}

class _TripRecordCard extends StatelessWidget {
  final Map<String, dynamic> trip;
  final AppState state;
  final VoidCallback? onEdit;
  final void Function(int index) onViewPhoto;

  const _TripRecordCard({required this.trip, required this.state, this.onEdit, required this.onViewPhoto});

  @override
  Widget build(BuildContext context) {
    final dateText = formatTripDateRange((trip['start_date'] ?? '').toString(), (trip['end_date'] ?? '').toString());
    final notes = (trip['notes'] ?? '').toString().trim();
    final urls = tripPhotoUrls(trip);
    final active = trip['active'] == true || trip['active'] == 1;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: const [BoxShadow(color: Color(0x0A0F172A), blurRadius: 10, offset: Offset(0, 3))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.calendar_month_outlined, size: 14, color: _kTeal),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  dateText,
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155)),
                ),
              ),
              if (active)
                Container(
                  margin: const EdgeInsets.only(right: 4),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(color: const Color(0xFFD1FAE5), borderRadius: BorderRadius.circular(6)),
                  child: const Text('进行中', style: TextStyle(fontSize: 10, color: Color(0xFF047857), fontWeight: FontWeight.w700)),
                ),
              if (onEdit != null)
                InkWell(
                  onTap: onEdit,
                  borderRadius: BorderRadius.circular(8),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    child: Row(
                      children: [
                        Icon(Icons.edit_outlined, size: 14, color: _kTeal),
                        SizedBox(width: 2),
                        Text('编辑', style: TextStyle(fontSize: 12, color: _kTeal, fontWeight: FontWeight.w700)),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          if (notes.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(notes, style: const TextStyle(fontSize: 12.5, color: Color(0xFF475569), height: 1.45)),
          ],
          if (urls.isNotEmpty) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 76,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: urls.length,
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (context, i) => GestureDetector(
                  onTap: () => onViewPhoto(i),
                  child: Stack(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: PlaceImage(url: urls[i], client: state.client, width: 76, height: 76),
                      ),
                      Positioned(
                        right: 4,
                        bottom: 4,
                        child: Container(
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(5)),
                          child: const Icon(Icons.zoom_out_map_rounded, size: 11, color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
