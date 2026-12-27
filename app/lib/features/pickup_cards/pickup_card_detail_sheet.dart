// ignore_for_file: deprecated_member_use
// 家庭代取卡详情与动作：按角色 + 当前状态显示可执行动作，始终带最新 expected_version。

import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import 'pickup_cards_api.dart';
import 'pickup_cards_models.dart';
import 'pickup_cards_widgets.dart';

Future<void> showPickupCardDetailSheet(
  BuildContext context, {
  required AppState state,
  required String cardId,
  PickupCard? initialCard,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    isDismissible: false,
    enableDrag: false,
    backgroundColor: Colors.transparent,
    builder: (_) => PickupCardDetailSheet(
      state: state,
      cardId: cardId,
      initialCard: initialCard,
    ),
  );
}

class PickupCardDetailSheet extends StatefulWidget {
  const PickupCardDetailSheet({
    super.key,
    required this.state,
    required this.cardId,
    this.initialCard,
  });

  final AppState state;
  final String cardId;
  final PickupCard? initialCard;

  @override
  State<PickupCardDetailSheet> createState() => _PickupCardDetailSheetState();
}

class _PickupCardDetailSheetState extends State<PickupCardDetailSheet> {
  late final PickupCardsApi _api;
  PickupCard? _card;
  bool _loading = false;
  bool _refreshing = false;
  bool _busy = false;
  String? _error;
  String? _notice;
  bool _noticeIsWarning = false;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _api = PickupCardsApi(widget.state);
    _card = widget.initialCard;
    _loading = _card == null;
    _refreshing = _card != null;
    unawaited(_loadDetail(initial: true));
  }

  @override
  void dispose() {
    _loadSeq++;
    super.dispose();
  }

  Future<void> _loadDetail({bool initial = false}) async {
    final seq = ++_loadSeq;
    if (!initial && mounted) {
      setState(() {
        _refreshing = true;
        if (_card == null) _loading = true;
        _error = null;
      });
    }
    try {
      final detail = await _api.fetchDetail(widget.cardId);
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _card = detail.card;
        _loading = false;
        _refreshing = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted || seq != _loadSeq) return;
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

  void _refresh() {
    if (_busy || _refreshing || _loading) return;
    unawaited(_loadDetail());
  }

  /// 有动作在提交或正在读最新详情时，不允许再发动作，保证 expected_version 来自最新状态。
  bool get _actionLocked => _busy || _refreshing || _loading;

  bool _actionAvailable(PickupCardAction action, PickupCard card) {
    switch (action) {
      case PickupCardAction.accept:
        return card.showAccept;
      case PickupCardAction.feedback:
        return card.showFeedback;
      case PickupCardAction.urge:
        return card.showOwnerUrge;
      case PickupCardAction.withdraw:
        return card.showOwnerWithdraw;
      case PickupCardAction.selfPickup:
        return card.showOwnerSelfPickup;
      case PickupCardAction.confirm:
        return card.showOwnerConfirm;
      case PickupCardAction.close:
        return card.showOwnerClose;
    }
  }

  _ConfirmCopy? _confirmCopy(PickupCardAction action) {
    switch (action) {
      case PickupCardAction.withdraw:
        return const _ConfirmCopy(
          title: '撤回这张代取卡？',
          body: '撤回后其他家人不能再接手，待发送的提醒会取消，这张卡会变为“已撤回”。',
          confirmLabel: '确认撤回',
        );
      case PickupCardAction.selfPickup:
        return const _ConfirmCopy(
          title: '改为自己去取？',
          body: '改为自取后，其他家人不能再接手这张卡，代取卡会关闭；取件码请继续在你的本地私密消息里查看。',
          confirmLabel: '改为自取',
        );
      case PickupCardAction.close:
        return const _ConfirmCopy(
          title: '关闭这张代取卡？',
          body: '关闭后这张卡结束，不能重新打开，待发送的提醒也会失效。',
          confirmLabel: '关闭代取卡',
        );
      case PickupCardAction.confirm:
        return const _ConfirmCopy(
          title: '确认已收到包裹？',
          body: '确认后代取完成，这张卡会关闭且不能重新打开。请先核对包裹确实已到手。',
          confirmLabel: '确认已收到',
        );
      case PickupCardAction.accept:
      case PickupCardAction.feedback:
      case PickupCardAction.urge:
        return null;
    }
  }

  Future<void> _handleAction(PickupCardAction action) async {
    if (_busy || _refreshing || _loading) return;
    final copy = _confirmCopy(action);
    if (copy == null) {
      await _runAction(action);
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(copy.title),
        content: Text(copy.body),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(copy.confirmLabel),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _runAction(action);
  }

  Future<void> _runAction(PickupCardAction action) async {
    final card = _card;
    if (card == null || _busy || _refreshing || _loading) return;
    if (!_actionAvailable(action, card)) {
      setState(() {
        _notice = '这个操作在当前状态下不可用，已刷新最新结果，请确认后再试。';
        _noticeIsWarning = true;
      });
      await _loadDetail();
      return;
    }
    final expectedVersion = card.version;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final result = await _api.act(card.id, action, expectedVersion);
      if (!mounted) return;
      setState(() {
        _card = result.card;
        _busy = false;
        _notice = _noticeFor(action, result);
        _noticeIsWarning = false;
      });
      // 接手/确认/撤回/关闭等会改变阶段：刷新共享同步缓存并重排本机提醒。
      unawaited(widget.state.refreshPickupCards());
    } on ApiException catch (error) {
      if (!mounted) return;
      if (error.statusCode == 409) {
        final isVersionConflict = error.code == 'version_conflict';
        setState(() {
          _busy = false;
          _notice = isVersionConflict
              ? '这张卡刚刚被家人更新，已为你刷新到最新状态，请确认后再操作。'
              : describePickupError(error, fallback: '状态刚刚发生变化，已为你刷新最新结果。');
          _noticeIsWarning = true;
        });
        // 无论版本冲突还是“已被接手/已关闭”等竞争，都重新拉取最新状态与最新 version。
        await _loadDetail();
        return;
      }
      setState(() {
        _busy = false;
        _notice = describePickupError(error, fallback: '操作失败，请稍后重试。');
        _noticeIsWarning = true;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = describePickupError(
          error,
          fallback: '操作失败，请检查网络后重试；若不确定是否成功，请先刷新。',
        );
        _noticeIsWarning = true;
      });
    }
  }

  /// 把这张卡的引用发到家庭群（幂等）：只发引用与脱敏摘要，不重新创建卡片。
  Future<void> _shareToFamilyChat() async {
    final card = _card;
    if (card == null || _busy || _refreshing || _loading) return;
    if (!card.showOwnerShare) {
      setState(() {
        _notice = '这张代取卡已结束，不能再发到家庭群。';
        _noticeIsWarning = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final result = await _api.shareToFamilyChat(card.id);
      if (!mounted) return;
      setState(() {
        _card = result.card;
        _busy = false;
        _notice = result.created
            ? '已把代取卡引用发到家庭群；家人点开就能看到脱敏摘要并接手。'
            : '这张代取卡的引用已经在家庭群里了，没有重复发送。';
        _noticeIsWarning = false;
      });
    } on ApiException catch (error) {
      if (!mounted) return;
      if (error.statusCode == 409) {
        setState(() {
          _busy = false;
          _notice = describePickupError(error, fallback: '这张代取卡已结束，不能再发到家庭群。');
          _noticeIsWarning = true;
        });
        await _loadDetail();
        return;
      }
      setState(() {
        _busy = false;
        _notice = '发到家庭群失败：${describePickupError(error, fallback: '请检查网络后重试。')}';
        _noticeIsWarning = true;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = '发到家庭群失败：${describePickupError(error, fallback: '请检查网络后重试。')}';
        _noticeIsWarning = true;
      });
    }
  }

  String _noticeFor(PickupCardAction action, PickupCardActionResult result) {
    switch (action) {
      case PickupCardAction.accept:
        return '已接手。取到包裹后请回来点“我取到了”；取件码请向货主私聊确认。';
      case PickupCardAction.feedback:
        return '已反馈“我取到了”，等待货主确认。';
      case PickupCardAction.confirm:
        return '已确认收到，这张代取卡已关闭。';
      case PickupCardAction.urge:
        if (result.deduped == true) {
          return '本阶段已提醒过，本次没有重复发送。';
        }
        return result.reminder?.stage == 'picked_up'
            ? '已提醒货主确认收到。'
            : '已提醒接手人。';
      case PickupCardAction.withdraw:
        return '已撤回代取，其他成员不能再接手。';
      case PickupCardAction.selfPickup:
        return '已改为自取，其他成员不能再接手这张卡。';
      case PickupCardAction.close:
        return '已关闭这张代取卡，提醒已失效。';
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_busy,
      child: PickupSheetFrame(
        title: '代取卡详情',
        onClose: _busy ? null : () => Navigator.of(context).pop(),
        trailing: IconButton(
          onPressed: _busy || _refreshing || _loading ? null : _refresh,
          tooltip: '刷新',
          icon: _refreshing
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.refresh),
        ),
        child: _buildBody(context),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final card = _card;
    if (_loading && card == null) {
      return const _DetailStateView(
        icon: Icons.hourglass_top_rounded,
        title: '正在读取代取卡…',
        loading: true,
      );
    }
    if (card == null) {
      return _DetailStateView(
        icon: Icons.cloud_off_outlined,
        title: '暂时无法读取详情',
        message: _error ?? '请检查网络后重试。',
        actionLabel: '重新加载',
        onAction: _refresh,
      );
    }
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final reminder = card.currentStageUrgeReminder;
    final hasPendingNudge =
        !card.isOwner && reminder != null && reminder.pending && reminder.stage == card.status;

    return RefreshIndicator(
      onRefresh: () => _loadDetail(),
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error != null) ...[
              PickupNoticeBanner(
                message: _error!,
                tone: PickupNoticeTone.error,
                onRetry: _busy || _refreshing ? null : _refresh,
              ),
              const SizedBox(height: 10),
            ],
            if (_notice != null) ...[
              PickupNoticeBanner(
                message: _notice!,
                tone: _noticeIsWarning
                    ? PickupNoticeTone.warning
                    : PickupNoticeTone.success,
                onDismiss: () => setState(() => _notice = null),
              ),
              const SizedBox(height: 10),
            ],
            _DetailSurface(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      PickupStatusChip(card: card),
                      const Spacer(),
                      if (_refreshing)
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    card.displayTitle,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                      height: 1.25,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    pickupStatusHint(card),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _DetailInfoRow(
                    icon: Icons.storefront_outlined,
                    label: '取件点',
                    value: card.displayStation ?? '驿站简称未共享或已隐藏',
                  ),
                  const SizedBox(height: 10),
                  _DetailInfoRow(
                    icon: Icons.schedule_outlined,
                    label: '取件截止',
                    value:
                        '${formatPickupDeadlineLongFromIso(card.pickupBy)}${card.isActive && isPickupDeadlineOverdue(card.pickupBy) ? '（已截止，等待系统对账）' : ''}',
                    valueColor:
                        card.isActive && isPickupDeadlineOverdue(card.pickupBy)
                            ? kDanger
                            : null,
                  ),
                  if (card.displayNote != null || card.note != null) ...[
                    const SizedBox(height: 10),
                    _DetailInfoRow(
                      icon: Icons.sticky_note_2_outlined,
                      label: '家人留言',
                      value: card.displayNote ?? '留言含敏感内容，已隐藏',
                    ),
                  ],
                ],
              ),
            ),
            if (card.reminderHint != null) ...[
              const SizedBox(height: 10),
              PickupNoticeBanner(
                message: card.reminderHint!,
                tone: hasPendingNudge
                    ? PickupNoticeTone.warning
                    : PickupNoticeTone.info,
              ),
            ],
            const SizedBox(height: 12),
            _DetailSurface(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '代取分工',
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 12),
                  _DetailPersonRow(
                    role: '货主',
                    name: _displayName(card.ownerName, fallback: '家庭成员'),
                    isMe: card.isOwner,
                    icon: Icons.home_outlined,
                  ),
                  const SizedBox(height: 10),
                  _DetailPersonRow(
                    role: '接手人',
                    name: card.assigneeId == null
                        ? '等待家人接手'
                        : _displayName(card.assigneeName, fallback: '家庭成员'),
                    isMe: card.isAssignee,
                    icon: Icons.how_to_reg_outlined,
                  ),
                ],
              ),
            ),
            if (card.isOwner && card.ownerContext != null) ...[
              const SizedBox(height: 12),
              _OwnerContextSection(card: card),
            ],
            if (card.showOwnerShare) ...[
              const SizedBox(height: 12),
              _DetailSurface(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '发到家庭群',
                      style: theme.textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      card.sharedToFamilyChat
                          ? '已把这张卡的引用发到家庭群；家人点开消息即可看到脱敏摘要并接手。重复点击只会重发同一引用，不会发第二条。'
                          : '还没发到家庭群。发送后群里只出现卡片引用和脱敏摘要（驿站简称、取件时限、可选留言），不会带取件码、完整单号、手机号或原始备注。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (card.sharedToFamilyChat)
                      _SecondaryActionButton(
                        key: const ValueKey('pickup_card_share_chat'),
                        label: '重发同一引用到家庭群',
                        icon: Icons.send_outlined,
                        onPressed: _actionLocked ? null : _shareToFamilyChat,
                      )
                    else
                      _PrimaryActionButton(
                        key: const ValueKey('pickup_card_share_chat'),
                        label: '发到家庭群',
                        icon: Icons.send_outlined,
                        busy: _busy,
                        onPressed: _actionLocked ? null : _shareToFamilyChat,
                      ),
                  ],
                ),
              ),
            ],
            if (card.hasAnyAction) ...[
              const SizedBox(height: 12),
              _DetailSurface(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '接下来',
                            style: theme.textTheme.titleSmall
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (_busy)
                          const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (card.showAccept)
                      _PrimaryActionButton(
                        label: '接手代取',
                        icon: Icons.handshake_outlined,
                        busy: _busy,
                        onPressed: _actionLocked
                            ? null
                            : () => _handleAction(PickupCardAction.accept),
                      ),
                    if (card.showFeedback)
                      _PrimaryActionButton(
                        label: '我取到了',
                        icon: Icons.check_circle_outline,
                        busy: _busy,
                        onPressed: _actionLocked
                            ? null
                            : () => _handleAction(PickupCardAction.feedback),
                      ),
                    if (card.showOwnerConfirm)
                      _PrimaryActionButton(
                        label: '货主确认已收到',
                        icon: Icons.verified_outlined,
                        busy: _busy,
                        onPressed: _actionLocked
                            ? null
                            : () => _handleAction(PickupCardAction.confirm),
                      ),
                    if (card.showOwnerUrge ||
                        card.showOwnerSelfPickup ||
                        card.showOwnerWithdraw ||
                        card.showOwnerClose)
                      const SizedBox(height: 8),
                    if (card.showOwnerUrge ||
                        card.showOwnerSelfPickup ||
                        card.showOwnerWithdraw ||
                        card.showOwnerClose)
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          if (card.showOwnerUrge)
                            _SecondaryActionButton(
                              label: '催促',
                              icon: Icons.notifications_active_outlined,
                              onPressed: _actionLocked
                                  ? null
                                  : () => _handleAction(PickupCardAction.urge),
                            ),
                          if (card.showOwnerSelfPickup)
                            _SecondaryActionButton(
                              label: '改为自取',
                              icon: Icons.directions_walk_outlined,
                              onPressed: _actionLocked
                                  ? null
                                  : () => _handleAction(PickupCardAction.selfPickup),
                            ),
                          if (card.showOwnerWithdraw)
                            _SecondaryActionButton(
                              label: '撤回',
                              icon: Icons.undo_outlined,
                              danger: true,
                              onPressed: _actionLocked
                                  ? null
                                  : () => _handleAction(PickupCardAction.withdraw),
                            ),
                          if (card.showOwnerClose)
                            _SecondaryActionButton(
                              label: '关闭',
                              icon: Icons.cancel_outlined,
                              danger: true,
                              onPressed: _actionLocked
                                  ? null
                                  : () => _handleAction(PickupCardAction.close),
                            ),
                        ],
                      ),
                    if (card.showOwnerUrge) ...[
                      const SizedBox(height: 8),
                      Text(
                        '每个阶段最多提醒一次；对方进入详情后提醒会标为已看。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ] else if (!card.isActive) ...[
              const SizedBox(height: 12),
              PickupNoticeBanner(
                message: '这张代取卡已经结束：${_endReason(card)}。无需再操作。',
                tone: PickupNoticeTone.info,
              ),
            ],
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.lock_outline, size: 15, color: cs.onSurfaceVariant),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '家庭共享卡只显示脱敏标题、驿站简称、截止时间和你选择的留言。'
                    '取件码、完整单号、手机号不会出现在这里；取件码请留在本地私密消息里。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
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

  String _displayName(String? name, {required String fallback}) {
    final trimmed = name?.trim();
    return trimmed == null || trimmed.isEmpty ? fallback : trimmed;
  }

  String _endReason(PickupCard card) {
    if (card.status == 'withdrawn') return '货主已撤回';
    if (card.status == 'expired') return '已超过取件截止时间';
    if (card.status == 'closed') {
      final reason = pickupCloseReasonLabel(card.closeReason);
      return reason.isEmpty ? '已关闭' : reason;
    }
    return '已结束';
  }
}

