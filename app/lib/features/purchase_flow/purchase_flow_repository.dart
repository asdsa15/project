// 本次购物（purchase flow）的 API 封装与「待确认提交」本地存储。
//
// 所有请求通过 AppState.client.requestJson 走现有鉴权/超时/错误归一化；
// 页面不直接拼 URL。服务端契约见 server/src/lib/purchase-flow.ts。

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import 'purchase_flow_models.dart';

const String _kBase = '/api/purchase-flow';
const String _kPendingKeyPrefix = 'purchase_flow_pending_v1_';

/// 生成小票凭证号：同一张表单在重试时必须复用这个 id。
String newPurchaseReceiptId({DateTime? now, Random? random}) {
  final at = (now ?? DateTime.now()).toUtc();
  final rng = random ?? Random();
  final rand = rng.nextInt(0x7fffffff).toRadixString(36).padLeft(6, '0');
  final micros = at.microsecondsSinceEpoch.toRadixString(36);
  return 'rcpt-$micros-$rand';
}

/// 服务端错误 / 网络异常的页面友好包装。
class PurchaseFlowFailure implements Exception {
  const PurchaseFlowFailure({
    required this.statusCode,
    required this.code,
    required this.message,
    this.body = const <String, dynamic>{},
  });

  /// 0 表示没有拿到 HTTP 响应（网络异常/超时）。
  final int statusCode;
  final String code;
  final String message;
  final Map<String, dynamic> body;

  factory PurchaseFlowFailure.fromApi(ApiException e) {
    final b = e.body ?? const <String, dynamic>{};
    final c = (e.code ?? asString(b['error'])).trim();
    return PurchaseFlowFailure(
      statusCode: e.statusCode,
      code: c.isEmpty ? 'request_failed' : c,
      message: e.message,
      body: b,
    );
  }

  factory PurchaseFlowFailure.from(Object error) {
    if (error is PurchaseFlowFailure) return error;
    if (error is ApiException) return PurchaseFlowFailure.fromApi(error);
    if (error is TimeoutException) {
      return const PurchaseFlowFailure(
        statusCode: 0,
        code: 'network_error',
        message: '请求超时，结果还不确定。请先在下方重试或刷新确认，不要另开一张小票。',
      );
    }
    return PurchaseFlowFailure(
      statusCode: 0,
      code: 'network_error',
      message: '网络连接失败：$error',
    );
  }

  /// 请求可能已经到达服务端（结果不确定，重试必须复用同一凭证号）。
  bool get outcomeUnknown => statusCode == 0 || statusCode >= 500;

  /// 兼容参数名：`error` 有时是字符串，有时是对象。
  String get _rawErrorMessage {
    final err = body['error'];
    if (err is Map) return asString(err['message']);
    return '';
  }

  String get displayMessage {
    if (message.trim().isNotEmpty && message != code) return message.trim();
    final nested = _rawErrorMessage;
    if (nested.trim().isNotEmpty) return nested.trim();
    return issueCodeLabel(code);
  }

  List<PurchaseIssue> get issues => <PurchaseIssue>[
    for (final it in asList(body['issues'])) PurchaseIssue.fromJson(it),
  ];

  List<PayloadDifference> get differences => <PayloadDifference>[
    for (final d in asList(body['differences'])) PayloadDifference.fromJson(d),
  ];

  List<TransactionCandidate> get candidates => <TransactionCandidate>[
    for (final c in asList(body['candidates'] ?? body['transactions']))
      TransactionCandidate.fromJson(c),
  ];

  List<PendingPaymentEvent> get paymentEvents => <PendingPaymentEvent>[
    for (final e in asList(body['pending_payment_events']))
      PendingPaymentEvent.fromJson(e),
  ];

  int? get currentVersion => asIntOrNull(body['current_version']);
  String? get targetStep => asNullableString(body['step']);
  String? get target => asNullableString(body['target'] ?? body['field']);
  String? get linkedReceiptId =>
      asNullableString(body['linked_receipt_id'] ?? body['linked_by']);
}

// ---------------------------------------------------------------------------
// 待确认提交（pending commit）持久化
// ---------------------------------------------------------------------------

/// 待确认提交的本地存储抽象（测试注入内存实现）。
abstract class PendingReceiptStore {
  Future<List<Map<String, dynamic>>> loadAll(String scopeKey);
  Future<void> saveAll(String scopeKey, List<Map<String, dynamic>> records);
}

class InMemoryPendingReceiptStore implements PendingReceiptStore {
  final Map<String, List<Map<String, dynamic>>> _byScope =
      <String, List<Map<String, dynamic>>>{};

  @override
  Future<List<Map<String, dynamic>>> loadAll(String scopeKey) async {
    final list = _byScope[scopeKey] ?? const <Map<String, dynamic>>[];
    // 返回深拷贝，避免调用方改动内存里的记录。
    return <Map<String, dynamic>>[
      for (final r in list) asMap(jsonDecode(jsonEncode(r))),
    ];
  }

