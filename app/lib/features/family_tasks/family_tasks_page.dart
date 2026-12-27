// ignore_for_file: deprecated_member_use
// LifeOS 2.6.x · C 批「家庭任务与车辆交接」页面。
//
// 两个页签：
//  1. 家务轮值：按周查看轮值人；轮值人本人可看到「与排班是否冲突」（只展示重叠时段，
//     仅本人可见），并针对本次轮值发起一次性换班；目标成员可接下/婉拒，发起人可撤回。
//  2. 车辆交接：车主从自己的车辆或保养计划里选择一项、填写愿意共享的备注后发布；
//     家庭成员可查看、接受、完成；车主可把完成结果关联到本人已有支出并设置下次维护日期；
//     取消不会改动原到期日，也不会动车辆与保养计划里的私人记录。
//
// 所有写操作都带 expected_version；遇到 409（版本过期/已被处理/已超时）会提示并刷新。
// 私密约束：本页从不读取、展示或提交任何排班名称/原因、车辆来源备注、车牌。

import 'package:flutter/material.dart';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import '../change_impact/change_impact_builders.dart';
import '../change_impact/change_impact_models.dart';
import '../change_impact/change_impact_sheet.dart';
import 'family_tasks_api.dart';
import 'family_tasks_models.dart';

/// 家庭任务入口页（家务轮值 + 车辆交接）。
class FamilyTasksPage extends StatefulWidget {
  const FamilyTasksPage({super.key, required this.state, this.api});

  final AppState state;

  /// 测试注入点；生产环境省略，由页面内部按 [state] 构造。
  final FamilyTasksApi? api;

  @override
  State<FamilyTasksPage> createState() => _FamilyTasksPageState();
}

class _FamilyTasksPageState extends State<FamilyTasksPage> with SingleTickerProviderStateMixin {
  late final TabController _tabController = TabController(length: 2, vsync: this);

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('家庭任务'),
        bottom: TabBar(
          controller: _tabController,
          tabs: const [
            Tab(text: '家务轮值'),
            Tab(text: '车辆交接'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _ChoresTab(state: widget.state, api: widget.api),
          _VehicleErrandsTab(state: widget.state, api: widget.api),
        ],
      ),
    );
  }
}

// ===========================================================================
// 家务轮值
// ===========================================================================

class _SwapDraft {
  const _SwapDraft({required this.targetId, required this.ttlHours});

  final String targetId;
  final int ttlHours;
}

class _ChoresTab extends StatefulWidget {
  const _ChoresTab({required this.state, this.api});

  final AppState state;
  final FamilyTasksApi? api;

  @override
  State<_ChoresTab> createState() => _ChoresTabState();
}

class _ChoresTabState extends State<_ChoresTab> with AutomaticKeepAliveClientMixin {
  static const int _historyPreview = 6;

  late final FamilyTasksApi _api;
  DateTime _weekStart = mondayOf(DateTime.now());

  List<FtOccurrence>? _occurrences;
  List<FtSwap>? _swaps;
  bool _loading = true;
  String? _error;
  String? _busyKey;
  bool _dialogOpen = false;
  bool _showAllSwaps = false;
  int _seq = 0;

  @override
  bool get wantKeepAlive => true;

  String get _myId {
    final raw = widget.state.currentMember?['id'];
    return raw == null ? '' : raw.toString();
  }

  @override
  void initState() {
    super.initState();
    _api = widget.api ?? FamilyTasksApi(widget.state);
    _load(showSpinner: false);
  }

  @override
  void dispose() {
    _seq++;
    super.dispose();
  }

  void _toast(String message, {bool error = false}) {
    if (!mounted) return;
    _showToast(context, message, error: error);
  }

  Map<String, String> _memberNames() {
    final map = <String, String>{};
    for (final row in widget.state.familyMembers) {
      final id = row['id']?.toString() ?? '';
      final name = (row['name']?.toString() ?? '').trim();
      if (id.isNotEmpty) map[id] = name.isEmpty ? '家人' : name;
    }
    return map;
  }

  Future<void> _load({required bool showSpinner}) async {
    final seq = ++_seq;
    final from = ymd(_weekStart);
    final to = ymd(addDays(_weekStart, 6));
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final results = await Future.wait<Object>([
        _api.fetchChores(from: from, to: to),
        _api.fetchSwaps(),
      ]);
      if (!mounted || seq != _seq) return;
      setState(() {
        _occurrences = results[0] as List<FtOccurrence>;
        _swaps = results[1] as List<FtSwap>;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      if (showSpinner || _occurrences == null) {
        setState(() {
          _loading = false;
          _error = describeTaskError(e);
        });
      } else {
        setState(() => _loading = false);
        _toast('刷新失败：${describeTaskError(e)}', error: true);
      }
    }
  }

  int _weekOffset() {
    final thisMonday = mondayOf(DateTime.now());
    final diff = DateTime.utc(_weekStart.year, _weekStart.month, _weekStart.day)
        .difference(DateTime.utc(thisMonday.year, thisMonday.month, thisMonday.day))
        .inDays;
    return (diff / 7).round();
  }

  String _relativeWeekLabel(int offset) {
    if (offset == 0) return '本周';
    if (offset == -1) return '上一周';
    if (offset == 1) return '下一周';
    return offset > 0 ? '$offset 周后' : '${-offset} 周前';
  }

  void _goWeek(int delta) {
    if (_busyKey != null) return;
    setState(() {
      _weekStart = addDays(_weekStart, 7 * delta);
      _occurrences = null;
      _swaps = null;
      _showAllSwaps = false;
    });
    _load(showSpinner: true);
  }

  void _goThisWeek() {
    if (_busyKey != null) return;
    setState(() {
      _weekStart = mondayOf(DateTime.now());
      _occurrences = null;
      _swaps = null;
      _showAllSwaps = false;
    });
    _load(showSpinner: true);
  }

  /// 统一的写操作：防重复提交 → 成功提示并刷新 → 409 提示冲突并刷新 → 其他错误提示。
  Future<void> _runAction({
    required String key,
    required Future<Map<String, dynamic>> Function() action,
    required String successText,
  }) async {
    if (_busyKey != null) return;
    setState(() => _busyKey = key);
    try {
      await action();
      if (!mounted) return;
      _toast(successText);
      await _load(showSpinner: false);
    } on ApiException catch (err) {
      if (!mounted) return;
      if (err.statusCode == 409) {
        _toast('${describeTaskError(err)}，已为你刷新最新状态', error: true);
        await _load(showSpinner: false);
      } else {
        _toast(describeTaskError(err), error: true);
      }
    } catch (err) {
      if (!mounted) return;
      _toast(describeTaskError(err), error: true);
    } finally {
      if (mounted) setState(() => _busyKey = null);
    }
  }

  Future<void> _propose(FtOccurrence occ) async {
    if (_busyKey != null || _dialogOpen) return;
    final members = FtMember.fromRows(widget.state.familyMembers, excludeId: _myId);
    final names = _memberNames();
    _dialogOpen = true;
    _SwapDraft? draft;
    try {
      draft = await showModalBottomSheet<_SwapDraft>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        builder: (_) => _ProposeSwapSheet(
          occurrence: occ,
          members: members,
          currentAssigneeName: _resolveName(occ.assigneeId, occ.assigneeName, names),
        ),
      );
    } finally {
      _dialogOpen = false;
    }
    final chosen = draft;
    if (!mounted || chosen == null) return;
    final body = buildProposeSwapBody(
      date: occ.date,
      targetId: chosen.targetId,
      expectedVersion: occ.version,
      // 48 小时是服务端默认值：直接省略，由服务端时钟计算。
      expiresAt: chosen.ttlHours == 48 ? null : DateTime.now().add(Duration(hours: chosen.ttlHours)),
    );
    await _runAction(
      key: 'propose:${occ.choreId}:${occ.date}',
      action: () => _api.proposeSwap(choreId: occ.choreId, body: body),
      successText: '已发起换班请求，等待对方回应',
    );
  }

