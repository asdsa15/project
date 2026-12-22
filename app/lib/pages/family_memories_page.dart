// 家庭共同回忆页（v2.0）：派生内容三分区 —— 「那年今日」「年度家庭地图」「同城今昔」。
// 数据只聚合全家可见的行程 / 回忆 / 相册照片；每段独立空态，整页支持下拉刷新与错误重试。

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/v20_service.dart';
import '../theme/tokens.dart';
import '../widgets/common/app_async_view.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_section_title.dart';

const String _kMemoriesScopeNote = '仅聚合全家可见的行程、回忆与相册照片，私密内容不会出现。';

class FamilyMemoriesPage extends StatefulWidget {
  const FamilyMemoriesPage({
    super.key,
    required this.state,
    this.service,
    this.now,
  });

  final AppState state;

  /// 测试注入；为 null 时用 `state.client` 的 baseUrl/apiKey 新建 [V20Service]。
  final V20Service? service;

  /// 测试注入的当前时间（可选，服务端按 Asia/Shanghai 计算「今天」）。
  final DateTime Function()? now;

  @override
  State<FamilyMemoriesPage> createState() => _FamilyMemoriesPageState();
}

class _FamilyMemoriesPageState extends State<FamilyMemoriesPage> {
  late final V20Service _service;
  V20MemoriesFeed? _feed;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? V20Service.fromClient(widget.state.client);
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      if (_feed == null) _loading = true;
      _error = null;
    });
    try {
      final feed = await _service.getFamilyMemoriesFeed();
      if (!mounted) return;
      setState(() {
        _feed = feed;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final msg = describeV20Error(e, fallback: '加载失败，请稍后重试');
      if (_feed == null) {
        setState(() {
          _loading = false;
          _error = msg;
        });
      } else {
        setState(() => _loading = false);
        _toast('刷新失败：$msg');
      }
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('共同回忆')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: _MemoriesBaseUrlScope(
          baseUrl: _service.baseUrl,
          child: _buildBody(context),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final feed = _feed;
    if (feed == null) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(kGapPage, 16, kGapPage, 32),
        children: [
          AppAsyncView(
            loading: _loading,
            error: _error,
            isEmpty: false,
            onRetry: _loading ? null : _load,
            emptyBuilder: (_) => const SizedBox.shrink(),
            child: const SizedBox.shrink(),
          ),
        ],
      );
    }

    final cs = Theme.of(context).colorScheme;
    return ListView(
      key: const ValueKey('family-memories-list'),
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(kGapPage, kGapItem, kGapPage, 40),
      children: [
        AppCard(
          key: const ValueKey('memories-header'),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(kRadiusControl),
                ),
                child: Icon(Icons.auto_awesome_outlined, color: cs.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '全家的时光切片',
                      style: kSectionTitleStyle.copyWith(color: cs.onSurface),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      feed.date.isNotEmpty
                          ? '今天是 ${feed.date} · 时间旅行由此开始'
                          : '时间旅行由此开始',
                      style: kCaptionStyle.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _kMemoriesScopeNote,
                      style: kCaptionStyle.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),

        // 1. 那年今日
        AppSectionTitle(
          '那年今日',
          trailing: feed.onThisDay.isEmpty
              ? null
              : _countLabel(context, '${feed.onThisDay.length} 条'),
        ),
        if (feed.onThisDay.isEmpty)
          AppCard(
            padding: EdgeInsets.zero,
            child: AppEmptyState(
              key: const ValueKey('memories-on-this-day-empty'),
              compact: true,
              icon: Icons.history_toggle_off_outlined,
              title: '往年的今天还没有故事',
              message: '往年的今天还没有留下记录。这里$_kMemoriesScopeNote',
            ),
          )
        else
          ...feed.onThisDay.asMap().entries.map(
            (entry) => _OnThisDayCard(index: entry.key, item: entry.value),
          ),

        // 2. 年度家庭地图
        AppSectionTitle(
          '年度家庭地图',
          trailing: feed.yearMap.isEmpty
              ? null
              : _countLabel(context, '${feed.yearMap.length} 个年度'),
        ),
        if (feed.yearMap.isEmpty)
          AppCard(
            padding: EdgeInsets.zero,
            child: AppEmptyState(
              key: const ValueKey('memories-year-map-empty'),
              compact: true,
              icon: Icons.map_outlined,
              title: '年度家庭地图还未点亮',
              message: '还没有可绘制的年度足迹。这里$_kMemoriesScopeNote',
            ),
          )
        else
          ...feed.yearMap.asMap().entries.map(
            (entry) => _YearMapCard(index: entry.key, entry: entry.value),
          ),

        // 3. 同城今昔
        AppSectionTitle(
          '同城今昔',
          trailing: feed.sameCityThenNow.isEmpty
              ? null
              : _countLabel(context, '${feed.sameCityThenNow.length} 座城市'),
        ),
        if (feed.sameCityThenNow.isEmpty)
          AppCard(
            padding: EdgeInsets.zero,
            child: AppEmptyState(
              key: const ValueKey('memories-same-city-empty'),
              compact: true,
              icon: Icons.location_city_outlined,
              title: '同城今昔暂无对比',
              message: '还没有重复到访的城市。这里$_kMemoriesScopeNote',
            ),
          )
        else
          ...feed.sameCityThenNow.asMap().entries.map(
            (entry) => _SameCityCard(index: entry.key, entry: entry.value),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 那年今日
// ---------------------------------------------------------------------------

String _kindLabel(String? kind) {
  switch (kind) {
    case 'trip':
      return '行程';
    case 'memory':
      return '回忆';
    case 'photo':
      return '照片';
    default:
      return '记录';
  }
}

IconData _kindIcon(String? kind) {
  switch (kind) {
    case 'trip':
      return Icons.luggage_outlined;
    case 'memory':
      return Icons.auto_stories_outlined;
    case 'photo':
      return Icons.photo_library_outlined;
    default:
      return Icons.place_outlined;
  }
}

String _placeLine(Map<String, dynamic> item) {
  final place = item['place']?.toString().trim() ?? '';
  return place.isNotEmpty ? place : '';
}

class _OnThisDayCard extends StatelessWidget {
  const _OnThisDayCard({required this.index, required this.item});

  final int index;
  final Map<String, dynamic> item;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final year = item['year']?.toString() ?? '—';
    final date = item['date']?.toString() ?? '';
    final kind = item['kind']?.toString();
    final rawTitle = item['title']?.toString().trim() ?? '';
    final title = rawTitle.isEmpty ? _kindLabel(kind) : rawTitle;
    final place = _placeLine(item);
    final content = item['content']?.toString().trim() ?? '';
    final photos = <String>[
      for (final p in (item['photo_urls'] is List ? item['photo_urls'] as List : const <dynamic>[]))
        if (p != null && p.toString().trim().isNotEmpty) p.toString().trim(),
    ];

    return AppCard(
      key: ValueKey('memory-on-this-day-$index'),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 54,
            padding: const EdgeInsets.symmetric(vertical: 7),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(kRadiusControl),
            ),
            child: Column(
              children: [
                Text(
                  year,
                  key: ValueKey('memory-on-this-day-year-$index'),
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    height: 1.15,
                    color: cs.primary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '那年',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _tag(context, _kindLabel(kind), icon: _kindIcon(kind), primary: true),
                    if (date.isNotEmpty) _tag(context, date),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                    color: cs.onSurface,
                  ),
                ),
                if (place.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(
                          Icons.place_outlined,
                          size: 14,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          place,
                          style: kCaptionStyle.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (content.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    content,
                    maxLines: 5,
                    overflow: TextOverflow.ellipsis,
                    style: kCaptionStyle.copyWith(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
                if (photos.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  _PhotoStrip(
                    urls: photos,
                    baseUrl: _baseUrlOf(context),
                    photoKeyPrefix: 'memory-on-this-day-photo-$index',
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _baseUrlOf(BuildContext context) {
  final scope = context.dependOnInheritedWidgetOfExactType<_MemoriesBaseUrlScope>();
  return scope?.baseUrl ?? '';
}

class _MemoriesBaseUrlScope extends InheritedWidget {
  const _MemoriesBaseUrlScope({required this.baseUrl, required super.child});

  final String baseUrl;

  @override
  bool updateShouldNotify(_MemoriesBaseUrlScope oldWidget) =>
      oldWidget.baseUrl != baseUrl;
}

class _PhotoStrip extends StatelessWidget {
  const _PhotoStrip({
    required this.urls,
    required this.baseUrl,
    required this.photoKeyPrefix,
  });

  final List<String> urls;
  final String baseUrl;
  final String photoKeyPrefix;

  String _resolve(String raw) {
    final t = raw.trim();
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    if (baseUrl.isEmpty) return t;
    return t.startsWith('/') ? '$baseUrl$t' : '$baseUrl/$t';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: 84,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: urls.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          final url = _resolve(urls[i]);
          return ClipRRect(
            key: ValueKey('$photoKeyPrefix-$i'),
            borderRadius: BorderRadius.circular(kRadiusControl),
            child: Container(
              width: 112,
              height: 84,
              color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
              child: Image.network(
                url,
                fit: BoxFit.cover,
                // v2.1 P1-B §8 D：112×84 缩略图按显示宽度解码。
                cacheWidth: (112 * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1080).toInt(),
                errorBuilder: (context, error, stackTrace) => Center(
                  child: Icon(
                    Icons.broken_image_outlined,
                    size: 24,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                loadingBuilder: (context, child, progress) {
                  if (progress == null) return child;
                  return Center(
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 年度家庭地图
// ---------------------------------------------------------------------------

class _YearMapCard extends StatelessWidget {
  const _YearMapCard({required this.index, required this.entry});

  final int index;
  final Map<String, dynamic> entry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final year = entry['year']?.toString() ?? '—';
    final cities = <Map<String, dynamic>>[
      for (final c in (entry['cities'] is List ? entry['cities'] as List : const <dynamic>[]))
        if (c is Map) Map<String, dynamic>.from(c),
    ];
    final trips = entry['trips_count'] ?? 0;
    final memories = entry['memories_count'] ?? 0;
    final photos = entry['photos_count'] ?? 0;
    final maxChipWidth = MediaQuery.sizeOf(context).width - 100;

    return AppCard(
      key: ValueKey('memory-year-map-$index'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  '$year 年',
                  key: ValueKey('memory-year-map-year-$index'),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: cs.primary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 2,
                  children: [
                    _stat(context, Icons.luggage_outlined, '行程 $trips'),
                    _stat(context, Icons.auto_stories_outlined, '回忆 $memories'),
                    _stat(context, Icons.photo_library_outlined, '照片 $photos'),
                  ],
                ),
              ),
            ],
          ),
          if (cities.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < cities.length; i++)
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxChipWidth),
                    child: _cityChip(
                      context,
                      cities[i],
                      key: ValueKey('memory-year-map-$index-city-$i'),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _cityChip(
    BuildContext context,
    Map<String, dynamic> city, {
    Key? key,
  }) {
    final cs = Theme.of(context).colorScheme;
    final name = city['city']?.toString().trim() ?? '';
    final count = city['count'] ?? 0;
    final first = city['first_visited']?.toString().trim() ?? '';
    final last = city['last_visited']?.toString().trim() ?? '';
    final String range;
    if (first.isEmpty) {
      range = '';
    } else if (last.isEmpty || last == first) {
      range = '首次 $first';
    } else {
      range = '$first ~ $last';
    }
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: _mutedOf(cs),
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.place_outlined, size: 14, color: cs.primary),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  name.isEmpty ? '未命名城市' : name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '$count 次',
                style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
          if (range.isNotEmpty) ...[
            const SizedBox(height: 2),
            Padding(
              padding: const EdgeInsets.only(left: 18),
              child: Text(
                range,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: kCaptionStyle.copyWith(
                  fontSize: 11,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _stat(BuildContext context, IconData icon, String text) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13, color: cs.onSurfaceVariant),
        const SizedBox(width: 3),
        Text(
          text,
          style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 同城今昔
// ---------------------------------------------------------------------------

class _SameCityCard extends StatelessWidget {
  const _SameCityCard({required this.index, required this.entry});

  final int index;
  final Map<String, dynamic> entry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final city = entry['city']?.toString().trim() ?? '';
    final visits = <Map<String, dynamic>>[
      for (final v in (entry['visits'] is List ? entry['visits'] as List : const <dynamic>[]))
        if (v is Map) Map<String, dynamic>.from(v),
    ];

    return AppCard(
      key: ValueKey('memory-same-city-$index'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.location_city_outlined, size: 20, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  city.isEmpty ? '未命名城市' : city,
                  key: ValueKey('memory-same-city-name-$index'),
                  style: kSectionTitleStyle.copyWith(color: cs.onSurface),
                ),
              ),
              const SizedBox(width: 8),
              _tag(context, '${visits.length} 次到访', primary: true),
            ],
          ),
          for (var i = 0; i < visits.length; i++) ...[
            const SizedBox(height: 10),
            _visitRow(context, visits[i], i),
          ],
        ],
      ),
    );
  }

  Widget _visitRow(BuildContext context, Map<String, dynamic> visit, int i) {
    final cs = Theme.of(context).colorScheme;
    final year = visit['year']?.toString() ?? '—';
    final date = visit['date']?.toString() ?? '';
    final rawTitle = visit['title']?.toString().trim() ?? '';
    final title = rawTitle.isEmpty ? '一次到访' : rawTitle;
    return Row(
      key: ValueKey('memory-same-city-$index-visit-$i'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: cs.primary.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            year,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: cs.primary,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                  color: cs.onSurface,
                ),
              ),
              if (date.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  date,
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 小组件
// ---------------------------------------------------------------------------

Widget _countLabel(BuildContext context, String text) {
  final cs = Theme.of(context).colorScheme;
  return Text(
    text,
    style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
  );
}

Widget _tag(
  BuildContext context,
  String text, {
  IconData? icon,
  bool primary = false,
}) {
  final cs = Theme.of(context).colorScheme;
  final fg = primary ? cs.onPrimaryContainer : cs.onSurfaceVariant;
  final bg = primary ? cs.primaryContainer : _mutedOf(cs);
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 13, color: fg),
          const SizedBox(width: 4),
        ],
        Text(
          text,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            height: 1.3,
            color: fg,
          ),
        ),
      ],
    ),
  );
}

Color _mutedOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? kSurfaceMutedDark : kSurfaceMuted;