  @override
  Future<void> saveAll(
    String scopeKey,
    List<Map<String, dynamic>> records,
  ) async {
    _byScope[scopeKey] = <Map<String, dynamic>>[
      for (final r in records) asMap(jsonDecode(jsonEncode(r))),
    ];
  }
}

class SharedPrefsPendingReceiptStore implements PendingReceiptStore {
  const SharedPrefsPendingReceiptStore();

  String _key(String scopeKey) => '$_kPendingKeyPrefix$scopeKey';

  @override
  Future<List<Map<String, dynamic>>> loadAll(String scopeKey) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key(scopeKey));
    if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
    try {
      final decoded = jsonDecode(raw);
      return <Map<String, dynamic>>[for (final r in asList(decoded)) asMap(r)];
    } catch (_) {
      // 本地缓存损坏时丢弃，不能阻止页面打开。
      return <Map<String, dynamic>>[];
    }
  }

  @override
  Future<void> saveAll(
    String scopeKey,
    List<Map<String, dynamic>> records,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key(scopeKey), jsonEncode(records));
  }
}

/// 一份「已经/可能已经发出，但还没确认入账结果」的小票提交。
///
/// [request] 是完整的小票 commit 请求体（含 receipt_id 与规范化 cents payload、
/// 控制字段）；重试时只把 `steps` 收窄为失败步骤，其余字段保持完全一致，
/// 因此服务端 payload hash 相同，不会重复写账。
class PendingReceipt {
  const PendingReceipt({
    required this.receiptId,
    required this.request,
    required this.runId,
    required this.savedAt,
    required this.phase,
    required this.lastError,
    required this.lastStatus,
    required this.merchantLabels,
    required this.paidCents,
    required this.occurredAt,
    required this.steps,
  });

  final String receiptId;
  final Map<String, dynamic> request;
  final String? runId;
  final String savedAt;

  /// sending：请求发出前/进行中；unknown：网络异常或 5xx，结果不确定；
  /// partial / draft：服务端已保存但未完成。
  final String phase;
  final String? lastError;
  final String? lastStatus;
  final String? merchantLabels;
  final int? paidCents;
  final String? occurredAt;
  final List<String> steps;