  FtSwap? _swapById(String id) {
    for (final s in _swaps ?? const <FtSwap>[]) {
      if (s.id == id) return s;
    }
    return null;
  }

  Future<void> _respond(FtSwap swap, String action) async {
    if (_busyKey != null || _dialogOpen) return;
    if (action != 'accept') {
      // 婉拒 / 撤回只结束请求，不改任何人的轮值；保持原入口直接提交。
      const success = <String, String>{
        'decline': '已婉拒换班，原轮值人保持不变',
        'withdraw': '已撤回换班请求',
      };
      await _runAction(
        key: 'swap:$action:${swap.id}',
        action: () => _api.respondSwap(swapId: swap.id, action: action, expectedVersion: swap.version),
        successText: success[action] ?? '已完成操作',
      );
      return;
    }
    // 接下换班：先只读三栏影响（本次要改 / 保留不动 / 需要核对），确认后才调原来的 respondSwap。
    var current = swap;
    var preview = buildChoreSwapAcceptPreview(swap: current, myId: _myId, names: _memberNames());
    if (preview == null) return;
    _dialogOpen = true;
    try {
      await showChangeImpactSheet<bool>(
        context,
        preview: preview,
        confirmKey: ValueKey('ft-swap-confirm:${swap.id}'),
        onReload: () async {
          // 409：重新读取最新轮值与请求，按最新 version 重算影响；请求已结束时返回 null。
          await _load(showSpinner: false);
          final fresh = _swapById(swap.id);
          if (fresh == null || !fresh.isProposed || fresh.targetId != _myId) return null;
          current = fresh;
          preview = buildChoreSwapAcceptPreview(swap: fresh, myId: _myId, names: _memberNames());
          return preview;
        },
        onConfirm: () async {
          if (_busyKey != null) return const ChangeImpactApplyFailed('正在处理，请稍候再试。');
          setState(() => _busyKey = 'swap:accept:${current.id}');
          try {
            await _api.respondSwap(swapId: current.id, action: 'accept', expectedVersion: current.version);
            if (mounted) _toast('已接受换班，本次轮值已更新');
            await _load(showSpinner: false);
            return const ChangeImpactApplied();
          } on ApiException catch (err) {
            if (err.statusCode == 409) return ChangeImpactApplyStale(describeTaskError(err));
            return ChangeImpactApplyFailed(describeTaskError(err));
          } catch (err) {
            return ChangeImpactApplyFailed(describeTaskError(err));
          } finally {
            if (mounted) setState(() => _busyKey = null);
          }
        },
      );
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cs = Theme.of(context).colorScheme;
    final offset = _weekOffset();
    final today = ymd(DateTime.now());
    final counts = <String, int>{};
    for (final o in _occurrences ?? const <FtOccurrence>[]) {
      counts[o.date] = (counts[o.date] ?? 0) + 1;
    }
    final canNavigate = _busyKey == null;
    return RefreshIndicator(
      onRefresh: () => _load(showSpinner: false),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          // ---- 周切换条 ----
          Container(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 10),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    IconButton(
                      key: const ValueKey('ft-prev-week'),
                      tooltip: '上一周',
                      onPressed: canNavigate ? () => _goWeek(-1) : null,
                      icon: const Icon(Icons.chevron_left_rounded),
                    ),
                    Expanded(
                      child: Column(
                        children: [
                          Text(
                            '${monthDay(_weekStart)} – ${monthDay(addDays(_weekStart, 6))}',
                            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_relativeWeekLabel(offset)} · ${_weekStart.year}年',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.primary),
                          ),
                        ],
                      ),
                    ),
                    if (offset != 0)
                      TextButton(
                        key: const ValueKey('ft-this-week'),
                        onPressed: canNavigate ? _goThisWeek : null,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 32),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: const Text('回本周'),
                      ),
                    IconButton(
                      key: const ValueKey('ft-next-week'),
                      tooltip: '下一周',
                      onPressed: canNavigate ? () => _goWeek(1) : null,
                      icon: const Icon(Icons.chevron_right_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    for (var i = 0; i < 7; i++)
                      Expanded(
                        child: _DayCell(
                          day: addDays(_weekStart, i),
                          today: today,
                          count: counts[ymd(addDays(_weekStart, i))] ?? 0,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          ..._buildBody(cs, offset, canNavigate),
        ],
      ),
    );
  }

  List<Widget> _buildBody(ColorScheme cs, int offset, bool canNavigate) {
    if (_loading) {
      return const [
        Padding(
          padding: EdgeInsets.symmetric(vertical: 48),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_error != null && _occurrences == null) {
      return [_ErrorBox(message: _error!, onRetry: () => _load(showSpinner: true))];
    }
    final occs = _occurrences ?? const <FtOccurrence>[];
    final swaps = _swaps ?? const <FtSwap>[];
    final names = _memberNames();
    final myId = _myId;
    final pending = swaps.where((s) => s.isProposed).toList(growable: false);
    final history = swaps.where((s) => !s.isProposed).toList(growable: false);
    final visibleHistory = _showAllSwaps ? history : history.take(_historyPreview).toList(growable: false);
    final sectionTitle = offset == 0 ? '本周轮值' : '${_relativeWeekLabel(offset)}轮值';
    return [
      Row(
        children: [
          Text(sectionTitle, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: cs.primary)),
          const SizedBox(width: 8),
          Text('${occs.length} 项', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ],
      ),
      const SizedBox(height: 8),
      if (occs.isEmpty)
        const _EmptyBox(
          icon: Icons.cleaning_services_outlined,
          title: '这一周没有家务轮值',
          hint: '到「家务」里新增家务并设置轮值顺序后，这里会显示每周的轮值人和可能的换班请求。',
        )
      else
        for (final occ in occs)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _OccurrenceCard(
              occurrence: occ,
              myId: myId,
              names: names,
              busy: _busyKey != null,
              onPropose: () => _propose(occ),
              onRespond: (swap, action) => _respond(swap, action),
            ),
          ),
      const SizedBox(height: 10),
      Row(
        children: [
          Text('换班请求', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: cs.primary)),
          const SizedBox(width: 8),
          if (pending.isNotEmpty)
            _Tag(label: '待回应 ${pending.length}', bg: cs.tertiaryContainer, fg: cs.onTertiaryContainer),
          const Spacer(),
          IconButton(
            key: const ValueKey('ft-refresh-swaps'),
            tooltip: '刷新',
            visualDensity: VisualDensity.compact,
            onPressed: canNavigate ? () => _load(showSpinner: false) : null,
            icon: const Icon(Icons.refresh_rounded, size: 20),
          ),
        ],
      ),
      const SizedBox(height: 4),
      if (swaps.isEmpty)
        const _InlineNote(text: '还没有换班请求。轮值人需要调整时，可以在上方的轮值卡片里发起一次性换班。')
      else ...[
        for (final s in pending)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _SwapCard(
              swap: s,
              myId: myId,
              names: names,
              busy: _busyKey != null,
              onRespond: _respond,
            ),
          ),
        for (final s in visibleHistory)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _SwapCard(
              swap: s,
              myId: myId,
              names: names,
              busy: _busyKey != null,
              onRespond: _respond,
            ),
          ),
        if (history.length > _historyPreview)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const ValueKey('ft-swaps-toggle'),
              onPressed: () => setState(() => _showAllSwaps = !_showAllSwaps),
              child: Text(_showAllSwaps ? '收起历史记录' : '展开全部 ${history.length} 条历史记录'),
            ),
          ),
      ],
    ];
  }
}

