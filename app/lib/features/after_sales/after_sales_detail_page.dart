// ignore_for_file: deprecated_member_use
// LifeOS 2.7.x · 售后管理：售后单详情。
//
// 展示：整单摘要（状态/进度金额）、逐条目的状态、期限/保修、已退/待退、
// 物流（仅用户填写过才显示）、备注、退款到账记录、时间线与账本关联。
// 操作：登记退款到账（仅退货退款条目）、更新进展/备注、编辑期限、关联资产。
// 冲突（409）：以服务端 latest 为准刷新；进度不复用旧数据。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/common/app_card.dart';
import 'after_sales_impact_sheet.dart';
import 'after_sales_models.dart';
import 'after_sales_repository.dart';
import 'after_sales_sheets.dart';
import 'after_sales_widgets.dart';

class AfterSalesDetailPage extends StatefulWidget {
  const AfterSalesDetailPage({
    super.key,
    required this.state,
    required this.caseId,
    this.initial,
    this.focusItemId,
  });

  final AppState state;
  final String caseId;
  final AfterSalesCase? initial;

  /// 从周决策等入口按条目 id 定位：加载完成后滚动到该条目并短暂高亮。
  /// 未知、无权或已被删去的条目静默忽略，不改变整单详情的行为。
  final String? focusItemId;

  @override
  State<AfterSalesDetailPage> createState() => _AfterSalesDetailPageState();
}

class _AfterSalesDetailPageState extends State<AfterSalesDetailPage> {
  late final AfterSalesRepository _repo;
  AfterSalesCase? _case;
  bool _loading = false;
  String? _error;
  final GlobalKey _focusAnchorKey = GlobalKey();
  String? _focusStartedId;

  @override
  void initState() {
    super.initState();
    _repo = AfterSalesRepository(widget.state);
    _case = widget.initial;
    _loading = widget.initial == null;
    _scheduleFocus(widget.initial);
    _refresh(silent: widget.initial != null);
  }

