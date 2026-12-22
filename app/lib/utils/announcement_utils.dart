// v2.3 公告客户端筛选 / 状态 / 未读再提醒纯函数（不依赖 Flutter，便于单测）。
//
// 服务器已按时间窗与目标过滤；客户端仍做一层防御：
//  - 定时生效：未到 starts_at 的公告不提前展示；
//  - 到期收起：已过 ends_at 的公告不占横幅/弹窗，消息中心归入「已结束」分组；
//  - 未读再提醒：未读的重要/维护公告超过 [kAnnouncementRemindAfter] 后给出本机提醒标记
//    （只做标记，不重复弹窗/不重复打扰）。
import '../services/announcement_service.dart';

/// 未读再提醒阈值：重要/维护公告未读超过该时长后标记「未读再提醒」。
const Duration kAnnouncementRemindAfter = Duration(hours: 12);

enum AnnouncementWindowStatus { upcoming, active, expired }

/// 按本地时间判断公告时间窗状态：未开始 / 生效中 / 已结束。
AnnouncementWindowStatus announcementWindowStatus(Announcement a, DateTime now) {
  final start = a.startsAt == null ? null : DateTime.tryParse(a.startsAt!);
  if (start != null && start.isAfter(now)) return AnnouncementWindowStatus.upcoming;
  final end = a.endsAt == null ? null : DateTime.tryParse(a.endsAt!);
  if (end != null && end.isBefore(now)) return AnnouncementWindowStatus.expired;
  return AnnouncementWindowStatus.active;
}

String announcementWindowStatusLabel(Announcement a, DateTime now) {
  switch (announcementWindowStatus(a, now)) {
    case AnnouncementWindowStatus.upcoming:
      return '待生效';
    case AnnouncementWindowStatus.expired:
      return '已结束';
    case AnnouncementWindowStatus.active:
      return '生效中';
  }
}

/// 只保留当前时间窗内生效的公告（定时生效、到期收起）。
List<Announcement> activeAnnouncementsAt(Iterable<Announcement> items, DateTime now) {
  return items.where((a) => a.id.isNotEmpty && a.isActiveAt(now)).toList(growable: false);
}

/// 已到期公告（用于消息中心「已结束」收起分组）。
List<Announcement> expiredAnnouncementsAt(Iterable<Announcement> items, DateTime now) {
  return items
      .where((a) => a.id.isNotEmpty && announcementWindowStatus(a, now) == AnnouncementWindowStatus.expired)
      .toList(growable: false);
}

/// 未读统计：全部未读 + 重要/维护未读（含已关闭未读除外：已关闭视为已读）。
({int unread, int importantUnread}) announcementUnreadCounts(Iterable<Announcement> items) {
  var unread = 0;
  var importantUnread = 0;
  for (final a in items) {
    if (a.isRead || a.isDismissed) continue;
    unread += 1;
    if (a.isImportant || a.isMaintenance) importantUnread += 1;
  }
  return (unread: unread, importantUnread: importantUnread);
}

/// 参考时间：优先 startsAt，其次 createdAt（解析失败返回 null → 不触发再提醒）。
DateTime? announcementReferenceTime(Announcement a) {
  for (final raw in <String?>[a.startsAt, a.createdAt]) {
    if (raw == null || raw.trim().isEmpty) continue;
    final dt = DateTime.tryParse(raw);
    if (dt != null) return dt;
  }
  return null;
}

/// 未读再提醒：生效中的重要/维护公告，未读且超过 [after] 仍未读时返回 true。
bool announcementNeedsReminder(
  Announcement a,
  DateTime now, {
  Duration after = kAnnouncementRemindAfter,
}) {
  if (a.id.isEmpty || a.isRead || a.isDismissed) return false;
  if (!a.isImportant && !a.isMaintenance) return false;
  if (!a.isActiveAt(now)) return false;
  final ref = announcementReferenceTime(a);
  if (ref == null) return false;
  return now.difference(ref) >= after;
}
