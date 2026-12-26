// ignore_for_file: deprecated_member_use
// LifeOS 2.7.x · 售后管理入口页（D：退货 / 换货 / 换新 / 保修）。
//
// 路由契约：`AfterSalesPage({super.key, required this.state})`。
// 页面结构：摘要（处理中 / 部分结清 / 已结清 单数 + 可退/已退到账/待退分）→
// 状态与处理方式筛选（概览始终是全量）→ 售后单卡片列表 → 详情 / 新建。
// 所有金额都是整数「分」；日期只展示已知值，留空显示未知、绝不补造。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/common/app_card.dart';
import 'after_sales_create_page.dart';
import 'after_sales_detail_page.dart';
import 'after_sales_models.dart';
import 'after_sales_repository.dart';
import 'after_sales_widgets.dart';

class AfterSalesPage extends StatefulWidget {
  const AfterSalesPage({super.key, required this.state});

  final AppState state;

  @override
  State<AfterSalesPage> createState() => _AfterSalesPageState();
}

class _AfterSalesPageState extends State<AfterSalesPage> {
  static const int _pageSize = 20;
  static const List<(String?, String)> _statusOptions = <(String?, String)>[
    (null, '全部'),
    ('open', '处理中'),
    ('partially_settled', '部分结清'),
    ('settled', '已结清'),
  ];
  static const List<(String?, String)> _resolutionOptions = <(String?, String)>[
    (null, '全部'),
    ('return', '退货退款'),
    ('exchange', '换货'),
    ('asset', '换新'),
    ('warranty', '保修'),
  ];

  late AfterSalesRepository _repo;
  final ScrollController _scroll = ScrollController();

  AfterSalesSummary _summary = const AfterSalesSummary();
  List<AfterSalesCase> _items = const <AfterSalesCase>[];
  int _count = 0;
  bool _hasLoaded = false;
  bool _initialLoading = true;
  bool _refreshing = false;
  bool _loadingMore = false;
  String? _error;
  String? _statusFilter;
  String? _resolutionFilter;
  int _reqSeq = 0;

