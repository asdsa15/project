import 'dart:convert';

import 'package:flutter/material.dart';

/// 家庭聊天 C4（v1.9）前端用到的轻量模型与纯函数：引用草稿、@提及解析、
/// 转换请求、关联状态文案/配色。全部无副作用，便于单测。

/// 输入区当前正在引用回复的原消息。
class ChatReplyDraft {
  const ChatReplyDraft({
    required this.messageId,
    required this.authorName,
    required this.preview,
  });

  final String messageId;
  final String authorName;
  final String preview;
}

/// 服务端 convert 的 target 取值。
class ChatConvertTargets {
  static const String handoff = 'handoff';
  static const String todo = 'todo';
  static const String shopping = 'shopping';
  static const String ledger = 'ledger';
  static const List<String> all = <String>[handoff, todo, shopping, ledger];
}

String chatConvertTargetLabel(String target) {
  switch (target) {
    case ChatConvertTargets.handoff:
      return '家庭交接';
    case ChatConvertTargets.todo:
      return '待办';
    case ChatConvertTargets.shopping:
      return '购物';
    case ChatConvertTargets.ledger:
      return '记一笔';
  }
  return target;
}

/// 长按动作面板的一次选择。
enum ChatMessageAction {
  pin,
  unpin,
  quote,
  copy,
  convertHandoff,
  convertTodo,
  convertShopping,
  convertLedger,
  delete,
}

/// 转换表单收集到的参数（只传服务端接受的字段）。
class ChatConvertRequest {
  const ChatConvertRequest({
    required this.target,
    this.assigneeId,
    this.title,
    this.dueDate,
    this.note,
    this.amount,
    this.type,
    this.category,
    this.qty,
  });

  final String target;
  final String? assigneeId;
  final String? title;
  final String? dueDate;
  final String? note;
  final num? amount;

  /// 仅 ledger：`expense` / `income`。
  final String? type;
  final String? category;
  final Object? qty;

  String? get assigneeName {
    final n = _assigneeNames[assigneeId];
    return n;
  }

  static final Map<String?, String> _assigneeNames = <String?, String>{};

  /// 记录 assignee 的显示名（仅用于 UI 展示，提交只带 ID）。
  static void rememberAssignee(String id, String name) {
    _assigneeNames[id] = name;
  }
}

String chatRowId(Map<String, dynamic> m) => m['id']?.toString() ?? '';

String chatRowOwner(Map<String, dynamic> m) {
  final owner = m['owner_id'] ?? m['member_id'] ?? m['author_id'];
  return owner?.toString() ?? '';
}

bool chatRowIsDeleted(Map<String, dynamic> m) =>
    m['deleted_at'] != null && m['deleted_at'].toString().isNotEmpty;

/// 解析消息上的 @提及：兼容 `mentions` 为字符串数组 / 对象数组 / JSON 字符串，
/// 以及 `mentions_json` 原始列。返回成员 ID 或昵称（去重、去空）。
List<String> chatMentionsOf(Map<String, dynamic> m) {
  Object? raw = m['mentions'] ?? m['mentions_json'];
  if (raw is String) {
    final s = raw.trim();
    if (s.isEmpty) return const <String>[];
    try {
      raw = jsonDecode(s);
    } catch (_) {
      return const <String>[];
    }
  }
  if (raw is! List) return const <String>[];
  final out = <String>[];
  for (final item in raw) {
    String v;
    if (item is Map) {
      v = (item['member_id'] ?? item['id'] ?? item['name'] ?? '').toString().trim();
    } else {
      v = item?.toString().trim() ?? '';
    }
    if (v.isNotEmpty && !out.contains(v)) out.add(v);
  }
  return out;
}

/// 消息文本里显式 `@昵称` 出现的昵称（用于本地乐观行与服务端 mentions 缺失时兜底）。
List<String> chatMentionNamesInText(String text) {
  final out = <String>[];
  final re = RegExp(r'@([^\s@，,。.!！?？:：;；、]+)');
  for (final m in re.allMatches(text)) {
    final name = m.group(1) ?? '';
    if (name.isNotEmpty && !out.contains(name)) out.add(name);
  }
  return out;
}