  factory PendingReceipt.fromJson(dynamic raw) {
    final j = asMap(raw);
    return PendingReceipt(
      receiptId: asString(j['receipt_id']),
      request: asMap(j['request']),
      runId: asNullableString(j['run_id']),
      savedAt: asString(j['saved_at']),
      phase: asString(j['phase'], fallback: 'unknown'),
      lastError: asNullableString(j['last_error']),
      lastStatus: asNullableString(j['last_status']),
      merchantLabels: asNullableString(j['merchant_labels']),
      paidCents: asIntOrNull(j['paid_cents']),
      occurredAt: asNullableString(j['occurred_at']),
      steps: asStringList(j['steps']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'receipt_id': receiptId,
    'request': request,
    'run_id': runId,
    'saved_at': savedAt,
    'phase': phase,
    'last_error': lastError,
    'last_status': lastStatus,
    'merchant_labels': merchantLabels,
    'paid_cents': paidCents,
    'occurred_at': occurredAt,
    'steps': steps,
  };

  PendingReceipt copyWith({
    String? phase,
    String? lastError,
    String? lastStatus,
    List<String>? steps,
    Map<String, dynamic>? request,
  }) {
    return PendingReceipt(
      receiptId: receiptId,
      request: request ?? this.request,
      runId: runId,
      savedAt: savedAt,
      phase: phase ?? this.phase,
      lastError: lastError ?? this.lastError,
      lastStatus: lastStatus ?? this.lastStatus,
      merchantLabels: merchantLabels,
      paidCents: paidCents,
      occurredAt: occurredAt,
      steps: steps ?? this.steps,
    );
  }

  /// 入口页/列表上的一句话状态（phase → 中文）。
  String get phaseLabel {
    switch (phase) {
      case 'unknown':
        return '提交结果不确定（可能已入账）：刷新，或沿用同一小票号重试';
      case 'partial':
        return '部分步骤未完成：点开重试失败项';
      case 'draft':
        return '小票已暂存：点开继续入账';
      case 'sending':
      default:
        return '上次提交还没确认结果：点开刷新或重试';
    }
  }
}

// ---------------------------------------------------------------------------
// Repository
// ---------------------------------------------------------------------------

class PurchaseFlowRepository {
  PurchaseFlowRepository(
    this.state, {
    PendingReceiptStore? pendingStore,
    Random? random,
  }) : _pendingStore = pendingStore ?? const SharedPrefsPendingReceiptStore(),
       _random = random ?? Random();

  final AppState state;
  final PendingReceiptStore _pendingStore;
  final Random _random;

  final Map<String, Future<PurchaseReceipt>> _inFlightCommits =
      <String, Future<PurchaseReceipt>>{};
  List<PendingReceipt>? _pendingCache;
  bool _pendingLoaded = false;

  String get memberId => (state.currentMember?['id'] ?? '').toString().trim();
  String get memberName =>
      (state.currentMember?['name'] ?? '').toString().trim();

  /// 本地待确认提交按成员隔离（同一设备切换账号时不串数据）。
  String get _scopeKey {
    final id = memberId;
    if (id.isNotEmpty) return id;
    final account = (state.accountScopeKey).trim();
    if (account.isNotEmpty) return account;
    return 'anonymous';
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    try {
      return await state.client.requestJson(method, path, body: body);
    } on ApiException catch (e) {
      throw PurchaseFlowFailure.fromApi(e);
    } catch (e) {
      // 仅网络/超时异常会被包装；Repository 不做静默重发。
      throw PurchaseFlowFailure.from(e);
    }
  }

  String _enc(String id) => Uri.encodeComponent(id.trim());

  // ---- 小票 ----

  Future<PurchasePreview> previewReceipt(
    Map<String, dynamic> payload, {
    bool saveDraft = false,
  }) async {
    final data = await _request(
      'POST',
      '$_kBase/receipts/preview',
      body: <String, dynamic>{...payload, 'save_draft': saveDraft},
    );
    return PurchasePreview.fromJson(data);
  }

  Future<PurchaseReceipt> fetchReceipt(String receiptId) async {
    final data = await _request('GET', '$_kBase/receipts/${_enc(receiptId)}');
    return PurchaseReceipt.fromJson(data);
  }

  /// 提交小票。同一 receipt_id 的并发调用共享同一个请求。
  Future<PurchaseReceipt> commitReceipt(Map<String, dynamic> request) {
    final rid = asString(request['receipt_id']).trim();
    if (rid.isEmpty) {
      return Future<PurchaseReceipt>.error(
        const PurchaseFlowFailure(
          statusCode: 400,
          code: 'invalid_receipt_id',
          message: '缺少小票凭证号，无法提交',
        ),
      );
    }
    final existing = _inFlightCommits[rid];
    if (existing != null) return existing;
    late final Future<PurchaseReceipt> tracked;
    tracked = _request('POST', '$_kBase/receipts/commit', body: request)
        .then(PurchaseReceipt.fromJson)
        .whenComplete(() {
          if (identical(_inFlightCommits[rid], tracked)) {
            _inFlightCommits.remove(rid);
          }
        });
    _inFlightCommits[rid] = tracked;
    return tracked;
  }

  Future<PurchaseReceipt> undoReceipt(
    String receiptId, {
    required int expectedVersion,
    List<String>? steps,
  }) async {
    final data = await _request(
      'POST',
      '$_kBase/receipts/${_enc(receiptId)}/undo',
      body: <String, dynamic>{
        'expected_version': expectedVersion,
        'steps': ?steps,
      },
    );
    return PurchaseReceipt.fromJson(data);
  }

  // ---- 购物清单（run）----

  Future<List<ShoppingCandidate>> loadOpenShoppingCandidates() async {
    final rows = await state.client.listResource('shopping');
    final me = memberId;
    final name = memberName;
    final out = <ShoppingCandidate>[];
    for (final row in rows) {
      if (!isShoppingItemClaimable(row, memberId: me, memberName: name)) {
        continue;
      }
      final candidate = ShoppingCandidate.fromJson(row);
      if (candidate.id.isEmpty || candidate.title.trim().isEmpty) continue;
      out.add(candidate);
    }
    // 保持服务端返回顺序（与服务端 createShoppingRun 的取数顺序一致）。
    return out;
  }

  Future<ShoppingRun> createRun({
    required String title,
    required List<String> shoppingItemIds,
  }) async {
    final data = await _request(
      'POST',
      '$_kBase/shopping-runs',
      body: buildCreateRunBody(title: title, shoppingItemIds: shoppingItemIds),
    );
    return ShoppingRun.fromJson(data);
  }

  Future<ShoppingRun> fetchRun(String runId) async {
    final data = await _request('GET', '$_kBase/shopping-runs/${_enc(runId)}');
    return ShoppingRun.fromJson(data);
  }

  /// 任意家庭成员可读的脱敏结果（只有 title / qty / status）。
  Future<FamilyRunResult> fetchFamilyRun(String runId) async {
    final data = await _request(
      'GET',
      '$_kBase/shopping-runs/${_enc(runId)}/family',
    );
    return FamilyRunResult.fromJson(data);
  }

  Future<ShoppingRun> matchRun(String runId, Map<String, dynamic> body) async {
    final data = await _request(
      'POST',
      '$_kBase/shopping-runs/${_enc(runId)}/match',
      body: body,
    );
    final matched = ShoppingRun.fromJson(data);
    if (matched.title.trim().isNotEmpty) return matched;
    // 服务端 match 回执只有 run_id/status/version/items/summary，没有 title；
    // 补读一次 run 视图取得标题，失败时退回占位标题（不影响结果展示）。
    try {
      final full = await fetchRun(runId);
      if (full.title.trim().isNotEmpty || full.items.isNotEmpty) {
        return ShoppingRun(
          runId: full.runId,
          title: full.title.trim().isEmpty ? matched.title : full.title,
          status: matched.status,
          version: matched.version,
          receiptId: matched.receiptId ?? full.receiptId,
          items: matched.items,
          summary: matched.summary,
          createdAt: full.createdAt,
          updatedAt: full.updatedAt,
          matchedAt: full.matchedAt,
          undoneAt: matched.undoneAt,
        );
      }
    } catch (_) {
      // 保留 match 回执本身，不因补读失败而把已成功的匹配当成失败。
    }
    return ShoppingRun(
      runId: matched.runId,
      title: matched.title.trim().isEmpty ? '本次购物' : matched.title,
      status: matched.status,
      version: matched.version,
      receiptId: matched.receiptId,
      items: matched.items,
      summary: matched.summary,
      createdAt: matched.createdAt,
      updatedAt: matched.updatedAt,
      matchedAt: matched.matchedAt,
      undoneAt: matched.undoneAt,
    );
  }

  Future<ShoppingRun> undoRun(
    String runId, {
    required int expectedVersion,
  }) async {
    final data = await _request(
      'POST',
      '$_kBase/shopping-runs/${_enc(runId)}/undo',
      body: <String, dynamic>{'expected_version': expectedVersion},
    );
    return ShoppingRun.fromJson(data);
  }

  // ---- 待确认提交 ----

  Future<void> _ensurePendingLoaded() async {
    if (_pendingLoaded) return;
    final raw = await _pendingStore.loadAll(_scopeKey);
    _pendingCache = <PendingReceipt>[
      for (final r in raw)
        if (asString(r['receipt_id']).isNotEmpty) PendingReceipt.fromJson(r),
    ];
    _pendingLoaded = true;
  }

  Future<List<PendingReceipt>> listPending() async {
    await _ensurePendingLoaded();
    final list = List<PendingReceipt>.of(_pendingCache ?? <PendingReceipt>[]);
    list.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return list;
  }

  Future<PendingReceipt?> findPending(String receiptId) async {
    await _ensurePendingLoaded();
    for (final p in _pendingCache ?? const <PendingReceipt>[]) {
      if (p.receiptId == receiptId) return p;
    }
    return null;
  }

  Future<void> putPending(PendingReceipt pending) async {
    await _ensurePendingLoaded();
    final list = List<PendingReceipt>.of(
      _pendingCache ?? const <PendingReceipt>[],
    );
    final index = list.indexWhere((p) => p.receiptId == pending.receiptId);
    if (index >= 0) {
      list[index] = pending;
    } else {
      list.add(pending);
    }
    // 只保留最近 20 条，避免本地缓存无限增长。
    while (list.length > 20) {
      list.removeAt(0);
    }
    _pendingCache = list;
    await _pendingStore.saveAll(_scopeKey, <Map<String, dynamic>>[
      for (final p in list) p.toJson(),
    ]);
  }

  Future<void> removePending(String receiptId) async {
    await _ensurePendingLoaded();
    final list = <PendingReceipt>[
      for (final p in _pendingCache ?? const <PendingReceipt>[])
        if (p.receiptId != receiptId) p,
    ];
    _pendingCache = list;
    await _pendingStore.saveAll(_scopeKey, <Map<String, dynamic>>[
      for (final p in list) p.toJson(),
    ]);
  }

  /// 生成待确认提交的请求体。仅当 [onlySteps] 非空（部分完成后的失败项重试）
  /// 时才替换 `steps`；其余字段与首次提交逐字节一致（同一 receipt_id + payload）。
  Map<String, dynamic> pendingRetryRequest(
    PendingReceipt pending, {
    List<String>? onlySteps,
  }) {
    final request = asMap(jsonDecode(jsonEncode(pending.request)));
    if (onlySteps != null && onlySteps.isNotEmpty) {
      final allowed = <String>[
        for (final s in onlySteps)
          if (kPurchaseReceiptSteps.contains(s)) s,
      ];
      if (allowed.isNotEmpty) request['steps'] = allowed;
    }
    return request;
  }

  /// 新建小票凭证号（页面在打开表单时调用一次，之后重试始终复用）。
  String newReceiptId() => newPurchaseReceiptId(random: _random);
}
