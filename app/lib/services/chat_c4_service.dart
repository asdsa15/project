import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_client.dart';

/// `GET /api/family/chat/unread` 与 `POST /api/family/chat/read` 的返回。
///
/// 服务端实际字段为 `unread_seqs`（方案文档里写作 `unread_seq_list`），
/// [ChatUnread.fromJson] 两个都兼容。
class ChatUnread {
  const ChatUnread({
    required this.lastReadSeq,
    required this.unreadCount,
    required this.unreadSeqs,
    required this.maxSeq,
    this.previousLastReadSeq = 0,
    this.advanced = false,
    this.clamped = false,
  });

  final int lastReadSeq;
  final int unreadCount;

  /// 未读消息 seq 列表（升序）。
  final List<int> unreadSeqs;

  /// 服务端当前最大消息 seq。
  final int maxSeq;
  final int previousLastReadSeq;

  /// markRead 返回：本次是否真的推进了已读位。
  final bool advanced;

  /// markRead 返回：请求值超过 max_seq 时被服务端钳制。
  final bool clamped;

  List<int> get unreadSeqList => unreadSeqs;

  bool get hasUnread => unreadCount > 0 || unreadSeqs.isNotEmpty;

  /// 最新一条未读的 seq（无未读时回落到 lastReadSeq）。
  int get latestUnreadSeq => unreadSeqs.isEmpty ? lastReadSeq : unreadSeqs.last;

  factory ChatUnread.fromJson(Map<String, dynamic> json) {
    final lastRead = _asInt(json['last_read_seq']) ?? 0;
    final rawSeqs = json['unread_seqs'] ?? json['unread_seq_list'];
    final seqs = <int>[];
    if (rawSeqs is List) {
      for (final item in rawSeqs) {
        final v = _asInt(item);
        if (v != null && !seqs.contains(v)) seqs.add(v);
      }
    }
    seqs.sort();
    final declaredCount = _asInt(json['unread_count']);
    final maxSeq = _asInt(json['max_seq']) ??
        (seqs.isNotEmpty ? seqs.last : lastRead);
    return ChatUnread(
      lastReadSeq: lastRead,
      unreadCount: declaredCount ?? seqs.length,
      unreadSeqs: List<int>.unmodifiable(seqs),
      maxSeq: maxSeq < lastRead ? lastRead : maxSeq,
      previousLastReadSeq: _asInt(json['previous_last_read_seq']) ?? lastRead,
      advanced: json['advanced'] == true,
      clamped: json['clamped'] == true,
    );
  }

  @override
  String toString() =>
      'ChatUnread(lastReadSeq: $lastReadSeq, unreadCount: $unreadCount, unreadSeqs: $unreadSeqs, maxSeq: $maxSeq)';
}

/// `POST /api/family/chat/messages/:id/convert` 的返回。
class ChatConvertResult {
  const ChatConvertResult({
    required this.created,
    required this.idempotent,
    required this.target,
    required this.linkedEntityType,
    this.linkedEntityId,
    this.linkedStatus,
    this.entity,
    this.message,
  });

  final bool created;

  /// 同一消息重复转同一目标时服务端幂等返回既有实体：true 表示「已关联」。
  final bool idempotent;
  final String target;
  final String linkedEntityType;
  final String? linkedEntityId;
  final String? linkedStatus;
  final Map<String, dynamic>? entity;

  /// 服务端装饰后的消息行（含 linked_entity_* / linked_status / reply_to / mentions）。
  final Map<String, dynamic>? message;

  factory ChatConvertResult.fromJson(Map<String, dynamic> json) {
    final target = json['target']?.toString() ?? '';
    final entityRaw = json['entity'];
    final messageRaw = json['message'];
    return ChatConvertResult(
      created: json['created'] == true,
      idempotent: json['idempotent'] == true,
      target: target,
      linkedEntityType: json['linked_entity_type']?.toString() ?? target,
      linkedEntityId: json['linked_entity_id']?.toString(),
      linkedStatus: json['linked_status']?.toString(),
      entity: entityRaw is Map
          ? entityRaw.map((k, v) => MapEntry(k.toString(), v))
          : null,
      message: messageRaw is Map
          ? messageRaw.map((k, v) => MapEntry(k.toString(), v))
          : null,
    );
  }
}

