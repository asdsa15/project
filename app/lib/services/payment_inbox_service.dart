// LifeOS v1.6 A 记账准确性核心 —— 支付事件收件箱客户端。
//
// 设计：
//  - 纯 helper（parseInboxResponse / PaymentEventItem.tryFromJson / parseYuanInputToCents /
//    formatYuanFromCents / paymentKindLabel / paymentStatusLabel ...）不依赖网络，可单测离线验证；
//  - 服务端是支付事件的唯一事实来源：去重、needs_amount、补金额入账、忽略、删除都在服务端完成，
//    客户端只负责展示与调用 /api/payment-events 系列接口；
//  - 只依赖 http + shared_preferences（均已在 pubspec），不引入新包；
//  - 服务器地址与访问密钥复用设置页写入的 SharedPreferences（server_url / api_key），
//    每次请求现读，不在模块里缓存密钥；错误信息不回显密钥或请求头。

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_boundary_guard.dart';
import 'native_bridge.dart';

/// 支付事件场景（与 server/src/lib/payment-events.ts PAYMENT_EVENT_KINDS 对齐）。
const List<String> kPaymentEventKinds = [
  'payment',
  'transfer',
  'red_packet',
  'refund',
  'auto_debit',
  'internal_move',
];

/// 支付事件状态：pending 待处理 / recorded 已记录（内部划转不计收支）/ resolved 已入账 / ignored 已忽略。
const List<String> kPaymentEventStatuses = [
  'pending',
  'recorded',
  'resolved',
  'ignored',
];

/// 服务端允许的最大金额：100_000_000_000 分（10 亿元）。
const int kPaymentEventMaxCents = 100000000000;

/// 把任意 kind 规范为六值枚举之一；未知值回退 payment（与服务端 normalizePaymentEventKind 一致）。
String normalizePaymentKind(dynamic raw) {
  final s = raw?.toString().trim().toLowerCase() ?? '';
  switch (s) {
    case 'payment':
    case 'purchase':
    case 'consume':
    case 'expense':
      return 'payment';
    case 'transfer':
    case 'remittance':
      return 'transfer';
    case 'red_packet':
    case 'redpacket':
    case 'red_packet_receive':
    case 'red_packet_send':
      return 'red_packet';
    case 'refund':
    case 'refund_partial':
      return 'refund';
    case 'auto_debit':
    case 'autodebit':
    case 'auto_pay':
    case 'autopay':
    case 'recurring':
      return 'auto_debit';
    case 'internal_move':
    case 'internal':
    case 'internal_transfer':
      return 'internal_move';
    default:
      return 'payment';
  }
}

String paymentKindLabel(dynamic kind) {
  switch (normalizePaymentKind(kind)) {
    case 'transfer':
      return '转账';
    case 'red_packet':
      return '红包';
    case 'refund':
      return '退款';
    case 'auto_debit':
      return '自动扣款';
    case 'internal_move':
      return '内部划转';
    case 'payment':
    default:
      return '消费';
  }
}

String normalizePaymentStatus(dynamic raw) {
  final s = raw?.toString().trim().toLowerCase() ?? '';
  switch (s) {
    case 'pending':
    case 'recorded':
    case 'resolved':
    case 'ignored':
      return s;
    case 'done':
    case 'completed':
      return 'resolved';
    default:
      return 'pending';
  }
}

String paymentStatusLabel(dynamic status) {
  switch (normalizePaymentStatus(status)) {
    case 'recorded':
      return '已记录';
    case 'resolved':
      return '已入账';
    case 'ignored':
      return '已忽略';
    case 'pending':
    default:
      return '待处理';
  }
}

String paymentDirectionLabel(dynamic direction) {
  switch (direction?.toString().trim().toLowerCase()) {
    case 'expense':
      return '支出';
    case 'income':
      return '收入';
    case 'refund':
      return '退款入账';
    case 'unknown':
    default:
      return '方向未知';
  }
}

String paymentChannelLabel(dynamic channel) {
  switch (channel?.toString().trim().toLowerCase()) {
    case 'notification':
    case 'sms':
      return '通知监听';
    case 'csv':
      return 'CSV 导入';
    case 'manual':
      return '手动录入';
    case 'screenshot':
    case 'image':
    case 'ocr':
      return '截图识图';
    case '':
    case null:
      return '';
    default:
      return channel.toString().trim();
  }
}

/// 分类来源中文标注（解析/规则/历史/模型/手动）；未知/空返回空串。
String categorySourceLabel(dynamic source) {
  switch (source?.toString().trim().toLowerCase()) {
    case 'parser':
      return '解析';
    case 'rule':
      return '规则';
    case 'history':
      return '历史';
    case 'llm':
      return '模型';
    case 'user':
      return '手动';
    default:
      return '';
  }
}

/// 低风险自动确认判定（v2.0 · 方案 §7 第 8 项）：
/// 金额 < ¥50（5000 分） && 分类置信度 >= 0.85 && 非首次商户（同对方已有已确认交易）&&
/// 非退款/非转账/非红包 && 用户未关闭自动确认（memberSettings.auto_confirm_payments == false）。
/// 纯函数，可离线单测；不满足时保持 pending 由人工核对。
bool shouldAutoConfirmAutoPayment({
  required int? amountCents,
  required double categoryConfidence,
  required bool isFirstMerchant,
  required bool enableAutoConfirm,
  String kind = 'payment',
  bool isRefund = false,
}) {
  if (!enableAutoConfirm) return false;
  if (amountCents == null || amountCents <= 0 || amountCents >= 5000)
    return false;
  if (!categoryConfidence.isFinite || categoryConfidence < 0.85) return false;
  if (isFirstMerchant) return false;
  if (isRefund) return false;
  final k = normalizePaymentKind(kind);
  if (k == 'refund' ||
      k == 'transfer' ||
      k == 'red_packet' ||
      k == 'internal_move') {
    return false;
  }
  return k == 'payment' || k == 'auto_debit';
}