  @override
  void initState() {
    super.initState();
    _repo = AfterSalesRepository(widget.state);
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reload();
    });
  }

  @override
  void didUpdateWidget(covariant AfterSalesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) {
      _repo = AfterSalesRepository(widget.state);
      _reqSeq++;
      _reload();
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    if (pos.pixels >= pos.maxScrollExtent - 300) _loadMore();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _reload() async {
    final seq = ++_reqSeq;
    if (!mounted) return;
    setState(() {
      _refreshing = true;
      _error = null;
      _initialLoading = _items.isEmpty;
    });
    try {
      final res = await _repo.list(
        status: _statusFilter,
        resolution: _resolutionFilter,
        limit: _pageSize,
        offset: 0,
      );
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _items = res.items;
        _count = res.count;
        _summary = res.summary;
        _hasLoaded = true;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _reqSeq) return;
      setState(() => _error = afterSalesErrorText(e));
    } finally {
      if (mounted && seq == _reqSeq) {
        setState(() {
          _refreshing = false;
          _initialLoading = false;
        });
      }
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _refreshing || _items.length >= _count) return;
    final seq = _reqSeq;
    final offset = _items.length;
    setState(() => _loadingMore = true);
    try {
      final res = await _repo.list(
        status: _statusFilter,
        resolution: _resolutionFilter,
        limit: _pageSize,
        offset: offset,
      );
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        final seen = <String>{for (final c in _items) c.id};
        _items = <AfterSalesCase>[
          ..._items,
          ...res.items.where((c) => seen.add(c.id)),
        ];
        _count = res.count;
        _summary = res.summary;
        _hasLoaded = true;
      });
    } catch (e) {
      if (!mounted || seq != _reqSeq) return;
      _showSnack('加载更多失败：${afterSalesErrorText(e)}');
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  void _resetAndReload() {
    _reqSeq++; // 让仍在路上的旧筛选请求作废
    setState(() {
      _items = const <AfterSalesCase>[];
      _count = 0;
      _initialLoading = true;
      _refreshing = false;
      _loadingMore = false;
      _error = null;
    });
    _reload();
  }

  void _setStatusFilter(String? value) {
    if (_statusFilter == value) return;
    _statusFilter = value;
    _resetAndReload();
  }

  void _setResolutionFilter(String? value) {
    if (_resolutionFilter == value) return;
    _resolutionFilter = value;
    _resetAndReload();
  }

  void _clearFilters() {
    if (_statusFilter == null && _resolutionFilter == null) return;
    _statusFilter = null;
    _resolutionFilter = null;
    _resetAndReload();
  }

  Future<void> _openCreate() async {
    final created = await Navigator.of(context).push<AfterSalesCase>(
      MaterialPageRoute<AfterSalesCase>(
        builder: (_) => AfterSalesCreatePage(state: widget.state),
      ),
    );
    if (!mounted) return;
    if (created != null) {
      _showSnack('已创建售后单「${created.title}」。');
      await _reload();
    }
  }

  Future<void> _openDetail(AfterSalesCase c) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) =>
            AfterSalesDetailPage(state: widget.state, caseId: c.id, initial: c),
      ),
    );
    if (!mounted) return;
    await _reload();
  }

  AfterSalesItem? _nearestDeadlineItem(AfterSalesCase c) {
    AfterSalesItem? best;
    int rank(AfterSalesItem it) {
      final d = it.daysUntilDeadline;
      if (d != null) return d;
      final parsed = parseYmd(it.deadline);
      if (parsed != null) {
        final now = DateTime.now();
        return parsed.difference(DateTime(now.year, now.month, now.day)).inDays;
      }
      return 1 << 30;
    }

    for (final it in c.items) {
      final d = it.deadline;
      if (d == null || d.trim().isEmpty) continue;
      if (it.status == 'settled' || it.status == 'replacement_received') {
        continue;
      }
      if (best == null || rank(it) < rank(best)) best = it;
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('售后管理'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('after_sales_refresh'),
            tooltip: '刷新',
            onPressed: _refreshing ? null : _reload,
            icon: _refreshing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('after_sales_create'),
        onPressed: _openCreate,
        backgroundColor: cs.primary,
        foregroundColor: cs.onPrimary,
        icon: const Icon(Icons.add_rounded),
        label: const Text('新建售后'),
      ),
      body: RefreshIndicator(
        onRefresh: _reload,
        color: cs.primary,
        child: CustomScrollView(
          controller: _scroll,
          physics: const AlwaysScrollableScrollPhysics(),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: <Widget>[
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    _buildSummaryCard(context),
                    const SizedBox(height: 12),
                    _buildFilters(context),
                    if (_error != null && _items.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: AfterSalesBanner(
                          key: const ValueKey('after_sales_list_error'),
                          message: '刷新失败：$_error',
                          tone: AfterSalesTone.danger,
                          icon: Icons.cloud_off_rounded,
                          action: TextButton(
                            onPressed: _reload,
                            child: const Text('重试'),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (_initialLoading && _items.isEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: EdgeInsets.only(bottom: 80),
                    child: CircularProgressIndicator(),
                  ),
                ),
              )
            else if (_error != null && _items.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _buildErrorState(context),
              )
            else if (_items.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _buildEmptyState(context),
              )
            else ...<Widget>[
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                sliver: SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, index) => _buildCaseCard(context, _items[index]),
                    childCount: _items.length,
                  ),
                ),
              ),
              SliverToBoxAdapter(child: _buildListFooter(context)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = _summary;
    final loaded = _hasLoaded;
    final successColor = afterSalesToneColor(context, AfterSalesTone.success);
    final warningColor = afterSalesToneColor(context, AfterSalesTone.warning);
    return AppCard(
      key: const ValueKey('after_sales_summary'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '售后概览',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
              ),
              Text(
                loaded ? '共 ${s.total} 单' : '加载中…',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              _countStat(
                context,
                label: '处理中',
                value: loaded ? '${s.open}' : '—',
                tone: AfterSalesTone.info,
              ),
              _countStat(
                context,
                label: '部分结清',
                value: loaded ? '${s.partiallySettled}' : '—',
                tone: AfterSalesTone.warning,
              ),
              _countStat(
                context,
                label: '已结清',
                value: loaded ? '${s.settled}' : '—',
                tone: AfterSalesTone.success,
              ),
            ],
          ),
          const SizedBox(height: 11),
          Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.45)),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              _summaryMoneyStat(
                context,
                label: '可退合计',
                value: loaded ? formatCents(s.refundableCents) : '—',
              ),
              _summaryMoneyStat(
                context,
                label: '已退到账',
                value: loaded ? formatCents(s.refundedCents) : '—',
                color: loaded && s.refundedCents > 0 ? successColor : null,
              ),
              _summaryMoneyStat(
                context,
                label: '待退',
                value: loaded ? formatCents(s.remainingCents) : '—',
                color: !loaded
                    ? null
                    : (s.remainingCents > 0 ? warningColor : successColor),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            '仅退货退款条目计入可退 / 已退 / 待退；换货、换新、保修不产生可退金额。',
            style: TextStyle(
              fontSize: 11,
              height: 1.4,
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _countStat(
    BuildContext context, {
    required String label,
    required String value,
    required AfterSalesTone tone,
  }) {
    final cs = Theme.of(context).colorScheme;
    final color = afterSalesToneColor(context, tone);
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Text(
                value,
                style: TextStyle(
                  fontSize: 21,
                  height: 1.15,
                  fontWeight: FontWeight.w700,
                  color: value == '—' ? cs.onSurfaceVariant : color,
                ),
              ),
              if (value != '—') ...<Widget>[
                const SizedBox(width: 3),
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    '单',
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _summaryMoneyStat(
    BuildContext context, {
    required String label,
    required String value,
    Color? color,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
                color: value == '—'
                    ? cs.onSurfaceVariant
                    : (color ?? cs.onSurface),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilters(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget groupLabel(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: cs.onSurfaceVariant,
        ),
      ),
    );
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          groupLabel('状态'),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final o in _statusOptions)
                _filterChip(
                  context,
                  chipKey: ValueKey('after_sales_status_${o.$1 ?? 'all'}'),
                  label: o.$2,
                  selected: _statusFilter == o.$1,
                  onTap: () => _setStatusFilter(o.$1),
                ),
            ],
          ),
          const SizedBox(height: 10),
          groupLabel('处理方式'),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final o in _resolutionOptions)
                _filterChip(
                  context,
                  chipKey: ValueKey(
                    'after_sales_resolution_filter_${o.$1 ?? 'all'}',
                  ),
                  label: o.$2,
                  selected: _resolutionFilter == o.$1,
                  onTap: () => _setResolutionFilter(o.$1),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _filterChip(
    BuildContext context, {
    required Key chipKey,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ChoiceChip(
      key: chipKey,
      label: Text(label),
      selected: selected,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      labelPadding: const EdgeInsets.symmetric(horizontal: 2),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.6),
      selectedColor: cs.primary,
      side: BorderSide(
        color: selected ? cs.primary : cs.outlineVariant.withValues(alpha: 0.6),
      ),
      labelStyle: TextStyle(
        fontSize: 12.5,
        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        color: selected ? cs.onPrimary : cs.onSurface,
      ),
      onSelected: (_) => onTap(),
    );
  }

  Widget _buildCaseCard(BuildContext context, AfterSalesCase c) {
    final cs = Theme.of(context).colorScheme;
    final successColor = afterSalesToneColor(context, AfterSalesTone.success);
    final warningColor = afterSalesToneColor(context, AfterSalesTone.warning);
    final dangerColor = afterSalesToneColor(context, AfterSalesTone.danger);
    final shownItems = c.items.take(4).toList(growable: false);
    final nearest = _nearestDeadlineItem(c);
    final days = nearest?.daysUntilDeadline;
    final overdue =
        nearest != null &&
        (nearest.deadlineState == 'overdue' || (days != null && days < 0));
    final dueToday =
        nearest != null &&
        !overdue &&
        (nearest.deadlineState == 'due_today' || days == 0);
    final soon =
        nearest != null &&
        !overdue &&
        !dueToday &&
        days != null &&
        days > 0 &&
        days <= 3;
    final deadlineColor = overdue
        ? dangerColor
        : (dueToday || soon ? warningColor : cs.onSurfaceVariant);

    String deadlineText;
    if (nearest == null) {
      deadlineText = '期限未填写（未知）';
    } else {
      String suffix;
      if (overdue) {
        suffix = days != null ? ' · 已逾期 ${-days} 天' : ' · 已逾期';
      } else if (dueToday) {
        suffix = ' · 今天到期';
      } else if (days != null && days > 0) {
        suffix = ' · 还剩 $days 天';
      } else {
        suffix = '';
      }
      deadlineText = '最近期限：${nearest.deadline}$suffix';
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: AppCard(
        key: ValueKey('after_sales_case_${c.id}'),
        onTap: () => _openDetail(c),
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          c.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            height: 1.3,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      AfterSalesPill(
                        label: caseStatusLabel(c.status),
                        tone: afterSalesCaseStatusTone(c.status),
                        dense: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '单号 ${shortAfterSalesId(c.id)} · 更新 ${formatLocalDateTime(c.updatedAt)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  for (final it in shownItems)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        children: <Widget>[
                          Container(
                            width: 6,
                            height: 6,
                            margin: const EdgeInsets.only(right: 6),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: afterSalesToneColor(
                                context,
                                afterSalesItemStatusTone(it.status),
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              it.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                color: cs.onSurface,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            resolutionLabel(it.resolution),
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 5),
                          AfterSalesPill(
                            label: itemStatusLabel(it.status),
                            tone: afterSalesItemStatusTone(it.status),
                            dense: true,
                          ),
                        ],
                      ),
                    ),
                  if (c.items.length > shownItems.length)
                    Padding(
                      padding: const EdgeInsets.only(left: 12, bottom: 4),
                      child: Text(
                        '还有 ${c.items.length - shownItems.length} 个条目，点开查看',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  if (c.hasReturnItems)
                    Padding(
                      padding: const EdgeInsets.only(top: 1, bottom: 2),
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 2,
                        children: <Widget>[
                          Text(
                            '已退 ${formatCents(c.totals.refundedCents)}',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurface,
                            ),
                          ),
                          Text(
                            '可退 ${formatCents(c.totals.refundableCents)}',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          Text(
                            '待退 ${formatCents(c.totals.remainingCents)}',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: c.totals.remainingCents > 0
                                  ? warningColor
                                  : successColor,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (!c.isSettled)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Icon(
                              Icons.event_outlined,
                              size: 14,
                              color: deadlineColor,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              deadlineText,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.3,
                                color: deadlineColor,
                                fontWeight: overdue || dueToday || soon
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 2, top: 3),
              child: Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: cs.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildListFooter(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 104),
      child: Center(
        child: _loadingMore
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : _items.length >= _count
            ? Text(
                '已显示全部 $_count 单',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              )
            : TextButton(
                key: const ValueKey('after_sales_load_more'),
                onPressed: _loadMore,
                child: Text('加载更多（还有 ${_count - _items.length} 单）'),
              ),
      ),
    );
  }

  Widget _buildErrorState(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 80),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: cs.errorContainer.withValues(alpha: 0.6),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.cloud_off_rounded,
                size: 26,
                color: cs.onErrorContainer,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '售后单加载失败',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _error ?? '网络或服务暂时不可用。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const ValueKey('after_sales_retry'),
              onPressed: _reload,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重新加载'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final filtered = _statusFilter != null || _resolutionFilter != null;
    return Center(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 4, 24, 80),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.10),
                shape: BoxShape.circle,
              ),
              child: Icon(
                filtered
                    ? Icons.filter_alt_off_rounded
                    : Icons.assignment_return_outlined,
                size: 30,
                color: cs.primary,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              filtered ? '当前筛选下没有售后单' : '还没有售后单',
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              filtered
                  ? '试试切换状态或处理方式；筛选只影响列表，上方概览始终统计全部售后单。'
                  : '退货、换货、换新、保修都可以在这里逐条跟踪；真实退款到账后再逐笔登记，不会自动生成退款。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            if (filtered)
              OutlinedButton.icon(
                key: const ValueKey('after_sales_clear_filters'),
                onPressed: _clearFilters,
                icon: const Icon(Icons.filter_alt_off_rounded, size: 17),
                label: const Text('清除筛选'),
              )
            else
              FilledButton.icon(
                key: const ValueKey('after_sales_empty_create'),
                onPressed: _openCreate,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('新建售后单'),
              ),
          ],
        ),
      ),
    );
  }
}