/// 未读摘要里的一条结构化待办。
class ChatActionItem {
  const ChatActionItem({
    required this.title,
    this.dueDate,
    this.assigneeName,
    this.sourceMessageId,
  });

  final String title;
  final String? dueDate;
  final String? assigneeName;
  final String? sourceMessageId;

  factory ChatActionItem.fromJson(Object? raw) {
    if (raw is String) return ChatActionItem(title: raw.trim());
    if (raw is Map) {
      final m = raw.map((k, v) => MapEntry(k.toString(), v));
      final title = (m['title'] ?? m['text'] ?? m['content'] ?? '').toString().trim();
      String? opt(Object? v) {
        final s = v?.toString().trim();
        return (s == null || s.isEmpty) ? null : s;
      }

      return ChatActionItem(
        title: title,
        dueDate: opt(m['due_date'] ?? m['dueDate']),
        assigneeName: opt(m['assignee_name'] ?? m['assigneeName'] ?? m['assignee']),
        sourceMessageId: opt(m['source_message_id'] ?? m['sourceMessageId']),
      );
    }
    return const ChatActionItem(title: '');
  }
}

/// `POST /api/ai/summarize/chat` 的返回。
class ChatSummary {
  const ChatSummary({
    required this.summary,
    required this.actionItems,
    required this.pendingQuestions,
    this.source = '',
    this.messageCount = 0,
  });

  final String summary;
  final List<ChatActionItem> actionItems;
  final List<String> pendingQuestions;

  /// `llm` 或 `template`（服务端降级模板）。
  final String source;
  final int messageCount;

  bool get isTemplate => source == 'template';

  factory ChatSummary.fromJson(Map<String, dynamic> json) {
    final items = <ChatActionItem>[];
    final rawItems = json['action_items'];
    if (rawItems is List) {
      for (final raw in rawItems) {
        final item = ChatActionItem.fromJson(raw);
        if (item.title.isNotEmpty) items.add(item);
      }
    }
    final questions = <String>[];
    final rawQuestions = json['pending_questions'];
    if (rawQuestions is List) {
      for (final raw in rawQuestions) {
        String text;
        if (raw is Map) {
          text = (raw['question'] ?? raw['text'] ?? raw['content'] ?? '').toString().trim();
        } else {
          text = raw?.toString().trim() ?? '';
        }
        if (text.isNotEmpty) questions.add(text);
      }
    }
    return ChatSummary(
      summary: json['summary']?.toString().trim() ?? '',
      actionItems: List<ChatActionItem>.unmodifiable(items),
      pendingQuestions: List<String>.unmodifiable(questions),
      source: json['source']?.toString() ?? '',
      messageCount: _asInt(json['message_count']) ?? 0,
    );
  }
}