class _ConfirmCopy {
  const _ConfirmCopy({
    required this.title,
    required this.body,
    required this.confirmLabel,
  });

  final String title;
  final String body;
  final String confirmLabel;
}

class _DetailStateView extends StatelessWidget {
  const _DetailStateView({
    required this.icon,
    required this.title,
    this.message,
    this.loading = false,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String? message;
  final bool loading;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading)
              const CircularProgressIndicator()
            else
              Icon(icon, size: 42, color: cs.onSurfaceVariant),
            const SizedBox(height: 14),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (message != null) ...[
              const SizedBox(height: 6),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: onAction,
                icon: const Icon(Icons.refresh, size: 18),
                label: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DetailSurface extends StatelessWidget {
  const _DetailSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      child: child,
    );
  }
}

class _DetailInfoRow extends StatelessWidget {
  const _DetailInfoRow({
    required this.icon,
    required this.label,
    required this.value,
    this.valueColor,
  });

  final IconData icon;
  final String label;
  final String value;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 18, color: cs.onSurfaceVariant),
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: 56,
          child: Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: valueColor,
              height: 1.35,
            ),
          ),
        ),
      ],
    );
  }
}

class _DetailPersonRow extends StatelessWidget {
  const _DetailPersonRow({
    required this.role,
    required this.name,
    required this.isMe,
    required this.icon,
  });

