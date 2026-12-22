// LifeOS v2.0 · 公告顶部横幅 + 详情弹窗 + 首页横幅宿主（方案 §4.5.7 D）
//
// 轻量不打断：
//  - display_mode=message 只进消息中心，不显示横幅；
//  - display_mode=popup 首次弹一次详情弹窗（本地记住已弹，避免重复）；
//  - display_mode=banner 顶部横幅：信息 / 维护 / 重要配色、置顶标识；可关闭（dismissible）；
//  - 无公告时宿主返回零高度 SizedBox，不改变首页布局。
import 'dart:async';

import 'package:flutter/material.dart';

import '../services/announcement_service.dart';
import '../utils/announcement_utils.dart';

/// 公告类型配色与图标（横幅、消息中心、管理端预览共用）。
({Color background, Color foreground, IconData icon}) announcementStyle(
  BuildContext context,
  String kind,
) {
  final cs = Theme.of(context).colorScheme;
  switch (kind) {
    case 'maintenance':
      return (
        background: cs.tertiaryContainer,
        foreground: cs.onTertiaryContainer,
        icon: Icons.build_outlined,
      );
    case 'important':
      return (
        background: cs.errorContainer,
        foreground: cs.onErrorContainer,
        icon: Icons.priority_high_rounded,
      );
    case 'info':
    default:
      return (
        background: cs.primaryContainer,
        foreground: cs.onPrimaryContainer,
        icon: Icons.info_outline_rounded,
      );
  }
}

String announcementWindowText(Announcement a) {
  String fmt(String? iso) {
    if (iso == null || iso.trim().isEmpty) return '';
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return iso;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  final s = fmt(a.startsAt);
  final e = fmt(a.endsAt);
  if (s.isEmpty && e.isEmpty) return '长期有效';
  if (s.isEmpty) return '截止 $e';
  if (e.isEmpty) return '$s 起';
  return '$s 至 $e';
}

/// 公告详情弹窗（横幅点击、消息中心点击、弹窗公告共用）。
Future<void> showAnnouncementDetailDialog(BuildContext context, Announcement a) {
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      final style = announcementStyle(ctx, a.kind);
      return AlertDialog(
        key: const ValueKey('announcement_detail_dialog'),
        titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
        title: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: style.background,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(style.icon, size: 18, color: style.foreground),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: style.background,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          a.kindLabel,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: style.foreground,
                          ),
                        ),
                      ),
                      if (a.pinned)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            color: cs.secondaryContainer,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '置顶',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: cs.onSecondaryContainer,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    a.title,
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, height: 1.3),
                  ),
                ],
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                announcementWindowText(a),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
              Text(
                a.body.trim().isEmpty ? '（无正文）' : a.body,
                style: const TextStyle(fontSize: 14, height: 1.55),
              ),
            ],
          ),
        ),
        actions: [
          FilledButton(
            key: const ValueKey('announcement_detail_close'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      );
    },
  );
}

/// 顶部横幅组件（可复用于首页、消息中心、管理端实时预览）。
class AnnouncementBanner extends StatelessWidget {
  const AnnouncementBanner({
    super.key,
    required this.announcement,
    this.onDismiss,
    this.onTap,
    this.preview = false,
  });

  final Announcement announcement;
  final VoidCallback? onDismiss;
  final VoidCallback? onTap;

  /// 管理端预览：不显示关闭按钮、不触发弹窗。
  final bool preview;

