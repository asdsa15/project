/// AI 聊天页的纯逻辑工具：额度提示、阶段状态、追问建议、历史会话排序与反馈键。
///
/// 这里不依赖任何网络接口，方便单测；页面里所有“后端暂缺”的能力（点赞/点踩、
/// 重命名、置顶、追问提取）都只做本地可用实现，不伪造接口。
library;

/// 额度提示阈值：已用比例严格大于 80% 才提示（方案 0.6）。
const double kAiQuotaWarnRatio = 0.8;
const String kAiChatWebSearchPrefsKey = 'ai_web_search';
const String kAiChatFeedbackPrefsKey = 'ai_message_feedback';
const String kAiChatLocalTitlesPrefsKey = 'ai_conv_local_titles';
const String kAiChatPinnedConvsPrefsKey = 'ai_conv_pinned';
/// 回复样式：true = 文档模式（AI 回复无气泡铺满宽度，默认）；false = 气泡模式。
const String kAiChatDocModePrefsKey = 'ai_chat_doc_mode';

// ---------------------------------------------------------------------------
// 额度
// ---------------------------------------------------------------------------

/// 已用比例（0..1）；额度未知/非法时返回 0，不误报。
double aiQuotaRatio(int used, int limit) {
  if (limit <= 0 || used <= 0) return 0;
  final ratio = used / limit;
  if (ratio.isNaN || ratio.isInfinite) return 0;
  return ratio.clamp(0.0, 1.0);
}

/// 是否展示额度提醒：仅当 `used / limit > 80%`。
bool aiQuotaShouldWarn(
  int used,
  int limit, {
  double threshold = kAiQuotaWarnRatio,
}) {
  if (limit <= 0 || used <= 0) return false;
  return used / limit > threshold;
}

/// 与旧版顶部额度条一致的 token 文案格式（10000 → 1万）。
String aiFormatTokens(int n) {
  if (n >= 10000) {
    return '${(n / 10000).toStringAsFixed(n % 10000 == 0 ? 0 : 1)}万';
  }
  return '$n';
}

/// 提醒文案：超过 80% 时至少显示 81%，避免出现“已用 80%”却触发提醒的歧义。
String aiQuotaWarningText(int used, int limit, int windowHours) {
  var percent = limit <= 0 ? 100 : (used * 100) ~/ limit;
  if (percent <= 80) percent = 81;
  if (percent > 100) percent = 100;
  return '近$windowHours小时额度已用 $percent%';
}

// ---------------------------------------------------------------------------
// 流式阶段状态
// ---------------------------------------------------------------------------

enum ChatPhase { thinking, searching, reading, planning, generating }

String aiChatPhaseLabel(ChatPhase phase) {
  switch (phase) {
    case ChatPhase.thinking:
      return '正在思考…';
    case ChatPhase.searching:
      return '正在联网搜索…';
    case ChatPhase.reading:
      return '正在读取你的账本…';
    case ChatPhase.planning:
      return '正在结合你的生活数据规划…';
    case ChatPhase.generating:
      return '正在生成…';
  }
}

/// 把服务端 `status.message` 归类到阶段。服务端当前只会在联网检索时下发
/// “正在联网搜索实时信息…”，其余阶段由页面根据 meta/delta 事件本地推进。
ChatPhase aiChatPhaseFromStatus(String? status) {
  final s = (status ?? '').trim();
  if (s.isEmpty) return ChatPhase.thinking;
  if (s.contains('联网') || s.contains('搜索') || s.contains('检索')) {
    return ChatPhase.searching;
  }
  // “结合你的生活数据规划…”同时命中“数据”和“规划”，规划优先。
  if (s.contains('规划') || s.contains('安排') || s.contains('预算')) {
    return ChatPhase.planning;
  }
  if (s.contains('读取') ||
      s.contains('账本') ||
      s.contains('待办') ||
      s.contains('数据') ||
      s.contains('参考')) {
    return ChatPhase.reading;
  }
  if (s.contains('生成') || s.contains('回复') || s.contains('整理') || s.contains('撰写')) {
    return ChatPhase.generating;
  }
  return ChatPhase.thinking;
}

// ---------------------------------------------------------------------------
// 追问建议（followups）
// ---------------------------------------------------------------------------

class ChatReplySplit {
  const ChatReplySplit({required this.visible, required this.followups});

  /// 展示给用户的正文字（已剥离末尾的“你可以继续问”建议段）。
  final String visible;

  /// 可点击发送的追问建议（优先服务端结构化字段，其次回复末尾的建议列表）。
  final List<String> followups;
}

const List<String> _kFollowupHeaders = [
  '你可能还想问',
  '你还可以问',
  '你可以继续问',
  '你可以接着问',
  '可以继续问我',
  '可以继续问',
  '继续问我',
  '继续追问',
  '猜你想问',
  '推荐追问',
  '相关问题',
  'you might also ask',
  'follow-up questions',
  'follow up questions',
  'related questions',
];

/// 解析服务端结构化 followups：字符串数组，或 `{text|question|prompt|title}` 对象数组。
List<String> aiChatParseServerFollowups(dynamic raw) {
  if (raw is! List) return const [];
  final out = <String>[];
  for (final item in raw) {
    String text = '';
    if (item is String) {
      text = item;
    } else if (item is Map) {
      text =
          (item['text'] ??
                  item['question'] ??
                  item['prompt'] ??
                  item['title'] ??
                  '')
              .toString();
    }
    text = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (text.isEmpty || text.length > 120) continue;
    if (!out.contains(text)) out.add(text);
    if (out.length >= 4) break;
  }
  return out;
}