  Future<void> _refresh({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final c = await _repo.detail(widget.caseId);
      if (!mounted) return;
      setState(() {
        _case = c;
        _error = null;
        _loading = false;
      });
      _scheduleFocus(c);
    } catch (e) {
      if (!mounted) return;
      final hadData = _case != null;
      setState(() {
        _loading = false;
        if (!hadData) _error = afterSalesErrorText(e);
      });
      if (hadData) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('刷新失败：${afterSalesErrorText(e)}')),
        );
      }
    }
  }

  void _applyLatest(AfterSalesCase latest) {
    if (!mounted) return;
    setState(() => _case = latest);
  }

  /// 首帧之后滚动到目标条目（只做一次）。目标条目不在单内 → 静默忽略，不提示不报错。
  void _scheduleFocus(AfterSalesCase? c) {
    final id = widget.focusItemId;
    if (id == null || id.isEmpty || c == null) return;
    if (_focusStartedId == id) return;
    if (!c.items.any((it) => it.id == id)) return;
    _focusStartedId = id;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final anchor = _focusAnchorKey.currentContext;
      if (anchor == null) return;
      await Scrollable.ensureVisible(
        anchor,
        alignment: 0.12,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _edit() async {
    final c = _case;
    if (c == null) return;
    final res = await showModalBottomSheet<AfterSalesCase>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      ),
      builder: (_) => AfterSalesEditSheet(
        repo: _repo,
        caseView: c,
        onCaseChanged: _applyLatest,
      ),
    );
    if (!mounted) return;
    if (res != null) {
      setState(() => _case = res);
      _showSnack('已保存修改。');
    }
  }

  Future<void> _addEvent(AfterSalesItem? item) async {
    final c = _case;
    if (c == null) return;
    final res = await showModalBottomSheet<AfterSalesCase>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      ),
      builder: (_) => AfterSalesEventSheet(
        repo: _repo,
        caseView: c,
        item: item,
        onCaseChanged: _applyLatest,
      ),
    );
    if (!mounted) return;
    if (res != null) {
      setState(() => _case = res);
      _showSnack(item == null ? '已添加整单备注。' : '已更新该条目的进展/备注。');
    }
  }

  /// 「改一处先看影响」：确认寄回前看三栏与默认不勾选的库存处理选项；也用于寄回成功后的库存重试
  /// 与「更正本次新增差额」。取消只关弹层（零写入）；提交后以服务端返回的最新售后单刷新。
  Future<void> _openImpact(AfterSalesItem item, {String mode = 'return'}) async {
    final c = _case;
    if (c == null) return;
    final res = await showModalBottomSheet<AfterSalesCase>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      ),
      builder: (_) => AfterSalesImpactSheet(
        repo: _repo,
        caseView: c,
        item: item,
        mode: mode,
        onCaseChanged: _applyLatest,
      ),
    );
    if (!mounted) return;
    if (res != null) {
      setState(() => _case = res);
      _showSnack(mode == 'correct' ? '已按当时新增的差额更正，并记了回执。' : '已按你的选择逐项记回执。');
      await _refresh(silent: true);
    }
  }

  Future<void> _recordRefund(AfterSalesItem item) async {
    final c = _case;
    if (c == null) return;
    final res = await showModalBottomSheet<AfterSalesRefundResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      ),
      builder: (_) => AfterSalesRefundSheet(
        state: widget.state,
        repo: _repo,
        caseView: c,
        item: item,
        onCaseChanged: _applyLatest,
      ),
    );
    if (!mounted) return;
    if (res != null) {
      setState(() => _case = res.caseView);
      final amount = res.refund?.amountCents;
      _showSnack(
        res.idempotent
            ? '这笔退款之前已记录过，已载入最新售后单。'
            : '已记录退款到账${amount == null ? '' : ' ${formatCents(amount)}'}。',
      );
    }
  }

  Future<void> _linkAsset(AfterSalesItem item) async {
    final c = _case;
    if (c == null) return;
    final res = await showModalBottomSheet<AfterSalesCase>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      ),
      builder: (_) => AfterSalesAssetLinkSheet(
        state: widget.state,
        repo: _repo,
        caseView: c,
        item: item,
        onCaseChanged: _applyLatest,
      ),
    );
    if (!mounted) return;
    if (res != null) {
      setState(() => _case = res);
      _showSnack('已关联资产。');
    }
  }

  String? _assetName(String? assetId) {
    if (assetId == null) return null;
    for (final a in widget.state.assets) {
      if ((a['id'] ?? '').toString() == assetId) {
        final name = (a['name'] ?? '').toString().trim();
        if (name.isNotEmpty) return name;
      }
    }
    return null;
  }

  String _deadlinePrefix(AfterSalesItem it) {
    switch (it.resolution) {
      case 'return':
        return '退款期限';
      case 'exchange':
        return '换货期限';
      case 'asset':
        return '换新期限';
      case 'warranty':
        return '处理期限';
    }
    return '期限';
  }

  String _deadlineText(AfterSalesItem it) {
    if (it.deadline == null) return '${_deadlinePrefix(it)}：未填写（未知）';
    final d = it.daysUntilDeadline;
    var suffix = '';
    if (d != null) {
      if (d < 0) {
        suffix = ' · 已逾期 ${-d} 天';
      } else if (d == 0) {
        suffix = ' · 今天到期';
      } else {
        suffix = ' · 还剩 $d 天';
      }
    } else if (it.deadlineState == 'overdue') {
      suffix = ' · 已逾期';
    } else if (it.deadlineState == 'due_today') {
      suffix = ' · 今天到期';
    }
    return '${_deadlinePrefix(it)}：${it.deadline}$suffix';
  }

  String _eventActionLabel(AfterSalesItem it) {
    if (it.isReturn) {
      switch (it.status) {
        case 'opened':
          return '确认寄回';
        case 'return_shipped':
          return '登记等待退款';
      }
      return '添加备注';
    }
    if (it.isExchange) {
      switch (it.status) {
        case 'opened':
          return '登记换货寄出';
        case 'replacement_shipped':
          return '确认收到换货';
      }
      return '添加备注';
    }
    return '添加备注';
  }

  Widget _spinner() => const SizedBox(
    width: 18,
    height: 18,
    child: CircularProgressIndicator(strokeWidth: 2),
  );

  @override
  Widget build(BuildContext context) {
    final c = _case;
    final cs = Theme.of(context).colorScheme;
    final bool focusing = (widget.focusItemId ?? '').isNotEmpty;
    final List<Widget> children = c == null
        ? const <Widget>[]
        : <Widget>[
            if (_loading)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: LinearProgressIndicator(
                  minHeight: 2,
                  color: cs.primary,
                  backgroundColor: cs.primary.withValues(alpha: 0.12),
                ),
              ),
            ..._buildContent(context, c),
          ];
    return Scaffold(
      appBar: AppBar(
        title: const Text('售后详情'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('after_sales_detail_refresh'),
            tooltip: '刷新',
            onPressed: _loading ? null : () => _refresh(),
            icon: _loading && c != null
                ? _spinner()
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: c == null
          ? _buildPlaceholder(context)
          : RefreshIndicator(
              onRefresh: () => _refresh(silent: true),
              child: focusing
                  // 需要按条目 id 定位时一次构建全部内容；否则目标条目在视口外时 ListView
                  // 不会构建它，就无法滚动过去（高亮也无法挂载）。
                  ? SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 36),
                      physics: const AlwaysScrollableScrollPhysics(),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: children,
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 36),
                      physics: const AlwaysScrollableScrollPhysics(),
                      children: children,
                    ),
            ),
    );
  }

  Widget _buildPlaceholder(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
      children: <Widget>[
        AfterSalesBanner(
          key: const ValueKey('after_sales_detail_error'),
          message: _error ?? '没有找到这张售后单。',
          tone: AfterSalesTone.danger,
          icon: Icons.error_outline_rounded,
        ),
        const SizedBox(height: 14),
        Center(
          child: FilledButton.icon(
            key: const ValueKey('after_sales_detail_retry'),
            onPressed: _loading ? null : () => _refresh(),
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('重新加载'),
          ),
        ),
        const SizedBox(height: 10),
        Center(
          child: Text(
            '只有创建者本人可以查看这张售后单。',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  List<Widget> _buildContent(BuildContext context, AfterSalesCase c) {
    final cs = Theme.of(context).colorScheme;
    final itemNames = <String, String>{
      for (final it in c.items) it.id: it.name,
    };
    final refunds = List<AfterSalesRefund>.of(c.refunds)
      ..sort((a, b) {
        final byTime = b.occurredAt.compareTo(a.occurredAt);
        if (byTime != 0) return byTime;
        final byCreate = b.createdAt.compareTo(a.createdAt);
        if (byCreate != 0) return byCreate;
        return b.id.compareTo(a.id);
      });
    final events = c.timelineDesc;
    return <Widget>[
      _buildHeaderCard(context, c),
      AfterSalesSectionTitle(
        title: '商品条目（${c.items.length}）',
        subtitle: '各条目分别推进、分别结清；退款按条目累计，不会互相顶替。',
      ),
      for (final it in c.items) _buildItemRow(context, it),
      AfterSalesSectionTitle(
        title: '退款到账记录（${c.refunds.length}）',
        subtitle: c.hasReturnItems
            ? '逐笔记录真实到账；只追加售后关联，不改写或删除原记账流水。'
            : '本单没有退货退款条目',
      ),
      if (refunds.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 0, 2, 4),
          child: Text(
            c.hasReturnItems
                ? '还没有退款到账。点退货条目上的「记录退款到账」登记真实到账金额，可分多笔。'
                : '换货 / 换新 / 保修不会产生退款记录，也不需要填写退款金额。',
            style: TextStyle(
              fontSize: 12.5,
              height: 1.5,
              color: cs.onSurfaceVariant,
            ),
          ),
        )
      else
        AppCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          child: Column(
            children: <Widget>[
              for (var i = 0; i < refunds.length; i++) ...<Widget>[
                if (i > 0)
                  Divider(
                    height: 1,
                    color: cs.outlineVariant.withValues(alpha: 0.5),
                  ),
                _buildRefundRow(
                  context,
                  refunds[i],
                  itemNames[refunds[i].itemId],
                ),
              ],
            ],
          ),
        ),
      if (c.links.isNotEmpty) ...<Widget>[
        AfterSalesSectionTitle(
          title: '账本关联（${c.links.length}）',
          subtitle: '售后单与原记账流水之间的独立关系表记录，原流水保持不动。',
        ),
        AppCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          child: Column(
            children: <Widget>[
              for (var i = 0; i < c.links.length; i++) ...<Widget>[
                if (i > 0)
                  Divider(
                    height: 1,
                    color: cs.outlineVariant.withValues(alpha: 0.5),
                  ),
                _buildLinkRow(context, c.links[i], itemNames),
              ],
            ],
          ),
        ),
      ],
      AfterSalesSectionTitle(
        title: '时间线（${events.length}）',
        subtitle: events.isEmpty ? null : '最新在前；只记录你登记过的真实进展。',
      ),
      if (events.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 0, 2, 4),
          child: Text(
            '还没有时间线事件。',
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
          ),
        )
      else
        for (final ev in events) _buildEventRow(context, ev, itemNames),
    ];
  }

  Widget _meta(BuildContext context, IconData icon, String text) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 13, color: cs.onSurfaceVariant),
        const SizedBox(width: 3),
        Text(
          text,
          style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _headerStat(
    BuildContext context,
    String label,
    String value, {
    Color? valueColor,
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
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: valueColor ?? cs.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeaderCard(BuildContext context, AfterSalesCase c) {
    final cs = Theme.of(context).colorScheme;
    final compactButton = OutlinedButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      minimumSize: const Size(0, 40),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return AppCard(
      key: const ValueKey('after_sales_detail_header'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Text(
                  c.title,
                  style: TextStyle(
                    fontSize: 18,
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
                icon: c.status == 'settled'
                    ? Icons.check_circle_outline_rounded
                    : Icons.autorenew_rounded,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              _meta(
                context,
                Icons.tag_rounded,
                '单号 ${shortAfterSalesId(c.id)}',
              ),
              _meta(context, Icons.sync_rounded, '版本 v${c.version}'),
              _meta(
                context,
                Icons.history_rounded,
                '更新于 ${formatLocalDateTime(c.updatedAt)}',
              ),
            ],
          ),
          if (c.deadline != null) ...<Widget>[
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Icon(
                  Icons.event_outlined,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '整单期限：${c.deadline}',
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ],
          if (c.note != null) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                c.note!,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: cs.onSurface,
                ),
              ),
            ),
          ],
          if (c.hasReturnItems) ...<Widget>[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: cs.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                children: <Widget>[
                  _headerStat(
                    context,
                    '可退合计',
                    formatCents(c.totals.refundableCents),
                  ),
                  _headerStat(
                    context,
                    '已退合计',
                    formatCents(c.totals.refundedCents),
                  ),
                  _headerStat(
                    context,
                    '待退合计',
                    formatCents(c.totals.remainingCents),
                    valueColor: afterSalesToneColor(
                      context,
                      c.totals.remainingCents > 0
                          ? AfterSalesTone.warning
                          : AfterSalesTone.success,
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('after_sales_detail_edit'),
                  onPressed: _edit,
                  style: compactButton,
                  icon: const Icon(Icons.edit_calendar_outlined, size: 17),
                  label: const Text(
                    '编辑期限',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('after_sales_detail_add_note'),
                  onPressed: () => _addEvent(null),
                  style: compactButton,
                  icon: const Icon(Icons.note_add_outlined, size: 17),
                  label: const Text(
                    '添加备注',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _itemMoneyStat(
    BuildContext context,
    String label,
    String value, {
    Color? valueColor,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 1),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: valueColor ?? cs.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 条目行。被 [AfterSalesDetailPage.focusItemId] 命中的那一条带稳定 key
  /// `after-sales-focus-<itemId>`，进入页面后短暂高亮（约 2.6 秒渐隐），其余条目原样渲染。
  Widget _buildItemRow(BuildContext context, AfterSalesItem it) {
    final card = _buildItemCard(context, it);
    final focusId = widget.focusItemId;
    if (focusId == null || focusId != it.id) return card;
    final cs = Theme.of(context).colorScheme;
    return TweenAnimationBuilder<double>(
      key: ValueKey('after-sales-focus-${it.id}'),
      tween: Tween<double>(begin: 1, end: 0),
      duration: const Duration(milliseconds: 2600),
      curve: Curves.easeIn,
      child: KeyedSubtree(key: _focusAnchorKey, child: card),
      builder: (context, t, child) {
        if (t <= 0.01) return child!;
        return Container(
          decoration: BoxDecoration(
            color: cs.primary.withValues(alpha: 0.08 * t),
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(
              color: cs.primary.withValues(alpha: 0.85 * t),
              width: 1.5,
            ),
          ),
          child: child,
        );
      },
    );
  }

  Widget _buildItemCard(BuildContext context, AfterSalesItem it) {
    final cs = Theme.of(context).colorScheme;
    final overdue = it.deadlineState == 'overdue';
    final dueToday = it.deadlineState == 'due_today';
    final deadlineColor = overdue
        ? afterSalesToneColor(context, AfterSalesTone.danger)
        : (dueToday
              ? afterSalesToneColor(context, AfterSalesTone.warning)
              : cs.onSurfaceVariant);

    final effectiveWarranty = it.warrantyExpiryEffective ?? it.warrantyExpiry;
    final warrantyKnown =
        effectiveWarranty != null && effectiveWarranty.trim().isNotEmpty;
    final warrantyColor = !warrantyKnown
        ? cs.onSurfaceVariant
        : afterSalesToneColor(
            context,
            it.warrantyActive ? AfterSalesTone.success : AfterSalesTone.danger,
          );
    final showWarranty = !(it.isReturn && it.status == 'settled');
    final assetName = _assetName(it.assetId);

    final filledStyle = FilledButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      minimumSize: const Size(0, 40),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    final outlinedStyle = OutlinedButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      minimumSize: const Size(0, 40),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    final textStyle = TextButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      minimumSize: const Size(0, 36),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
    );

    return AppCard(
      // 同一个条目 id 在测试与滚动定位中使用固定 key；卡片内另有版本号，数据刷新时随状态重建。
      key: ValueKey('after_sales_item_${it.id}'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Text(
                  it.name,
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
                label: itemStatusLabel(it.status),
                tone: afterSalesItemStatusTone(it.status),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: <Widget>[
              AfterSalesPill(
                label: resolutionLabel(it.resolution),
                tone: AfterSalesTone.neutral,
                dense: true,
              ),
              if (it.quantity != 1)
                AfterSalesPill(
                  label: '数量 ${_quantityText(it.quantity)}',
                  tone: AfterSalesTone.neutral,
                  dense: true,
                ),
              if (it.isReturn && it.status == 'settled')
                AfterSalesPill(
                  label: '已退清',
                  tone: AfterSalesTone.success,
                  dense: true,
                  icon: Icons.check_circle_outline_rounded,
                ),
              if (it.status == 'partially_refunded')
                AfterSalesPill(
                  label: '待退 ${formatCents(it.remainingCents)}',
                  tone: AfterSalesTone.warning,
                  dense: true,
                ),
              if (!it.isReturn && !it.isExchange)
                AfterSalesPill(
                  label: it.warrantyBadge,
                  tone: it.warrantyActive
                      ? AfterSalesTone.info
                      : AfterSalesTone.neutral,
                  dense: true,
                ),
            ],
          ),
          if (it.isReturn) ...<Widget>[
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                _itemMoneyStat(context, '可退', formatCents(it.refundableCents)),
                _itemMoneyStat(context, '已退', formatCents(it.refundedCents)),
                _itemMoneyStat(
                  context,
                  '待退',
                  formatCents(it.remainingCents),
                  valueColor: afterSalesToneColor(
                    context,
                    it.remainingCents > 0
                        ? AfterSalesTone.warning
                        : AfterSalesTone.success,
                  ),
                ),
                if (it.paidCents != null)
                  _itemMoneyStat(context, '实付', formatCents(it.paidCents!)),
              ],
            ),
          ],
          const SizedBox(height: 9),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.event_outlined,
                  size: 15,
                  color: deadlineColor,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _deadlineText(it),
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.35,
                    color: deadlineColor,
                    fontWeight: overdue || dueToday
                        ? FontWeight.w600
                        : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
          if (showWarranty) ...<Widget>[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.verified_user_outlined,
                    size: 15,
                    color: warrantyColor,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    it.warrantyText,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.35,
                      color: warrantyColor,
                      fontWeight: it.warrantyActive
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
            if (!warrantyKnown && it.resolution == 'warranty') ...<Widget>[
              Padding(
                padding: const EdgeInsets.only(left: 21, top: 2),
                child: Text(
                  '保修到期日未填写，保持空白；可点「编辑期限」补填。',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: cs.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ],
          if (it.shipment != null && !it.shipment!.isEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.local_shipping_outlined,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '物流：${it.shipment!.displayText}',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.35,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (it.assetId != null) ...<Widget>[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.inventory_2_outlined,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '已关联资产：${assetName ?? shortAfterSalesId(it.assetId)}'
                    '${it.assetDocumentId != null ? ' · 凭证 ${shortAfterSalesId(it.assetDocumentId)}' : ''}',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.35,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (it.note != null) ...<Widget>[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.sticky_note_2_outlined,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    it.note!,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: cs.onSurfaceVariant,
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
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (it.canRecordRefund)
                FilledButton.icon(
                  key: ValueKey('after_sales_refund_${it.id}'),
                  onPressed: () => _recordRefund(it),
                  style: filledStyle,
                  icon: const Icon(Icons.payments_outlined, size: 17),
                  label: const Text('记录退款到账'),
                ),
              OutlinedButton.icon(
                key: ValueKey('after_sales_event_${it.id}'),
                onPressed: it.isReturn && it.status == 'opened'
                    ? () => _openImpact(it, mode: 'return')
                    : () => _addEvent(it),
                style: outlinedStyle,
                icon: const Icon(Icons.edit_note_rounded, size: 17),
                label: Text(_eventActionLabel(it)),
              ),
              if (_case?.pendingImpactRetryActions(it.id).isNotEmpty ?? false)
                OutlinedButton.icon(
                  key: ValueKey('after_sales_impact_retry_${it.id}'),
                  onPressed: () => _openImpact(it, mode: 'return'),
                  style: outlinedStyle,
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                  label: const Text('重试库存处理'),
                ),
              if (_case?.correctableImpactReceipts(it.id).isNotEmpty ?? false)
                TextButton.icon(
                  key: ValueKey('after_sales_impact_correct_${it.id}'),
                  onPressed: () => _openImpact(it, mode: 'correct'),
                  style: textStyle,
                  icon: const Icon(Icons.undo_rounded, size: 16),
                  label: const Text('更正库存影响'),
                ),
              TextButton.icon(
                key: ValueKey('after_sales_link_asset_${it.id}'),
                onPressed: () => _linkAsset(it),
                style: textStyle,
                icon: const Icon(Icons.link_rounded, size: 16),
                label: Text(it.assetId == null ? '关联资产' : '更换资产'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _quantityText(num q) {
    if (q == q.roundToDouble()) return q.round().toString();
    return q.toString();
  }

  Widget _buildRefundRow(
    BuildContext context,
    AfterSalesRefund r,
    String? itemName,
  ) {
    final cs = Theme.of(context).colorScheme;
    final when = r.occurredAt.isNotEmpty
        ? formatLocalDate(r.occurredAt)
        : formatLocalDate(r.createdAt);
    final created = formatLocalDateTime(r.createdAt);
    return Padding(
      key: ValueKey('after_sales_refund_row_${r.id}'),
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: afterSalesToneColor(
                context,
                AfterSalesTone.success,
              ).withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.south_west_rounded,
              size: 17,
              color: afterSalesToneColor(context, AfterSalesTone.success),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: <Widget>[
                    Text(
                      formatCents(r.amountCents),
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        itemName ?? '售后条目',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  '到账日 ${when.isEmpty ? '未知' : when}'
                  '${r.note != null ? ' · ${r.note}' : ''}',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.4,
                    color: cs.onSurface,
                  ),
                ),
                if (r.txnId != null) ...<Widget>[
                  const SizedBox(height: 3),
                  Row(
                    children: <Widget>[
                      Icon(
                        Icons.receipt_long_outlined,
                        size: 13,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          '已关联到账流水 ${shortAfterSalesId(r.txnId)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (created.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    '登记于 $created',
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLinkRow(
    BuildContext context,
    AfterSalesLink l,
    Map<String, String> itemNames,
  ) {
    final cs = Theme.of(context).colorScheme;
    final isRefund = l.relationType == 'refund';
    final label = isRefund
        ? '退款流水'
        : (l.relationType == 'source' ? '来源流水' : l.relationType);
    final itemName = itemNames[l.itemId];
    return Padding(
      key: ValueKey('after_sales_link_row_${l.id}'),
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.link_rounded,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '$label · ${formatCents(l.amountCents)}${itemName == null ? '' : ' · $itemName'}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${l.txnId != null ? '流水 ${shortAfterSalesId(l.txnId)}' : '凭证 ${shortAfterSalesId(l.receiptId)}'}'
                  '${l.refundId != null ? ' · 对应退款 ${shortAfterSalesId(l.refundId)}' : ''}',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEventRow(
    BuildContext context,
    AfterSalesEvent ev,
    Map<String, String> itemNames,
  ) {
    final cs = Theme.of(context).colorScheme;
    final isDone = ev.type == 'settled' || ev.type == 'replacement_received';
    final isNote = ev.type == 'note' || ev.type == 'note_added';
    final tone = isDone
        ? AfterSalesTone.success
        : (isNote ? AfterSalesTone.neutral : AfterSalesTone.info);
    final color = afterSalesToneColor(context, tone);
    final when = formatLocalDateTime(
      ev.occurredAt.isNotEmpty ? ev.occurredAt : ev.createdAt,
    );
    final itemName = ev.itemId == null ? null : itemNames[ev.itemId];
    String? transition;
    if (ev.fromStatus != null &&
        ev.toStatus != null &&
        ev.fromStatus != ev.toStatus) {
      transition =
          '${itemStatusLabel(ev.fromStatus!)} → ${itemStatusLabel(ev.toStatus!)}';
    }
    return Padding(
      key: ValueKey('after_sales_event_row_${ev.id}'),
      padding: const EdgeInsets.only(bottom: 10, left: 2, right: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            margin: const EdgeInsets.only(top: 5),
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        ev.label,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    if (itemName != null) ...<Widget>[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          itemName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  <String>[
                    when,
                    ?transition,
                  ].where((s) => s.isNotEmpty).join(' · '),
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
                if (ev.note != null) ...<Widget>[
                  const SizedBox(height: 3),
                  Text(
                    ev.note!,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.4,
                      color: cs.onSurface,
                    ),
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
