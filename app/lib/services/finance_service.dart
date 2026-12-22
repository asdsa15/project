// LifeOS v1.8 财务闭环 · App 端报销 / 垫付服务。
//
// 契约见 docs/v18/server-finance.md（服务端实现：server/src/routes/v19-finance.ts +
// server/src/modules/v19/reimburse.ts）。要点：
//   - 所有金额字段以「分」为单位的整数传输（*_cents），另有服务端派生的 *_amount 元字段仅供展示；
//   - 错误包络 `{error:{code,message}}`（App 的旧接口可能是顶层 `error` 字符串 + `message`，两者都兼容）；
//   - 列表返回 `{items, count, summary, receivables}`；详情/创建/更新/结算/核销返回 Reimbursement view。
//
// 用法：
//   final service = FinanceService.fromState(state);           // 读取 state.client 的 baseUrl / apiKey
//   final res = await service.list(status: 'open');             // open 在服务端等价于 open + partial
//   await service.settle(id, amountCents: 12345, txnId: 't1');  // 元↔分 由 UI 层完成
//
// 说明：本文件不依赖 AppState 的具体字段以外的任何全局状态；测试可注入 http.Client（MockClient）或直接
// 构造 FinanceService(baseUrl: ..., apiKey: ..., client: fakeHttpClient)。
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_client.dart' show ApiException;
import 'app_state.dart';

/// 单张报销单金额上限：1e11 分（10 亿元）。超出后服务端返回 400 invalid_amount，UI 层提前拦截。
const int kMaxReimbursementCents = 100000000000;

/// 报销接口默认超时。与 ApiClient 的 20s 对齐。
const Duration kFinanceTimeout = Duration(seconds: 20);

/* -------------------------------------------------------------------------- */
/*                                  异常                                       */
/* -------------------------------------------------------------------------- */

/// 报销模块的结构化异常。[code] 为服务端错误码（如 `amount_exceeds_remaining` /
/// `reimbursement_has_settlements`），网络错误时为 `timeout` / `network_error`。
class FinanceApiException implements Exception {
  final int statusCode;
  final String code;
  final String message;
  final Map<String, dynamic>? body;

  /// 便捷构造：`FinanceApiException('reimbursement_has_settlements', '…', statusCode: 409)`。
  FinanceApiException(this.code, this.message, {this.statusCode = 0, this.body});

  bool get isConflict => statusCode == 409;
  bool get isNotFound => statusCode == 404;
  bool get isBadRequest => statusCode == 400;

  /// 400 amount_exceeds_remaining 时服务端附带 `extra.remaining_cents`（可能缺省）。
  int? get remainingCentsHint {
    final extra = body?['extra'];
    if (extra is Map) {
      final v = extra['remaining_cents'];
      if (v is num) return v.round();
    }
    return null;
  }

  @override
  String toString() => 'FinanceApiException($statusCode $code): $message';
}

/// 把任意非 2xx 响应解析为 [FinanceApiException]。兼容两种错误包络：
///   1) `{error:{code,message}, extra?:{…}}`（v1.9 服务端统一错误处理）
///   2) `{error:'code', message:'…'}`（旧版接口）
String _defaultMessage(int status, String code) {
  switch (code) {
    case 'reimbursement_not_found':
    case 'txn_not_found':
    case 'source_txn_not_found':
      return '记录不存在或已被删除';
    case 'reimbursement_has_settlements':
      return '已有到账记录，请改为核销剩余';
    case 'reimbursement_locked':
      return '已发生结算或核销，不能修改预计金额';
    case 'reimbursement_settled':
      return '报销单已结清';
    case 'reimbursement_written_off':
      return '报销单已核销';
    case 'reimbursement_state_changed':
      return '报销单状态已变化，请刷新后重试';
    case 'amount_exceeds_remaining':
      return '结算金额超过剩余应收';
    case 'amount_must_equal_remaining':
      return '核销金额必须等于剩余应收';
    case 'invalid_amount':
      return '金额无效，请检查后重试';
    case 'invalid_due_date':
      return '到期日格式无效，请重新选择';
    case 'txn_not_income':
      return '只能关联收入方向的交易';
    case 'invalid_query':
    case 'invalid_body':
    case 'invalid_id':
      return '请求参数有误';
  }
  if (status == 409) return '操作冲突，请刷新后重试';
  if (status == 404) return '记录不存在或已被删除';
  if (status == 400) return '请求参数有误';
  if (status >= 500) return '服务器开小差了，请稍后重试';
  return '请求失败（HTTP $status）';
}

