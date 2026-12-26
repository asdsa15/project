// ignore_for_file: deprecated_member_use
// E2 行程准备入口页：行程列表 + 导入车票（预览 / 创建 / 幂等更新）底部弹层。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'trip_import_sheet.dart';
import 'trip_prep_api.dart';
import 'trip_prep_detail_page.dart';
import 'trip_prep_widgets.dart';

/// 行程准备页（根导航在 `features_hub_page.dart` 等处挂载为独立路由）。
class TripPrepPage extends StatefulWidget {
  const TripPrepPage({super.key, required this.state});

  final AppState state;

  @override
  State<TripPrepPage> createState() => _TripPrepPageState();
}

class _TripPrepPageState extends State<TripPrepPage> {
  late final TripPrepApi _api;
  List<Map<String, dynamic>> _trips = const <Map<String, dynamic>>[];
  Object? _error;
  bool _loading = true;
  bool _refreshing = false;
  bool _requestInFlight = false;
  bool _reloadQueued = false;
  bool _modalOpen = false;

  @override
  void initState() {
    super.initState();
    _api = TripPrepApi(widget.state);
    _load();
  }

  Future<void> _load() async {
    if (_requestInFlight) {
      _reloadQueued = true;
      return;
    }
    _requestInFlight = true;
    if (!_loading && mounted) {
      setState(() => _refreshing = true);
    }
    try {
      final res = await _api.listTrips();
      if (mounted) {
        setState(() {
          _trips = asMapList(res['trips']);
          _error = null;
          _loading = false;
          _refreshing = false;
        });
      }
    } catch (e) {
      if (mounted) {
        final hadData = _trips.isNotEmpty;
        setState(() {
          _loading = false;
          _refreshing = false;
          if (!hadData) _error = e;
        });
        if (hadData) {
          showTripPrepSnack(context, describeTripPrepError(e), isError: true);
        }
      }
    } finally {
      _requestInFlight = false;
    }
    if (_reloadQueued && mounted) {
      _reloadQueued = false;
      await _load();
    }
  }

  Future<void> _retryInitial() async {
    if (_requestInFlight) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    await _load();
  }

