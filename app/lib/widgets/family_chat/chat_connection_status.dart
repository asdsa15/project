import 'package:flutter/material.dart';

/// 家庭聊天连接/待发状态的可读映射（纯数据，便于单测）。
///
/// 只描述「当前确实可观测」的事实：
/// - [reconnecting]：App 级 SSE 已启用，但未连接或有重连尝试；
/// - [refetching]：正在拉取消息，或上一次增量刷新失败（页面会退避后重试）；
/// - [pendingCount]：本机待发队列里尚未被服务端确认的消息数
///   （含发送失败待重试的条目，口径由调用方传入）。
class ChatConnectionStatus {
  const ChatConnectionStatus({
    required this.sseEnabled,
    required this.sseConnected,
    required this.reconnectAttempt,
    required this.refreshing,
    required this.refreshFailed,
    required this.pendingCount,
  });

  final bool sseEnabled;
  final bool sseConnected;
  final int reconnectAttempt;
  final bool refreshing;
  final bool refreshFailed;
  final int pendingCount;

  /// 实时通道是否健康（展示「实时」小胶囊的依据）。
  bool get live =>
      sseEnabled &&
      sseConnected &&
      reconnectAttempt == 0 &&
      !refreshing &&
      !refreshFailed;

  bool get reconnecting =>
      sseEnabled && (!sseConnected || reconnectAttempt > 0);

  bool get refetching => refreshing || refreshFailed;

  bool get hasPending => pendingCount > 0;

  /// 是否需要在聊天页顶部展示连接/待发提示条。
  bool get hasNotice => reconnecting || refetching || hasPending;

  /// 例：「待发送 3 条」。
  String get pendingLabel => '待发送 $pendingCount 条';
}

/// 健康的实时通道小胶囊：`实时`。
class ChatLiveStatusPill extends StatelessWidget {
  const ChatLiveStatusPill({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = cs.primary;
    return Container(
      key: const Key('family_chat_live_status'),
      margin: const EdgeInsets.only(right: 2),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.circle, size: 8, color: color),
          const SizedBox(width: 4),
          Text(
            '实时',
            key: const Key('family_chat_live_status_text'),
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

/// 聊天页顶部提示条：`正在重连` / `重新拉取` / `待发送 N 条`。
///
/// 全部健康且无待发时返回空组件（不占位）。保留页面原有的轮询退避与待发队列，
/// 这里只负责把状态如实展示出来。
class ChatConnectionStatusStrip extends StatelessWidget {
  const ChatConnectionStatusStrip({super.key, required this.status});

  final ChatConnectionStatus status;

  @override
  Widget build(BuildContext context) {
    if (!status.hasNotice) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final warn = status.reconnecting || status.refreshFailed;
    final bg = warn
        ? cs.tertiaryContainer.withValues(alpha: 0.55)
        : cs.surfaceContainerHighest;
    final fg = warn ? cs.onTertiaryContainer : cs.onSurfaceVariant;
    return Container(
      key: const Key('family_chat_connection_status'),
      width: double.infinity,
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (status.reconnecting)
                _chip(
                  Icons.sync_problem,
                  '正在重连',
                  const Key('family_chat_connection_reconnecting'),
                  fg,
                ),
              if (status.refetching)
                _chip(
                  Icons.refresh,
                  '重新拉取',
                  const Key('family_chat_connection_refetching'),
                  fg,
                ),
              if (status.hasPending)
                _chip(
                  Icons.schedule_send,
                  status.pendingLabel,
                  const Key('family_chat_connection_pending'),
                  fg,
                ),
            ],
          ),
          if (status.refreshFailed)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                '消息刷新失败，先显示已同步的消息，稍后自动重试',
                key: const Key('family_chat_connection_refetch_note'),
                style: TextStyle(fontSize: 11, color: fg),
              ),
            ),
        ],
      ),
    );
  }

  Widget _chip(IconData icon, String text, Key key, Color color) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13, color: color),
        const SizedBox(width: 4),
        Text(
          text,
          key: key,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ],
    );
  }
}