/// 从输入文本解析 @提及 的成员 ID（按昵称/备注匹配成员列表；`@所有人` 等非成员忽略）。
/// 返回去重后的成员 ID 列表。
List<String> parseMentionsFromText(
  String text,
  List<Map<String, dynamic>> members,
) {
  if (!text.contains('@')) return const <String>[];
  final ids = <String>[];
  // 先长昵称优先，避免 `@小` 抢在 `@小明` 前匹配。
  final sorted = List<Map<String, dynamic>>.of(members)
    ..sort((a, b) =>
        (b['name']?.toString().length ?? 0) - (a['name']?.toString().length ?? 0));
  for (final member in sorted) {
    final id = member['id']?.toString() ?? '';
    final name = member['name']?.toString().trim() ?? '';
    if (id.isEmpty || name.isEmpty) continue;
    if (text.contains('@$name') && !ids.contains(id)) ids.add(id);
  }
  return ids;
}

/// 当前用户是否被这条消息 @到：mentions 里包含我的成员 ID 或昵称，或正文含 `@我的昵称`。
bool chatMessageMentionsMe(
  Map<String, dynamic> m, {
  required String? myMemberId,
  required String? myName,
}) {
  final mentions = chatMentionsOf(m);
  for (final v in mentions) {
    if (myMemberId != null && myMemberId.isNotEmpty && v == myMemberId) return true;
    if (myName != null && myName.isNotEmpty && v == myName) return true;
  }
  if (myName != null && myName.isNotEmpty) {
    final content = m['content']?.toString() ?? '';
    if (content.contains('@$myName')) return true;
  }
  return false;
}

/// 被引用原消息的展示信息；`unavailable == true` 时显示「原消息不可用」。
class ChatQuotedInfo {
  const ChatQuotedInfo({
    required this.unavailable,
    this.id,
    this.authorName = '',
    this.content = '',
  });

  final bool unavailable;
  final String? id;
  final String authorName;
  final String content;

  static const ChatQuotedInfo missing = ChatQuotedInfo(unavailable: true);
}

/// 计算一条消息应显示的引用块：
/// 1. 没有 `reply_to_id` → null（非引用消息）；
/// 2. 服务端装饰 `reply_to.unavailable == true` → 原消息不可用；
/// 3. `reply_to` 有内容 → 用它；
/// 4. 只有 `reply_to_id`（本机乐观行/旧缓存）→ 在当前可见消息里找；找不到或已删除 →
///    原消息不可用。
ChatQuotedInfo? chatQuotedInfoFor(
  Map<String, dynamic> m,
  List<Map<String, dynamic>> visibleMessages,
) {
  final rawReply = m['reply_to'];
  String? replyId = m['reply_to_id']?.toString();
  if (replyId != null && replyId.isEmpty) replyId = null;
  if (rawReply is Map) {
    final r = rawReply.map((k, v) => MapEntry(k.toString(), v));
    final rid = r['id']?.toString() ?? replyId;
    if (r['unavailable'] == true) {
      return ChatQuotedInfo(unavailable: true, id: rid);
    }
    return ChatQuotedInfo(
      unavailable: false,
      id: rid,
      authorName: r['author_name']?.toString() ?? '成员',
      content: r['content']?.toString() ?? '',
    );
  }
  if (replyId == null) return null;
  Map<String, dynamic>? target;
  for (final row in visibleMessages) {
    if (chatRowId(row) == replyId) {
      target = row;
      break;
    }
  }
  if (target == null || chatRowIsDeleted(target)) {
    return ChatQuotedInfo(unavailable: true, id: replyId);
  }
  final content = target['content']?.toString() ?? '';
  final name = target['author_name']?.toString() ?? '';
  return ChatQuotedInfo(unavailable: false, id: replyId, authorName: name, content: content);
}