  final String role;
  final String name;
  final bool isMe;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Row(
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: cs.primaryContainer.withValues(alpha: 0.6),
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: 18, color: cs.onPrimaryContainer),
        ),
        const SizedBox(width: 10),
        SizedBox(
          width: 52,
          child: Text(
            role,
            style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: Text.rich(
            TextSpan(
              text: name,
              children: [
                if (isMe)
                  TextSpan(
                    text: '（我）',
                    style: theme.textTheme.bodyMedium?.copyWith(color: cs.primary),
                  ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

class _OwnerContextSection extends StatelessWidget {
  const _OwnerContextSection({required this.card});

  final PickupCard card;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final contextInfo = card.ownerContext;
    if (contextInfo == null) return const SizedBox.shrink();
    return _DetailSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.visibility_outlined, size: 16, color: cs.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '包裹与物流（仅你可见）',
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (!contextInfo.packageExists)
            Text(
              '关联包裹已不存在或已删除。共享卡已保留，但不能继续联动物流状态。',
              style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            )
          else ...[
            _DetailInfoRow(
              icon: Icons.inventory_2_outlined,
              label: '包裹',
              value: pickupPackageStatusLabel(contextInfo.packageStatus),
            ),
            const SizedBox(height: 8),
            _DetailInfoRow(
              icon: Icons.local_shipping_outlined,
              label: '物流',
              value: pickupPackageStatusLabel(contextInfo.logisticsState),
            ),
          ],
          if (card.ownerCheckRequired) ...[
            const SizedBox(height: 10),
            const PickupNoticeBanner(
              message: '物流状态与接手人反馈不一致，请先核对包裹是否真的收到，再决定是否确认。',
              tone: PickupNoticeTone.warning,
            ),
          ],
        ],
      ),
    );
  }
}

class _PrimaryActionButton extends StatelessWidget {
  const _PrimaryActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.busy,
    required this.onPressed,
  });

  final String label;
  final IconData icon;
  final bool busy;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return FilledButton.icon(
      onPressed: busy ? null : onPressed,
      icon: busy
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(icon),
      label: Text(busy ? '正在处理…' : label),
      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
    );
  }
}

class _SecondaryActionButton extends StatelessWidget {
  const _SecondaryActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.danger = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final style = danger
        ? OutlinedButton.styleFrom(
            foregroundColor: kDanger,
            side: BorderSide(color: kDanger.withValues(alpha: 0.45)),
          )
        : OutlinedButton.styleFrom();
    return OutlinedButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 18),
      label: Text(label),
      style: style,
    );
  }
}
