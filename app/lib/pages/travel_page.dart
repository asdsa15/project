// 足迹独立页（LifeOS 1.4.7 / 方案 §5 足迹重做）。
//
// 页面结构（自上而下）：
// 1. 统计条：一行 56dp —— 点亮省份 / 城市 / 行程数 + 进度环；
// 2. 地图卡 [TravelMapCard]：只展示已点亮省份与城市（未点亮不画点、不画标签），
//    右上角 `?` 帮助；点击已点亮城市 → 底部城市足迹弹层（行程 + 照片）；
// 3. 时间轴：按年份分组，行程卡 = 城市 · 起止日期 · 照片缩略图 · 同行人 · 备注。
//
// 空态：AppEmptyState + 主按钮「点亮第一座城市」（此时不显示 FAB，保证页面只有一个主操作）。
// 非空：右下角唯一 FAB「点亮城市」→ 全屏编辑器 [showTravelEditor]（唯一录入路径）；
//       点击行程卡同样进入全屏编辑器（编辑沿用同一路径）。

import 'package:flutter/material.dart';

import '../data/china_region_tree.dart';
import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/footprint.dart';
import '../widgets/common/common.dart';
import '../widgets/place_city_sheet.dart';
import '../widgets/place_photo.dart';
import '../widgets/place_services.dart';
import '../widgets/travel_map_view.dart';
import '../widgets/trip_editor_sheet.dart';

/// 34 个省级单位的简称（与离线底图一致），用于统计「点亮省份 N/34」与省份归一。
final List<String> kTravelKnownProvinceShortNames = List<String>.unmodifiable(
  ChinaRegionTree.instance.provinces.map((p) => regionShortName(p.name)),
);

/// 足迹独立页：统计条 + 地图卡 + 按年时间轴；唯一录入路径是全屏编辑器。
class TravelPage extends StatefulWidget {
  const TravelPage({super.key, required this.state});

  final AppState state;

  @override
  State<TravelPage> createState() => _TravelPageState();
}

