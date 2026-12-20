// AppAsyncView：统一异步四态 —— 加载（静态骨架占位）/ 错误（文案 + 重试）/ 空（emptyBuilder）/
// 正常（child）；offline 为 true 且给了 lastSyncedAt 时在顶部显示「离线 · 上次同步 HH:mm」。

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

class AppAsyncView extends StatelessWidget {
  const AppAsyncView({
    super.key,
    required this.loading,
    required this.error,
    required this.isEmpty,
    required this.child,
    required this.emptyBuilder,
    this.onRetry,
    this.offline = false,
    this.lastSyncedAt,
  });

  /// 加载中。
  final bool loading;

  /// 错误文案；null 或空串视为无错误。
  final String? error;

  /// 数据为空（由调用方判定）。
  final bool isEmpty;

  /// 正常态内容。
  final Widget child;

  /// 空态构建器（通常返回 `AppEmptyState`）。
  final WidgetBuilder emptyBuilder;

  /// 错误态「重试」按钮回调；为 null 时不渲染按钮。
  final VoidCallback? onRetry;

  /// 是否离线；仅用于展示提示条，不改变四态判定。
  final bool offline;

  /// 上次同步时间；离线时显示为 HH:mm。
  final DateTime? lastSyncedAt;

  /// 骨架占位条数量（静态占位，无无限动画）。
  static const int _skeletonCount = 3;

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _formatHm(DateTime t) => '${_two(t.hour)}:${_two(t.minute)}';

  @override
  Widget build(BuildContext context) {
    final Widget body;
    if (loading) {
      body = const _SkeletonList(count: _skeletonCount);
    } else if (error != null && error!.trim().isNotEmpty) {
      body = _ErrorState(message: error!.trim(), onRetry: onRetry);
    } else if (isEmpty) {
      body = Builder(builder: emptyBuilder);
    } else {
      body = child;
    }

    final syncedAt = lastSyncedAt;
    if (!offline || syncedAt == null) return body;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _OfflineBanner(time: _formatHm(syncedAt)),
        const SizedBox(height: kGapItem),
        body,
      ],
    );
  }
}

class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner({required this.time});

  final String time;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: kGapItem, vertical: 4),
      decoration: BoxDecoration(
        color: kWarning.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(kRadiusControl),
        border: Border.all(color: kWarning.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          const Icon(Icons.cloud_off_outlined, size: 14, color: kWarning),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              '离线 · 上次同步 $time',
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                height: 1.25,
                color: kWarning,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.message, this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: kGapPage, vertical: 16),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 40, color: cs.error),
            const SizedBox(height: kGapItem),
            Text(
              '加载失败',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                height: 1.3,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                color: cs.onSurfaceVariant,
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(height: 12),
              FilledButton(onPressed: onRetry, child: const Text('重试')),
            ],
          ],
        ),
      ),
    );
  }
}

class _SkeletonList extends StatelessWidget {
  const _SkeletonList({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final base = cs.onSurface;
    return Semantics(
      container: true,
      label: '加载中',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < count; i++)
            Padding(
              padding: EdgeInsets.only(
                bottom: i == count - 1 ? 0 : kGapCard,
              ),
              child: Container(
                height: 64,
                padding: const EdgeInsets.all(kGapCard + 2),
                decoration: BoxDecoration(
                  color: base.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(kRadiusCard),
                  border: Border.all(color: base.withValues(alpha: 0.07)),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FractionallySizedBox(
                      widthFactor: 0.45,
                      child: _SkeletonBar(height: 12, alpha: 0.10),
                    ),
                    const SizedBox(height: kGapItem),
                    FractionallySizedBox(
                      widthFactor: 0.72,
                      child: _SkeletonBar(height: 10, alpha: 0.07),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SkeletonBar extends StatelessWidget {
  const _SkeletonBar({required this.height, required this.alpha});

  final double height;
  final double alpha;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      height: height,
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: alpha),
        borderRadius: BorderRadius.circular(6),
      ),
    );
  }
}