/// 周切换条里的单日格子：只用于标记「今天」与当日是否有轮值，不承担筛选。
class _DayCell extends StatelessWidget {
  const _DayCell({required this.day, required this.today, required this.count});

  final DateTime day;
  final String today;
  final int count;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final key = ymd(day);
    final isToday = key == today;
    final isPast = key.compareTo(today) < 0;
    return Column(
      children: [
        Text(
          weekdayShort(day.weekday),
          style: TextStyle(
            fontSize: 11,
            fontWeight: isToday ? FontWeight.w700 : FontWeight.w500,
            color: isToday ? cs.primary : cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 4),
        Container(
          width: 32,
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: isToday ? cs.primary : Colors.transparent,
            shape: BoxShape.circle,
          ),
          child: Text(
            '${day.day}',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: isToday ? cs.onPrimary : (isPast ? cs.onSurfaceVariant : cs.onSurface),
            ),
          ),
        ),
        const SizedBox(height: 4),
        SizedBox(
          height: 5,
          child: count > 0
              ? Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(
                    color: isToday ? cs.primary : cs.tertiary,
                    shape: BoxShape.circle,
                  ),
                )
              : null,
        ),
      ],
    );
  }
}

/// 一次轮值卡片。冲突信息只会出现在 `occurrence.conflict != null`（即本人是轮值人）时。
class _OccurrenceCard extends StatelessWidget {
  const _OccurrenceCard({
    required this.occurrence,
    required this.myId,
    required this.names,
    required this.busy,
    required this.onPropose,
    required this.onRespond,
  });

