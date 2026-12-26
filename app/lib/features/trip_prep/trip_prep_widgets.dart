// ignore_for_file: deprecated_member_use
// E2 行前清单与旅后整理：共用的只读展示组件。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'trip_prep_api.dart';

/// 圆角、浅边框的卡片容器，统一页面视觉。
class TripPrepCard extends StatelessWidget {
  const TripPrepCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.onTap,
    this.color,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final content = Padding(padding: padding, child: child);
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: color ?? cs.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      child: onTap == null ? content : InkWell(onTap: onTap, child: content),
    );
  }
}

enum TripPrepBannerTone { primary, secondary, warning, neutral }

/// 带图标的提示横幅/说明卡，可附带要点列表与操作按钮。
class TripPrepInfoBanner extends StatelessWidget {
  const TripPrepInfoBanner({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.bullets = const <String>[],
    this.tone = TripPrepBannerTone.primary,
    this.action,
    this.child,
  });

  final IconData icon;
  final String title;
  final String? message;
  final List<String> bullets;
  final TripPrepBannerTone tone;
  final Widget? action;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final (Color bg, Color fg) = switch (tone) {
      TripPrepBannerTone.primary => (
        cs.primaryContainer.withValues(alpha: 0.62),
        cs.onPrimaryContainer,
      ),
      TripPrepBannerTone.secondary => (
        cs.secondaryContainer.withValues(alpha: 0.62),
        cs.onSecondaryContainer,
      ),
      TripPrepBannerTone.warning => (
        cs.tertiaryContainer.withValues(alpha: 0.66),
        cs.onTertiaryContainer,
      ),
      TripPrepBannerTone.neutral => (
        cs.surfaceContainerHighest,
        cs.onSurfaceVariant,
      ),
    };
    final bodyStyle = ts.bodySmall?.copyWith(color: fg, height: 1.5);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: fg.withValues(alpha: 0.10)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(icon, size: 20, color: fg),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      title,
                      style: ts.titleSmall?.copyWith(
                        color: fg,
                        fontWeight: FontWeight.w700,
                        height: 1.35,
                      ),
                    ),
                    if (message != null && message!.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(message!.trim(), style: bodyStyle),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (bullets.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 30, top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  for (final bullet in bullets)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            '•',
                            style: bodyStyle?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(width: 7),
                          Expanded(child: Text(bullet, style: bodyStyle)),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          if (action != null)
            Padding(
              padding: const EdgeInsets.only(top: 8, left: 30),
              child: action,
            ),
          if (child != null)
            Padding(padding: const EdgeInsets.only(top: 10), child: child),
        ],
      ),
    );
  }
}

/// 分组标题：标题 + 可选副标题 + 右侧计数/操作。
class TripPrepSectionTitle extends StatelessWidget {
  const TripPrepSectionTitle(
    this.title, {
    super.key,
    this.subtitle,
    this.trailing,
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  title,
                  style: ts.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle!,
                      style: ts.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (trailing != null)
            Padding(padding: const EdgeInsets.only(left: 8), child: trailing),
        ],
      ),
    );
  }
}

/// 小号胶囊标签。
class TripPrepTag extends StatelessWidget {
  const TripPrepTag(
    this.label, {
    super.key,
    this.icon,
    this.color,
    this.foreground,
    this.dense = false,
  });

  final String label;
  final IconData? icon;
  final Color? color;
  final Color? foreground;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final bg = color ?? cs.surfaceContainerHighest;
    final fg = foreground ?? cs.onSurfaceVariant;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: dense ? 8 : 10,
        vertical: dense ? 3 : 5,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: fg.withValues(alpha: 0.12)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[
            Icon(icon, size: dense ? 13 : 15, color: fg),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: fg,
              fontWeight: FontWeight.w600,
              height: 1.25,
            ),
          ),
        ],
      ),
    );
  }
}

/// 需要登录态读取的相册缩略图；加载中/失败/无地址时显示占位。
class TripPrepPhotoThumb extends StatelessWidget {
  const TripPrepPhotoThumb({
    super.key,
    required this.state,
    required this.url,
    this.width = 84,
    this.height = 84,
    this.cacheWidth = 240,
    this.borderRadius = 10,
  });