String _normalizeFollowupHeader(String line) {
  var s = line.trim();
  s = s.replaceAll(RegExp(r'^[>#\-\*\s]+'), '');
  s = s.replaceAll('**', '').replaceAll('__', '');
  s = s.replaceAll(RegExp(r'[：:。.!！\s]+$'), '').trim();
  return s.toLowerCase();
}

bool _isFollowupHeader(String line) {
  final s = _normalizeFollowupHeader(line);
  if (s.isEmpty || s.length > 24) return false;
  for (final h in _kFollowupHeaders) {
    if (s == h) return true;
    if (s.startsWith(h) && s.length <= h.length + 3) return true;
  }
  return false;
}

/// 去掉列表项符号（`-`、`*`、`•`、`1.`、`1、` 等），返回纯文本；不是列表项返回 null。
String? _followupItemText(String line) {
  final trimmed = line.trim();
  final m = RegExp(r'^(?:[-*+•]|\d+[.、)])\s+(.+)$').firstMatch(trimmed);
  if (m == null) return null;
  var text = m.group(1)!.trim();
  text = text.replaceAll('**', '').trim();
  if (text.isEmpty || text.length > 120) return null;
  return text;
}

/// 拆分助手回复：剥离末尾“你可以继续问：\\n- 问题1\\n- 问题2”形式的建议段，
/// 并合并服务端已提供的结构化 `followups`（若后端将来在 done/message 里下发）。
///
/// 只有确实命中明确的追问标题且其后全是短列表项时才剥离，避免误伤正文。
ChatReplySplit aiChatSplitFollowups(String content, {dynamic serverFollowups}) {
  final server = aiChatParseServerFollowups(serverFollowups);
  final normalized = content.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final lines = normalized.split('\n');

  int end = lines.length;
  while (end > 0 && lines[end - 1].trim().isEmpty) {
    end--;
  }

  final local = <String>[];
  var cut = end; // 保留 lines[0..cut)
  if (end >= 2) {
    final lowest = end - 10 < 0 ? 0 : end - 10;
    for (var j = end - 1; j >= lowest; j--) {
      if (!_isFollowupHeader(lines[j])) continue;
      final items = <String>[];
      var valid = true;
      for (var k = j + 1; k < end; k++) {
        final raw = lines[k].trim();
        if (raw.isEmpty) continue;
        final text = _followupItemText(raw);
        if (text == null) {
          valid = false;
          break;
        }
        if (!items.contains(text)) items.add(text);
      }
      if (valid && items.isNotEmpty && items.length <= 6) {
        local.addAll(items);
        cut = j;
      }
      break; // 只看最靠近末尾的那个标题
    }
  }

  final followups = <String>[];
  for (final s in [...server, ...local]) {
    if (!followups.contains(s)) followups.add(s);
    if (followups.length >= 4) break;
  }

  final visible = cut == lines.length
      ? content
      : lines.sublist(0, cut).join('\n').trimRight();
  return ChatReplySplit(visible: visible, followups: followups);
}

// ---------------------------------------------------------------------------
// 历史会话：本地搜索 / 重命名 / 置顶（后端无对应接口，本地持久化覆盖层）
// ---------------------------------------------------------------------------

String aiChatConversationId(Map<String, dynamic> c) =>
    (c['conversation_id'] ?? '').toString();

String aiChatConversationTitle(
  Map<String, dynamic> c, [
  Map<String, String> localTitles = const {},
]) {
  final id = aiChatConversationId(c);
  final local = (localTitles[id] ?? '').trim();
  if (local.isNotEmpty) return local;
  final title = (c['title'] ?? '').toString().trim();
  return title.isEmpty ? '新对话' : title;
}

/// 本地搜索（标题不区分大小写包含）+ 置顶优先排序；非置顶保持服务端原顺序。
List<Map<String, dynamic>> aiChatSortAndFilterConversations(
  List<Map<String, dynamic>> conversations, {
  String query = '',
  Map<String, String> localTitles = const {},
  List<String> pinnedIds = const [],
}) {
  final q = query.trim().toLowerCase();
  final indexed = <(int, Map<String, dynamic>)>[];
  for (var i = 0; i < conversations.length; i++) {
    final c = conversations[i];
    final title = aiChatConversationTitle(c, localTitles);
    if (q.isNotEmpty && !title.toLowerCase().contains(q)) continue;
    indexed.add((i, c));
  }
  int pinIndex(Map<String, dynamic> c) =>
      pinnedIds.indexOf(aiChatConversationId(c));
  indexed.sort((a, b) {
    final ai = pinIndex(a.$2);
    final bi = pinIndex(b.$2);
    if (ai >= 0 && bi >= 0) return ai.compareTo(bi);
    if (ai >= 0) return -1;
    if (bi >= 0) return 1;
    return a.$1.compareTo(b.$1);
  });
  return indexed.map((e) => e.$2).toList();
}

// ---------------------------------------------------------------------------
// 本地反馈（赞/踩）
// ---------------------------------------------------------------------------

/// 消息反馈的本地键：优先 `会话|消息id`，旧消息没有 id 时退回 `会话|下标|内容hash`。
String aiChatFeedbackKey({
  String? conversationId,
  Map<String, dynamic>? message,
  int index = 0,
}) {
  final cid = (conversationId == null || conversationId.isEmpty)
      ? 'local'
      : conversationId;
  final id = (message?['id'] ?? '').toString().trim();
  if (id.isNotEmpty) return '$cid|id:$id';
  final content = (message?['content'] ?? '').toString();
  return '$cid|i:$index|${content.hashCode}';
}

Map<String, String> aiChatNormalizeFeedback(dynamic raw) {
  if (raw is! Map) return <String, String>{};
  final out = <String, String>{};
  raw.forEach((k, v) {
    final key = k.toString();
    final value = v.toString();
    if (value == 'up' || value == 'down') out[key] = value;
  });
  return out;
}