/// 从待核对交易/通知提取用于「这不是账单」拉黑的关键词（counterparty / merchant / note 尾段）。
List<String> paymentBlockKeywordsFor(Map<String, dynamic> row) {
  final out = <String>[];
  void add(dynamic value, {bool lastSegment = false}) {
    var s = value?.toString().trim() ?? '';
    if (s.isEmpty) return;
    if (lastSegment && s.contains('·')) {
      final segs = s
          .split('·')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (segs.length > 1) s = segs.last;
    }
    if (s.length < 2) return;
    if (s.length > 30) s = s.substring(0, 30);
    if (!out.contains(s)) out.add(s);
  }

  add(row['counterparty']);
  add(row['merchant']);
  add(row['note'], lastSegment: true);
  add(row['title'], lastSegment: true);
  return out;
}

/// 文本是否命中拉黑关键词（大小写不敏感包含）；空文本/无关键词返回 false。
bool matchesBlockedPaymentKeyword(String? text, Iterable<String> keywords) {
  final t = text?.trim().toLowerCase() ?? '';
  if (t.isEmpty) return false;
  for (final k in keywords) {
    final kw = k.trim().toLowerCase();
    if (kw.length >= 2 && t.contains(kw)) return true;
  }
  return false;
}

/// 分 → 元字符串（两位小数，不带货币符号）；null 返回空串。
String formatYuanFromCents(int? cents) {
  if (cents == null) return '';
  final sign = cents < 0 ? '-' : '';
  final abs = cents.abs();
  final fen = abs % 100;
  return '$sign${abs ~/ 100}.${fen.toString().padLeft(2, '0')}';
}

/// 解析用户输入的金额（元）为分：容忍 `¥`/`￥`/千分位逗号/空白/尾部「元」；
/// 只接受正数、最多两位小数、不超过服务端上限；非法返回 null（不抛异常）。
int? parseYuanInputToCents(String? raw) {
  if (raw == null) return null;
  final s = raw
      .trim()
      .replaceAll(RegExp(r'[¥￥,，\s]'), '')
      .replaceAll(RegExp(r'元$'), '');
  if (s.isEmpty) return null;
  if (!RegExp(r'^\d+(\.\d{1,2})?$').hasMatch(s)) return null;
  final parts = s.split('.');
  if (parts[0].length > 10) return null; // 远超上限，避免无意义的大整数运算
  final yuan = int.parse(parts[0]);
  final fen = parts.length > 1 ? int.parse(parts[1].padRight(2, '0')) : 0;
  final cents = yuan * 100 + fen;
  if (cents <= 0) return null;
  if (cents > kPaymentEventMaxCents) return null;
  return cents;
}