  final AppState state;
  final String? url;
  final double width;
  final double height;
  final int cacheWidth;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget placeholder(IconData icon) => ColoredBox(
      color: cs.surfaceContainerHighest,
      child: Center(
        child: Icon(
          icon,
          size: 24,
          color: cs.onSurfaceVariant.withValues(alpha: 0.65),
        ),
      ),
    );

    final raw = asText(url);
    final Widget image;
    if (raw.isEmpty) {
      image = placeholder(Icons.image_not_supported_outlined);
    } else {
      image = Image.network(
        state.client.fullUrl(raw),
        headers: state.client.authHeaders,
        width: width,
        height: height,
        fit: BoxFit.cover,
        cacheWidth: cacheWidth,
        loadingBuilder: (
          BuildContext context,
          Widget child,
          ImageChunkEvent? progress,
        ) => progress == null ? child : placeholder(Icons.photo_outlined),
        errorBuilder: (
          BuildContext context,
          Object error,
          StackTrace? stackTrace,
        ) => placeholder(Icons.broken_image_outlined),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: SizedBox(width: width, height: height, child: image),
    );
  }
}

/// 加载失败的可重试面板。
class TripPrepErrorPanel extends StatelessWidget {
  const TripPrepErrorPanel({
    super.key,
    required this.message,
    this.onRetry,
    this.compact = false,
  });

  final String message;
  final VoidCallback? onRetry;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    return TripPrepCard(
      padding: EdgeInsets.all(compact ? 12 : 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.cloud_off_rounded,
            size: compact ? 26 : 42,
            color: cs.error,
          ),
          SizedBox(height: compact ? 6 : 10),
          Text(
            '加载失败',
            style: ts.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            message,
            textAlign: TextAlign.center,
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.5,
            ),
          ),
          if (onRetry != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: FilledButton.tonalIcon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试'),
              ),
            ),
        ],
      ),
    );
  }
}

/// 空态面板。
class TripPrepEmptyPanel extends StatelessWidget {
  const TripPrepEmptyPanel({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
  });

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    return TripPrepCard(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 26),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.55),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 30, color: cs.onPrimaryContainer),
          ),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: ts.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            message,
            textAlign: TextAlign.center,
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.55,
            ),
          ),
          if (action != null)
            Padding(padding: const EdgeInsets.only(top: 16), child: action),
        ],
      ),
    );
  }
}

/// 非创建者/无权操作的锁定提示。
class TripPrepLockNotice extends StatelessWidget {
  const TripPrepLockNotice({
    super.key,
    required this.title,
    required this.message,
    this.icon = Icons.lock_outline_rounded,
  });

  final String title;
  final String message;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return TripPrepInfoBanner(
      icon: icon,
      title: title,
      message: message,
      tone: TripPrepBannerTone.neutral,
    );
  }
}

/// 表单内联错误提示。
class TripPrepInlineError extends StatelessWidget {
  const TripPrepInlineError(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ts = Theme.of(context).textTheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.error_outline_rounded,
            size: 19,
            color: cs.onErrorContainer,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              message,
              style: ts.bodySmall?.copyWith(
                color: cs.onErrorContainer,
                height: 1.45,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 统一的轻提示：成功用反色底，失败用错误容器色。
void showTripPrepSnack(
  BuildContext context,
  String message, {
  bool isError = false,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final cs = Theme.of(context).colorScheme;
  final Color bg = isError ? cs.errorContainer : cs.inverseSurface;
  final Color fg = isError ? cs.onErrorContainer : cs.onInverseSurface;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: bg,
        dismissDirection: DismissDirection.down,
        content: Row(
          children: <Widget>[
            Icon(
              isError
                  ? Icons.error_outline_rounded
                  : Icons.check_circle_outline_rounded,
              color: fg,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(message, style: TextStyle(color: fg, height: 1.35)),
            ),
          ],
        ),
      ),
    );
}