  @override
  Widget build(BuildContext context) {
    final style = announcementStyle(context, announcement.kind);
    final showClose =
        !preview && announcement.dismissible && onDismiss != null;
    final body = announcement.body.trim();
    return Material(
      key: ValueKey('announcement_banner_${announcement.id}'),
      color: style.background,
      child: InkWell(
        onTap: onTap ??
            (preview ? null : () => showAnnouncementDetailDialog(context, announcement)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(style.icon, size: 18, color: style.foreground),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        if (announcement.pinned) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: style.foreground.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '置顶',
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w700,
                                height: 1.2,
                                color: style.foreground,
                              ),
                            ),
                          ),
                          const SizedBox(width: 5),
                        ],
                        Flexible(
                          child: Text(
                            announcement.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              height: 1.25,
                              color: style.foreground,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (body.isNotEmpty) ...[
                      const SizedBox(height: 1),
                      Text(
                        body,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.25,
                          color: style.foreground.withValues(alpha: 0.86),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (showClose)
                IconButton(
                  key: ValueKey('announcement_banner_close_${announcement.id}'),
                  tooltip: '关闭公告',
                  onPressed: onDismiss,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  icon: Icon(Icons.close_rounded, size: 17, color: style.foreground),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 17,
                    color: style.foreground.withValues(alpha: 0.7),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 首页顶部横幅宿主：拉取生效公告 → 展示首条横幅（置顶优先）→ 处理弹窗公告。
/// 无公告时返回零高度 SizedBox，不影响首页布局与测试。
class AnnouncementBannerHost extends StatefulWidget {
  const AnnouncementBannerHost({
    super.key,
    required this.service,
    this.onOpenMessageCenter,
    this.enablePopup = true,
  });

  final AnnouncementService service;
  final VoidCallback? onOpenMessageCenter;
  final bool enablePopup;

  @override
  State<AnnouncementBannerHost> createState() => _AnnouncementBannerHostState();
}

class _AnnouncementBannerHostState extends State<AnnouncementBannerHost> {
  List<Announcement> _items = const <Announcement>[];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    List<Announcement> items;
    try {
      items = await widget.service.fetchActive();
    } catch (_) {
      items = const <Announcement>[];
    }
    if (!mounted) return;
    // v2.3：客户端再按时间窗过滤一次（定时生效/到期收起），避免未到时间或已过期公告提前出现。
    final active = activeAnnouncementsAt(items, DateTime.now());
    setState(() => _items = active);
    if (widget.enablePopup) {
      unawaited(_maybeShowPopup(active));
    }
  }

  Future<void> _maybeShowPopup(List<Announcement> items) async {
    final popups = items
        .where((a) => a.displayMode == 'popup' && !a.isDismissed && a.id.isNotEmpty)
        .toList(growable: false);
    for (final a in popups) {
      try {
        if (await widget.service.wasPopupShown(a.id)) continue;
        await widget.service.markPopupShown(a.id);
      } catch (_) {
        continue;
      }
      if (!mounted) return;
      await showAnnouncementDetailDialog(context, a);
      unawaited(widget.service.markRead(a.id));
      return; // 每次启动最多弹一次，不打扰关键操作
    }
  }

  Announcement? get _banner {
    for (final a in _items) {
      if (a.displayMode == 'banner' && !a.isDismissed) return a;
    }
    return null;
  }

  Future<void> _dismiss(Announcement a) async {
    setState(() {
      _items = _items.where((it) => it.id != a.id).toList(growable: false);
    });
    unawaited(widget.service.dismiss(a.id));
  }

  Future<void> _openDetail(Announcement a) async {
    await showAnnouncementDetailDialog(context, a);
    if (!mounted) return;
    setState(() {
      _items = _items
          .map((it) => it.id == a.id ? it.copyWith(isRead: true, readAt: DateTime.now().toUtc().toIso8601String()) : it)
          .toList(growable: false);
    });
    unawaited(widget.service.markRead(a.id));
  }

  @override
  Widget build(BuildContext context) {
    final a = _banner;
    if (a == null) return const SizedBox.shrink(key: ValueKey('announcement_banner_host_empty'));
    final topPad = MediaQuery.paddingOf(context).top;
    return Padding(
      key: const ValueKey('announcement_banner_host'),
      padding: EdgeInsets.only(top: topPad),
      child: AnnouncementBanner(
        announcement: a,
        onTap: () => _openDetail(a),
        onDismiss: () => _dismiss(a),
      ),
    );
  }
}