FinanceApiException financeExceptionFromResponse(int statusCode, String bodyText) {
  Map<String, dynamic>? decoded;
  final trimmed = bodyText.trim();
  if (trimmed.isNotEmpty) {
    try {
      final raw = jsonDecode(trimmed);
      if (raw is Map) decoded = Map<String, dynamic>.from(raw);
    } catch (_) {
      /* 非 JSON（网关 HTML 等），走默认文案 */
    }
  }
  var code = '';
  var message = '';
  if (decoded != null) {
    final err = decoded['error'];
    if (err is Map) {
      code = (err['code'] ?? '').toString().trim();
      message = (err['message'] ?? '').toString().trim();
    } else if (err is String) {
      code = err.trim();
    }
    final topMessage = decoded['message'];
    if (message.isEmpty && topMessage != null) message = topMessage.toString().trim();
    if (message.isEmpty && err is String) message = err.trim();
  }
  if (code.isEmpty) code = 'http_$statusCode';
  if (message.isEmpty) message = _defaultMessage(statusCode, code);
  return FinanceApiException(code, message, statusCode: statusCode, body: decoded);
}

/// 把 [FinanceApiException] 转成统一的文案：优先用服务端 message（通常已是中文），
/// 只有服务端没给时按 code 映射默认中文。已知 409 的 `reimbursement_has_settlements`
/// 在删除场景使用产品指定文案「已有到账记录，请改为核销剩余」。
String financeErrorText(Object error, {String? fallback}) {
  if (error is FinanceApiException) {
    if (error.code == 'reimbursement_has_settlements') {
      return '已有到账记录，请改为核销剩余';
    }
    if (error.message.trim().isNotEmpty) return error.message.trim();
    return _defaultMessage(error.statusCode, error.code);
  }
  if (error is ApiException) {
    final m = error.message.trim();
    if (m.isNotEmpty) return m;
    return fallback ?? '请求失败，请稍后重试';
  }
  return fallback ?? '请求失败，请稍后重试';
}

/* -------------------------------------------------------------------------- */
/*                                  解析工具                                    */
/* -------------------------------------------------------------------------- */

