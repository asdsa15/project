// ignore_for_file: deprecated_member_use
// 家庭代取（B 取件码与家人代取）：家庭共享状态卡列表、发起与详情入口。
//
// 契约：`PickupCardsPage(state: state)`，由根路由挂载。
// 共享卡只展示脱敏后的标题、驿站简称、截止时间与留言；取件码只留在本地私密消息里。

import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import 'create_pickup_sheet.dart';
import 'pickup_card_detail_sheet.dart';
import 'pickup_cards_api.dart';
import 'pickup_cards_models.dart';
import 'pickup_cards_widgets.dart';

class PickupCardsPage extends StatefulWidget {
  const PickupCardsPage({super.key, required this.state});

  final AppState state;

  @override
  State<PickupCardsPage> createState() => _PickupCardsPageState();
}

class _PickupCardsPageState extends State<PickupCardsPage>
    with SingleTickerProviderStateMixin {
  late final PickupCardsApi _api;
  late final TabController _tabController;

  PickupCardFilter _filter = PickupCardFilter.all;
  List<PickupCard> _cards = const [];
  bool _loading = true;
  bool _refreshing = false;
  bool _creating = false;
  bool _openingDetail = false;
  String? _error;
  String? _notice;
  int _requestSeq = 0;

  @override
  void initState() {
    super.initState();
    _api = PickupCardsApi(widget.state);
    _tabController = TabController(
      length: PickupCardFilter.values.length,
      vsync: this,
      initialIndex: _filter.index,
    );
    unawaited(_load(initial: true));
  }

  @override
  void dispose() {
    _requestSeq++;
    _tabController.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // 数据加载
  // -------------------------------------------------------------------------

  Future<void> _load({bool initial = false}) async {
    if (!initial && _refreshing) return;
    final filter = _filter;
    final seq = ++_requestSeq;
    if (!initial && mounted) {
      setState(() {
        _refreshing = true;
        _error = null;
      });
    }
    try {
      final cards = await _api.fetchCards(filter);
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _cards = cards;
        _loading = false;
        _refreshing = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        _error = describePickupError(
          error,
          fallback: '加载代取卡失败，请检查网络后重试。',
        );
      });
    }
  }

  void _switchFilter(
    PickupCardFilter filter, {
    String? notice,
    bool animateTab = true,
  }) {
    if (_creating || _openingDetail) return;
    if (animateTab && _tabController.index != filter.index) {
      _tabController.animateTo(filter.index);
    }
    _requestSeq++;
    setState(() {
      _filter = filter;
      _cards = const [];
      _loading = true;
      _refreshing = false;
      _error = null;
      _notice = notice;
    });
    unawaited(_load(initial: true));
  }

  void _onTabTap(int index) {
    final filter = PickupCardFilter.values[index];
    if (filter == _filter) return;
    _switchFilter(filter, animateTab: false);
  }

  void _refreshFromHeader() {
    if (_loading || _refreshing || _creating || _openingDetail) return;
    unawaited(_load());
  }

  // -------------------------------------------------------------------------
  // 页面跳转
  // -------------------------------------------------------------------------

  Future<void> _openCreate() async {
    if (_creating || _openingDetail) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _creating = true;
      _notice = null;
    });
    try {
      final created = await showModalBottomSheet<PickupCard>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        isDismissible: false,
        enableDrag: false,
        backgroundColor: Colors.transparent,
        builder: (_) => CreatePickupSheet(state: widget.state),
      );
      if (!mounted) return;
      setState(() => _creating = false);
      if (created != null) {
        // 创建后切到“我家的”，让货主立刻看到新卡；家人能在“待接手”里接手。
        _switchFilter(
          PickupCardFilter.owner,
          notice: '已创建“${created.displayTitle}”的共享代取卡，家人现在可以在“待接手”里看到。',
        );
      }
    } finally {
      if (mounted && _creating) setState(() => _creating = false);
    }
  }

  Future<void> _openDetail(PickupCard card) async {
    if (_openingDetail || _creating) return;
    setState(() => _openingDetail = true);
    try {
      await showPickupCardDetailSheet(
        context,
        state: widget.state,
        cardId: card.id,
        initialCard: card,
      );
      if (!mounted) return;
      await _load();
    } finally {
      if (mounted) setState(() => _openingDetail = false);
    }
  }

  // -------------------------------------------------------------------------
  // 界面
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: const ValueKey('pickup_cards_page'),
      appBar: AppBar(
        title: const Text('家庭代取'),
        actions: [
          IconButton(
            key: const ValueKey('pickup_cards_refresh'),
            tooltip: '刷新',
            onPressed: _loading || _refreshing || _creating || _openingDetail
                ? null
                : _refreshFromHeader,
            icon: _refreshing
                ? const SizedBox(
                    width: 19,
                    height: 19,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
          const SizedBox(width: 4),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(46),
          child: TabBar(
            controller: _tabController,
            onTap: _onTabTap,
            labelPadding: const EdgeInsets.symmetric(horizontal: 4),
            indicatorSize: TabBarIndicatorSize.label,
            tabs: [
              for (final filter in PickupCardFilter.values)
                Tab(
                  key: ValueKey('pickup_cards_tab_${filter.name}'),
                  height: 44,
                  child: Text(filter.label),
                ),
            ],
          ),
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('pickup_cards_create'),
        onPressed: _creating || _openingDetail ? null : _openCreate,
        icon: _creating
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.add),
        label: const Text('发起代取'),
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            if (_refreshing && _cards.isNotEmpty)
              const LinearProgressIndicator(minHeight: 2)
            else
              const SizedBox(height: 2),
            if (_notice != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                child: PickupNoticeBanner(
                  key: const ValueKey('pickup_cards_notice'),
                  message: _notice!,
                  tone: PickupNoticeTone.success,
                  onDismiss: () => setState(() => _notice = null),
                ),
              ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: () => _load(),
                child: _buildContent(context),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context) {
    if (_cards.isEmpty && (_loading || _refreshing)) {
      return _fillScrollable(context, _buildLoadingState(context));
    }
    if (_cards.isEmpty && _error != null) {
      return _fillScrollable(context, _buildErrorState(context));
    }
    if (_cards.isEmpty) {
      return _fillScrollable(context, _buildEmptyState(context));
    }

    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return ListView(
      key: const ValueKey('pickup_cards_list'),
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 112),
      children: [
        if (_error != null) ...[
          PickupNoticeBanner(
            message: _error!,
            tone: PickupNoticeTone.error,
            onRetry: _loading || _refreshing ? null : () => unawaited(_load()),
          ),
          const SizedBox(height: 10),
        ],
        Text(
          _summaryText(),
          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        Text(
          '共享卡只含脱敏标题、驿站简称、截止时间和留言；取件码只留在私密消息里。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 12),
        for (final card in _cards)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _PickupCardTile(
              key: ValueKey('pickup_card_${card.id}'),
              card: card,
              onTap: () => _openDetail(card),
            ),
          ),
        const SizedBox(height: 2),
        Center(
          child: Text(
            '点开卡片查看最新状态与可执行操作。',
            style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  String _summaryText() {
    final count = _cards.length;
    switch (_filter) {
      case PickupCardFilter.all:
        return count == 0 ? '还没有家庭代取卡' : '共 $count 张家庭代取卡';
      case PickupCardFilter.open:
        return count == 0 ? '暂无待接手' : '$count 张等待家人接手';
      case PickupCardFilter.owner:
        return count == 0 ? '我家的代取卡' : '我发起的 $count 张';
      case PickupCardFilter.assignee:
        return count == 0 ? '我接手的代取卡' : '我接手的 $count 张';
    }
  }

  Widget _fillScrollable(BuildContext context, Widget child) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: child,
          ),
        );
      },
    );
  }

  Widget _buildLoadingState(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      key: const ValueKey('pickup_cards_loading'),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 14),
            Text(
              '正在读取代取卡…',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorState(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Center(
      key: const ValueKey('pickup_cards_error'),
      child: Padding(
        padding: const EdgeInsets.all(26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 70,
              height: 70,
              decoration: BoxDecoration(
                color: kDanger.withValues(alpha: 0.10),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.cloud_off_outlined, size: 34, color: kDanger),
            ),
            const SizedBox(height: 16),
            Text(
              '代取卡暂时没加载出来',
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              _error ?? '请检查网络后重试。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _loading || _refreshing ? null : () => unawaited(_load()),
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final IconData icon;
    final String title;
    final String message;
    switch (_filter) {
      case PickupCardFilter.all:
        icon = Icons.inventory_2_outlined;
        title = '还没有家庭代取卡';
        message = '从自己的包裹发起一张共享卡，取件码继续留在私密消息里。';
      case PickupCardFilter.open:
        icon = Icons.handshake_outlined;
        title = '暂时没有待接手的代取';
        message = '家人发起代取后会出现在这里；也可以下拉刷新看看。';
      case PickupCardFilter.owner:
        icon = Icons.home_outlined;
        title = '你还没有发起代取';
        message = '点下方“发起代取”，选一个自己的包裹生成脱敏共享卡。';
      case PickupCardFilter.assignee:
        icon = Icons.how_to_reg_outlined;
        title = '你还没有接手代取';
        message = '去“待接手”看看有没有家人需要帮忙；接手后其他成员不能再接手。';
    }
    return Center(
      key: const ValueKey('pickup_cards_empty'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(28, 24, 28, 96),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 74,
              height: 74,
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.65),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, size: 36, color: cs.onPrimaryContainer),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 16),
            _buildEmptyAction(context),
            const SizedBox(height: 16),
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.lock_outline, size: 14, color: cs.onSurfaceVariant),
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    '共享卡不含取件码、完整单号、手机号或原始备注',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyAction(BuildContext context) {
    switch (_filter) {
      case PickupCardFilter.all:
      case PickupCardFilter.owner:
        return FilledButton.icon(
          onPressed: _creating ? null : _openCreate,
          icon: const Icon(Icons.add, size: 18),
          label: const Text('发起代取'),
        );
      case PickupCardFilter.open:
        return OutlinedButton.icon(
          onPressed: _loading || _refreshing ? null : () => unawaited(_load()),
          icon: const Icon(Icons.refresh, size: 18),
          label: const Text('刷新'),
        );
      case PickupCardFilter.assignee:
        return OutlinedButton.icon(
          onPressed: () => _switchFilter(PickupCardFilter.open),
          icon: const Icon(Icons.handshake_outlined, size: 18),
          label: const Text('看看待接手'),
        );
    }
  }
}

class _PickupCardTile extends StatelessWidget {
  const _PickupCardTile({
    super.key,
    required this.card,
    required this.onTap,
  });

  final PickupCard card;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final station = card.displayStation;
    final overdue = card.isActive && isPickupDeadlineOverdue(card.pickupBy);
    final hasNewNudge = card.remindersForMe.any(
      (reminder) =>
          reminder.active &&
          reminder.pending &&
          reminder.stage == card.status &&
          reminder.reason == 'urge',
    );
    final people = card.peopleLine;
    final roleLabel = card.isOwner
        ? '我发起的'
        : card.isAssignee
            ? '我接手的'
            : null;
    return Material(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(kRadiusCard),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(
              color: hasNewNudge
                  ? kWarning.withValues(alpha: 0.55)
                  : cs.outlineVariant.withValues(alpha: 0.55),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  PickupStatusChip(card: card),
                  const Spacer(),
                  if (hasNewNudge)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: kWarning.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.notifications_active_outlined,
                            size: 13,
                            color: kWarning,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            '有提醒',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: kWarning,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    )
                  else if (roleLabel != null)
                    Text(
                      roleLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 11),
              Text(
                card.displayTitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  height: 1.3,
                ),
              ),
              const SizedBox(height: 10),
              _TileMetaRow(
                icon: Icons.storefront_outlined,
                text: station ?? '驿站简称未共享',
                muted: station == null,
              ),
              const SizedBox(height: 6),
              _TileMetaRow(
                icon: Icons.schedule_outlined,
                text:
                    '取件截止 ${formatPickupDeadlineShort(card.pickupBy)}${overdue ? ' · 已截止' : ''}',
                color: overdue ? kDanger : null,
              ),
              if (people != null) ...[
                const SizedBox(height: 6),
                _TileMetaRow(
                  icon: Icons.people_alt_outlined,
                  text: people,
                ),
              ],
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      card.isAssignee && card.status == 'accepted'
                          ? '取到后点开卡片反馈“我取到了”'
                          : card.isOwner && card.status == 'picked_up'
                              ? '家人已反馈取到，点开卡片确认'
                              : card.canAccept
                                  ? '点开卡片可以接手代取'
                                  : '查看最新状态与详情',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(Icons.chevron_right, size: 20, color: cs.onSurfaceVariant),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TileMetaRow extends StatelessWidget {
  const _TileMetaRow({
    required this.icon,
    required this.text,
    this.color,
    this.muted = false,
  });

  final IconData icon;
  final String text;
  final Color? color;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 16, color: color ?? cs.onSurfaceVariant),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: color ?? (muted ? cs.outline : cs.onSurface),
              fontWeight: FontWeight.w500,
              height: 1.35,
            ),
          ),
        ),
      ],
    );
  }
}