  final FtOccurrence occurrence;
  final String myId;
  final Map<String, String> names;
  final bool busy;
  final VoidCallback onPropose;
  final void Function(FtSwap swap, String action) onRespond;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final occ = occurrence;
    final assigneeName = _resolveName(occ.assigneeId, occ.assigneeName, names);
    final isAssignee = myId.isNotEmpty && occ.assigneeId == myId;
    final pending = occ.pendingSwap;
    final conflict = occ.conflict;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: .7),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(Icons.cleaning_services_outlined, size: 21, color: cs.onPrimaryContainer),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(occ.title, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, height: 1.3)),
                    const SizedBox(height: 3),
                    Text('轮次：${relativeDayLabel(occ.date)}', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
                  ],
                ),
              ),
              if (occ.swapped)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: _Tag(label: '已换班', bg: cs.secondaryContainer, fg: cs.onSecondaryContainer),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Icon(Icons.person_outline_rounded, size: 17, color: cs.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '本轮轮值：$assigneeName${isAssignee ? '（我）' : ''}',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: isAssignee ? FontWeight.w700 : FontWeight.w500,
                    color: isAssignee ? cs.primary : cs.onSurface,
                  ),
                ),
              ),
            ],
          ),
          if (conflict != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: _ConflictBanner(conflict: conflict),
            ),
          if (pending != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: _buildPending(cs, pending),
            ),
          if (isAssignee && pending == null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  FilledButton.tonalIcon(
                    key: ValueKey('ft-propose:${occ.choreId}:${occ.date}'),
                    onPressed: busy ? null : onPropose,
                    icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                    label: const Text('发起换班'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPending(ColorScheme cs, FtSwap pending) {
    final fromName = _resolveName(pending.fromAssigneeId, pending.fromAssigneeName, names);
    final toName = _resolveName(pending.targetId, pending.targetName, names);
    final forMe = myId.isNotEmpty && pending.isProposed && pending.targetId == myId;
    final byMe = myId.isNotEmpty && pending.isProposed && pending.proposerId == myId;
    final String line;
    if (!pending.isProposed) {
      line = '换班已${swapStatusLabel(pending.status)}';
    } else if (forMe) {
      line = '$fromName 想请你接手这一轮轮值';
    } else if (byMe) {
      line = '已向 $toName 发起换班，等待对方回应';
    } else {
      line = '换班处理中：$fromName → $toName';
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.swap_horiz_rounded, size: 17, color: cs.onTertiaryContainer),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  line,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: cs.onTertiaryContainer,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
          if (pending.isProposed && pending.expiresAt != null)
            Padding(
              padding: const EdgeInsets.only(top: 4, left: 23),
              child: Text(
                '回应截止 ${formatLocalDateTime(pending.expiresAt)}',
                style: TextStyle(fontSize: 11.5, color: cs.onTertiaryContainer.withValues(alpha: .9)),
              ),
            ),
          if (forMe || byMe)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: forMe
                    ? [
                        OutlinedButton(
                          key: ValueKey('ft-swap-decline:${pending.id}:occ'),
                          onPressed: busy ? null : () => onRespond(pending, 'decline'),
                          child: const Text('婉拒'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          key: ValueKey('ft-swap-accept:${pending.id}:occ'),
                          onPressed: busy ? null : () => onRespond(pending, 'accept'),
                          child: const Text('接下'),
                        ),
                      ]
                    : [
                        OutlinedButton(
                          key: ValueKey('ft-swap-withdraw:${pending.id}:occ'),
                          onPressed: busy ? null : () => onRespond(pending, 'withdraw'),
                          child: const Text('撤回请求'),
                        ),
                      ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 本人排班冲突提示：只展示重叠时段与「仅你可见」，不展示任何班次名称或原因。
class _ConflictBanner extends StatelessWidget {
  const _ConflictBanner({required this.conflict});

  final FtConflict conflict;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (!conflict.conflict) {
      return Row(
        children: [
          Icon(Icons.event_available_rounded, size: 16, color: cs.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text('该时段与你的排班不冲突', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
          ),
        ],
      );
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.errorContainer.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 18, color: cs.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '与你在该时段的排班冲突',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onErrorContainer),
                ),
                if (conflict.hasOverlap) ...[
                  const SizedBox(height: 2),
                  Text(
                    '重叠时段：${conflict.maskedTimes}',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onErrorContainer),
                  ),
                ],
                const SizedBox(height: 2),
                Text(
                  '仅你可见，其他家庭成员看不到你的排班信息',
                  style: TextStyle(fontSize: 11.5, color: cs.onErrorContainer.withValues(alpha: .85)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

(Color, Color) _swapStatusColors(ColorScheme cs, String status) {
  switch (status) {
    case swapStatusProposed:
      return (cs.tertiaryContainer, cs.onTertiaryContainer);
    case swapStatusAccepted:
      return (cs.primaryContainer, cs.onPrimaryContainer);
    case swapStatusExpired:
      return (cs.errorContainer, cs.onErrorContainer);
    default:
      return (cs.surfaceContainerHighest, cs.onSurfaceVariant);
  }
}

/// 换班请求列表项：待回应的给目标成员「接下/婉拒」，给发起人「撤回请求」。
class _SwapCard extends StatelessWidget {
  const _SwapCard({
    required this.swap,
    required this.myId,
    required this.names,
    required this.busy,
    required this.onRespond,
  });

  final FtSwap swap;
  final String myId;
  final Map<String, String> names;
  final bool busy;
  final void Function(FtSwap swap, String action) onRespond;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = swap;
    final fromName = _resolveName(s.fromAssigneeId, s.fromAssigneeName, names);
    final toName = _resolveName(s.targetId, s.targetName, names);
    final colors = _swapStatusColors(cs, s.status);
    final forMe = myId.isNotEmpty && s.isProposed && s.targetId == myId;
    final byMe = myId.isNotEmpty && s.isProposed && s.proposerId == myId;
    final String statusLine;
    switch (s.status) {
      case swapStatusAccepted:
        statusLine = '$toName 已接手本次轮值；之后的轮次仍按原来的轮值顺序进行。';
      case swapStatusDeclined:
        statusLine = '$toName 已婉拒，本次仍由 $fromName 轮值。';
      case swapStatusWithdrawn:
        statusLine = '发起人已撤回请求，本次仍由 $fromName 轮值。';
      case swapStatusExpired:
        statusLine = '已超时未回应，本次仍由 $fromName 轮值。';
      default:
        statusLine = s.expiresAt != null
            ? '等待 $toName 回应，截止 ${formatLocalDateTime(s.expiresAt)}。'
            : '等待 $toName 回应。';
    }
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.choreTitle ?? '家务',
                      style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${relativeDayLabel(s.occurrenceDate)} · $fromName → $toName',
                      style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _Tag(label: swapStatusLabel(s.status), bg: colors.$1, fg: colors.$2),
            ],
          ),
          const SizedBox(height: 6),
          Text(statusLine, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.4)),
          if (forMe || byMe)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: forMe
                    ? [
                        OutlinedButton(
                          key: ValueKey('ft-swap-decline:${s.id}:row'),
                          onPressed: busy ? null : () => onRespond(s, 'decline'),
                          child: const Text('婉拒'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          key: ValueKey('ft-swap-accept:${s.id}:row'),
                          onPressed: busy ? null : () => onRespond(s, 'accept'),
                          child: const Text('接下'),
                        ),
                      ]
                    : [
                        OutlinedButton(
                          key: ValueKey('ft-swap-withdraw:${s.id}:row'),
                          onPressed: busy ? null : () => onRespond(s, 'withdraw'),
                          child: const Text('撤回请求'),
                        ),
                      ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 发起换班的底部面板：选择目标成员 + 回应期限；只产出草稿，由页面带 expected_version 提交。
class _ProposeSwapSheet extends StatefulWidget {
  const _ProposeSwapSheet({
    required this.occurrence,
    required this.members,
    required this.currentAssigneeName,
  });

  final FtOccurrence occurrence;
  final List<FtMember> members;
  final String currentAssigneeName;

  @override
  State<_ProposeSwapSheet> createState() => _ProposeSwapSheetState();
}

class _ProposeSwapSheetState extends State<_ProposeSwapSheet> {
  static const List<int> _ttlOptions = [24, 48, 72];

  String? _targetId;
  int _ttlHours = 48;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final occ = widget.occurrence;
    final members = widget.members;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.9),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('发起一次性换班', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(
                '${occ.title} · ${relativeDayLabel(occ.date)} · 当前轮值人 ${widget.currentAssigneeName}',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.4),
              ),
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: .45),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.info_outline_rounded, size: 17, color: cs.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '换班只会调整本次轮值的接手人，不会改动原来的轮值顺序；对方接受后立即生效，拒绝、撤回或超时都保持原轮值人，之后的轮次仍按原顺序进行。',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.45),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const _SheetLabel('请选择接手人'),
              const SizedBox(height: 6),
              if (members.isEmpty)
                const _SheetNotice('家里暂时没有其他成员可以接手。可以先把家人加入同一个家庭后再来发起换班。')
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final m in members)
                      ChoiceChip(
                        key: ValueKey('ft-swap-target:${m.id}'),
                        label: Text(m.name),
                        selected: _targetId == m.id,
                        onSelected: (_) => setState(() => _targetId = m.id),
                      ),
                  ],
                ),
              const SizedBox(height: 14),
              const _SheetLabel('回应期限'),
              const SizedBox(height: 6),
              SegmentedButton<int>(
                showSelectedIcon: false,
                segments: [
                  for (final h in _ttlOptions) ButtonSegment<int>(value: h, label: Text('$h 小时')),
                ],
                selected: <int>{_ttlHours},
                onSelectionChanged: (selection) {
                  if (selection.isNotEmpty) setState(() => _ttlHours = selection.first);
                },
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('ft-swap-sheet-submit'),
                      onPressed: _targetId == null
                          ? null
                          : () => Navigator.of(context).pop(_SwapDraft(targetId: _targetId!, ttlHours: _ttlHours)),
                      child: const Text('发送换班请求'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ===========================================================================
// 车辆交接
// ===========================================================================

class _CompleteDraft {
  const _CompleteDraft({required this.transactionId, required this.nextDueDate});

  final String? transactionId;
  final String? nextDueDate;
}

class _VehicleErrandsTab extends StatefulWidget {
  const _VehicleErrandsTab({required this.state, this.api});

  final AppState state;
  final FamilyTasksApi? api;

  @override
  State<_VehicleErrandsTab> createState() => _VehicleErrandsTabState();
}

class _VehicleErrandsTabState extends State<_VehicleErrandsTab> with AutomaticKeepAliveClientMixin {
  late final FamilyTasksApi _api;

  /// null 表示「全部」。
  String? _status;
  List<FtErrand>? _errands;
  bool _loading = true;
  String? _error;
  String? _busyKey;
  bool _dialogOpen = false;
  int _seq = 0;

  @override
  bool get wantKeepAlive => true;

  String get _myId {
    final raw = widget.state.currentMember?['id'];
    return raw == null ? '' : raw.toString();
  }

  @override
  void initState() {
    super.initState();
    _api = widget.api ?? FamilyTasksApi(widget.state);
    _load(showSpinner: false);
  }

  @override
  void dispose() {
    _seq++;
    super.dispose();
  }

  void _toast(String message, {bool error = false}) {
    if (!mounted) return;
    _showToast(context, message, error: error);
  }

  Map<String, String> _memberNames() {
    final map = <String, String>{};
    for (final row in widget.state.familyMembers) {
      final id = row['id']?.toString() ?? '';
      final name = (row['name']?.toString() ?? '').trim();
      if (id.isNotEmpty) map[id] = name.isEmpty ? '家人' : name;
    }
    return map;
  }

  List<FtMember> _otherMembers() => FtMember.fromRows(widget.state.familyMembers, excludeId: _myId);

  Future<void> _load({required bool showSpinner}) async {
    final seq = ++_seq;
    final status = _status;
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final list = await _api.fetchErrands(status: status);
      if (!mounted || seq != _seq) return;
      setState(() {
        _errands = list;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      if (showSpinner || _errands == null) {
        setState(() {
          _loading = false;
          _error = describeTaskError(e);
        });
      } else {
        setState(() => _loading = false);
        _toast('刷新失败：${describeTaskError(e)}', error: true);
      }
    }
  }

  void _setStatus(String? status) {
    if (_busyKey != null || _dialogOpen || status == _status) return;
    setState(() {
      _status = status;
      _errands = null;
      _error = null;
    });
    _load(showSpinner: true);
  }

  /// 统一的写操作：防重复提交 → 成功提示并刷新 → 409 提示冲突并刷新 → 其他错误提示。
  Future<void> _runAction({
    required String key,
    required Future<Map<String, dynamic>> Function() action,
    required String Function(Map<String, dynamic> result) successText,
  }) async {
    if (_busyKey != null) return;
    setState(() => _busyKey = key);
    try {
      final result = await action();
      if (!mounted) return;
      _toast(successText(result));
      await _load(showSpinner: false);
    } on ApiException catch (err) {
      if (!mounted) return;
      if (err.statusCode == 409) {
        _toast('${describeTaskError(err)}，已为你刷新最新状态', error: true);
        await _load(showSpinner: false);
      } else {
        _toast(describeTaskError(err), error: true);
      }
    } catch (err) {
      if (!mounted) return;
      _toast(describeTaskError(err), error: true);
    } finally {
      if (mounted) setState(() => _busyKey = null);
    }
  }

  Future<void> _accept(FtErrand errand) {
    return _runAction(
      key: 'accept:${errand.id}',
      action: () => _api.acceptErrand(errand.id, errand.version),
      successText: (_) => '已接受任务，完成后记得回到这里标记完成',
    );
  }

  Future<void> _createErrand() async {
    if (_busyKey != null || _dialogOpen) return;
    _dialogOpen = true;
    FtErrand? created;
    try {
      created = await showModalBottomSheet<FtErrand>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        builder: (_) => _CreateErrandSheet(
          api: _api,
          names: _memberNames(),
          members: _otherMembers(),
        ),
      );
    } finally {
      _dialogOpen = false;
    }
    if (!mounted || created == null) return;
    _toast('已发布车辆任务，家人可以查看并接手');
    if (_status != null && _status != errandStatusOpen) {
      // 新任务是「待接受」状态，切回全部才能看到它。
      setState(() {
        _status = null;
        _errands = null;
      });
    }
    await _load(showSpinner: _errands == null);
  }

  Future<void> _complete(FtErrand errand) async {
    if (_busyKey != null || _dialogOpen) return;
    final myId = _myId;
    final isOwner = myId.isNotEmpty && errand.ownerId == myId;
    final expenses = isOwner
        ? FtExpense.listFromTransactions(widget.state.transactions, myId)
        : const <FtExpense>[];
    _dialogOpen = true;
    _CompleteDraft? draft;
    try {
      draft = await showModalBottomSheet<_CompleteDraft>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        builder: (_) => _CompleteErrandSheet(
          errand: errand,
          isOwner: isOwner,
          expenses: expenses,
        ),
      );
    } finally {
      _dialogOpen = false;
    }
    final chosen = draft;
    if (!mounted || chosen == null) return;
    await _runAction(
      key: 'complete:${errand.id}',
      action: () => _api.completeErrand(
        errand.id,
        buildCompleteErrandBody(
          expectedVersion: errand.version,
          transactionId: chosen.transactionId,
          nextDueDate: chosen.nextDueDate,
        ),
      ),
      successText: (result) {
        var msg = '任务已完成';
        if (chosen.transactionId != null) msg += '，已关联所选支出';
        if (chosen.nextDueDate != null) {
          msg += result['source_updated'] == true ? '，下一次维护日期已更新' : '（来源条目未更新，可能已被删除）';
        }
        return msg;
      },
    );
  }

  FtErrand? _errandById(String id) {
    for (final e in _errands ?? const <FtErrand>[]) {
      if (e.id == id) return e;
    }
    return null;
  }

  Future<void> _cancel(FtErrand errand) async {
    if (_busyKey != null || _dialogOpen) return;
    var current = errand;
    var preview = buildVehicleCancelPreview(errand: current, myId: _myId, names: _memberNames());
    // 非车主或任务已结束：不展示影响清单、不发任何写请求（服务端仍会校验 owner 与版本）。
    if (preview == null) return;
    _dialogOpen = true;
    try {
      await showChangeImpactSheet<void>(
        context,
        preview: preview,
        confirmKey: const ValueKey('ft-cancel-confirm'),
        onReload: () async {
          // 409：重新拉取最新任务列表，仅当仍可取消时按最新 version 重算影响。
          await _load(showSpinner: false);
          final fresh = _errandById(errand.id);
          if (fresh == null) return null;
          final next = buildVehicleCancelPreview(errand: fresh, myId: _myId, names: _memberNames());
          if (next == null) return null;
          current = fresh;
          preview = next;
          return next;
        },
        onConfirm: () async {
          if (_busyKey != null) return const ChangeImpactApplyFailed('正在处理，请稍候再试。');
          setState(() => _busyKey = 'cancel:${current.id}');
          try {
            await _api.cancelErrand(current.id, current.version);
            if (mounted) _toast('已取消任务，原到期日保持不变');
            await _load(showSpinner: false);
            return const ChangeImpactApplied();
          } on ApiException catch (err) {
            if (err.statusCode == 409) return ChangeImpactApplyStale(describeTaskError(err));
            return ChangeImpactApplyFailed(describeTaskError(err));
          } catch (err) {
            return ChangeImpactApplyFailed(describeTaskError(err));
          } finally {
            if (mounted) setState(() => _busyKey = null);
          }
        },
      );
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cs = Theme.of(context).colorScheme;
    final canCreate = _busyKey == null && !_dialogOpen;
    return RefreshIndicator(
      onRefresh: () => _load(showSpinner: false),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '需要家人帮忙的保养或预约，可以交给全家一起完成。',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.45),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton.tonalIcon(
                key: const ValueKey('ft-create-errand'),
                onPressed: canCreate ? _createErrand : null,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('发起车辆任务'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.lock_outline_rounded, size: 14, color: cs.onSurfaceVariant),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  '这里只会出现车主明确选择并填写的分享内容；车辆资料、车牌与私人保养备注不会同步给家庭成员。',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.45),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _filterChip(label: '全部', value: null),
                for (final s in vehicleErrandFilters)
                  _filterChip(label: errandStatusLabel(s), value: s),
              ],
            ),
          ),
          const SizedBox(height: 12),
          ..._buildBody(cs),
        ],
      ),
    );
  }

  Widget _filterChip({required String label, required String? value}) {
    final selected = _status == value;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        key: ValueKey('ft-filter-${value ?? 'all'}'),
        label: Text(label),
        selected: selected,
        showCheckmark: false,
        visualDensity: VisualDensity.compact,
        onSelected: _busyKey != null || _dialogOpen ? null : (_) => _setStatus(value),
      ),
    );
  }

  List<Widget> _buildBody(ColorScheme cs) {
    if (_loading) {
      return const [
        Padding(
          padding: EdgeInsets.symmetric(vertical: 48),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_error != null && _errands == null) {
      return [_ErrorBox(message: _error!, onRetry: () => _load(showSpinner: true))];
    }
    final list = _errands ?? const <FtErrand>[];
    if (list.isEmpty) {
      final status = _status;
      return [
        _EmptyBox(
          icon: Icons.directions_car_outlined,
          title: status == null ? '还没有车辆交接任务' : '没有「${errandStatusLabel(status)}」的任务',
          hint: status == null
              ? '车主可以从自己的车辆或保养计划里选择一项，填写愿意分享的备注后发布，再由家人接手完成。'
              : '换个筛选条件看看，或者发起一个新的车辆任务。',
        ),
      ];
    }
    final names = _memberNames();
    final myId = _myId;
    final busy = _busyKey != null;
    return [
      for (final e in list)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _ErrandCard(
            errand: e,
            myId: myId,
            names: names,
            busy: busy,
            onAccept: () => _accept(e),
            onComplete: () => _complete(e),
            onCancel: () => _cancel(e),
          ),
        ),
    ];
  }
}