int? _intOrNull(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

bool _boolOf(dynamic v) => v == true || v == 1 || v == '1' || v == 'true';

String _strOf(dynamic v) => v == null ? '' : v.toString().trim();

String? _nullableStr(dynamic v) {
  final s = _strOf(v);
  return s.isEmpty ? null : s;
}

int? _centsOf(Map<String, dynamic> json) {
  final c = _intOrNull(json['amount_cents']);
  if (c != null) return c;
  final a = json['amount'];
  if (a is num) return (a * 100).round();
  if (a is String) {
    final d = double.tryParse(a.trim());
    if (d != null) return (d * 100).round();
  }
  return null;
}

/// 单条支付事件（与服务端 PaymentEventView 对齐；字段全部做宽松解析，缺失不抛异常）。
class PaymentEventItem {
  const PaymentEventItem({
    required this.id,
    required this.kind,
    required this.direction,
    required this.status,
    this.amountCents,
    this.needsAmount = false,
    this.excludeFromLedger = false,
    this.channel = '',
    this.source = '',
    this.merchant,
    this.counterparty,
    this.note,
    this.transactionNo,
    this.relatedTxnNo,
    this.rawText,
    this.ruleVersion,
    this.occurredAt = '',
    this.resolvedAt,
    this.linkedTxnId,
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;

  /// payment / transfer / red_packet / refund / auto_debit / internal_move
  final String kind;

  /// expense / income / refund / unknown
  final String direction;

  /// pending / recorded / resolved / ignored
  final String status;

  /// 分；缺金额为 null
  final int? amountCents;

  /// 红包或任何缺金额事件为 true：需要用户补金额
  final bool needsAmount;

  /// 内部划转强制为 true：只写事件、不进入收支
  final bool excludeFromLedger;

  final String channel;
  final String source;
  final String? merchant;
  final String? counterparty;
  final String? note;
  final String? transactionNo;
  final String? relatedTxnNo;
  final String? rawText;
  final String? ruleVersion;
  final String occurredAt;
  final String? resolvedAt;
  final String? linkedTxnId;
  final String createdAt;
  final String updatedAt;

  /// 宽松解析：不是 Map 或缺少 id 时返回 null（列表里跳过该条）。
  static PaymentEventItem? tryFromJson(dynamic raw) {
    if (raw is! Map) return null;
    final json = Map<String, dynamic>.from(raw);
    final id = _strOf(json['id']);
    if (id.isEmpty) return null;
    return PaymentEventItem(
      id: id,
      kind: normalizePaymentKind(json['kind']),
      direction: _strOf(json['direction']).toLowerCase().isEmpty
          ? 'unknown'
          : _strOf(json['direction']).toLowerCase(),
      status: normalizePaymentStatus(json['status']),
      amountCents: _centsOf(json),
      needsAmount: _boolOf(json['needs_amount']),
      excludeFromLedger: _boolOf(json['exclude_from_ledger']),
      channel: _strOf(json['channel']),
      source: _strOf(json['source']),
      merchant: _nullableStr(json['merchant']),
      counterparty: _nullableStr(json['counterparty']),
      note: _nullableStr(json['note']),
      transactionNo: _nullableStr(json['transaction_no']),
      relatedTxnNo: _nullableStr(json['related_txn_no']),
      rawText: _nullableStr(json['raw_text']),
      ruleVersion: _nullableStr(json['rule_version']),
      occurredAt: _strOf(json['occurred_at']),
      resolvedAt: _nullableStr(json['resolved_at']),
      linkedTxnId: _nullableStr(json['linked_txn_id']),
      createdAt: _strOf(json['created_at']),
      updatedAt: _strOf(json['updated_at']),
    );
  }

  factory PaymentEventItem.fromJson(Map<String, dynamic> json) {
    return tryFromJson(json) ??
        const PaymentEventItem(
          id: '',
          kind: 'payment',
          direction: 'unknown',
          status: 'pending',
        );
  }

  /// 是否还在等待处理（可补金额 / 忽略）：pending 或 recorded（内部划转已记录但可补金额）。
  bool get isOpen => status == 'pending' || status == 'recorded';

  /// 是否必须用户先补金额才能入账（红包缺金额、或金额为空且 needs_amount）。
  bool get awaitingAmount => needsAmount || amountCents == null;

  /// 与服务端 resolveEvent 的入账方向裁决保持一致：
  /// 红包按事件方向（未知按收入），退款恒为收入，其余仅 income 记收入。
  /// 用于确认/补金额文案，避免「口头上记支出、账本里记收入」。
  bool get isIncomeLedger {
    if (kind == 'red_packet') return direction != 'expense';
    if (kind == 'refund') return true;
    return direction == 'income';
  }

  /// 能否执行「补金额/确认入账」：内部划转即使补金额也不产生交易（excludeFromLedger），
  /// 但服务端允许把它们标记为 resolved，所以 UI 仍可调用 resolve。
  bool get canResolve => isOpen;

  /// 能否忽略：仅未入账、未忽略的事件。
  bool get canIgnore => isOpen;

  /// 卡片主标题：优先对方/商户，其次备注，最后场景名。
  String get displayTitle {
    for (final v in [counterparty, merchant, note]) {
      final t = v?.trim() ?? '';
      if (t.isNotEmpty) return t;
    }
    return paymentKindLabel(kind);
  }

  /// 金额展示：已知金额「¥12.50」，缺金额「金额待补」。
  String get amountText {
    final c = amountCents;
    if (c == null) return '金额待补';
    return '¥${formatYuanFromCents(c)}';
  }

  /// 已入账事件的关联交易提示。
  String get linkedText =>
      linkedTxnId == null || linkedTxnId!.isEmpty ? '' : '已生成账目 $linkedTxnId';
}

/// 解析收件箱/通用列表响应：接受 `{items: [...]}` 或直接数组；非法条目跳过，不抛异常。
List<PaymentEventItem> parseInboxResponse(dynamic decoded) {
  List<dynamic> raw;
  if (decoded is Map) {
    final items = decoded['items'];
    raw = items is List ? items : const [];
  } else if (decoded is List) {
    raw = decoded;
  } else {
    raw = const [];
  }
  final out = <PaymentEventItem>[];
  for (final e in raw) {
    final item = PaymentEventItem.tryFromJson(e);
    if (item != null) out.add(item);
  }
  return out;
}

/// 解析 resolve 响应 `{event, transaction, idempotent}` → 事件；缺失返回 null。
PaymentEventItem? parseEventEnvelope(dynamic decoded) {
  if (decoded is! Map) return null;
  final ev = decoded['event'];
  if (ev != null) return PaymentEventItem.tryFromJson(ev);
  return PaymentEventItem.tryFromJson(decoded);
}

/// 错误类型：message 永远是可展示给用户的中文文案，不携带请求头/密钥。
class PaymentInboxApiException implements Exception {
  PaymentInboxApiException(
    this.statusCode,
    this.message, {
    this.code,
    this.body,
  });
  final int statusCode;
  final String message;
  final String? code;

  /// 服务端原始错误响应（如 resolve 的 409 关联候选/差异/冲突）；解析失败或
  /// 网络错误时为 null。只保留响应体，不携带请求头/密钥。
  final Map<String, dynamic>? body;

  @override
  String toString() => message;
}

typedef PaymentInboxConfig = ({String baseUrl, String apiKey});
typedef PaymentInboxConfigLoader = Future<PaymentInboxConfig?> Function();

Future<PaymentInboxConfig?> _loadConfigFromPrefs() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final url = (prefs.getString('server_url') ?? '').trim().replaceAll(
      RegExp(r'/+$'),
      '',
    );
    final key = (prefs.getString('api_key') ?? '').trim();
    if (url.isEmpty) return null;
    return (baseUrl: url, apiKey: key);
  } catch (_) {
    return null;
  }
}

String defaultPaymentInboxErrorForStatus(int status) {
  if (status == 401) return '未授权：访问密钥缺失或无效，请在设置中重新连接服务器';
  if (status == 403) return '没有权限执行该操作';
  if (status == 404) return '记录不存在或已被删除';
  if (status == 409) return '该支付事件当前状态不允许此操作';
  if (status == 429) return '操作过于频繁，请稍后再试';
  if (status >= 500) return '服务器暂时不可用，请稍后重试';
  return '请求失败（HTTP $status）';
}

/// 统一请求助手（PaymentInboxService 与 NativePaymentReviewService 共用）：
/// 读取 SharedPreferences 配置、带 X-API-Key、超时/网络/HTTP 错误统一映射为中文
/// [PaymentInboxApiException]，不回显任何密钥或请求头。
Future<Map<String, dynamic>> paymentInboxRequest(
  http.Client client,
  PaymentInboxConfigLoader configLoader,
  Duration timeout,
  String method,
  String path, {
  Map<String, String>? query,
  Map<String, dynamic>? body,
}) async {
  final cfg = await configLoader();
  if (cfg == null || cfg.baseUrl.isEmpty) {
    throw PaymentInboxApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
  }
  final base = cfg.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  var uri = Uri.parse('$base$path');
  if (query != null && query.isNotEmpty) {
    uri = uri.replace(queryParameters: {...uri.queryParameters, ...query});
  }
  final headers = <String, String>{
    'Accept': 'application/json',
    if (body != null) 'Content-Type': 'application/json',
    if (cfg.apiKey.isNotEmpty) 'X-API-Key': cfg.apiKey,
  };
  http.Response res;
  try {
    switch (method) {
      case 'GET':
        res = await client.get(uri, headers: headers).timeout(timeout);
        break;
      case 'POST':
        res = await client
            .post(
              uri,
              headers: headers,
              body: jsonEncode(body ?? const <String, dynamic>{}),
            )
            .timeout(timeout);
        break;
      case 'DELETE':
        res = await client.delete(uri, headers: headers).timeout(timeout);
        break;
      default:
        throw PaymentInboxApiException(0, '不支持的请求方式');
    }
  } on TimeoutException {
    throw PaymentInboxApiException(0, '请求超时，请检查服务器连接后重试');
  } on SocketException {
    throw PaymentInboxApiException(0, '无法连接服务器，请检查网络后重试');
  } on http.ClientException {
    throw PaymentInboxApiException(0, '网络请求失败，请检查服务器连接后重试');
  }
  Map<String, dynamic> decoded = const <String, dynamic>{};
  if (res.bodyBytes.isNotEmpty) {
    try {
      final raw = jsonDecode(utf8.decode(res.bodyBytes));
      if (raw is Map) decoded = Map<String, dynamic>.from(raw);
    } catch (_) {
      // 非 JSON 响应（如网关 502 页面）：下面按状态码给出通用错误
    }
  }
  if (res.statusCode < 200 || res.statusCode >= 300) {
    final msg = (decoded['message'] ?? decoded['error'] ?? '')
        .toString()
        .trim();
    // 服务端 HttpError 统一把错误码放在 `error`，部分旧路由放 `code`；两者都认。
    final code = (decoded['code'] ?? decoded['error'])?.toString();
    throw PaymentInboxApiException(
      res.statusCode,
      msg.isNotEmpty ? msg : defaultPaymentInboxErrorForStatus(res.statusCode),
      code: code,
      body: decoded.isEmpty ? null : Map<String, dynamic>.unmodifiable(decoded),
    );
  }
  return decoded;
}

/// 收件箱接口抽象：页面只依赖此接口，测试可注入假实现。
abstract class PaymentInboxApi {
  /// 列出事件；[status] 取 pending / recorded / resolved / ignored / all（默认 pending），
  /// [kind] 可选六类场景过滤。
  Future<List<PaymentEventItem>> listInbox({
    String status = 'pending',
    String? kind,
    int limit = 100,
  });

  /// 补金额/确认入账。已 resolved 的事件重复调用由服务端幂等返回原结果，不会重复记账。
  /// [amountCents] 为 null 时表示按事件已有金额直接确认入账（缺金额会得到 400 amount_required）。
  Future<PaymentEventItem> resolveEvent(String id, {int? amountCents});

  /// 忽略事件（幂等）；已 resolved 的事件返回 409。
  Future<PaymentEventItem> ignoreEvent(String id);

  /// 删除事件（幂等软删）；已入账的关联交易保留。返回是否删除成功（含重复删除）。
  Future<bool> deleteEvent(String id);
}

/// 关联选择能力（v2.0）：resolve 收到 409 association_needs_confirmation /
/// association_conflict 后，带上用户明确选择的 `association` 重试。
///
/// 单独拆成接口而不是给 [PaymentInboxApi.resolveEvent] 增加参数，是为了不破坏
/// 既有假实现/调用方的源码兼容；页面可用 [resolvePaymentEventWithAssociation]
/// 统一判断。
abstract class PaymentInboxAssociationApi {
  Future<PaymentEventItem> resolveEventWithAssociation(
    String id, {
    int? amountCents,
    Map<String, dynamic>? association,
  });
}

/// 带关联选择的 resolve：未指定 association 时保持旧行为（不向 body 写该字段）。
Future<PaymentEventItem> resolvePaymentEventWithAssociation(
  PaymentInboxApi api,
  String id, {
  int? amountCents,
  Map<String, dynamic>? association,
}) {
  if (association == null || association.isEmpty) {
    return api.resolveEvent(id, amountCents: amountCents);
  }
  if (api is PaymentInboxAssociationApi) {
    return (api as PaymentInboxAssociationApi).resolveEventWithAssociation(
      id,
      amountCents: amountCents,
      association: association,
    );
  }
  throw PaymentInboxApiException(501, '当前收件箱不支持关联选择，请更新后重试');
}

/// 支付事件收件箱 API 客户端。
class PaymentInboxService implements PaymentInboxApi, PaymentInboxAssociationApi {
  PaymentInboxService({
    http.Client? client,
    PaymentInboxConfigLoader? configLoader,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client ?? http.Client(),
       _configLoader = configLoader ?? _loadConfigFromPrefs;

  static final PaymentInboxService instance = PaymentInboxService();

  final http.Client _client;
  final PaymentInboxConfigLoader _configLoader;
  final Duration timeout;

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
  }) {
    return paymentInboxRequest(
      _client,
      _configLoader,
      timeout,
      method,
      path,
      query: query,
      body: body,
    );
  }

  @override
  Future<List<PaymentEventItem>> listInbox({
    String status = 'pending',
    String? kind,
    int limit = 100,
  }) async {
    final query = <String, String>{
      'status': status,
      if (kind != null && kind.isNotEmpty) 'kind': kind,
      'limit': '$limit',
    };
    final res = await _request(
      'GET',
      '/api/payment-events/inbox',
      query: query,
    );
    return parseInboxResponse(res);
  }

  @override
  Future<PaymentEventItem> resolveEvent(
    String id, {
    int? amountCents,
    Map<String, dynamic>? association,
  }) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) throw PaymentInboxApiException(400, '缺少支付事件编号');
    final body = <String, dynamic>{
      if (amountCents != null) 'amount_cents': amountCents,
      if (association != null && association.isNotEmpty)
        'association': association,
    };
    final res = await _request(
      'POST',
      '/api/payment-events/${Uri.encodeComponent(cleanId)}/resolve',
      body: body,
    );
    final event = parseEventEnvelope(res);
    if (event == null) throw PaymentInboxApiException(502, '服务器返回的支付事件无法解析');
    return event;
  }

  @override
  Future<PaymentEventItem> resolveEventWithAssociation(
    String id, {
    int? amountCents,
    Map<String, dynamic>? association,
  }) {
    return resolveEvent(
      id,
      amountCents: amountCents,
      association: association,
    );
  }

  @override
  Future<PaymentEventItem> ignoreEvent(String id) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) throw PaymentInboxApiException(400, '缺少支付事件编号');
    final res = await _request(
      'POST',
      '/api/payment-events/${Uri.encodeComponent(cleanId)}/ignore',
      body: const {},
    );
    final event = parseEventEnvelope(res);
    if (event == null) throw PaymentInboxApiException(502, '服务器返回的支付事件无法解析');
    return event;
  }

  @override
  Future<bool> deleteEvent(String id) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) throw PaymentInboxApiException(400, '缺少支付事件编号');
    final res = await _request(
      'DELETE',
      '/api/payment-events/${Uri.encodeComponent(cleanId)}',
    );
    return res['deleted'] == true || res['already_deleted'] == true;
  }
}

