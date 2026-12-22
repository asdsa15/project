// 城记（LifeOS v2.0 / 方案 §3.5 F2.1）：按城市的卡片墙 + 城市故事 + 票根册。
//
// - 卡片墙：封面取该城第一张照片（没有照片时用主题色占位）+ 城市名 + 去过 N 次 /
//   累计停留 X 天 / 最近一次日期 / 省份；支持排序（最近 / 次数）与按出行类型筛选；
// - 票根册：横向长串的票根式卡片（不引入任何新依赖）；
// - 点城市卡片进入城市故事：照片墙 + 次数/停留 + 出行类型 + 交通方式 + 该城行程。

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/footprint.dart';
import '../utils/travel_stats.dart';
import '../widgets/common/common.dart';
import '../widgets/place_photo.dart';
import '../widgets/travel_city_marks.dart';
import '../widgets/trip_editor_sheet.dart' show tripDisplayTitle;

class TravelCityDiaryPage extends StatefulWidget {
  const TravelCityDiaryPage({
    super.key,
    required this.state,
    required this.marks,
    this.initialCityKey,
  });

  final AppState state;
  final TravelCityMarks marks;
  final String? initialCityKey;

  @override
  State<TravelCityDiaryPage> createState() => _TravelCityDiaryPageState();
}

class _TravelCityDiaryPageState extends State<TravelCityDiaryPage> {
  String? _selectedKey;
  String _sort = 'recent'; // recent | count
  String _style = 'wall'; // wall | ticket
  String _filterType = ''; // '' = 全部

  @override
  void initState() {
    super.initState();
    _selectedKey = widget.initialCityKey;
  }

  List<TravelCityMark> get _cities {
    final list = <TravelCityMark>[];
    for (final c in widget.marks.all) {
      if (_filterType.isNotEmpty && !c.trips.any((t) => tripVisitTypeOf(t) == _filterType)) continue;
      list.add(c);
    }
    DateTime? latest(TravelCityMark c) => c.latestDate ?? c.firstDate;
    list.sort((a, b) {
      if (_sort == 'count') {
        final byCount = b.visitCount.compareTo(a.visitCount);
        if (byCount != 0) return byCount;
        final byStay = b.stayDays.compareTo(a.stayDays);
        if (byStay != 0) return byStay;
      } else {
        final da = latest(a), db = latest(b);
        if (da != null && db != null) {
          final c = db.compareTo(da);
          if (c != 0) return c;
        } else if (da == null && db != null) {
          return 1;
        } else if (da != null && db == null) {
          return -1;
        }
        final byCount = b.visitCount.compareTo(a.visitCount);
        if (byCount != 0) return byCount;
      }
      return a.name.compareTo(b.name);
    });
    return list;
  }