/// 关联状态文案：交接 / 待办 / 购物 / 记一笔 / 家庭代取 以及服务端兜底值。
/// [linkedType] 用于区分同名状态（如 `open` 在待办是「未完成」，在代取卡是「待接手」；
/// `accepted` 在代取卡是「已接手」）。
String chatLinkedStatusLabel(String? status, {String? linkedType}) {
  if (linkedType == 'pickup_card') {
    switch (status) {
      case 'open':
        return '待接手';
      case 'accepted':
        return '已接手';
      case 'picked_up':
        return '已取待确认';
      case 'closed':
        return '已结束';
      case 'withdrawn':
        return '已撤回';
      case 'expired':
        return '已过期';
      case 'unavailable':
        return '关联已失效';
    }
  }
  switch (status) {
    case 'offered':
      return '待接受';
    case 'accepted':
      return '已接受';
    case 'completed':
      return '已完成';
    case 'declined':
      return '已拒绝';
    case 'withdrawn':
      return '已撤回';
    case 'open':
      return '未完成';
    case 'done':
      return '已购买';
    case 'pending':
      return '待确认';
    case 'recorded':
      return '已记一笔';
    case 'unavailable':
      return '关联已失效';
    case 'linked':
      return '已关联';
  }
  if (status == null || status.isEmpty) return '已关联';
  return status;
}

/// 根据消息的 `linked_entity_type` 给出面向用户的关联类型名。
String? chatLinkedTypeLabel(String? linkedType) {
  switch (linkedType) {
    case 'task_handoff':
    case 'handoff':
      return '家庭交接';
    case 'todo':
      return '待办';
    case 'shopping':
    case 'shopping_item':
      return '购物';
    case 'ledger':
    case 'transaction':
      return '记一笔';
    case 'pickup_card':
      return '家庭代取';
  }
  return null;
}

/// 关联状态条的颜色角色（由主题 colorScheme 派生）。
enum ChatLinkedTone { neutral, info, success, danger, muted }

ChatLinkedTone chatLinkedTone(String? status, {String? linkedType}) {
  if (linkedType == 'pickup_card') {
    switch (status) {
      case 'open':
      case 'accepted':
      case 'picked_up':
        return ChatLinkedTone.info;
      case 'closed':
      case 'withdrawn':
      case 'expired':
      case 'unavailable':
        return ChatLinkedTone.muted;
    }
    return ChatLinkedTone.neutral;
  }
  switch (status) {
    case 'offered':
    case 'pending':
      return ChatLinkedTone.info;
    case 'accepted':
    case 'open':
    case 'linked':
      return ChatLinkedTone.info;
    case 'completed':
    case 'done':
    case 'recorded':
      return ChatLinkedTone.success;
    case 'declined':
      return ChatLinkedTone.danger;
    case 'withdrawn':
    case 'unavailable':
    case 'cancelled':
      return ChatLinkedTone.muted;
  }
  return ChatLinkedTone.neutral;
}

/// 构造一段带 @提及 高亮富文本：正文里的 `@xxx`（xxx 在 [highlightNames] 中，
/// 或缺省时任意 `@非空白串`）用主色加粗。为了不依赖外部包，手写分段。
List<InlineSpan> buildChatRichText(
  String text, {
  required TextStyle baseStyle,
  required Color mentionColor,
  Set<String>? highlightNames,
}) {
  final spans = <InlineSpan>[];
  final re = RegExp(r'@([^\s@，,。.!！?？:：;；、]+)');
  var cursor = 0;
  for (final m in re.allMatches(text)) {
    final name = m.group(1) ?? '';
    final matched = highlightNames == null ||
        highlightNames.isEmpty ||
        highlightNames.contains(name);
    if (!matched) continue;
    if (m.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, m.start), style: baseStyle));
    }
    spans.add(TextSpan(
      text: m.group(0),
      style: baseStyle.copyWith(
        color: mentionColor,
        fontWeight: FontWeight.w700,
      ),
    ));
    cursor = m.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor), style: baseStyle));
  }
  return spans;
}

/// 引用摘要压缩为单行。
String chatQuotePreview(String content, {int maxChars = 60}) {
  final flat = content.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= maxChars) return flat;
  return '${flat.substring(0, maxChars)}…';
}

/// 摘要待办的本地勾选状态 key 后缀（页面用 index 区分）。
String chatActionItemKey(int index) => 'chat_summary_item_$index';