class _TravelPageState extends State<TravelPage> {
  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onStateChanged);
  }

  @override
  void didUpdateWidget(covariant TravelPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (mounted) setState(() {});
  }

  /// 唯一的录入 / 编辑入口：全屏编辑器（新增与编辑同一条路径）。
  Future<void> _openEditor({Map<String, dynamic>? existing}) async {
    await showTravelEditor(context, widget.state, existing: existing);
    if (mounted) setState(() {});
  }

  /// 点击地图上的已点亮城市：底部弹层展示该城市的行程与照片，可继续新增 / 编辑。
  Future<void> _openCity(String cityName, String province, List<Map<String, dynamic>> trips) async {
    await showCityFootprintSheet(
      context,
      state: widget.state,
      cityName: cityName,
      provinceShort: province,
      knownShortNames: kTravelKnownProvinceShortNames,
      onChanged: () {
        if (mounted) setState(() {});
      },
      onAddTrip: () async {
        if (!mounted) return;
        await _openEditor();
      },
      onEditTrip: (trip) async {
        if (!mounted) return;
        await _openEditor(existing: trip);
      },
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final trips = widget.state.trips;
    final summary = summarizeTrips(trips, kTravelKnownProvinceShortNames);
    final hasTrips = trips.isNotEmpty;
    final groups = _groupTripsByYear(trips);
    final client = widget.state.client;

    return Scaffold(
      appBar: AppBar(title: const Text('足迹')),
      floatingActionButton: hasTrips
          ? FloatingActionButton.extended(
              key: const ValueKey('travel-fab'),
              onPressed: () => _openEditor(),
              icon: const Icon(Icons.add_location_alt_outlined),
              label: const Text('点亮城市'),
            )
          : null,
      body: SafeArea(
        top: false,
        child: ListView(
          padding: EdgeInsets.fromLTRB(kGapPage + 4, kGapItem, kGapPage + 4, hasTrips ? 104 : 32),
          children: [
            _TravelStatsBar(summary: summary),
            const SizedBox(height: kGapPage),
            if (!hasTrips)
              Padding(
                padding: const EdgeInsets.only(top: 24),
                child: AppCard(
                  padding: const EdgeInsets.symmetric(horizontal: kGapCard, vertical: 24),
                  child: AppEmptyState(
                    key: const ValueKey('travel-empty'),
                    icon: Icons.explore_outlined,
                    title: '还没有点亮任何城市',
                    message: '去过的地方，值得一张会发光的地图。从最近的一次出发开始吧。',
                    actionLabel: '点亮第一座城市',
                    onAction: () => _openEditor(),
                  ),
                ),
              )
            else ...[
              TravelMapCard(
                key: const ValueKey('travel-map-card'),
                trips: trips,
                onCityTap: _openCity,
                height: 240,
              ),
              const SizedBox(height: kGapPage + 2),
              for (final group in groups) _buildYearGroup(context, group, client),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildYearGroup(BuildContext context, _TripYearGroup group, LifeOsApiClient client) {
    final cs = Theme.of(context).colorScheme;
    final label = group.year == 0 ? '日期待补' : '${group.year} 年';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, right: 2, top: 4, bottom: 8),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 16,
                decoration: BoxDecoration(color: cs.primary, borderRadius: BorderRadius.circular(2)),
              ),
              const SizedBox(width: 8),
              Text(
                label,
                style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: cs.onSurface),
              ),
              const SizedBox(width: 8),
              Text(
                '${group.trips.length} 段行程',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        for (var i = 0; i < group.trips.length; i++)
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 20,
                  child: Column(
                    children: [
                      const SizedBox(height: 20),
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: cs.primary,
                          border: Border.all(color: cs.primaryContainer, width: 2),
                        ),
                      ),
                      Expanded(
                        child: Container(
                          width: 1.5,
                          color: i == group.trips.length - 1
                              ? Colors.transparent
                              : cs.outlineVariant.withValues(alpha: 0.7),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 6, bottom: kGapItem + 2),
                    child: _TravelTripCard(
                      trip: group.trips[i],
                      client: client,
                      onEdit: () => _openEditor(existing: group.trips[i]),
                    ),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 4),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 数据分组（纯函数）
// ---------------------------------------------------------------------------

class _TripYearGroup {
  const _TripYearGroup(this.year, this.trips);

  /// 0 表示没有合法开始日期的旧记录（排在最后）。
  final int year;
  final List<Map<String, dynamic>> trips;
}

List<_TripYearGroup> _groupTripsByYear(List<Map<String, dynamic>> trips) {
  final buckets = <int, List<Map<String, dynamic>>>{};
  for (final trip in trips) {
    final d = parseIsoDate((trip['start_date'] ?? '').toString());
    buckets.putIfAbsent(d?.year ?? 0, () => <Map<String, dynamic>>[]).add(trip);
  }
  final years = buckets.keys.toList()
    ..sort((a, b) {
      if (a == 0) return 1;
      if (b == 0) return -1;
      return b.compareTo(a);
    });
  return [
    for (final year in years)
      _TripYearGroup(
        year,
        buckets[year]!
          ..sort((a, b) {
            final sa = (a['start_date'] ?? '').toString();
            final sb = (b['start_date'] ?? '').toString();
            final byStart = sb.compareTo(sa);
            if (byStart != 0) return byStart;
            final ea = (a['end_date'] ?? '').toString();
            final eb = (b['end_date'] ?? '').toString();
            return eb.compareTo(ea);
          }),
      ),
  ];
}

// ---------------------------------------------------------------------------
// 统计条（56dp）
// ---------------------------------------------------------------------------

class _TravelStatsBar extends StatelessWidget {
  const _TravelStatsBar({required this.summary});

  final FootprintSummary summary;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final total = summary.totalProvinces > 0 ? summary.totalProvinces : 34;
    final ratio = (total > 0 ? summary.litProvinceCount / total : 0.0).clamp(0.0, 1.0).toDouble();
    final percent = (ratio * 100).round();
    return SizedBox(
      height: 56,
      child: AppCard(
        key: const ValueKey('travel-stats'),
        padding: const EdgeInsets.symmetric(horizontal: kGapCard + 2),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Expanded(
                    child: _StatItem(
                      value: '${summary.litProvinceCount}',
                      suffix: '/$total',
                      label: '点亮省份',
                    ),
                  ),
                  _StatDivider(color: cs.outlineVariant.withValues(alpha: 0.55)),
                  Expanded(
                    child: _StatItem(value: '${summary.cityCount}', suffix: '座', label: '城市'),
                  ),
                  _StatDivider(color: cs.outlineVariant.withValues(alpha: 0.55)),
                  Expanded(
                    child: _StatItem(value: '${summary.tripCount}', suffix: '段', label: '行程'),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 36,
              height: 36,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  SizedBox.expand(
                    child: CircularProgressIndicator(
                      value: ratio,
                      strokeWidth: 4,
                      strokeCap: StrokeCap.round,
                      backgroundColor: cs.primary.withValues(alpha: 0.14),
                      valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                    ),
                  ),
                  Text(
                    '$percent%',
                    style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: cs.primary),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatDivider extends StatelessWidget {
  const _StatDivider({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 22,
      margin: const EdgeInsets.symmetric(horizontal: 6),
      color: color,
    );
  }
}

class _StatItem extends StatelessWidget {
  const _StatItem({required this.value, required this.suffix, required this.label});

  final String value;
  final String suffix;
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                value,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, height: 1.15, color: cs.onSurface),
              ),
              const SizedBox(width: 1),
              Text(
                suffix,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 10.5, height: 1.2, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 行程卡
// ---------------------------------------------------------------------------

class _TravelTripCard extends StatelessWidget {
  const _TravelTripCard({required this.trip, required this.client, required this.onEdit});

  final Map<String, dynamic> trip;
  final LifeOsApiClient client;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final city = tripCityName(trip);
    final province = tripProvinceShort(trip, knownShortNames: kTravelKnownProvinceShortNames);
    final meta = decodeTripNotes((trip['notes'] ?? '').toString());
    final title = tripDisplayTitle(trip);
    final dateText = formatTripDateRange(
      (trip['start_date'] ?? '').toString(),
      (trip['end_date'] ?? '').toString(),
    );
    final companions = meta.companions.trim();
    final notes = meta.notes.trim();
    final photos = tripPhotoUrls(trip);
    final place = city.isEmpty ? province : (province.isEmpty || province == city ? city : '$city · $province');

    return AppCard(
      key: ValueKey('travel-trip-${trip['id'] ?? title}'),
      onTap: onEdit,
      padding: const EdgeInsets.all(kGapCard + 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.3, color: cs.onSurface),
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.location_on_outlined, size: 14, color: cs.primary),
              ),
              const SizedBox(width: 3),
              Expanded(
                child: Text(
                  place.isEmpty ? dateText : '$place · $dateText',
                  style: TextStyle(fontSize: 12.5, height: 1.35, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
          if (companions.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.group_outlined, size: 14, color: cs.onSurfaceVariant),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '同行：$companions',
                    style: TextStyle(fontSize: 12.5, height: 1.35, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ],
          if (photos.isNotEmpty) ...[
            const SizedBox(height: 10),
            SizedBox(
              height: 58,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                physics: const ClampingScrollPhysics(),
                itemCount: photos.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, i) => SizedBox(
                  width: 76,
                  height: 58,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: PlaceImage(url: photos[i], client: client, fit: BoxFit.cover),
                  ),
                ),
              ),
            ),
          ],
          if (notes.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              notes,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, height: 1.45, color: cs.onSurface),
            ),
          ],
        ],
      ),
    );
  }
}
