// LifeOS v2.0 · 消息中心（方案 §4.5.7 D）
//
// 列出当前生效公告 + 本地缓存的历史公告（维护 / 重要）：
//  - 显示已读 / 未读、置顶、类型、时间窗；
//  - 点开详情并标记已读；
//  - 可关闭（dismissible）公告可关闭；
//  - 离线时仍可看到最近缓存的重要 / 维护公告。
import 'dart:async';

import 'package:flutter/material.dart';
import '../widgets/attention_strip.dart';

import '../services/announcement_service.dart';
import '../services/app_state.dart';
import '../utils/announcement_utils.dart';
import '../widgets/announcement_banner.dart';

class MessageCenterPage extends StatefulWidget {
  const MessageCenterPage({
    super.key,
    required this.state,
    this.service,
  });

  final AppState state;
  final AnnouncementService? service;

  @override
  State<MessageCenterPage> createState() => _MessageCenterPageState();
}

class _MessageCenterPageState extends State<MessageCenterPage> {
  late final AnnouncementService _service;
  bool _loading = true;
  bool _showExpired = false;
  List<Announcement> _items = const <Announcement>[];

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? AnnouncementService.instance;
    unawaited(_load());
  }

  Future<void> _load() async {
    if (mounted) setState(() => _loading = true);
    List<Announcement> active = const <Announcement>[];
    List<Announcement> cached = const <Announcement>[];
    try {
      active = await _service.fetchActive();
    } catch (_) {}
    try {
      cached = await _service.loadCachedAnnouncements();
    } catch (_) {}
    final byId = <String, Announcement>{};
    for (final a in cached) {
      byId[a.id] = a;
    }
    for (final a in active) {
      byId[a.id] = a;
    }
    final list = byId.values.toList();
    int timeOf(Announcement a) =>
        DateTime.tryParse(a.createdAt)?.millisecondsSinceEpoch ?? 0;
    list.sort((a, b) {
      final pin = (b.pinned ? 1 : 0) - (a.pinned ? 1 : 0);
      if (pin != 0) return pin;
      final t = timeOf(b).compareTo(timeOf(a));
      if (t != 0) return t;
      return a.id.compareTo(b.id);
    });
    if (!mounted) return;
    setState(() {
      _items = list;
      _loading = false;
    });
  }

  Future<void> _open(Announcement a) async {
    await showAnnouncementDetailDialog(context, a);
    if (!mounted) return;
    if (!a.isRead) {
      final readAt = DateTime.now().toUtc().toIso8601String();
      setState(() {
        _items = _items
            .map((it) => it.id == a.id ? it.copyWith(isRead: true, readAt: readAt) : it)
            .toList(growable: false);
      });
      unawaited(_service.markRead(a.id));
    }
  }

  Future<void> _dismiss(Announcement a) async {
    final now = DateTime.now().toUtc().toIso8601String();
    setState(() {
      _items = _items
          .map(
            (it) => it.id == a.id
                ? it.copyWith(isRead: true, readAt: it.readAt ?? now, isDismissed: true, dismissedAt: now)
                : it,
          )
          .toList(growable: false);
    });
    unawaited(_service.dismiss(a.id));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final now = DateTime.now();
    // v2.3：定时生效（未到时间不提前展示）；到期收起为「已结束」分组（默认折叠）。
    final live = activeAnnouncementsAt(_items, now);
    final expired = expiredAnnouncementsAt(_items, now);
    final unread = announcementUnreadCounts(live);
    return Scaffold(
      appBar: AppBar(
        title: const Text('消息中心'),
        actions: [
          IconButton(
            key: const ValueKey('message_center_refresh'),
            tooltip: '刷新',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child:Column(children:[AttentionStrip(widget.state),Expanded(child: _loading
            ? const Center(
                child: CircularProgressIndicator(key: ValueKey('message_center_loading')),
              )
            : _items.isEmpty || (live.isEmpty && expired.isEmpty)
                ? Center(
                    child: Padding(
                      key: const ValueKey('message_center_empty'),
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.notifications_off_outlined, size: 40, color: cs.onSurfaceVariant),
                          const SizedBox(height: 10),
                          Text(
                            '暂无公告',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '管理员发布公告后会出现在这里，重要与维护公告离线也可查看。',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.4),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView(
                    key: const ValueKey('message_center_list'),
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
                    children: [
                      Container(
                        key: const ValueKey('message_center_unread_summary'),
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          unread.unread == 0
                              ? '全部已读'
                              : '未读 ${unread.unread} 条'
                                  '${unread.importantUnread > 0 ? ' · 重要/维护未读 ${unread.importantUnread} 条' : ''}',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: unread.unread == 0 ? cs.onSurfaceVariant : cs.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final a in live) ...[
                        _buildItem(context, a, now),
                        const SizedBox(height: 8),
                      ],
                      if (expired.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Material(
                          color: cs.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(12),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            key: const ValueKey('message_center_expired_toggle'),
                            onTap: () => setState(() => _showExpired = !_showExpired),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              child: Row(
                                children: [
                                  Icon(Icons.history_rounded, size: 18, color: cs.onSurfaceVariant),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '已结束（${expired.length}）',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                  Icon(
                                    _showExpired
                                        ? Icons.expand_less_rounded
                                        : Icons.expand_more_rounded,
                                    size: 20,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        if (_showExpired)
                          for (final a in expired) ...[
                            const SizedBox(height: 8),
                            _buildItem(context, a, now),
                          ],
                      ],
                    ],
                  ))]),
      ),
    );
  }

  Widget _buildItem(BuildContext context, Announcement a, DateTime now) {
    final cs = Theme.of(context).colorScheme;
    final style = announcementStyle(context, a.kind);
    final body = a.body.trim();
    final needsReminder = announcementNeedsReminder(a, now);
    return Material(
      key: ValueKey('message_center_item_${a.id}'),
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _open(a),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
          child: Row(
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
                    Row(
                      children: [
                        if (!a.isRead)
                          Container(
                            key: ValueKey('message_center_unread_${a.id}'),
                            width: 8,
                            height: 8,
                            margin: const EdgeInsets.only(right: 6),
                            decoration: BoxDecoration(color: cs.error, shape: BoxShape.circle),
                          ),
                        if (a.pinned) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: cs.secondaryContainer,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '置顶',
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w700,
                                height: 1.2,
                                color: cs.onSecondaryContainer,
                              ),
                            ),
                          ),
                          const SizedBox(width: 5),
                        ],
                        Expanded(
                          child: Text(
                            a.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: a.isRead ? FontWeight.w600 : FontWeight.w800,
                              color: a.isDismissed ? cs.onSurfaceVariant : cs.onSurface,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (body.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        body,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, height: 1.35, color: cs.onSurfaceVariant),
                      ),
                    ],
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 6,
                      runSpacing: 3,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          [
                            a.kindLabel,
                            announcementWindowText(a),
                            if (a.isDismissed) '已关闭' else if (a.isRead) '已读' else '未读',
                          ].join(' · '),
                          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant.withValues(alpha: 0.9)),
                        ),
                        if (needsReminder)
                          Container(
                            key: ValueKey('message_center_remind_${a.id}'),
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: cs.errorContainer.withValues(alpha: 0.7),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '未读再提醒',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: cs.onErrorContainer,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              if (a.dismissible && !a.isDismissed)
                IconButton(
                  key: ValueKey('message_center_dismiss_${a.id}'),
                  tooltip: '关闭公告',
                  onPressed: () => _dismiss(a),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  icon: Icon(Icons.close_rounded, size: 17, color: cs.onSurfaceVariant),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(right: 6, top: 4),
                  child: Icon(Icons.chevron_right_rounded, size: 18, color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