// ---------------------------------------------------------------------------
// v1.9：本机待核对通知（原生 review_queue_json）+ LLM 文本兜底识别
// ---------------------------------------------------------------------------

/// 本机待核对通知缓存键（SharedPreferences，JSON 数组；与原生队列契约 review_id 对齐）。
const String kPaymentReviewsCacheKey = 'payment_reviews_cache_v1';

/// 原生待核对原因中文文案。
String localPaymentReviewReasonLabel(dynamic reason) {
  switch (reason?.toString().trim()) {
    case 'unparsed':
      return '未能识别';
    case 'ambiguous_direction':
      return '方向需确认';
    case 'no_amount':
      return '缺少金额';
    default:
      return '需人工核对';
  }
}

/// 通知摘要脱敏：长数字串（手机号/卡号/单号）保留首尾各 2 位、中间打码；压缩空白并限制最长 200 字。
String maskPaymentSummary(dynamic raw, {int maxLen = 200}) {
  var s = raw?.toString().replaceAll(RegExp(r'\s+'), ' ').trim() ?? '';
  if (s.isEmpty) return '';
  s = s.replaceAllMapped(RegExp(r'\d{5,}'), (m) {
    final digits = m.group(0)!;
    if (digits.length <= 6) return '${digits.substring(0, 2)}****';
    return '${digits.substring(0, 2)}****${digits.substring(digits.length - 2)}';
  });
  if (s.length > maxLen) s = '${s.substring(0, maxLen - 1)}…';
  return s;
}