/// 家庭聊天 C4 服务端接口薄封装（未读 / 已读推进 / 消息转任务 / 未读摘要）。
///
/// 独立持有注入的 `http.Client`（默认自建，[dispose] 时关闭），不改 api_client.dart。
/// 所有方法失败时抛出 [ApiException]（含服务端 `code` / `message` / 额外字段 `body`）。
class ChatC4Service {
  ChatC4Service({
    required String baseUrl,
    required String apiKey,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 20),
  })  : _baseUrl = baseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
        _apiKey = apiKey.trim(),
        _ownsHttp = httpClient == null,
        _http = httpClient ?? http.Client();

  final String _baseUrl;
  final String _apiKey;
  final http.Client _http;
  final bool _ownsHttp;
  final Duration timeout;

  ChatUnread? _lastUnread;

  /// 最近一次 fetchUnread / markRead 的结果缓存（markRead 用它保证客户端侧单调推进）。
  ChatUnread? get lastUnread => _lastUnread;

  bool get isConfigured => _baseUrl.isNotEmpty && _apiKey.isNotEmpty;

  Uri _uri(String path) => Uri.parse('$_baseUrl$path');

  Map<String, String> get _headers => <String, String>{
        'Accept': 'application/json',
        'Content-Type': 'application/json; charset=utf-8',
        if (_apiKey.isNotEmpty) 'X-API-Key': _apiKey,
      };

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    http.Response response;
    try {
      final request = http.Request(method, _uri(path));
      request.headers.addAll(_headers);
      if (body != null) request.body = jsonEncode(body);
      final streamed = await _http.send(request).timeout(timeout);
      response = await http.Response.fromStream(streamed).timeout(timeout);
    } on TimeoutException {
      throw ApiException(408, '请求超时，请检查网络后重试');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException(0, '网络异常：$e');
    }
    Map<String, dynamic> decoded = const <String, dynamic>{};
    final text = utf8.decode(response.bodyBytes, allowMalformed: true);
    if (text.trim().isNotEmpty) {
      try {
        final raw = jsonDecode(text);
        if (raw is Map) {
          decoded = raw.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (_) {
        decoded = const <String, dynamic>{};
      }
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw apiExceptionFromResponse(response.statusCode, decoded);
    }
    return decoded;
  }

  /// 拉取未读状态；进入聊天页时调用，绝不顺手推进已读。
  Future<ChatUnread> fetchUnread() async {
    final json = await _send('GET', '/api/family/chat/unread');
    final unread = ChatUnread.fromJson(json);
    _lastUnread = unread;
    return unread;
  }

  /// 单调推进已读位到 [lastReadSeq]。
  ///
  /// 服务端以 `MAX(last_read_seq, excluded.last_read_seq)` upsert 并把超过 max_seq 的值钳制到
  /// max_seq；客户端在已知本地游标时对 `<= lastReadSeq` 的请求直接短路，不回退也不重复发请求。
  Future<ChatUnread> markRead(int lastReadSeq) async {
    final target = lastReadSeq < 0 ? 0 : lastReadSeq;
    final cached = _lastUnread;
    if (cached != null && target <= cached.lastReadSeq) return cached;
    final json = await _send(
      'POST',
      '/api/family/chat/read',
      body: <String, dynamic>{'last_read_seq': target},
    );
    final unread = ChatUnread.fromJson(json);
    _lastUnread = unread;
    return unread;
  }

  /// 把一条家庭消息转为 `handoff` / `todo` / `shopping` / `ledger`。
  ///
  /// - handoff：`assigneeId` 必填（其它家庭成员，不能是自己）；
  /// - ledger：`amount` 必填（> 0，单位元），可选 `type`(expense/income) / `category` / `note` / `occurredAt`；
  /// - todo：可选 `title` / `dueDate`；shopping：可选 `title` / `qty`。
  Future<ChatConvertResult> convert(
    String messageId,
    String target, {
    String? assigneeId,
    String? title,
    String? dueDate,
    String? note,
    num? amount,
    String? type,
    String? category,
    Object? qty,
    String? occurredAt,
  }) async {
    final body = <String, dynamic>{
      'target': target,
      if (assigneeId != null && assigneeId.trim().isNotEmpty)
        'assignee_id': assigneeId.trim(),
      if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
      if (dueDate != null && dueDate.trim().isNotEmpty) 'due_date': dueDate.trim(),
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      if (amount != null && amount > 0) 'amount': amount,
      if (type == 'expense' || type == 'income') 'type': type,
      if (category != null && category.trim().isNotEmpty) 'category': category.trim(),
      if (qty != null) 'qty': qty,
      if (occurredAt != null && occurredAt.trim().isNotEmpty) 'occurred_at': occurredAt.trim(),
    };
    final json = await _send(
      'POST',
      '/api/family/chat/messages/${Uri.encodeComponent(messageId)}/convert',
      body: body,
    );
    return ChatConvertResult.fromJson(json);
  }

  /// 一键摘要：优先按未读消息 ID 列表，没有 ID 时用 `limit` 取最近 N 条。
  Future<ChatSummary> summarizeUnread({List<String>? messageIds, int? limit}) async {
    final body = <String, dynamic>{
      if (messageIds != null && messageIds.isNotEmpty) 'message_ids': messageIds,
      if (limit != null) 'limit': limit,
    };
    final json = await _send('POST', '/api/ai/summarize/chat', body: body);
    return ChatSummary.fromJson(json);
  }

  void dispose() {
    if (_ownsHttp) {
      try {
        _http.close();
      } catch (_) {}
    }
  }
}

int? _asInt(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString());
}