(Color, Color) _errandStatusColors(ColorScheme cs, String status) {
  switch (status) {
    case errandStatusOpen:
      return (cs.tertiaryContainer, cs.onTertiaryContainer);
    case errandStatusAccepted:
      return (cs.primaryContainer, cs.onPrimaryContainer);
    case errandStatusCompleted:
      return (cs.secondaryContainer, cs.onSecondaryContainer);
    default:
      return (cs.surfaceContainerHighest, cs.onSurfaceVariant);
  }
}

/// 家庭侧的车辆任务卡片：只展示任务名、日期、显式分享的备注与流程信息。
class _ErrandCard extends StatelessWidget {
  const _ErrandCard({
    required this.errand,
    required this.myId,
    required this.names,
    required this.busy,
    required this.onAccept,
    required this.onComplete,
    required this.onCancel,
  });

  final FtErrand errand;
  final String myId;
  final Map<String, String> names;
  final bool busy;
  final VoidCallback onAccept;
  final VoidCallback onComplete;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final e = errand;
    final ownerName = myId.isNotEmpty && e.ownerId == myId ? '我' : _resolveName(e.ownerId, null, names);
    final assigneeName = _resolveName(e.assigneeId, null, names);
    final completedByName = _resolveName(e.completedBy, null, names);
    final statusColors = _errandStatusColors(cs, e.status);
    final canAccept = myId.isNotEmpty && e.isOpen && (e.assigneeId == null || e.assigneeId == myId);
    final canComplete = myId.isNotEmpty && e.isAccepted && (e.ownerId == myId || e.assigneeId == myId);
    final canCancel = myId.isNotEmpty && e.ownerId == myId && (e.isOpen || e.isAccepted);
    final hasActions = canAccept || canComplete || canCancel;
    final dueLine = e.dueDateChanged
        ? '到期日 ${e.dueDate} · ${relativeDayLabel(e.dueDate)}\n原定到期日 ${e.originalDueDate}'
        : '到期日 ${e.dueDate} · ${relativeDayLabel(e.dueDate)}';
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: .7),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(Icons.directions_car_outlined, size: 22, color: cs.onPrimaryContainer),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(e.title, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, height: 1.3)),
                    const SizedBox(height: 3),
                    Text(dueLine, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.4)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _Tag(label: errandStatusLabel(e.status), bg: statusColors.$1, fg: statusColors.$2),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _MetaPill(
                icon: Icons.person_outline_rounded,
                label: _assigneeLine(e, assigneeName, completedByName),
              ),
              _MetaPill(icon: Icons.account_circle_outlined, label: '车主：$ownerName'),
              if (e.hasLinkedExpense) const _MetaPill(icon: Icons.receipt_long_outlined, label: '已关联支出'),
              if (e.nextDueDate != null) _MetaPill(icon: Icons.event_repeat_outlined, label: '下次维护 ${e.nextDueDate}'),
            ],
          ),
          if (e.note != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: .55),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(Icons.sticky_note_2_outlined, size: 17, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '车主分享的备注',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(e.note!, style: const TextStyle(fontSize: 13.5, height: 1.45)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (e.isCancelled)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '已取消 · 原到期日保持不变',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
          if (hasActions)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (canCancel)
                    TextButton(
                      key: ValueKey('ft-errand-cancel:${e.id}'),
                      onPressed: busy ? null : onCancel,
                      style: TextButton.styleFrom(foregroundColor: cs.error),
                      child: const Text('取消任务'),
                    ),
                  if (canCancel && (canAccept || canComplete)) const SizedBox(width: 8),
                  if (canAccept)
                    FilledButton.tonal(
                      key: ValueKey('ft-errand-accept:${e.id}'),
                      onPressed: busy ? null : onAccept,
                      child: const Text('接受任务'),
                    ),
                  if (canComplete)
                    FilledButton(
                      key: ValueKey('ft-errand-complete:${e.id}'),
                      onPressed: busy ? null : onComplete,
                      child: const Text('完成任务'),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  String _assigneeLine(FtErrand e, String assigneeName, String completedByName) {
    final me = myId;
    if (e.isCancelled) return '已取消，不再需要接手';
    if (e.isOpen) {
      if (e.assigneeId == null) return '开放池 · 家人都可接手';
      final picked = e.assigneeId == me ? '我' : assigneeName;
      return '指定给 $picked · 等待接受';
    }
    if (e.isAccepted) {
      final who = e.assigneeId == me ? '我' : assigneeName;
      return '接手人：$who';
    }
    if (e.isCompleted) {
      final String who;
      if (e.completedBy == null) {
        who = e.assigneeId == null ? '家人' : (e.assigneeId == me ? '我' : assigneeName);
      } else {
        who = e.completedBy == me ? '我' : completedByName;
      }
      return '完成人：$who';
    }
    return '状态：${errandStatusLabel(e.status)}';
  }
}

/// 「发起车辆任务」底部面板：选车辆 → 只选一个条目 → 填写愿意共享的备注 → 开放池或指定成员。
class _CreateErrandSheet extends StatefulWidget {
  const _CreateErrandSheet({
    required this.api,
    required this.names,
    required this.members,
  });

  final FamilyTasksApi api;
  final Map<String, String> names;
  final List<FtMember> members;

  @override
  State<_CreateErrandSheet> createState() => _CreateErrandSheetState();
}

class _CreateErrandSheetState extends State<_CreateErrandSheet> {
  final TextEditingController _noteController = TextEditingController();

  List<FtVehicle>? _vehicles;
  bool _loadingVehicles = true;
  String? _vehiclesError;
  String? _vehicleId;

  int _itemSeq = 0;
  List<FtErrandItem>? _items;
  bool _loadingItems = false;
  String? _itemsError;
  FtErrandItem? _selectedItem;

  String? _assigneeId;
  bool _submitting = false;
  String? _submitError;

  @override
  void initState() {
    super.initState();
    _loadVehicles();
  }

  @override
  void dispose() {
    _itemSeq++;
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _loadVehicles() async {
    setState(() {
      _loadingVehicles = true;
      _vehiclesError = null;
    });
    try {
      final list = await widget.api.fetchOwnedVehicles();
      if (!mounted) return;
      final autoPick = list.length == 1 ? list.first.id : null;
      setState(() {
        _vehicles = list;
        _loadingVehicles = false;
        if (autoPick != null && _vehicleId == null) _vehicleId = autoPick;
      });
      if (autoPick != null && _vehicleId == autoPick) {
        await _loadItems(autoPick);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingVehicles = false;
        _vehiclesError = describeTaskError(e);
      });
    }
  }

  void _selectVehicle(String id) {
    if (_submitting || id == _vehicleId) return;
    setState(() {
      _vehicleId = id;
      _selectedItem = null;
      _items = null;
      _itemsError = null;
    });
    _loadItems(id);
  }

  Future<void> _loadItems(String vehicleId) async {
    final seq = ++_itemSeq;
    setState(() {
      _loadingItems = true;
      _itemsError = null;
      _items = null;
      _selectedItem = null;
    });
    try {
      final list = await widget.api.fetchErrandItems(vehicleId);
      if (!mounted || seq != _itemSeq) return;
      setState(() {
        _items = list;
        _loadingItems = false;
      });
    } catch (e) {
      if (!mounted || seq != _itemSeq) return;
      setState(() {
        _loadingItems = false;
        _itemsError = describeTaskError(e);
      });
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final vehicleId = _vehicleId;
    final item = _selectedItem;
    if (vehicleId == null || item == null) {
      setState(() => _submitError = '请先选择车辆，再选择要共享的条目');
      return;
    }
    final note = _noteController.text.trim();
    if (note.length > 2000) {
      setState(() => _submitError = '共享备注最多 2000 字');
      return;
    }
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    try {
      final created = await widget.api.createErrand(buildCreateErrandBody(
        vehicleId: vehicleId,
        item: item,
        sharedNote: note,
        assigneeId: _assigneeId,
      ));
      if (!mounted) return;
      final raw = created['errand'];
      if (raw is Map) {
        Navigator.of(context).pop(FtErrand.fromJson(Map<String, dynamic>.from(raw)));
      } else {
        setState(() {
          _submitting = false;
          _submitError = '服务端返回的数据不完整，请关闭后刷新列表查看';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = describeTaskError(e);
      });
    }
  }

  String _assigneeLabel(String? id) {
    if (id == null) return '';
    for (final m in widget.members) {
      if (m.id == id) return m.name;
    }
    return widget.names[id] ?? '家人';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final vehicles = _vehicles ?? const <FtVehicle>[];
    final items = _items ?? const <FtErrandItem>[];
    final selectedKey = _selectedItem?.key;
    final assigneeId = _assigneeId;
    final submitError = _submitError;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.9),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('发起车辆任务', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(
                '从你的车辆资料或保养计划里选择一项。家人只会看到任务名、到期日和你在这里明确填写的共享备注。',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.45),
              ),
              const SizedBox(height: 14),
              const _SheetLabel('1. 选择车辆'),
              const SizedBox(height: 6),
              if (_loadingVehicles)
                const _SheetLoading('正在读取你的车辆…')
              else if (_vehiclesError != null)
                _SheetError(message: _vehiclesError!, onRetry: _loadVehicles)
              else if (vehicles.isEmpty)
                const _SheetNotice('还没有车辆资料。请先在「车辆」里新增车辆与保养日期后，再来发起车辆任务。')
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final v in vehicles)
                      ChoiceChip(
                        key: ValueKey('ft-vehicle:${v.id}'),
                        label: Text(v.name),
                        selected: _vehicleId == v.id,
                        onSelected: _submitting ? null : (_) => _selectVehicle(v.id),
                      ),
                  ],
                ),
              if (_vehicleId != null) ...[
                const SizedBox(height: 14),
                const _SheetLabel('2. 选择要共享的条目'),
                const SizedBox(height: 6),
                if (_loadingItems)
                  const _SheetLoading('正在读取可分享的维护条目…')
                else if (_itemsError != null)
                  _SheetError(message: _itemsError!, onRetry: () => _loadItems(_vehicleId!))
                else if (items.isEmpty)
                  const _SheetNotice('这辆车暂时没有可分享的到期条目。可以到「车辆」里补充保养计划或到期日后重试。')
                else ...[
                  for (final item in items)
                    _ErrandItemTile(
                      key: ValueKey('ft-errand-item:${item.key}'),
                      item: item,
                      selected: selectedKey == item.key,
                      enabled: !_submitting,
                      onTap: () {
                        if (_submitting) return;
                        setState(() => _selectedItem = item);
                      },
                    ),
                  Text(
                    '只会共享你选中的这一项，车辆上的其他日期与记录不会被带出。',
                    style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.4),
                  ),
                ],
                const SizedBox(height: 14),
                const _SheetLabel('3. 共享备注（可选 · 会展示给家人）'),
                const SizedBox(height: 6),
                TextField(
                  key: const ValueKey('ft-shared-note-field'),
                  controller: _noteController,
                  enabled: !_submitting,
                  minLines: 2,
                  maxLines: 4,
                  maxLength: 2000,
                  textInputAction: TextInputAction.newline,
                  onChanged: (_) {
                    if (_submitError != null) setState(() => _submitError = null);
                  },
                  decoration: InputDecoration(
                    hintText: '例如：周六上午顺路去换机油，大概 300 元，谢谢！',
                    helperText: '只填写愿意让家人看到的内容；这条共享备注会展示给家人，不会自动带上车辆的原始备注。',
                    helperMaxLines: 2,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    filled: true,
                    fillColor: cs.surfaceContainerHighest.withValues(alpha: .35),
                  ),
                ),
                const SizedBox(height: 10),
                const _SheetLabel('4. 由谁接手（可选）'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ChoiceChip(
                      key: const ValueKey('ft-assignee:open'),
                      label: const Text('开放池 · 家人都可接手'),
                      selected: assigneeId == null,
                      onSelected: _submitting ? null : (_) => setState(() => _assigneeId = null),
                    ),
                    for (final m in widget.members)
                      ChoiceChip(
                        key: ValueKey('ft-assignee:${m.id}'),
                        label: Text('指定给 ${m.name}'),
                        selected: assigneeId == m.id,
                        onSelected: _submitting ? null : (_) => setState(() => _assigneeId = m.id),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  assigneeId == null
                      ? '发布后家庭成员都可以在「车辆交接」里接受任务；你也可以自己接受后完成。'
                      : '发布后只有 ${_assigneeLabel(assigneeId)} 可以接受该任务，其他家人可以看到但无法接手。',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.45),
                ),
                if (submitError != null) _SubmitErrorBanner(message: submitError),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        key: const ValueKey('ft-errand-sheet-cancel'),
                        onPressed: _submitting ? null : () => Navigator.of(context).pop(),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('ft-errand-sheet-submit'),
                        onPressed: _submitting || _selectedItem == null ? null : _submit,
                        child: _submitting
                            ? Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
                                  ),
                                  const SizedBox(width: 8),
                                  const Text('发布中…'),
                                ],
                              )
                            : const Text('发布任务'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 可分享维护条目的单选行。模型里没有来源备注字段，这里也不会展示任何来源备注。
class _ErrandItemTile extends StatelessWidget {
  const _ErrandItemTile({
    super.key,
    required this.item,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final FtErrandItem item;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final lastDone = item.lastDoneAt;
    final lastDoneShort = lastDone == null ? null : (lastDone.length >= 10 ? lastDone.substring(0, 10) : lastDone);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected
            ? cs.primaryContainer.withValues(alpha: .7)
            : cs.surfaceContainerHighest.withValues(alpha: .45),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: enabled ? onTap : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Row(
              children: [
                Icon(
                  selected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                  size: 20,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(item.name, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 2),
                      Text(
                        '${item.sourceLabel} · 到期日 ${item.dueDate}',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                if (lastDoneShort != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text(
                      '上次 $lastDoneShort',
                      style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 「完成任务」底部面板：可选关联车主本人的已有支出 + 可选下次维护日期；只产出草稿。
class _CompleteErrandSheet extends StatefulWidget {
  const _CompleteErrandSheet({
    required this.errand,
    required this.isOwner,
    required this.expenses,
  });

  final FtErrand errand;
  final bool isOwner;
  final List<FtExpense> expenses;

  @override
  State<_CompleteErrandSheet> createState() => _CompleteErrandSheetState();
}

class _CompleteErrandSheetState extends State<_CompleteErrandSheet> {
  String? _expenseId;
  String? _nextDueDate;
  bool _pickingDate = false;

  FtExpense? _selectedExpense() {
    final id = _expenseId;
    if (id == null) return null;
    for (final e in widget.expenses) {
      if (e.id == id) return e;
    }
    return null;
  }

  Future<void> _pickExpense() async {
    if (_expenseId != null && _selectedExpense() == null) {
      // 缓存里已找不到这笔支出时，允许直接清除后重选。
      setState(() => _expenseId = null);
    }
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => _ExpensePickerSheet(
        expenses: widget.expenses,
        selectedId: _expenseId,
      ),
    );
    if (!mounted || picked == null) return;
    setState(() => _expenseId = picked.isEmpty ? null : picked);
  }

  Future<void> _pickNextDueDate() async {
    if (_pickingDate) return;
    _pickingDate = true;
    try {
      final now = DateTime.now();
      final first = DateTime(now.year - 1, 1, 1);
      final last = DateTime(now.year + 10, 12, 31);
      var initial = tryParseYmd(_nextDueDate) ?? addDays(DateTime(now.year, now.month, now.day), 30);
      if (initial.isBefore(first)) initial = first;
      if (initial.isAfter(last)) initial = last;
      final picked = await showDatePicker(
        context: context,
        initialDate: initial,
        firstDate: first,
        lastDate: last,
        helpText: '选择下次维护日期',
        cancelText: '取消',
        confirmText: '确定',
      );
      if (!mounted || picked == null) return;
      setState(() => _nextDueDate = ymd(picked));
    } finally {
      _pickingDate = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final errand = widget.errand;
    final selectedExpense = _selectedExpense();
    final expenseId = _expenseId;
    final nextDue = _nextDueDate;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.9),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('完成任务', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(
                '${errand.title} · 到期日 ${errand.dueDate}',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.4),
              ),
              const SizedBox(height: 6),
              Text(
                '完成后任务会标记为已完成；本次到期日会作为历史保留，不会被改动。',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.45),
              ),
              const SizedBox(height: 14),
              if (widget.isOwner) ...[
                const _SheetLabel('关联已有支出（可选）'),
                const SizedBox(height: 6),
                if (selectedExpense != null)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
                    decoration: BoxDecoration(
                      color: cs.primaryContainer.withValues(alpha: .5),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.receipt_long_outlined, size: 18, color: cs.onPrimaryContainer),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                selectedExpense.displayTitle,
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, height: 1.3),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${selectedExpense.dateShort} · ${formatMoney(selectedExpense.amount)}',
                                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                        TextButton(
                          key: const ValueKey('ft-expense-clear'),
                          onPressed: () => setState(() => _expenseId = null),
                          child: const Text('清除'),
                        ),
                      ],
                    ),
                  )
                else if (expenseId != null)
                  const _SheetNotice('已选择的支出不在当前缓存里，提交时会由服务端校验；也可以清除后重新选择。')
                else
                  Text('还没有选择支出记录。', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('ft-pick-expense'),
                      onPressed: _pickExpense,
                      icon: const Icon(Icons.receipt_long_outlined, size: 17),
                      label: Text(selectedExpense == null && expenseId == null ? '选择支出' : '更换支出'),
                    ),
                    if (expenseId != null && selectedExpense == null)
                      TextButton(
                        key: const ValueKey('ft-expense-clear-fallback'),
                        onPressed: () => setState(() => _expenseId = null),
                        child: const Text('不关联支出'),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  widget.expenses.isEmpty
                      ? '记账里还没有可关联的支出。可以先到记账页记一笔，或直接完成任务。'
                      : '只会记录关联关系，不会修改这笔支出的金额、分类或备注。',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.4),
                ),
              ] else
                const _SheetNotice('只有车主可以把这次维护关联到已有支出。你可以直接完成任务，完成人会被记录为当前账号。'),
              const SizedBox(height: 14),
              const _SheetLabel('下次维护日期（可选）'),
              const SizedBox(height: 6),
              if (nextDue != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer.withValues(alpha: .55),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.event_repeat_outlined, size: 18, color: cs.onSecondaryContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '下次维护：$nextDue',
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('ft-next-due-clear'),
                        tooltip: '清除日期',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => setState(() => _nextDueDate = null),
                        icon: const Icon(Icons.close_rounded, size: 18),
                      ),
                    ],
                  ),
                )
              else
                Text('还没有设置下次维护日期。', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('ft-pick-next-due'),
                onPressed: _pickNextDueDate,
                icon: const Icon(Icons.calendar_month_outlined, size: 17),
                label: Text(nextDue == null ? '选择下一次维护日期' : '更改日期'),
              ),
              const SizedBox(height: 4),
              Text(
                '设置后会推进车辆或保养计划的下一次日期，并记录本次完成时间；不设置则只把任务标记为完成。',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.4),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('ft-complete-cancel'),
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('再想想'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('ft-complete-confirm'),
                      onPressed: () => Navigator.of(context).pop(
                        _CompleteDraft(transactionId: _expenseId, nextDueDate: _nextDueDate),
                      ),
                      child: const Text('确认完成'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 关联支出选择器：只展示本人的支出缓存；返回 null 表示关闭，空串表示不关联。
class _ExpensePickerSheet extends StatelessWidget {
  const _ExpensePickerSheet({required this.expenses, required this.selectedId});

  final List<FtExpense> expenses;
  final String? selectedId;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.72),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Text('选择要关联的支出', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
            child: Text(
              '只列出你自己记账里的支出记录；关联不会改动支出本身。',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.4),
            ),
          ),
          ListTile(
            key: const ValueKey('ft-expense:none'),
            leading: Icon(
              selectedId == null ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
              color: selectedId == null ? cs.primary : cs.onSurfaceVariant,
            ),
            title: const Text('不关联支出'),
            onTap: () => Navigator.of(context).pop(''),
          ),
          const Divider(height: 1),
          if (expenses.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
              child: Text(
                '记账里还没有可关联的支出。可以先到记账页记一笔，或直接完成任务。',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.45),
              ),
            )
          else
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.only(bottom: 20),
                itemCount: expenses.length,
                separatorBuilder: (_, _) => const Divider(height: 1, indent: 16, endIndent: 16),
                itemBuilder: (_, index) {
                  final e = expenses[index];
                  final selected = e.id == selectedId;
                  return ListTile(
                    key: ValueKey('ft-expense:${e.id}'),
                    selected: selected,
                    leading: Icon(
                      selected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                      color: selected ? cs.primary : cs.onSurfaceVariant,
                    ),
                    title: Text(e.displayTitle, maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text(e.dateShort),
                    trailing: Text(
                      formatMoney(e.amount),
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                    ),
                    onTap: () => Navigator.of(context).pop(e.id),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

// ===========================================================================
// 公共小组件与工具
// ===========================================================================

String _resolveName(String? id, String? fallback, Map<String, String> names) {
  final f = fallback?.trim() ?? '';
  if (f.isNotEmpty) return f;
  final key = id?.trim() ?? '';
  if (key.isEmpty) return '家人';
  return names[key] ?? '家人';
}

void _showToast(BuildContext context, String message, {bool error = false}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final cs = Theme.of(context).colorScheme;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: error ? Text(message, style: TextStyle(color: cs.onError)) : Text(message),
      backgroundColor: error ? cs.error : null,
      duration: Duration(seconds: error ? 3 : 2),
    ),
  );
}

class _SheetLabel extends StatelessWidget {
  const _SheetLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w700,
        color: Theme.of(context).colorScheme.onSurface,
      ),
    );
  }
}