/// 待核对项 id（原生契约为 review_id；兼容 reviewId / id）。
String paymentReviewIdOf(Map<String, dynamic> review) {
  final v = review['review_id'] ?? review['reviewId'] ?? review['id'];
  return v?.toString().trim() ?? '';
}

/// 宽松解析缓存/原生队列 JSON（字符串或 List）→ 只保留含 review_id 的 Map（统一写入 review_id 键）。
List<Map<String, dynamic>> normalizePaymentReviews(dynamic raw) {
  dynamic list = raw;
  if (list is String) {
    if (list.trim().isEmpty) return const [];
    try {
      list = jsonDecode(list);
    } catch (_) {
      return const [];
    }
  }
  if (list is! List) return const [];
  final out = <Map<String, dynamic>>[];
  for (final e in list) {
    if (e is! Map) continue;
    final m = Map<String, dynamic>.from(e);
    final id = paymentReviewIdOf(m);
    if (id.isEmpty) continue;
    m['review_id'] = id;
    out.add(m);
  }
  return out;
}

/// 合并本机缓存与原生新 drain 出的待核对项（按 review_id 去重）：
/// 原生新项优先并排在前（同 id 时新字段覆盖旧字段），缓存中未出现在原生队列的项保留在后（等待用户处理）。
List<Map<String, dynamic>> mergePaymentReviews(
  List<Map<String, dynamic>> cached,
  List<Map<String, dynamic>> incoming,
) {
  final cachedById = <String, Map<String, dynamic>>{};
  for (final e in cached) {
    final id = paymentReviewIdOf(e);
    if (id.isNotEmpty) cachedById[id] = Map<String, dynamic>.from(e);
  }
  final out = <Map<String, dynamic>>[];
  final seen = <String>{};
  for (final e in incoming) {
    final id = paymentReviewIdOf(e);
    if (id.isEmpty || seen.contains(id)) continue;
    out.add({
      ...?cachedById[id],
      ...Map<String, dynamic>.from(e),
      'review_id': id,
    });
    seen.add(id);
  }
  for (final e in cached) {
    final id = paymentReviewIdOf(e);
    if (id.isEmpty || seen.contains(id)) continue;
    out.add({...Map<String, dynamic>.from(e), 'review_id': id});
    seen.add(id);
  }
  return out;
}