  String _fmtDate(DateTime? d) =>
      d == null ? '日期待补' : '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Color _typeColor(String type) => travelVisitTypeColor(type);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    TravelCityMark? selected;
    if (_selectedKey != null) {
      for (final c in widget.marks.all) {
        if (c.key == _selectedKey) {
          selected = c;
          break;
        }
      }
    }
    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        backgroundColor: cs.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(
          selected == null ? '城记' : '城记 · ${selected.name}',
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
        ),
      ),
      body: SafeArea(
        top: false,
        child: selected == null ? _buildWall(context) : _buildStory(context, selected),
      ),
    );
  }

  Widget _buildWall(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final cities = _cities;
    return Column(
      key: const ValueKey('travel-city-diary'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 38,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [
              _chip(
                key: const ValueKey('travel-city-diary-sort-recent'),
                label: '最近',
                selected: _sort == 'recent',
                onTap: () => setState(() => _sort = 'recent'),
              ),
              const SizedBox(width: 6),
              _chip(
                key: const ValueKey('travel-city-diary-sort-count'),
                label: '次数',
                selected: _sort == 'count',
                onTap: () => setState(() => _sort = 'count'),
              ),
              const SizedBox(width: 10),
              _chip(
                key: const ValueKey('travel-city-diary-style-wall'),
                label: '卡片墙',
                selected: _style == 'wall',
                onTap: () => setState(() => _style = 'wall'),
              ),
              const SizedBox(width: 6),
              _chip(
                key: const ValueKey('travel-city-diary-style-ticket'),
                label: '票根册',
                selected: _style == 'ticket',
                onTap: () => setState(() => _style = 'ticket'),
              ),
            ],
          ),
        ),
        const SizedBox(height: 4),
        SizedBox(
          height: 36,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [
              _chip(
                key: const ValueKey('travel-city-diary-filter-all'),
                label: '全部',
                selected: _filterType.isEmpty,
                onTap: () => setState(() => _filterType = ''),
              ),
              for (final type in kTripVisitTypes) ...[
                const SizedBox(width: 6),
                _chip(
                  key: ValueKey('travel-city-diary-filter-$type'),
                  label: visitTypeLabel(type),
                  selected: _filterType == type,
                  dotColor: _typeColor(type),
                  onTap: () => setState(() => _filterType = _filterType == type ? '' : type),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: cities.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      '还没有可写成城记的城市\n去过的城市会在这里排成一面卡片墙',
                      key: const ValueKey('travel-city-diary-empty'),
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              : _style == 'ticket'
                  ? _buildTickets(context, cities)
                  : _buildCards(context, cities),
        ),
      ],
    );
  }

  Widget _chip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    Color? dotColor,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ChoiceChip(
      key: key,
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dotColor != null) ...[
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
            ),
            const SizedBox(width: 4),
          ],
          Text(label),
        ],
      ),
      selected: selected,
      onSelected: (_) => onTap(),
      showCheckmark: false,
      visualDensity: const VisualDensity(horizontal: -4, vertical: -4),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      labelStyle: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: selected ? cs.onPrimary : cs.onSurfaceVariant),
      selectedColor: cs.primary,
      backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
      side: BorderSide.none,
    );
  }

  Widget _buildCards(BuildContext context, List<TravelCityMark> cities) {
    final cs = Theme.of(context).colorScheme;
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: 0.82,
      ),
      itemCount: cities.length,
      itemBuilder: (context, index) {
        final city = cities[index];
        final cover = city.photos.isNotEmpty ? city.photos.first : '';
        return Material(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(18),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey('travel-city-diary-card-${city.key}'),
            onTap: () => setState(() => _selectedKey = city.key),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: cover.isNotEmpty
                      ? PlaceImage(url: cover, client: widget.state.client, fit: BoxFit.cover)
                      : DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [
                                _typeColor(city.dominantVisitType).withValues(alpha: 0.85),
                                _typeColor(city.dominantVisitType).withValues(alpha: 0.45),
                              ],
                            ),
                          ),
                          child: Center(
                            child: Text(
                              city.name.isEmpty ? '?' : city.name.characters.first,
                              style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: Colors.white),
                            ),
                          ),
                        ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(9, 7, 9, 9),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _typeColor(city.dominantVisitType),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              city.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: cs.onSurface),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${city.province.isEmpty ? '足迹' : city.province} · 去过 ${city.visitCount} 次',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        '最近 ${_fmtDate(city.latestDate)}${city.stayDays > 0 ? ' · 停留 ${city.stayDays} 天' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 票根册：横向长串的票根式卡片（左侧色条 + 虚线撕口 + 城市 / 次数 / 日期）。
  Widget _buildTickets(BuildContext context, List<TravelCityMark> cities) {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      key: const ValueKey('travel-city-diary-ticket-mode'),
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        for (final city in cities)
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: GestureDetector(
              key: ValueKey('travel-city-diary-ticket-${city.key}'),
              onTap: () => setState(() => _selectedKey = city.key),
              child: Container(
                width: 210,
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLowest,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 10, offset: const Offset(0, 4)),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      width: 10,
                      decoration: BoxDecoration(
                        color: _typeColor(city.dominantVisitType),
                        borderRadius: const BorderRadius.horizontal(left: Radius.circular(15)),
                      ),
                    ),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'CITY TICKET · ${city.province.isEmpty ? '足迹' : city.province}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, letterSpacing: 0.4, color: cs.onSurfaceVariant),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              city.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: cs.onSurface),
                            ),
                            const SizedBox(height: 6),
                            Divider(height: 1, thickness: 1, color: cs.outlineVariant.withValues(alpha: 0.7)),
                            const SizedBox(height: 6),
                            Text(
                              '去过 ${city.visitCount} 次 · 停留 ${city.stayDays} 天',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.onSurface),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '最近 ${_fmtDate(city.latestDate)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                            ),
                            const Spacer(),
                            Text(
                              visitTypeLabel(city.dominantVisitType),
                              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: _typeColor(city.dominantVisitType)),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildStory(BuildContext context, TravelCityMark city) {
    final cs = Theme.of(context).colorScheme;
    final photos = city.photos;
    final types = city.visitTypes.isEmpty ? <String>[kTripVisitTypeDefault] : city.visitTypes;
    final modes = city.transportModes.isEmpty ? <String>[kTripTransportModeDefault] : city.transportModes;
    return ListView(
      key: const ValueKey('travel-city-diary-story'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [
        Row(
          children: [
            TextButton.icon(
              key: const ValueKey('travel-city-diary-story-back'),
              onPressed: () => setState(() => _selectedKey = null),
              icon: const Icon(Icons.grid_view_rounded, size: 16),
              label: const Text('全部城记'),
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            ),
          ],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '城市故事 · ${city.province.isEmpty ? '足迹' : city.province}',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: cs.primary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    city.name,
                    key: const ValueKey('travel-city-diary-story-name'),
                    style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, height: 1.2, color: cs.onSurface),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '去过 ${city.visitCount} 次 · 累计停留 ${city.stayDays} 天 · 最近 ${_fmtDate(city.latestDate)}',
                    key: const ValueKey('travel-city-diary-story-summary'),
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final type in types)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: _typeColor(type).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  visitTypeLabel(type),
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: _typeColor(type)),
                ),
              ),
            for (final mode in modes)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '交通：${transportModeLabel(mode)}',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                ),
              ),
          ],
        ),
        if (photos.isNotEmpty) ...[
          const SizedBox(height: 12),
          SizedBox(
            height: 132,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: photos.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (_, i) => ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: SizedBox(
                  width: 160,
                  height: 132,
                  child: PlaceImage(url: photos[i], client: widget.state.client, fit: BoxFit.cover),
                ),
              ),
            ),
          ),
        ],
        const SizedBox(height: 14),
        Text(
          '这里的 ${city.tripCount} 段行程',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: cs.onSurface),
        ),
        const SizedBox(height: 8),
        for (final trip in city.trips)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: AppCard(
              padding: const EdgeInsets.all(kGapCard + 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tripDisplayTitle(trip),
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: cs.onSurface),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${formatTripDateRange((trip['start_date'] ?? '').toString(), (trip['end_date'] ?? '').toString())} · '
                    '${visitTypeLabel(tripVisitTypeOf(trip))} · ${transportModeLabel(tripTransportModeOf(trip))} · 停留 ${tripStayDays(trip)} 天',
                    style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