class _SheetNotice extends StatelessWidget {
  const _SheetNotice(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: .45),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(text, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.45)),
    );
  }
}

class _SheetLoading extends StatelessWidget {
  const _SheetLoading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant))),
        ],
      ),
    );
  }
}

class _SheetError extends StatelessWidget {
  const _SheetError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.errorContainer.withValues(alpha: .45),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 18, color: cs.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message, style: TextStyle(fontSize: 12.5, color: cs.onErrorContainer, height: 1.4)),
          ),
          const SizedBox(width: 6),
          TextButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    );
  }
}

class _SubmitErrorBanner extends StatelessWidget {
  const _SubmitErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.errorContainer.withValues(alpha: .5),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline_rounded, size: 17, color: cs.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message, style: TextStyle(fontSize: 12.5, color: cs.onErrorContainer, height: 1.4)),
          ),
        ],
      ),
    );
  }
}

class _ErrorBox extends StatelessWidget {
  const _ErrorBox({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: [
          Icon(Icons.cloud_off_rounded, size: 36, color: cs.onSurfaceVariant),
          const SizedBox(height: 10),
          const Text('加载失败', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.45),
          ),
          const SizedBox(height: 10),
          FilledButton.tonal(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    );
  }
}

class _EmptyBox extends StatelessWidget {
  const _EmptyBox({required this.icon, required this.title, required this.hint});

  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: [
          Icon(icon, size: 38, color: cs.onSurfaceVariant),
          const SizedBox(height: 10),
          Text(title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(
            hint,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.5),
          ),
        ],
      ),
    );
  }
}

class _InlineNote extends StatelessWidget {
  const _InlineNote({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Text(text, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.5)),
    );
  }
}

class _Tag extends StatelessWidget {
  const _Tag({required this.label, required this.bg, required this.fg});

  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
      child: Text(
        label,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: fg, height: 1.2),
      ),
    );
  }
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: .5),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: cs.onSurfaceVariant),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}