/// 读取本机待核对缓存（缺省/损坏/测试环境异常 → 空列表，不抛异常）。
Future<List<Map<String, dynamic>>> loadPaymentReviewCache() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kPaymentReviewsCacheKey);
    if (raw == null || raw.trim().isEmpty) return const [];
    return normalizePaymentReviews(raw);
  } catch (_) {
    return const [];
  }
}

/// 写入本机待核对缓存（失败静默忽略，不影响界面）。
Future<void> savePaymentReviewCache(List<Map<String, dynamic>> reviews) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kPaymentReviewsCacheKey, jsonEncode(reviews));
  } catch (_) {
    // ignore
  }
}

/// v2.3 B3：已入账/已忽略、但原生 ack 尚未成功的本机通知（待移除记录）。
///
/// 语义：
///  - 记录在**账本写入成功之后、移除本地卡之前**持久化；ack 成功后删除；
///  - 存在该记录时，原生队列再次 drain 出来的同 `review_id` 一律过滤（不会重新出现）；
///  - 下次同步/前台恢复只重试原生 ack，绝不再写一次账；
///  - 记录设备级（原生 review_queue_json 本身是设备级队列），不随成员切换丢失。
const String kPaymentReviewPendingAckKey = 'payment_review_pending_ack_v1';

/// 读取「待移除记录」（review_id 集合）。
Future<Set<String>> loadPendingReviewAckIds() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kPaymentReviewPendingAckKey);
    if (raw == null || raw.trim().isEmpty) return <String>{};
    final decoded = jsonDecode(raw);
    if (decoded is! List) return <String>{};
    final out = <String>{};
    for (final e in decoded) {
      if (e is Map) {
        final id = (e['review_id'] ?? '').toString().trim();
        if (id.isNotEmpty) out.add(id);
      } else {
        final id = e.toString().trim();
        if (id.isNotEmpty) out.add(id);
      }
    }
    return out;
  } catch (_) {
    return <String>{};
  }
}

/// 读取带时间/关联交易的待移除记录明细（供审计与测试）。
Future<List<Map<String, dynamic>>> loadPendingReviewAckEntries() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kPaymentReviewPendingAckKey);
    if (raw == null || raw.trim().isEmpty) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return decoded
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList(growable: false);
  } catch (_) {
    return const [];
  }
}

Future<void> _writePendingReviewAckEntries(
  List<Map<String, dynamic>> entries,
) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kPaymentReviewPendingAckKey, jsonEncode(entries));
  } catch (_) {
    // ignore
  }
}

/// 持久化一条「待移除记录」（已存在则保留原记录并补齐 txnId）。
Future<void> markPendingReviewAck(
  String reviewId, {
  String? txnId,
  String? eventId,
}) async {
  final id = reviewId.trim();
  if (id.isEmpty) return;
  final entries = List<Map<String, dynamic>>.from(
    await loadPendingReviewAckEntries(),
  );
  final idx = entries.indexWhere((e) => (e['review_id'] ?? '') == id);
  if (idx >= 0) {
    if (txnId != null &&
        txnId.isNotEmpty &&
        (entries[idx]['txn_id'] ?? '') == '') {
      entries[idx]['txn_id'] = txnId;
    }
    if (eventId != null &&
        eventId.isNotEmpty &&
        (entries[idx]['event_id'] ?? '') == '') {
      entries[idx]['event_id'] = eventId;
    }
  } else {
    entries.add(<String, dynamic>{
      'review_id': id,
      if (txnId != null && txnId.isNotEmpty) 'txn_id': txnId,
      if (eventId != null && eventId.isNotEmpty) 'event_id': eventId,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    });
  }
  await _writePendingReviewAckEntries(entries);
}

/// 原生 ack 成功后移除「待移除记录」。
Future<void> removePendingReviewAck(String reviewId) async {
  final id = reviewId.trim();
  if (id.isEmpty) return;
  final entries = await loadPendingReviewAckEntries();
  if (entries.isEmpty) return;
  final next = entries.where((e) => (e['review_id'] ?? '') != id).toList();
  if (next.length == entries.length) return;
  await _writePendingReviewAckEntries(next);
}

