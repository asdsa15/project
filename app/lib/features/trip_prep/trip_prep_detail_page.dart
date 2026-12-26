// ignore_for_file: deprecated_member_use
// E2 行程准备详情：行前清单、改期/退票、旅后整理（照片/消费候选）与家庭摘要预览。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'trip_cancel_sheet.dart';
import 'trip_prep_api.dart';
import 'trip_prep_widgets.dart';
import 'trip_reschedule_sheet.dart';

const Widget _buttonSpinner = SizedBox(
  width: 16,
  height: 16,
  child: CircularProgressIndicator(strokeWidth: 2),
);

class TripPrepDetailPage extends StatefulWidget {
  const TripPrepDetailPage({
    super.key,
    required this.state,
    required this.tripId,
  });

  final AppState state;
  final String tripId;

  @override
  State<TripPrepDetailPage> createState() => _TripPrepDetailPageState();
}

class _TripPrepDetailPageState extends State<TripPrepDetailPage>
    with SingleTickerProviderStateMixin {
  late final TripPrepApi _api;
  late final TabController _tabs;

  Map<String, dynamic>? _detail;
  Map<String, dynamic>? _familyPreview;
  Map<String, dynamic>? _candidates;
  Object? _loadError;
  Object? _familyError;
  Object? _candidatesError;
  bool _loading = true;
  bool _refreshing = false;
  bool _requestInFlight = false;
  bool _reloadQueued = false;
  bool _modalOpen = false;
  final Set<String> _taskBusy = <String>{};
  final Set<String> _selectionBusy = <String>{};
  final Map<String, Map<String, dynamic>> _unsharedLocally =
      <String, Map<String, dynamic>>{};

  bool get _isOwner => asText(_detail?['role']) == 'owner';

  @override
  void initState() {
    super.initState();
    _api = TripPrepApi(widget.state);
    _tabs = TabController(length: 4, vsync: this);
    _load();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  /// 刷新详情、家庭摘要与（创建者）旅后候选。已有数据时静默重载；失败只提示、不清空旧数据。
  Future<void> _load() async {
    if (_requestInFlight) {
      _reloadQueued = true;
      return;
    }
    _requestInFlight = true;
    if (_detail != null && mounted) {
      setState(() => _refreshing = true);
    }
    try {
      final detail = await _api.getDetail(widget.tripId);
      Map<String, dynamic>? family;
      Object? familyError;
      try {
        family = await _api.familyPreview(widget.tripId);
      } catch (e) {
        familyError = e;
      }
      Map<String, dynamic>? candidates;
      Object? candidatesError;
      if (asText(detail['role']) == 'owner') {
        try {
          candidates = await _api.candidates(widget.tripId);
        } catch (e) {
          candidatesError = e;
        }
      }
      if (mounted) {
        if (candidates != null) {
          final serverIds = <String>{
            ...asMapList(candidates['photos'])
                .map((p) => asText(p['candidate_id'])),
            ...asMapList(candidates['transactions'])
                .map((t) => asText(t['candidate_id'])),
          };
          _unsharedLocally.removeWhere(
            (String id, Map<String, dynamic> _) => serverIds.contains(id),
          );
        }
        setState(() {
          _detail = detail;
          _familyPreview = family;
          _familyError = familyError;
          _candidates = candidates;
          _candidatesError = candidatesError;
          _loadError = null;
          _loading = false;
          _refreshing = false;
        });
      }
    } catch (e) {
      if (mounted) {
        final hadData = _detail != null;
        setState(() {
          _loading = false;
          _refreshing = false;
          if (!hadData) _loadError = e;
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

  Future<void> _retryInitialLoad() async {
    if (_requestInFlight) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    await _load();
  }

  Future<void> _openReschedule() async {
    final detail = _detail;
    if (detail == null || _modalOpen) return;
    final trip = asMap(detail['trip']);
    _modalOpen = true;
    try {
      final result = await showTripRescheduleSheet(
        context,
        api: _api,
        tripId: widget.tripId,
        initialDeparture: asText(trip['start_date']),
        initialReturn: asText(trip['end_date']),
      );
      if (!mounted || result == null) return;
      final counts = asMap(result['counts']);
      showTripPrepSnack(
        context,
        '改期已应用：移动 ${asInt(counts['pending_moving'])} 项待办到期日，${asInt(counts['completed_untouched'])} 项已完成保持不动',
      );
      await _load();
    } finally {
      _modalOpen = false;
    }
  }

  Future<void> _openCancel() async {
    if (_detail == null || _modalOpen) return;
    _modalOpen = true;
    try {
      final result = await showTripCancelSheet(
        context,
        api: _api,
        tripId: widget.tripId,
      );
      if (!mounted || result == null) return;
      final newly = result['newly_dropped_ids'];
      final droppedCount = newly is List ? newly.length : 0;
      final retained = result['retained_completed_ids'];
      final retainedCount = retained is List ? retained.length : 0;
      showTripPrepSnack(
        context,
        droppedCount > 0
            ? '已应用退票/取消：丢弃 $droppedCount 项未完成事项，$retainedCount 项已完成全部保留'
            : '已应用退票/取消：未完成事项已按你的选择保留，$retainedCount 项已完成全部保留',
      );
      await _load();
    } finally {
      _modalOpen = false;
    }
  }

  Future<void> _toggleTask(Map<String, dynamic> task) async {
    final id = asText(task['id']);
    if (id.isEmpty || _taskBusy.contains(id)) return;
    final wasCompleted = asText(task['status']) == 'completed';
    final target = !wasCompleted;
    setState(() => _taskBusy.add(id));
    try {
      await _api.toggleTask(widget.tripId, id, completed: target);
      if (!mounted) return;
      await _load();
      if (!mounted) return;
      final title = asText(task['title'], '准备事项');
      showTripPrepSnack(
        context,
        target ? '已完成：$title' : '已恢复为待办：$title（到期日按当前出发日重算）',
      );
    } catch (e) {
      if (mounted) {
        showTripPrepSnack(context, describeTripPrepError(e), isError: true);
      }
    } finally {
      if (mounted) {
        setState(() => _taskBusy.remove(id));
      } else {
        _taskBusy.remove(id);
      }
    }
  }

  Future<void> _setShared(
    Map<String, dynamic> candidate, {
    required bool share,
  }) async {
    final id = asText(candidate['candidate_id']);
    if (id.isEmpty || _selectionBusy.contains(id)) return;
    final isPhoto = asText(candidate['kind']) == 'photo';
    setState(() => _selectionBusy.add(id));
    try {
      if (share) {
        await _api.selectCandidates(widget.tripId, <String>[id]);
        _unsharedLocally.remove(id);
      } else {
        await _api.unselectCandidates(widget.tripId, <String>[id]);
        _unsharedLocally[id] = candidate;
      }
      if (!mounted) return;
      await _load();
      if (!mounted) return;
      showTripPrepSnack(
        context,
        share
            ? '已选入分享（仅该项）'
            : (isPhoto ? '已取消分享：原始照片仍保留，推荐列表不再展示' : '已取消分享：原账目仍保留，已解除行程关联'),
      );
    } catch (e) {
      if (mounted) {
        showTripPrepSnack(context, describeTripPrepError(e), isError: true);
      }
    } finally {
      if (mounted) {
        setState(() => _selectionBusy.remove(id));
      } else {
        _selectionBusy.remove(id);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // 页面骨架
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final detail = _detail;
    final title = detail == null
        ? '行程准备'
        : tripTitleLabel(asMap(detail['trip']));
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ts.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (detail != null)
              Text(
                _roleLine(detail),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ts.labelSmall?.copyWith(color: cs.onSurfaceVariant),
              ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新',
            onPressed: _loading || _refreshing ? null : () => _load(),
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(50),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TabBar(
                controller: _tabs,
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                tabs: const <Widget>[
                  Tab(text: '清单'),
                  Tab(text: '改期退票'),
                  Tab(text: '旅后整理'),
                  Tab(text: '家庭预览'),
                ],
              ),
              if (_refreshing)
                const LinearProgressIndicator(minHeight: 2)
              else
                const SizedBox(height: 2),
            ],
          ),
        ),
      ),
      body: _buildBody(context),
    );
  }

  String _roleLine(Map<String, dynamic> detail) {
    final trip = asMap(detail['trip']);
    final role = asText(detail['role']) == 'owner' ? '创建者' : '同行成员';
    return '$role · ${visibilityLabel(asText(trip['visibility'], 'self'))}';
  }

  Widget _buildBody(BuildContext context) {
    final detail = _detail;
    if (_loading && detail == null) {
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
    if (_loadError != null && detail == null) {
      return RefreshIndicator(
        onRefresh: _retryInitialLoad,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 30, 16, 30),
          children: <Widget>[
            TripPrepErrorPanel(
              message: describeTripPrepError(_loadError!),
              onRetry: _retryInitialLoad,
            ),
          ],
        ),
      );
    }
    if (detail == null) {
      return const Center(child: Text('暂无行程数据，请下拉刷新重试。'));
    }
    return TabBarView(
      controller: _tabs,
      children: <Widget>[
        _buildChecklistTab(context, detail),
        _buildManageTab(context, detail),
        _buildPostTripTab(context),
        _buildFamilyTab(context),
      ],
    );
  }

  List<Widget> _withGaps(List<Widget> items, {double gap = 12}) {
    final out = <Widget>[];
    for (var i = 0; i < items.length; i++) {
      if (i > 0) out.add(SizedBox(height: gap));
      out.add(items[i]);
    }
    return out;
  }

  Widget _scrollTab(
    BuildContext context, {
    double gap = 12,
    required List<Widget> children,
  }) {
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(
          16,
          14,
          16,
          MediaQuery.paddingOf(context).bottom + 28,
        ),
        children: _withGaps(children, gap: gap),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 共用：行程头部卡
  // ---------------------------------------------------------------------------

  Widget _buildHeaderCard(BuildContext context, Map<String, dynamic> detail) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final trip = asMap(detail['trip']);
    final prep = asMap(detail['prep']);
    final counts = asMap(detail['counts']);
    final participants = asMapList(detail['participants']);
    final owner = asText(detail['role']) == 'owner';
    final visibility = asText(trip['visibility'], 'self');
    final family = visibility == 'family';
    final selectedPhotos = asInt(counts['selected_photos']);
    final selectedTxns = asInt(counts['selected_transactions']);
    final droppedCount = asInt(counts['dropped']);
    final template = templateLabel(prep['template']);
    final ticket = owner ? asText(prep['ticket_no']) : '';
    final sub = ticket.isEmpty ? template : '$template · 车票 $ticket';
    final participantNames = <String>[
      for (final p in participants)
        '${asText(p['name'], '成员')}${asText(p['role']) == 'owner' ? '（创建者）' : ''}',
    ];

    return TripPrepCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(
                  Icons.route_rounded,
                  size: 24,
                  color: cs.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      tripPlaceLabel(trip),
                      style: ts.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      sub,
                      style: ts.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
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
            ],
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.date_range_outlined,
                  size: 17,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${formatTripDateWeek(trip['start_date'])} 出发 → ${formatTripDateWeek(trip['end_date'])} 返程',
                  style: ts.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              TripPrepTag(
                owner ? '创建者' : '同行成员',
                icon: owner
                    ? Icons.person_outline_rounded
                    : Icons.group_outlined,
                dense: true,
              ),
              TripPrepTag('待完成 ${asInt(counts['pending'])}', dense: true),
              TripPrepTag(
                '已完成 ${asInt(counts['completed'])}',
                dense: true,
                color: cs.secondaryContainer,
                foreground: cs.onSecondaryContainer,
              ),
              if (owner && droppedCount > 0)
                TripPrepTag('已丢弃 $droppedCount', dense: true),
              if (selectedPhotos > 0)
                TripPrepTag('已分享照片 $selectedPhotos', dense: true),
              if (selectedTxns > 0)
                TripPrepTag('已分享消费 $selectedTxns', dense: true),
            ],
          ),
          const SizedBox(height: 10),
          if (family)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.people_outline_rounded,
                    size: 17,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    participantNames.isEmpty
                        ? '尚未登记同行成员；共享摘要仅创建者可见。'
                        : '可见成员：${participantNames.join('、')}（仅已确认的同行可见共享摘要）',
                    style: ts.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            )
          else
            Text(
              '私人行程：其他人看不到；只有创建者能查看完整行程、清单与私人账目。',
              style: ts.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          if (owner && asText(prep['source_key']).isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              '幂等标识：${asText(prep['source_key'])}（同标识重复导入只更新本行程）',
              style: ts.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 1：清单
  // ---------------------------------------------------------------------------

  Widget _buildChecklistTab(BuildContext context, Map<String, dynamic> detail) {
    final cs = Theme.of(context).colorScheme;
    final trip = asMap(detail['trip']);
    final prep = asMap(detail['prep']);
    final tasks = asMapList(detail['checklist']);
    final owner = asText(detail['role']) == 'owner';
    final cancelledAt = prep['cancelled_at'];
    final pending = tasks
        .where((t) => asText(t['status']) == 'pending')
        .toList(growable: false);
    final completed = tasks
        .where((t) => asText(t['status']) == 'completed')
        .toList(growable: false);
    final dropped = tasks
        .where((t) => asText(t['status']) == 'dropped')
        .toList(growable: false);
    final visibility = asText(trip['visibility'], 'self');

    final children = <Widget>[
      _buildHeaderCard(context, detail),
      if (!owner)
        const TripPrepInfoBanner(
          icon: Icons.group_outlined,
          tone: TripPrepBannerTone.secondary,
          title: '你是本行程的同行成员',
          message: '你可以查看共享摘要并协助勾选行前清单；改期、退票与旅后整理只有创建者可以操作。',
        ),
      if (cancelledAt != null)
        TripPrepInfoBanner(
          icon: Icons.event_busy_rounded,
          tone: TripPrepBannerTone.warning,
          title: '该行程已标记退票 / 取消',
          message:
              '取消于 ${formatTripDateTime(cancelledAt)}。已完成事项仍然保留；剩余的未完成事项可在「改期退票」中继续决定保留或丢弃。',
        ),
      if (visibility == 'family' && !owner)
        const TripPrepInfoBanner(
          icon: Icons.visibility_outlined,
          tone: TripPrepBannerTone.neutral,
          title: '这里只显示共享给同行的内容',
          message: '照片、消费金额、精确位置、私人备注与创建者的私人账目默认不会出现在共享摘要里。',
        ),
      TripPrepSectionTitle(
        '待完成',
        subtitle: pending.isEmpty ? null : '到期日按出发日倒计时；改期只移动未完成事项',
        trailing: TripPrepTag(
          '${pending.length} 项',
          dense: true,
          color: cs.primaryContainer,
          foreground: cs.onPrimaryContainer,
        ),
      ),
      if (pending.isEmpty)
        const TripPrepCard(
          padding: EdgeInsets.all(14),
          child: Text('没有待完成事项。已完成的记录会一直保留在下方。'),
        )
      else
        for (final task in pending) _buildTaskCard(context, task),
      TripPrepSectionTitle(
        '已完成',
        subtitle: completed.isEmpty ? null : '点按可恢复为待办；改期不会移动已完成事项的到期日，也不会重复生成',
        trailing: TripPrepTag(
          '${completed.length} 项',
          dense: true,
          color: cs.secondaryContainer,
          foreground: cs.onSecondaryContainer,
        ),
      ),
      if (completed.isEmpty)
        const TripPrepCard(
          padding: EdgeInsets.all(14),
          child: Text('还没有已完成事项。勾选后，这里会保留完成时间与原始到期日。'),
        )
      else
        for (final task in completed) _buildTaskCard(context, task),
      if (owner && dropped.isNotEmpty) _buildDroppedSection(context, dropped),
    ];
    return _scrollTab(context, children: children);
  }

  Widget _buildTaskCard(BuildContext context, Map<String, dynamic> task) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final id = asText(task['id']);
    final done = asText(task['status']) == 'completed';
    final due = formatTripDate(task['due_date']);
    final offset = asInt(task['offset_days']);
    final overdue = !done && due != '—' && due.compareTo(localTodayIso()) < 0;
    final busy = _taskBusy.contains(id);
    final title = asText(task['title'], '准备事项');
    final detail = asText(task['detail']);
    final completedAt = asText(task['completed_at']);
    final canTap = !busy && id.isNotEmpty;

    return TripPrepCard(
      padding: const EdgeInsets.fromLTRB(4, 8, 12, 8),
      onTap: canTap ? () => _toggleTask(task) : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 42,
            height: 42,
            child: busy
                ? const Center(
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : IgnorePointer(
                    child: Checkbox(
                      value: done,
                      onChanged: canTap ? (bool? _) {} : null,
                      shape: const RoundedRectangleBorder(
                        borderRadius: BorderRadius.all(Radius.circular(5)),
                      ),
                    ),
                  ),
          ),
          const SizedBox(width: 2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  title,
                  style: ts.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                    color: done ? cs.onSurfaceVariant : cs.onSurface,
                  ),
                ),
                if (detail.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      detail,
                      style: ts.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                  ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: <Widget>[
                    TripPrepTag(
                      done ? '已完成 · 到期 $due' : '到期 $due',
                      icon: done
                          ? Icons.check_circle_outline_rounded
                          : Icons.schedule_rounded,
                      dense: true,
                      color: done
                          ? cs.secondaryContainer
                          : (overdue ? cs.errorContainer : null),
                      foreground: done
                          ? cs.onSecondaryContainer
                          : (overdue ? cs.onErrorContainer : null),
                    ),
                    if (!done)
                      TripPrepTag(
                        offset == 0
                            ? '出发当天'
                            : (offset > 0
                                  ? '出发后 $offset 天'
                                  : '出发前 ${offset.abs()} 天'),
                        dense: true,
                      ),
                    if (overdue)
                      TripPrepTag(
                        '已过期',
                        dense: true,
                        color: cs.errorContainer,
                        foreground: cs.onErrorContainer,
                      ),
                    if (done && completedAt.isNotEmpty)
                      TripPrepTag(
                        '完成于 ${formatTripDateTime(completedAt)}',
                        dense: true,
                      ),
                    if (done) const TripPrepTag('改期不动', dense: true),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDroppedSection(
    BuildContext context,
    List<Map<String, dynamic>> dropped,
  ) {
    final ts = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return TripPrepCard(
      padding: EdgeInsets.zero,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 14),
          childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
          leading: Icon(
            Icons.remove_circle_outline_rounded,
            color: cs.onSurfaceVariant,
          ),
          title: Text(
            '已丢弃（${dropped.length}）',
            style: ts.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          subtitle: Text(
            '退票 / 取消时未保留，不可勾选或恢复',
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          children: <Widget>[
            for (final task in dropped)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(
                        Icons.remove_rounded,
                        size: 16,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            asText(task['title'], '准备事项'),
                            style: ts.bodyMedium?.copyWith(
                              color: cs.onSurfaceVariant,
                              decoration: TextDecoration.lineThrough,
                              height: 1.35,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '原到期 ${formatTripDate(task['due_date'])}${asText(task['dropped_at']).isNotEmpty ? ' · 丢弃于 ${formatTripDateTime(task['dropped_at'])}' : ''}',
                            style: ts.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                              height: 1.4,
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
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2：改期退票
  // ---------------------------------------------------------------------------

  Widget _buildManageTab(BuildContext context, Map<String, dynamic> detail) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final owner = asText(detail['role']) == 'owner';
    final prep = asMap(detail['prep']);
    final cancelledAt = prep['cancelled_at'];

    if (!owner) {
      return _scrollTab(
        context,
        children: <Widget>[
          _buildHeaderCard(context, detail),
          const TripPrepLockNotice(
            title: '仅创建者可以改期或退票 / 取消',
            message:
                '同行成员可以协助勾选清单，并在「家庭预览」查看共享摘要；改期预览与应用、退票 / 取消以及旅后整理只有创建者可以操作。',
          ),
        ],
      );
    }

    return _scrollTab(
      context,
      children: <Widget>[
        _buildHeaderCard(context, detail),
        TripPrepCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: cs.secondaryContainer.withValues(alpha: 0.7),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.event_repeat_rounded,
                      size: 22,
                      color: cs.onSecondaryContainer,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          '改期',
                          style: ts.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '保留已完成，仅移动未完成事项的到期日',
                          style: ts.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            height: 1.45,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                '先预览新日期带来的影响，再明确应用。不会新增或复制任务；已完成事项的到期日与完成时间保持不动，未完成事项的到期日按新出发日重算。',
                style: ts.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton.tonalIcon(
                  onPressed: _refreshing || _modalOpen ? null : _openReschedule,
                  icon: const Icon(Icons.edit_calendar_outlined),
                  label: const Text('改期预览 / 应用'),
                ),
              ),
            ],
          ),
        ),
        TripPrepCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: cs.tertiaryContainer.withValues(alpha: 0.7),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.event_busy_rounded,
                      size: 22,
                      color: cs.onTertiaryContainer,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          '退票 / 取消',
                          style: ts.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '先看哪些未完成事项可丢弃，再明确保留哪些',
                          style: ts.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            height: 1.45,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (cancelledAt != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TripPrepTag(
                    '已取消 / 退票 · ${formatTripDateTime(cancelledAt)}',
                    icon: Icons.history_rounded,
                    dense: true,
                    color: cs.tertiaryContainer,
                    foreground: cs.onTertiaryContainer,
                  ),
                ),
              Text(
                '退票 / 取消不会删除已完成事项；未完成事项先展示，由你决定保留哪些，其余才可丢弃。丢弃只改变未完成事项的状态，不删除原始记录；已完成事项即使不在保留列表中也会保留。',
                style: ts.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _refreshing || _modalOpen ? null : _openCancel,
                  icon: const Icon(Icons.event_busy_rounded),
                  label: Text(
                    cancelledAt != null ? '继续处理退票 / 取消' : '退票 / 取消预览',
                  ),
                ),
              ),
            ],
          ),
        ),
        const TripPrepInfoBanner(
          icon: Icons.info_outline_rounded,
          tone: TripPrepBannerTone.neutral,
          title: '先预览、再应用，数据更可控',
          message: '预览不会修改任何数据；应用后清单事项 id 保持稳定，重复应用保持幂等。改期不会把已完成事项重新变成待办。',
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 3：旅后整理
  // ---------------------------------------------------------------------------

  Widget _buildPostTripTab(BuildContext context) {
    final detail = _detail;
    if (detail == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;

    if (!_isOwner) {
      return _scrollTab(
        context,
        children: <Widget>[
          _buildHeaderCard(context, detail),
          const TripPrepLockNotice(
            title: '旅后整理仅创建者可用',
            icon: Icons.privacy_tip_outlined,
            message:
                '候选来自创建者本人的私人相册与账本，因此不会向同行成员展示。你可以在「家庭预览」查看创建者已明确选择分享的照片与消费摘要。',
          ),
        ],
      );
    }

    final children = <Widget>[_buildHeaderCard(context, detail)];
    final cand = _candidates;
    if (cand == null) {
      if (_candidatesError != null) {
        children.add(
          TripPrepErrorPanel(
            message: describeTripPrepError(_candidatesError!),
            onRetry: _refreshing ? null : () => _load(),
          ),
        );
      } else {
        children.add(
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 32),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在整理旅后候选…'),
                ],
              ),
            ),
          ),
        );
      }
      return _scrollTab(context, children: children);
    }

    final available = asBool(cand['available']);
    final window = asMap(cand['window']);
    final photos = asMapList(cand['photos']);
    final txns = asMapList(cand['transactions']);
    final selected = asMap(cand['selected']);
    final selectedPhotos = asMapList(selected['photos']);
    final selectedTxns = asMapList(selected['transactions']);

    children.add(
      const TripPrepInfoBanner(
        icon: Icons.privacy_tip_outlined,
        tone: TripPrepBannerTone.primary,
        title: '默认不共享：由你逐项选择',
        message: '候选只来自你本人的私人照片与账本，且必须同时命中行程时间窗与可信地点线索。只有手动「选入分享」的照片和消费才会进入家庭预览与导出；精确坐标、私人备注、账户信息与未选金额始终不共享。',
      ),
    );

    if (!available) {
      children.add(
        TripPrepEmptyPanel(
          icon: Icons.hourglass_bottom_rounded,
          title: '返程结束后再整理',
          message:
              '今天是 ${formatTripDate(cand['today'])}，本行程返程日为 ${formatTripDate(window['end_date'])}。返程后才会推荐同时间窗、且有可信地点线索的照片与消费；不会调用外部 AI，也不会自动分享任何内容。',
        ),
      );
      return _scrollTab(context, children: children);
    }

    children.add(
      TripPrepCard(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                Icons.date_range_outlined,
                size: 18,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '匹配时间窗：${formatTripDate(window['start_date'])} → ${formatTripDate(window['end_date'])}（按拍摄 / 消费发生日，上海时区）',
                style: ts.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
      ),
    );

    children.add(
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: <Widget>[
          TripPrepTag(
            '已选入分享 ${selectedPhotos.length} 张照片',
            icon: Icons.photo_library_outlined,
            dense: true,
            color: selectedPhotos.isNotEmpty ? cs.secondaryContainer : null,
            foreground: selectedPhotos.isNotEmpty
                ? cs.onSecondaryContainer
                : null,
          ),
          TripPrepTag(
            '已选入分享 ${selectedTxns.length} 笔消费',
            icon: Icons.receipt_long_outlined,
            dense: true,
            color: selectedTxns.isNotEmpty ? cs.secondaryContainer : null,
            foreground: selectedTxns.isNotEmpty
                ? cs.onSecondaryContainer
                : null,
          ),
        ],
      ),
    );

    children.add(
      TripPrepSectionTitle(
        '照片候选',
        subtitle: '仅你本人的照片 · 行程时间窗内 · 说明文字含可信地点线索 · 相同链接只保留一张',
        trailing: TripPrepTag('${photos.length} 张', dense: true),
      ),
    );
    if (photos.isEmpty) {
      children.add(
        TripPrepCard(
          padding: const EdgeInsets.all(14),
          child: Text(
            '暂未找到匹配照片。需要同时满足：照片属于你本人、拍摄日期在行程时间窗内、说明文字含目的地线索（如“成都”）；重复链接只保留一张。',
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.5,
            ),
          ),
        ),
      );
    } else {
      for (final photo in photos) {
        children.add(_buildPhotoCandidate(context, photo));
      }
    }

    children.add(
      TripPrepSectionTitle(
        '消费候选',
        subtitle: '仅你本人的支出 · 行程时间窗内 · 说明含目的地线索或已关联本行程',
        trailing: TripPrepTag('${txns.length} 笔', dense: true),
      ),
    );
    children.add(
      Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: Text(
          '以下金额仅你可见；只有你点「选入分享」的消费才会以金额进入家庭摘要，未选中的金额、备注与账户信息不会共享。',
          style: ts.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.45,
          ),
        ),
      ),
    );
    if (txns.isEmpty) {
      children.add(
        TripPrepCard(
          padding: const EdgeInsets.all(14),
          child: Text(
            '暂未找到匹配消费。需要同时满足：属于你本人的消费支出、发生时间在行程时间窗内、说明含目的地线索（如“成都”）或已关联本行程。未选中的金额不会共享。',
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.5,
            ),
          ),
        ),
      );
    } else {
      for (final txn in txns) {
        children.add(_buildTxnCandidate(context, txn));
      }
    }

    final unshared = _unsharedLocally.values.toList(growable: false);
    if (unshared.isNotEmpty) {
      children.add(
        TripPrepSectionTitle(
          '本次已取消分享',
          subtitle: '原始记录仍保留；取消分享后不再出现在推荐中，这里可重新选入。',
          trailing: TripPrepTag('${unshared.length} 项', dense: true),
        ),
      );
      for (final candItem in unshared) {
        children.add(_buildUnsharedCard(context, candItem));
      }
    }

    children.add(
      Text(
        '候选由服务端按确定性规则（时间窗 + 地点文本 / 行程关联）匹配，不调用外部 AI。未选中的内容不会写进行程分享关系。',
        style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
      ),
    );
    return _scrollTab(context, children: children);
  }

  Widget _shareButton(
    BuildContext context, {
    required bool selected,
    required bool busy,
    required VoidCallback onPressed,
  }) {
    if (selected) {
      return OutlinedButton.icon(
        onPressed: busy ? null : onPressed,
        icon: busy
            ? _buttonSpinner
            : const Icon(Icons.link_off_rounded, size: 18),
        label: Text(busy ? '处理中…' : '取消分享'),
      );
    }
    return FilledButton.tonalIcon(
      onPressed: busy ? null : onPressed,
      icon: busy
          ? _buttonSpinner
          : const Icon(Icons.add_link_rounded, size: 18),
      label: Text(busy ? '处理中…' : '选入分享'),
    );
  }

  Widget _buildPhotoCandidate(
    BuildContext context,
    Map<String, dynamic> photo,
  ) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final cid = asText(photo['candidate_id']);
    final selected = asBool(photo['selected']);
    final busy = _selectionBusy.contains(cid);
    final matched = asText(photo['matched_location']);
    final selectedAt = asText(photo['selected_at']);
    final caption = asText(photo['caption'], '未命名照片');

    return TripPrepCard(
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          TripPrepPhotoThumb(
            state: widget.state,
            url: asTextOrNull(photo['photo_url']),
            width: 88,
            height: 88,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  caption,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: ts.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '拍摄 ${formatTripDate(photo['taken_at'])}',
                  style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: <Widget>[
                    if (matched.isNotEmpty)
                      TripPrepTag(
                        '地点匹配：$matched',
                        icon: Icons.location_on_outlined,
                        dense: true,
                      ),
                    if (selected)
                      TripPrepTag(
                        '已选入分享',
                        icon: Icons.check_circle_outline_rounded,
                        dense: true,
                        color: cs.secondaryContainer,
                        foreground: cs.onSecondaryContainer,
                      ),
                    if (selected && selectedAt.isNotEmpty)
                      TripPrepTag(
                        '选于 ${formatTripDateTime(selectedAt)}',
                        dense: true,
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: _shareButton(
                    context,
                    selected: selected,
                    busy: busy,
                    onPressed: () => _setShared(photo, share: !selected),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTxnCandidate(BuildContext context, Map<String, dynamic> txn) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final cid = asText(txn['candidate_id']);
    final selected = asBool(txn['selected']);
    final busy = _selectionBusy.contains(cid);
    final category = asText(txn['category'], '未分类');
    final note = asText(txn['note']);
    final counterparty = asText(txn['counterparty']);
    final matched = asText(txn['matched_location']);
    final keyword = asText(txn['matched_keyword']);
    final locationTag = matched == 'trip_link'
        ? '已关联本行程'
        : '地点匹配：${keyword.isNotEmpty ? keyword : matched}';
    final selectedAt = asText(txn['selected_at']);
    final subtitle = <String>[
      formatTripDate(txn['occurred_at']),
      if (counterparty.isNotEmpty) counterparty,
    ].join(' · ');

    return TripPrepCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: cs.secondaryContainer.withValues(alpha: 0.65),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.receipt_long_outlined,
                  size: 20,
                  color: cs.onSecondaryContainer,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      note.isNotEmpty ? '$category · $note' : category,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: ts.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ts.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                formatTripMoney(txn['amount']),
                style: ts.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: <Widget>[
              if (matched.isNotEmpty)
                TripPrepTag(
                  locationTag,
                  icon: matched == 'trip_link'
                      ? Icons.link_rounded
                      : Icons.location_on_outlined,
                  dense: true,
                ),
              if (selected)
                TripPrepTag(
                  '已选入分享',
                  icon: Icons.check_circle_outline_rounded,
                  dense: true,
                  color: cs.secondaryContainer,
                  foreground: cs.onSecondaryContainer,
                ),
              if (selected && selectedAt.isNotEmpty)
                TripPrepTag(
                  '选于 ${formatTripDateTime(selectedAt)}',
                  dense: true,
                ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: _shareButton(
              context,
              selected: selected,
              busy: busy,
              onPressed: () => _setShared(txn, share: !selected),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUnsharedCard(
    BuildContext context,
    Map<String, dynamic> candidate,
  ) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final isPhoto = asText(candidate['kind']) == 'photo';
    final cid = asText(candidate['candidate_id']);
    final busy = _selectionBusy.contains(cid);
    final String title;
    final String subtitle;
    if (isPhoto) {
      title = asText(candidate['caption'], '未命名照片');
      subtitle = '照片 · 拍摄 ${formatTripDate(candidate['taken_at'])}';
    } else {
      final category = asText(candidate['category'], '消费');
      final note = asText(candidate['note']);
      title = note.isNotEmpty ? '$category · $note' : category;
      subtitle =
          '消费 · ${formatTripDate(candidate['occurred_at'])} · ${formatTripMoney(candidate['amount'])}（仅你可见）';
    }

    return TripPrepCard(
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Icon(
            isPhoto ? Icons.photo_outlined : Icons.receipt_long_outlined,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: ts.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: ts.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (busy)
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            TextButton(
              onPressed: () => _setShared(candidate, share: true),
              child: const Text('重新选入'),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 4：家庭预览（同一份摘要数据供同行查看与导出）
  // ---------------------------------------------------------------------------

  Widget _buildFamilyTab(BuildContext context) {
    final preview = _familyPreview;
    final error = _familyError;
    if (preview == null) {
      return _scrollTab(
        context,
        children: <Widget>[
          if (error != null)
            TripPrepErrorPanel(
              message: describeTripPrepError(error),
              onRetry: _refreshing ? null : () => _load(),
            )
          else
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      );
    }

    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final trip = asMap(preview['trip']);
    final participants = asMapList(preview['participants']);
    final checklist = asMapList(preview['checklist']);
    final shared = asMap(preview['shared']);
    final photos = asMapList(shared['photos']);
    final txns = asMapList(shared['transactions']);
    final privacy = asMap(preview['privacy']);
    final family = asText(trip['visibility'], 'self') == 'family';
    final flags = <String>[
      for (final entry in privacy.entries)
        if (asBool(entry.value)) _privacyFlagLabel(entry.key.toString()),
    ];
    final names = <String>[
      for (final p in participants)
        '${asText(p['name'], '成员')}${asText(p['role']) == 'owner' ? '（创建者）' : ''}',
    ];

    final children = <Widget>[
      const TripPrepInfoBanner(
        icon: Icons.shield_outlined,
        tone: TripPrepBannerTone.primary,
        title: '仅共享明确选中的内容',
        bullets: <String>[
          '仅包含已选入分享的照片与消费；未选的照片、金额与备注不会出现在这里。',
          '精确坐标、原始账本、账户信息与私人备注始终不共享。',
          '私人行程仅自己可见；家庭共享行程也只对已确认的同行成员可见。',
        ],
      ),
      if (error != null)
        TripPrepInlineError(
          '共享摘要刷新失败：${describeTripPrepError(error)}。下方为上次加载的内容，可下拉重试。',
        ),
      TripPrepCard(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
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
                const SizedBox(width: 8),
                TripPrepTag(
                  family ? '家庭共享摘要' : '私人预览（仅自己）',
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
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '${formatTripDateWeek(trip['start_date'])} 出发 → ${formatTripDateWeek(trip['end_date'])} 返程',
              style: ts.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            if (names.isNotEmpty) ...<Widget>[
              const SizedBox(height: 6),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.people_outline_rounded,
                      size: 17,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '可见成员：${names.join('、')}',
                      style: ts.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                TripPrepTag('清单 ${checklist.length} 项', dense: true),
                TripPrepTag('分享照片 ${photos.length} 张', dense: true),
                TripPrepTag('分享消费 ${txns.length} 笔', dense: true),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              family
                  ? '共享摘要只包含上面列出的已选内容；同行成员看不到候选、其它账目与行程精确位置。'
                  : '当前是私人行程，此摘要仅你自己可见；即使曾勾选同行，对方也看不到。',
              style: ts.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ],
        ),
      ),
      TripPrepSectionTitle(
        '行前清单（共享部分）',
        subtitle: checklist.isEmpty ? null : '已丢弃的事项不会出现在共享摘要中',
        trailing: TripPrepTag('${checklist.length} 项', dense: true),
      ),
      if (checklist.isEmpty)
        TripPrepCard(
          padding: const EdgeInsets.all(14),
          child: Text(
            '暂无清单事项。',
            style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        )
      else
        TripPrepCard(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final task in checklist)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(
                          asText(task['status']) == 'completed'
                              ? Icons.check_circle_rounded
                              : Icons.radio_button_unchecked_rounded,
                          size: 19,
                          color: asText(task['status']) == 'completed'
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              asText(task['title'], '准备事项'),
                              style: ts.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                                height: 1.35,
                                color: asText(task['status']) == 'completed'
                                    ? cs.onSurfaceVariant
                                    : cs.onSurface,
                              ),
                            ),
                            const SizedBox(height: 1),
                            Text(
                              '到期 ${formatTripDate(task['due_date'])}${asText(task['completed_at']).isNotEmpty ? ' · 完成于 ${formatTripDateTime(task['completed_at'])}' : ''}',
                              style: ts.bodySmall?.copyWith(
                                color: cs.onSurfaceVariant,
                                height: 1.4,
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
        ),
      TripPrepSectionTitle(
        '已选择分享的照片',
        subtitle: '只有已选入分享的照片才会出现在摘要或导出中',
        trailing: TripPrepTag('${photos.length} 张', dense: true),
      ),
      if (photos.isEmpty)
        TripPrepCard(
          padding: const EdgeInsets.all(14),
          child: Text(
            '未选择分享照片。创建者在「旅后整理」中手动选入后才显示。',
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
        )
      else
        for (final photo in photos)
          TripPrepCard(
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TripPrepPhotoThumb(
                  state: widget.state,
                  url: asTextOrNull(photo['photo_url']),
                  width: 80,
                  height: 80,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        asText(photo['caption'], '未命名照片'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: ts.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '拍摄 ${formatTripDate(photo['taken_at'])}',
                        style: ts.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '已选入分享',
                        style: ts.labelSmall?.copyWith(
                          color: cs.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      TripPrepSectionTitle(
        '已选择分享的消费',
        subtitle: '金额同样默认不共享；只有已选入分享的消费才会列出',
        trailing: TripPrepTag('${txns.length} 笔', dense: true),
      ),
      if (txns.isEmpty)
        TripPrepCard(
          padding: const EdgeInsets.all(14),
          child: Text(
            '未选择分享消费。金额与账目默认不共享，创建者手动选入后才列出。',
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
        )
      else
        for (final txn in txns)
          TripPrepCard(
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer.withValues(alpha: 0.65),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.receipt_long_outlined,
                    size: 18,
                    color: cs.onSecondaryContainer,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        _txnTitle(txn),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: ts.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        <String>[
                          formatTripDate(txn['occurred_at']),
                          if (asText(txn['counterparty']).isNotEmpty)
                            asText(txn['counterparty']),
                        ].join(' · '),
                        style: ts.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  formatTripMoney(txn['amount']),
                  style: ts.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ],
            ),
          ),
      if (flags.isNotEmpty)
        TripPrepCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    Icons.verified_user_outlined,
                    size: 18,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '本摘要已应用的隐私边界',
                      style: ts.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  for (final flag in flags)
                    TripPrepTag(
                      flag,
                      icon: Icons.check_rounded,
                      dense: true,
                      color: cs.secondaryContainer,
                      foreground: cs.onSecondaryContainer,
                    ),
                ],
              ),
            ],
          ),
        ),
      Text(
        '这是按共享范围过滤后的只读摘要预览；在「旅后整理」取消分享后会同步移除。导出只使用同一份已选内容。',
        style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
      ),
      if (!family)
        Text(
          '提示：切换到「共享给同行」并登记同行成员后，已确认的同行才能看到这份摘要。',
          style: ts.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.5,
          ),
        ),
    ];
    return _scrollTab(context, children: children);
  }

  String _txnTitle(Map<String, dynamic> txn) {
    final category = asText(txn['category'], '消费');
    final note = asText(txn['note']);
    return note.isEmpty ? category : '$category · $note';
  }

  String _privacyFlagLabel(String key) {
    switch (key) {
      case 'selected_only':
        return '仅已选分享';
      case 'private_records_excluded':
        return '私人记录已排除';
      case 'precise_location_excluded':
        return '精确位置已排除';
      case 'ledger_accounts_excluded':
        return '账本账户已排除';
      default:
        return key;
    }
  }
}