  Future<void> _openTrip(String tripId) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext routeContext) =>
            TripPrepDetailPage(state: widget.state, tripId: tripId),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _openImport() async {
    if (_modalOpen) return;
    _modalOpen = true;
    try {
      final result = await showTripImportSheet(
        context,
        state: widget.state,
        api: _api,
      );
      if (!mounted || result == null) return;
      final created = asText(result['action']) == 'created';
      showTripPrepSnack(context, created ? '行程已创建，清单已生成' : '同一车票已更新，清单未重复生成');
      await _load();
      if (!mounted) return;
      final tripId = asText(result['trip_id']);
      if (tripId.isNotEmpty) await _openTrip(tripId);
    } finally {
      _modalOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('行程准备'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新',
            onPressed: _loading || _refreshing ? null : () => _load(),
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _openImport,
        icon: const Icon(Icons.add_card_rounded),
        label: const Text('导入车票'),
      ),
      body: Column(
        children: <Widget>[
          if (_refreshing) const LinearProgressIndicator(minHeight: 2),
          Expanded(child: _buildBody(context, cs)),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context, ColorScheme cs) {
    if (_loading && _trips.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircularProgressIndicator(),
            SizedBox(height: 14),
            Text('正在加载行程准备…'),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(
          16,
          14,
          16,
          MediaQuery.paddingOf(context).bottom + 104,
        ),
        children: _buildListChildren(context, cs),
      ),
    );
  }

  List<Widget> _buildListChildren(BuildContext context, ColorScheme cs) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final children = <Widget>[
      const TripPrepInfoBanner(
        icon: Icons.luggage_outlined,
        tone: TripPrepBannerTone.primary,
        title: '行前一件件准备，旅后只分享你选中的',
        bullets: <String>[
          '导入车票或行程号：同一车票重复导入只更新同一条行程，清单按出发前 7 / 3 / 1 天与当天生成。',
          '改期只移动未完成事项的到期日；退票 / 取消先预览，由你明确保留哪些未完成事项，已完成事项始终保留。',
          '返程后从你本人的照片与账本中，按时间窗 + 可信地点线索推荐候选；默认不共享，只有手动「选入分享」的才进入家庭摘要。',
        ],
      ),
      const SizedBox(height: 14),
    ];

    if (_error != null && _trips.isEmpty) {
      children.add(
        TripPrepErrorPanel(
          message: describeTripPrepError(_error!),
          onRetry: _retryInitial,
        ),
      );
      children.add(const SizedBox(height: 12));
    }

    if (_trips.isEmpty) {
      if (_error == null) {
        children.add(
          TripPrepEmptyPanel(
            icon: Icons.luggage_outlined,
            title: '还没有行程准备',
            message: '导入一张车票或输入车票号作为幂等标识，系统会按出发日生成倒计时清单。返程后，还会把同时间窗且地点匹配的照片与消费作为候选，由你决定分享哪些。',
            action: FilledButton.icon(
              onPressed: _openImport,
              icon: const Icon(Icons.add_card_rounded),
              label: const Text('导入车票 / 新建行程'),
            ),
          ),
        );
      }
    } else {
      children.add(
        TripPrepSectionTitle(
          '我的行程',
          subtitle: '只显示你创建的行程，以及共享给你且已确认同行的行程',
          trailing: TripPrepTag('共 ${_trips.length} 条', dense: true),
        ),
      );
      for (final trip in _trips) {
        children.add(_buildTripCard(context, trip, cs, ts));
        children.add(const SizedBox(height: 10));
      }
      children.add(const SizedBox(height: 2));
      children.add(
        Text(
          '私人行程不会出现在他人列表；家庭共享摘要只给已确认同行看已选内容，照片与金额默认不共享。',
          style: ts.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.5,
          ),
        ),
      );
    }
    return children;
  }

  Widget _buildTripCard(
    BuildContext context,
    Map<String, dynamic> trip,
    ColorScheme cs,
    TextTheme ts,
  ) {
    final tripId = asText(trip['trip_id']);
    final owner = asText(trip['role']) == 'owner';
    final counts = asMap(trip['counts']);
    final cancelled = asBool(trip['cancelled']);
    final visibility = asText(trip['visibility'], 'self');
    final family = visibility == 'family';
    final pending = asInt(counts['pending']);
    final completed = asInt(counts['completed']);
    final dropped = asInt(counts['dropped']);
    final total = asInt(counts['tasks_total']);
    final active = pending + completed;
    final selectedPhotos = asInt(counts['selected_photos']);
    final selectedTxns = asInt(counts['selected_transactions']);
    final ticketNo = asText(trip['ticket_no']);
    final progress = active > 0 ? completed / active : 0.0;

    return TripPrepCard(
      padding: const EdgeInsets.all(14),
      onTap: tripId.isEmpty ? null : () => _openTrip(tripId),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Text(
                  tripPlaceLabel(trip),
                  style: ts.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                  ),
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 22,
                color: cs.onSurfaceVariant,
              ),
            ],
          ),
          const SizedBox(height: 5),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.date_range_outlined,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${formatTripDateWeek(trip['start_date'])} → ${formatTripDateWeek(trip['end_date'])}',
                  style: ts.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 5,
            children: <Widget>[
              TripPrepTag(
                owner ? '创建者' : '同行成员',
                icon: owner
                    ? Icons.person_outline_rounded
                    : Icons.group_outlined,
                dense: true,
              ),
              TripPrepTag(
                family ? '家庭共享' : '仅自己',
                icon: family
                    ? Icons.group_outlined
                    : Icons.lock_outline_rounded,
                dense: true,
                color: family
                    ? cs.secondaryContainer
                    : cs.surfaceContainerHighest,
                foreground: family
                    ? cs.onSecondaryContainer
                    : cs.onSurfaceVariant,
              ),
              TripPrepTag(templateLabel(trip['template']), dense: true),
              if (cancelled)
                TripPrepTag(
                  '已退票 / 取消',
                  icon: Icons.event_busy_rounded,
                  dense: true,
                  color: cs.tertiaryContainer,
                  foreground: cs.onTertiaryContainer,
                ),
              if (ticketNo.isNotEmpty) TripPrepTag('车票 $ticketNo', dense: true),
              TripPrepTag(
                '待完成 $pending',
                dense: true,
                color: pending > 0 ? cs.primaryContainer : null,
                foreground: pending > 0 ? cs.onPrimaryContainer : null,
              ),
              TripPrepTag(
                '已完成 $completed',
                dense: true,
                color: completed > 0 ? cs.secondaryContainer : null,
                foreground: completed > 0 ? cs.onSecondaryContainer : null,
              ),
              if (dropped > 0) TripPrepTag('已丢弃 $dropped', dense: true),
              if (selectedPhotos > 0)
                TripPrepTag('分享照片 $selectedPhotos', dense: true),
              if (selectedTxns > 0)
                TripPrepTag('分享消费 $selectedTxns', dense: true),
            ],
          ),
          const SizedBox(height: 10),
          if (total > 0) ...<Widget>[
            if (active > 0) ...<Widget>[
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 5,
                  backgroundColor: cs.surfaceContainerHighest,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '清单进度 $completed / $active 已完成${dropped > 0 ? ' · $dropped 项已丢弃' : ''}',
                      style: ts.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            if (active == 0)
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '清单已无待办 · $dropped 项已丢弃',
                      style: ts.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
          ] else
            Text(
              family ? '共享摘要仅同行可见；照片、金额与私人备注默认不共享。' : '私人行程 · 其他人不可见。',
              style: ts.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          if (!owner) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '你以同行成员身份加入：这里只显示共享摘要与已确认同行的协作清单；改期、退票与旅后整理由创建者操作。',
              style: ts.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