/// 构造发给服务端 /api/payment-events/parse-text 的文本：标题 + 脱敏摘要（标题已含在摘要里不重复），≤800 字。
String buildPaymentReviewParseText(Map<String, dynamic> review) {
  final title = (review['title'] ?? '').toString().trim();
  final summary = (review['raw_summary'] ?? review['summary'] ?? '')
      .toString()
      .trim();
  final parts = <String>[];
  if (summary.isNotEmpty) {
    if (title.isNotEmpty && !summary.contains(title)) parts.add(title);
    parts.add(summary);
  } else if (title.isNotEmpty) {
    parts.add(title);
  }
  final text = parts.join('\n').trim();
  return text.length > 800 ? text.substring(0, 800) : text;
}

/// 服务端 /api/payment-events/parse-text 返回的建议字段（仅建议，必须用户确认，绝不自动入账）。
class PaymentAiParseResult {
  const PaymentAiParseResult({
    required this.kind,
    required this.direction,
    this.amountCents,
    this.counterparty,
    this.category = '',
    this.note = '',
    this.occurredAt,
    this.confidence = 0,
    this.warnings = const <String>[],
    this.model,
    this.source = 'llm',
    this.categorySource = 'llm',
    this.candidateCategories = const <String>[],
  });

  final String kind;
  final String direction;
  final int? amountCents;
  final String? counterparty;
  final String category;
  final String note;
  final String? occurredAt;
  final double confidence;
  final List<String> warnings;
  final String? model;
  final String source;

  /// v2.0：LLM 结果来源（固定 llm）与候选分类（供核对时快速点选）。
  final String categorySource;
  final List<String> candidateCategories;

  /// 置信度百分比展示（0–100 整数）。
  int get confidencePercent => (confidence.clamp(0.0, 1.0) * 100).round();

  /// 分类缺省值：转账→转账，红包→红包，退款→退款，其余→其他。
  String get effectiveCategory {
    if (category.trim().isNotEmpty) return category.trim();
    switch (kind) {
      case 'transfer':
        return '转账';
      case 'red_packet':
        return '红包';
      case 'refund':
        return '退款';
      default:
        return '其他';
    }
  }

  /// 宽松解析 parse-text 响应 `{ok, fields:{...}, confidence, warnings, model, source}`；非法返回 null。
  static PaymentAiParseResult? tryFromResponse(dynamic decoded) {
    if (decoded is! Map) return null;
    if (decoded['ok'] == false) return null;
    final fieldsRaw = decoded['fields'];
    if (fieldsRaw is! Map) return null;
    final f = Map<String, dynamic>.from(fieldsRaw);
    final kind = normalizePaymentKind(f['kind']);
    final dirRaw = (f['direction'] ?? '').toString().trim().toLowerCase();
    final direction = (dirRaw == 'expense' || dirRaw == 'income')
        ? dirRaw
        : 'unknown';
    int? amount;
    final a = f['amount_cents'];
    if (a is num && a.isFinite && a >= 0) {
      amount = a.round();
    } else if (a is String) {
      final p = int.tryParse(a.trim());
      if (p != null && p >= 0) amount = p;
    }
    double confidence = 0;
    final c = decoded['confidence'];
    if (c is num && c.isFinite) {
      confidence = c.clamp(0.0, 1.0).toDouble();
    }
    final warnsRaw = decoded['warnings'];
    final warnings = warnsRaw is List
        ? warnsRaw.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
        : const <String>[];
    final candRaw =
        decoded['candidate_categories'] ?? f['candidate_categories'];
    final candidates = candRaw is List
        ? candRaw
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList()
        : const <String>[];
    String? nullableStr(dynamic v) {
      final s = v?.toString().trim() ?? '';
      if (s.isEmpty || s == 'null') return null;
      return s;
    }

    return PaymentAiParseResult(
      kind: kind,
      direction: direction,
      amountCents: amount,
      counterparty: nullableStr(f['counterparty']),
      category: (f['category'] ?? '').toString().trim(),
      note: (f['note'] ?? '').toString().trim(),
      occurredAt: nullableStr(f['occurred_at']),
      confidence: confidence,
      warnings: warnings,
      model: nullableStr(decoded['model']),
      source: (decoded['source'] ?? 'llm').toString().trim().isEmpty
          ? 'llm'
          : (decoded['source'] ?? 'llm').toString().trim(),
      categorySource:
          (decoded['category_source'] ?? 'llm').toString().trim().isEmpty
          ? 'llm'
          : (decoded['category_source'] ?? 'llm').toString().trim(),
      candidateCategories: candidates,
    );
  }
}

/// 本机待核对通知的读取 / 确认 / AI 识别接口（页面与 AppState 可注入假实现）。
abstract class NativePaymentReviewApi {
  /// 读取原生 review_queue_json（drain）并与本机 SharedPreferences 缓存合并（按 review_id 去重）。
  Future<List<Map<String, dynamic>>> loadLocalReviews();

  /// 确认/忽略后调用原生 `ackPaymentReview` 并从本机缓存移除。
  Future<void> ackReview(String reviewId);

  /// 调用服务端 `POST /api/payment-events/parse-text` 返回 AI 建议字段（失败抛 [PaymentInboxApiException]）。
  Future<PaymentAiParseResult> aiParseReview(Map<String, dynamic> review);
}