int _asInt(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

double _asDouble(dynamic v, [double fallback = 0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim()) ?? fallback;
  return fallback;
}

String _asString(dynamic v, [String fallback = '']) => v == null ? fallback : v.toString();

String? _asStringOrNull(dynamic v) {
  if (v == null) return null;
  final s = v.toString();
  return s.isEmpty ? null : s;
}

/* -------------------------------------------------------------------------- */
/*                                  模型                                       */
/* -------------------------------------------------------------------------- */

/// 一条到账（结算）记录。
class ReimbursementSettlement {
  final String id;
  final String reimbursementId;
  final String? txnId;
  final int amountCents;
  final double amount;
  final String settledAt;

  const ReimbursementSettlement({
    required this.id,
    required this.reimbursementId,
    this.txnId,
    required this.amountCents,
    required this.amount,
    required this.settledAt,
  });

  factory ReimbursementSettlement.fromJson(Map<String, dynamic> json) {
    final cents = _asInt(json['amount_cents']);
    return ReimbursementSettlement(
      id: _asString(json['id']),
      reimbursementId: _asString(json['reimbursement_id']),
      txnId: _asStringOrNull(json['txn_id']),
      amountCents: cents,
      amount: json['amount'] is num ? _asDouble(json['amount']) : cents / 100.0,
      settledAt: _asString(json['settled_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'reimbursement_id': reimbursementId,
        'txn_id': txnId,
        'amount_cents': amountCents,
        'amount': amount,
        'settled_at': settledAt,
      };
}

/// 详情 view。`*Cents` 为服务端权威值；`*Amount` 为便于展示的派生元值（若服务端缺省则按分 / 100 计算）。
class Reimbursement {
  final String id;
  final String title;
  final String? counterparty;
  final String? dueDate; // YYYY-MM-DD
  final String? note;
  final String? attachmentUrl;
  final String? sourceTxnId;
  final Map<String, dynamic>? sourceTxn;
  final int expectedAmountCents;
  final int settledAmountCents;
  final int writtenOffCents;
  final int remainingCents;
  final String status; // open | partial | settled | written_off
  final double expectedAmount;
  final double settledAmount;
  final double writtenOffAmount;
  final double remainingAmount;
  final String createdAt;
  final String updatedAt;
  final String? deletedAt;
  final List<ReimbursementSettlement> settlements;

  const Reimbursement({
    required this.id,
    required this.title,
    this.counterparty,
    this.dueDate,
    this.note,
    this.attachmentUrl,
    this.sourceTxnId,
    this.sourceTxn,
    required this.expectedAmountCents,
    required this.settledAmountCents,
    required this.writtenOffCents,
    required this.remainingCents,
    required this.status,
    required this.expectedAmount,
    required this.settledAmount,
    required this.writtenOffAmount,
    required this.remainingAmount,
    required this.createdAt,
    required this.updatedAt,
    this.deletedAt,
    this.settlements = const [],
  });

  factory Reimbursement.fromJson(Map<String, dynamic> json) {
    final expected = _asInt(json['expected_amount_cents']);
    final settled = _asInt(json['settled_amount_cents']);
    final writtenOff = _asInt(json['written_off_cents']);
    final remaining = json['remaining_cents'] == null
        ? (expected - settled - writtenOff).clamp(0, expected)
        : _asInt(json['remaining_cents']);
    final rawSettlements = json['settlements'];
    final settlements = <ReimbursementSettlement>[];
    if (rawSettlements is List) {
      for (final item in rawSettlements) {
        if (item is Map) {
          settlements.add(ReimbursementSettlement.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final rawTxn = json['source_txn'];
    return Reimbursement(
      id: _asString(json['id']),
      title: _asString(json['title']),
      counterparty: _asStringOrNull(json['counterparty']),
      dueDate: _asStringOrNull(json['due_date']),
      note: _asStringOrNull(json['note']),
      attachmentUrl: _asStringOrNull(json['attachment_url']),
      sourceTxnId: _asStringOrNull(json['source_txn_id']),
      sourceTxn: rawTxn is Map ? Map<String, dynamic>.from(rawTxn) : null,
      expectedAmountCents: expected,
      settledAmountCents: settled,
      writtenOffCents: writtenOff,
      remainingCents: remaining,
      status: _asString(json['status'], 'open'),
      expectedAmount: json['expected_amount'] is num ? _asDouble(json['expected_amount']) : expected / 100.0,
      settledAmount: json['settled_amount'] is num ? _asDouble(json['settled_amount']) : settled / 100.0,
      writtenOffAmount:
          json['written_off_amount'] is num ? _asDouble(json['written_off_amount']) : writtenOff / 100.0,
      remainingAmount: json['remaining_amount'] is num ? _asDouble(json['remaining_amount']) : remaining / 100.0,
      createdAt: _asString(json['created_at']),
      updatedAt: _asString(json['updated_at']),
      deletedAt: _asStringOrNull(json['deleted_at']),
      settlements: settlements,
    );
  }

  bool get isOpen => status == 'open';
  bool get isPartial => status == 'partial';
  bool get isSettled => status == 'settled';
  bool get isWrittenOff => status == 'written_off';
  bool get isActive => status == 'open' || status == 'partial';

  /// 是否已有结算/核销，预计金额被锁定（与服务端 PATCH 的 409 条件一致）。
  bool get isAmountLocked => status != 'open' || settlements.isNotEmpty || settledAmountCents > 0;

  /// 到账 + 核销 占预计金额的比例（0..1），用于进度条展示。
  double get progress {
    if (expectedAmountCents <= 0) return 0;
    final done = settledAmountCents + writtenOffCents;
    final ratio = done / expectedAmountCents;
    return ratio.clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'counterparty': counterparty,
        'due_date': dueDate,
        'note': note,
        'attachment_url': attachmentUrl,
        'source_txn_id': sourceTxnId,
        'source_txn': sourceTxn,
        'expected_amount_cents': expectedAmountCents,
        'settled_amount_cents': settledAmountCents,
        'written_off_cents': writtenOffCents,
        'remaining_cents': remainingCents,
        'status': status,
        'expected_amount': expectedAmount,
        'settled_amount': settledAmount,
        'written_off_amount': writtenOffAmount,
        'remaining_amount': remainingAmount,
        'created_at': createdAt,
        'updated_at': updatedAt,
        'deleted_at': deletedAt,
        'settlements': settlements.map((s) => s.toJson()).toList(),
      };
}

/// 列表汇总（服务端根据当前成员全部未删除报销单计算，不受 status 筛选影响）。
class ReimbursementSummary {
  final int all;
  final int open;
  final int partial;
  final int settled;
  final int writtenOff;
  final int outstanding;
  final int receivableTotalCents;
  final double receivableTotal;

  const ReimbursementSummary({
    required this.all,
    required this.open,
    required this.partial,
    required this.settled,
    required this.writtenOff,
    required this.outstanding,
    required this.receivableTotalCents,
    required this.receivableTotal,
  });

  static const ReimbursementSummary empty = ReimbursementSummary(
    all: 0,
    open: 0,
    partial: 0,
    settled: 0,
    writtenOff: 0,
    outstanding: 0,
    receivableTotalCents: 0,
    receivableTotal: 0,
  );

  factory ReimbursementSummary.fromJson(Map<String, dynamic> json) {
    final cents = _asInt(json['receivable_total_cents']);
    return ReimbursementSummary(
      all: _asInt(json['all']),
      open: _asInt(json['open']),
      partial: _asInt(json['partial']),
      settled: _asInt(json['settled']),
      writtenOff: _asInt(json['written_off']),
      outstanding: _asInt(json['outstanding']),
      receivableTotalCents: cents,
      receivableTotal: json['receivable_total'] is num ? _asDouble(json['receivable_total']) : cents / 100.0,
    );
  }

  /// 「待报销」口径：open + partial（与服务端 status=open 过滤一致）。
  int get pendingCount => open + partial;
}

/// `GET /api/reimbursements` 的完整响应。
class ReimbursementListResult {
  final List<Reimbursement> items;
  final int count;
  final ReimbursementSummary summary;
  final ReimbursementSummary receivables;

  const ReimbursementListResult({
    required this.items,
    required this.count,
    required this.summary,
    required this.receivables,
  });

  factory ReimbursementListResult.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'];
    final items = <Reimbursement>[];
    if (rawItems is List) {
      for (final item in rawItems) {
        if (item is Map) items.add(Reimbursement.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    final rawSummary = json['summary'];
    final summary = rawSummary is Map
        ? ReimbursementSummary.fromJson(Map<String, dynamic>.from(rawSummary))
        : ReimbursementSummary.empty;
    final rawReceivables = json['receivables'];
    final receivables = rawReceivables is Map
        ? ReimbursementSummary.fromJson(Map<String, dynamic>.from(rawReceivables))
        : summary;
    return ReimbursementListResult(
      items: items,
      count: json['count'] == null ? items.length : _asInt(json['count']),
      summary: summary,
      receivables: receivables,
    );
  }
}

/* -------------------------------------------------------------------------- */
/*                                  Service                                    */
/* -------------------------------------------------------------------------- */

/// 垫付 / 报销 / 核销 API 客户端（App 端唯一入口）。
class FinanceService {
  FinanceService({
    required this.baseUrl,
    required this.apiKey,
    http.Client? client,
    this.timeout = kFinanceTimeout,
  }) : _http = client ?? http.Client();

  /// 从 `AppState.client`（LifeOsApiClient）读取 baseUrl / apiKey。
  factory FinanceService.fromState(AppState state, {http.Client? client}) {
    return FinanceService(
      baseUrl: state.client.baseUrl,
      apiKey: state.client.apiKey,
      client: client,
    );
  }

  final String baseUrl;
  final String apiKey;
  final Duration timeout;
  final http.Client _http;

  String get _base {
    var b = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (b.isEmpty) return '';
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(b)) b = 'http://$b';
    return b;
  }

  Map<String, String> _headers() => {
        'Accept': 'application/json',
        'Content-Type': 'application/json; charset=utf-8',
        if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
      };

  /// 统一请求：返回 2xx 的 JSON 解码结果；其余抛 [FinanceApiException]。
  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? query,
    Map<String, dynamic>? body,
  }) async {
    final base = _base;
    if (base.isEmpty) {
      throw FinanceApiException('not_configured', '尚未配置服务器地址，请先到设置中填写', statusCode: 0);
    }
    var uri = Uri.parse('$base$path');
    if (query != null && query.isNotEmpty) {
      final q = <String, String>{};
      query.forEach((k, v) {
        if (v != null) q[k] = v.toString();
      });
      if (q.isNotEmpty) uri = uri.replace(queryParameters: q);
    }
    http.Response res;
    try {
      final headers = _headers();
      final Future<http.Response> fut;
      switch (method) {
        case 'GET':
          fut = _http.get(uri, headers: headers);
        case 'POST':
          fut = _http.post(uri, headers: headers, body: body == null ? null : jsonEncode(body));
        case 'PATCH':
          fut = _http.patch(uri, headers: headers, body: body == null ? null : jsonEncode(body));
        case 'DELETE':
          fut = _http.delete(uri, headers: headers, body: body == null ? null : jsonEncode(body));
        default:
          throw ArgumentError('unsupported method $method');
      }
      res = await fut.timeout(timeout);
    } on TimeoutException {
      throw FinanceApiException('timeout', '请求超时，请稍后重试', statusCode: 0);
    } on FinanceApiException {
      rethrow;
    } catch (_) {
      throw FinanceApiException('network_error', '网络连接失败，请检查网络后重试', statusCode: 0);
    }

    final text = utf8.decode(res.bodyBytes, allowMalformed: true);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw financeExceptionFromResponse(res.statusCode, text);
    }
    if (text.trim().isEmpty) return const <String, dynamic>{};
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      throw FinanceApiException('bad_response', '服务器返回了无法识别的数据', statusCode: res.statusCode);
    } on FinanceApiException {
      rethrow;
    } catch (_) {
      throw FinanceApiException('bad_response', '服务器返回了无法识别的数据', statusCode: res.statusCode);
    }
  }

  /// 列表。`status`：all | open（= open + partial）| partial | settled | written_off。
  Future<ReimbursementListResult> list({
    String status = 'all',
    bool includeDeleted = false,
  }) async {
    final data = await _request('GET', '/api/reimbursements', query: {
      'status': status,
      if (includeDeleted) 'include_deleted': 'true',
    });
    return ReimbursementListResult.fromJson(data);
  }

  /// 新建报销单（201）。金额单位：分。
  Future<Reimbursement> create({
    required String title,
    required int expectedAmountCents,
    String? counterparty,
    String? dueDate,
    String? note,
    String? sourceTxnId,
    String? attachmentUrl,
  }) async {
    final body = <String, dynamic>{
      'title': title.trim(),
      'expected_amount_cents': expectedAmountCents,
      if (counterparty != null && counterparty.trim().isNotEmpty) 'counterparty': counterparty.trim(),
      if (dueDate != null && dueDate.trim().isNotEmpty) 'due_date': dueDate.trim(),
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      if (sourceTxnId != null && sourceTxnId.trim().isNotEmpty) 'source_txn_id': sourceTxnId.trim(),
      if (attachmentUrl != null && attachmentUrl.trim().isNotEmpty) 'attachment_url': attachmentUrl.trim(),
    };
    final data = await _request('POST', '/api/reimbursements', body: body);
    return Reimbursement.fromJson(data);
  }

  /// 详情。
  Future<Reimbursement> get(String id) async {
    final data = await _request('GET', '/api/reimbursements/${Uri.encodeComponent(id)}');
    return Reimbursement.fromJson(data);
  }

  /// 修改。仅传非 null 字段；`counterparty` / `dueDate` / `note` 传空串表示清空。
  /// `expectedAmountCents` 仅在未发生结算/核销时可改，否则服务端返回 409 reimbursement_locked。
  Future<Reimbursement> update(
    String id, {
    String? title,
    int? expectedAmountCents,
    String? counterparty,
    String? dueDate,
    String? note,
    String? attachmentUrl,
  }) async {
    final body = <String, dynamic>{
      if (title != null) 'title': title.trim(),
      'expected_amount_cents': ?expectedAmountCents,
      if (counterparty != null) 'counterparty': counterparty.trim(),
      if (dueDate != null) 'due_date': dueDate.trim(),
      if (note != null) 'note': note.trim(),
      if (attachmentUrl != null) 'attachment_url': attachmentUrl.trim(),
    };
    final data = await _request('PATCH', '/api/reimbursements/${Uri.encodeComponent(id)}', body: body);
    return Reimbursement.fromJson(data);
  }

  /// 软删除。已有到账记录时服务端返回 409 reimbursement_has_settlements。
  Future<void> remove(String id) async {
    final data = await _request('DELETE', '/api/reimbursements/${Uri.encodeComponent(id)}');
    // 服务端可能返回 `{deleted:true}` / `{id,…}` / 空体，均视为成功。
    if (data['deleted'] == false) {
      throw FinanceApiException('delete_failed', '删除失败，请稍后重试', statusCode: 500, body: data);
    }
  }

  /// 记到账。`amountCents` 必填（分），`txnId` 可关联一条本人收入交易，`settledAt` 为 ISO 时间。
  Future<Reimbursement> settle(
    String id, {
    required int amountCents,
    String? txnId,
    String? settledAt,
  }) async {
    final body = <String, dynamic>{
      'amount_cents': amountCents,
      if (txnId != null && txnId.trim().isNotEmpty) 'txn_id': txnId.trim(),
      if (settledAt != null && settledAt.trim().isNotEmpty) 'settled_at': settledAt.trim(),
    };
    final data = await _request('POST', '/api/reimbursements/${Uri.encodeComponent(id)}/settle', body: body);
    return Reimbursement.fromJson(data);
  }

  /// 核销剩余（转为个人承担）。`amountCents` 缺省 = 服务端剩余全额；
  /// 服务端当前只支持全额核销剩余，部分金额会返回 400 amount_must_equal_remaining。
  Future<Reimbursement> writeOff(String id, {int? amountCents}) async {
    final body = <String, dynamic>{'amount_cents': ?amountCents};
    final data = await _request('POST', '/api/reimbursements/${Uri.encodeComponent(id)}/write-off', body: body);
    return Reimbursement.fromJson(data);
  }
}