/// v2.3 B3：原生 ack 失败可感知的严格接口（只做移除 + 清缓存，绝不写账）。
///
/// 假实现（测试）无需实现本接口：AppState 对未实现者回退调用 [NativePaymentReviewApi.ackReview]，
/// 其抛错同样会被视为 ack 失败并保留「待移除记录」。
abstract class NativePaymentReviewAckStrict {
  /// 调原生 ack；失败必须抛出。成功后移除缓存与「待移除记录」。
  Future<void> ackReviewStrict(String reviewId);
}

/// 默认实现：NativeBridge（队列/ack）+ SharedPreferences（缓存）+ 独立 HTTP 请求（不经过 api_client.dart）。
class NativePaymentReviewService
    implements NativePaymentReviewApi, NativePaymentReviewAckStrict {
  NativePaymentReviewService({
    http.Client? client,
    PaymentInboxConfigLoader? configLoader,
    Future<List<Map<String, dynamic>>> Function()? drain,
    Future<void> Function(String reviewId)? ack,
    this.timeout = const Duration(seconds: 65),
  }) : _client = client ?? http.Client(),
       _configLoader = configLoader ?? _loadConfigFromPrefs,
       _drain = drain ?? NativeBridge.drainPendingPaymentReviews,
       _ack = ack ?? NativeBridge.ackPaymentReviewStrict;

  static final NativePaymentReviewService instance =
      NativePaymentReviewService();

  final http.Client _client;
  final PaymentInboxConfigLoader _configLoader;
  final Future<List<Map<String, dynamic>>> Function() _drain;
  final Future<void> Function(String reviewId) _ack;
  final Duration timeout;

  @override
  Future<List<Map<String, dynamic>>> loadLocalReviews() async {
    List<Map<String, dynamic>> cached = const [];
    try {
      cached = await loadPaymentReviewCache();
    } catch (_) {
      cached = const [];
    }
    List<Map<String, dynamic>> drained = const [];
    try {
      drained = normalizePaymentReviews(await _drain());
    } catch (_) {
      drained = const [];
    }
    // v2.3 B3：已入账/已忽略但原生 ack 未成功的通知只保留在「待移除记录」中，
    // 即使原生队列再次 drain 出来也绝不再显示（只会在下次同步时重试 ack）。
    final pendingAck = await loadPendingReviewAckIds();
    final filteredDrained = pendingAck.isEmpty
        ? drained
        : drained
              .where((e) => !pendingAck.contains(paymentReviewIdOf(e)))
              .toList(growable: false);
    final filteredCached = pendingAck.isEmpty
        ? cached
        : cached
              .where((e) => !pendingAck.contains(paymentReviewIdOf(e)))
              .toList(growable: false);
    final merged = mergePaymentReviews(filteredCached, filteredDrained);
    if (filteredDrained.isNotEmpty ||
        merged.length != cached.length ||
        filteredCached.length != cached.length) {
      await savePaymentReviewCache(merged);
    }
    return merged;
  }

  /// v2.3 B3：严格 ack —— 失败抛出且**不动**缓存与「待移除记录」（AppState 保留它，
  /// 下次只重试 ack，不再写账）；成功后清理缓存与待移除记录。
  @override
  Future<void> ackReviewStrict(String reviewId) async {
    final id = reviewId.trim();
    if (id.isEmpty) return;
    await _ack(id);
    await removePendingReviewAck(id);
    try {
      final cached = await loadPaymentReviewCache();
      final next = cached.where((e) => paymentReviewIdOf(e) != id).toList();
      await savePaymentReviewCache(next);
    } catch (_) {
      // ignore
    }
  }

  @override
  Future<void> ackReview(String reviewId) async {
    final id = reviewId.trim();
    if (id.isEmpty) return;
    try {
      await _ack(id);
      await removePendingReviewAck(id);
    } catch (_) {
      // 原生 ack 失败不阻塞本地移除；待移除记录由 AppState 保留，下次只重试 ack。
    }
    try {
      final cached = await loadPaymentReviewCache();
      final next = cached.where((e) => paymentReviewIdOf(e) != id).toList();
      await savePaymentReviewCache(next);
    } catch (_) {
      // ignore
    }
  }

  @override
  Future<PaymentAiParseResult> aiParseReview(
    Map<String, dynamic> review,
  ) async {
    final text = buildPaymentReviewParseText(review);
    if (text.isEmpty) {
      throw PaymentInboxApiException(400, '通知内容为空，无法识别');
    }
    // 方案 §6.2：通知正文会发往云端大模型做字段解析，必须在最终请求体之前做隐私边界
    // 检查（命中医药/证件/敏感保单等直接拦截，不发起请求）；取件码、手机号等取件凭据
    // 在发送前脱敏，避免离开设备。拦截后通知仍保留在本机待核对列表，可手动入账。
    final guard = checkClientOutboundBoundary(text);
    if (guard.blocked) {
      throw PaymentInboxApiException(
        422,
        guard.reason ?? '通知内容未通过本机隐私预检，不会发送给云端模型。',
        code: guard.reasonCode,
      );
    }
    final safeText = scrubClientPickupCredentials(text);
    final res = await paymentInboxRequest(
      _client,
      _configLoader,
      timeout,
      'POST',
      '/api/payment-events/parse-text',
      body: <String, dynamic>{'text': safeText},
    );
    final parsed = PaymentAiParseResult.tryFromResponse(res);
    if (parsed == null) {
      throw PaymentInboxApiException(502, '服务器返回的识别结果无法解析');
    }
    return parsed;
  }
}
