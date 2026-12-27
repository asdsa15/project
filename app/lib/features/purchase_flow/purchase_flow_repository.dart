// 本次购物（purchase flow）的 API 封装与「待确认提交」本地存储。
//
// 所有请求通过 AppState.client.requestJson 走现有鉴权/超时/错误归一化；
// 页面不直接拼 URL。服务端契约见 server/src/lib/purchase-flow.ts。

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import '../../services/api_client.dart';
import '../../services/account_scope.dart';
import '../../services/app_state.dart';
import 'purchase_flow_models.dart';

const String _kBase = '/api/purchase-flow';

/// 旧版（未按实例/入口分区）的待确认提交 key 前缀：`purchase_flow_pending_v1_<成员id 或旧草稿键>`。
/// 这类记录归属不明，只会在身份确认后被移入隔离区等待核对，不会被直接读取或删除。
const String _kPendingKeyPrefix = 'purchase_flow_pending_v1_';

/// 新版：按「归一化服务入口 + 实例 + 成员」的 scopeKey 共同分区的 key 前缀（后接 scopeId）。
const String _kPendingScopedKeyPrefix = 'purchase_flow_pending_v2_';

/// 待确认提交（凭证号）→ 账号分区 scopeId 的归属索引：防止旧页面在切号后把同一张
/// 小票写入或重放到另一个账号。
const String _kPendingOwnerPrefsKey = 'purchase_flow_pending_owner_v1';

/// 旧记录隔离区前缀（后接当前核对账号的 scopeId）。隔离记录不进入待确认列表、不自动重放。
const String _kPendingQuarantineKeyPrefix = 'purchase_flow_pending_quarantine_v1_';

/// 归属索引最多保留的凭证号数量（只用于防串号，超出后淘汰最旧记录）。
const int _kPendingOwnerLimit = 500;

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

  /// [scopeKey] 必须是已确认的 `入口|实例|成员`；落盘用短 scopeId，避免把地址/成员 id
  /// 直接拼进 key 造成跨实例/跨入口的成员编号冲突。
  String _key(String scopeKey) =>
      '$_kPendingScopedKeyPrefix${AccountScope.scopeIdOf(scopeKey)}';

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

/// 隔离区里的旧待确认提交：归属不明，只能核对后由用户决定认领到哪个账号，
/// 不进入 [PurchaseFlowRepository.listPending]、不会被重放。
class QuarantinedPendingReceipt {
  const QuarantinedPendingReceipt({
    required this.legacyKey,
    required this.ownerHint,
    required this.quarantinedAt,
    this.receipt,
    this.rawText,
  });

  /// 旧版存放它的 prefs key。
  final String legacyKey;

  /// 旧 key 后缀给出的归属提示（成员 id / 旧草稿键 / `anonymous`），不等于已确认归属。
  final String ownerHint;
  final String quarantinedAt;

  /// 能解析成待确认提交时的内容；损坏记录为 null（原文保留在 [rawText]）。
  final PendingReceipt? receipt;
  final String? rawText;

  factory QuarantinedPendingReceipt.fromEntry(Map<String, dynamic> entry) {
    final raw = entry['record'];
    final rawText = asNullableString(entry['raw']);
    PendingReceipt? receipt;
    if (raw != null) {
      try {
        final r = PendingReceipt.fromJson(raw);
        if (r.receiptId.isNotEmpty) receipt = r;
      } catch (_) {
        receipt = null;
      }
    }
    return QuarantinedPendingReceipt(
      legacyKey: asString(entry['legacy_key']),
      ownerHint: asString(entry['owner_hint']),
      quarantinedAt: asString(entry['quarantined_at']),
      receipt: receipt,
      rawText: rawText,
    );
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
  /// 当前 [_pendingCache] 对应的已确认 scopeKey；账号切换/身份未确认时必须失效重读。
  String? _pendingLoadedFor;
  /// 没有 SharedPreferences 可用时的归属索引兜底（仅内存）。
  final Map<String, String> _ownerFallback = <String, String>{};

  String get memberId => (state.currentMember?['id'] ?? '').toString().trim();
  String get memberName =>
      (state.currentMember?['name'] ?? '').toString().trim();

  /// 已确认的账号身份：必须是 AppState 已确认的「入口 + 实例 + 成员」分区，且与当前
  /// serverUrl / accountScopeKey / currentMember 一致。未确认或互不一致时返回 null，
  /// 此时待确认提交的读取与重放一律暂停（不凭同名成员编号猜测归属）。
  ConfirmedIdentity? get _confirmedIdentity {
    final id = state.confirmedIdentity;
    if (id == null) return null;
    final scopeKey = id.scopeKey;
    if (state.accountScopeKey.trim() != scopeKey) return null;
    if (AccountScope.normalizeServerUrl(state.serverUrl) != id.baseUrl) {
      return null;
    }
    final mid = memberId;
    if (mid.isNotEmpty && mid != id.memberId) return null;
    return id;
  }

  /// 待确认提交的本地分区键（= 已确认身份的 scopeKey）；身份未确认时为 null。
  String? get _confirmedScopeKey => _confirmedIdentity?.scopeKey;

  Future<SharedPreferences?> _tryPrefs() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, String>> _readOwners() async {
    final owners = <String, String>{..._ownerFallback};
    final prefs = await _tryPrefs();
    if (prefs == null) return owners;
    final raw = prefs.getString(_kPendingOwnerPrefsKey);
    if (raw == null || raw.isEmpty) return owners;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        decoded.forEach((key, value) {
          final rid = key.toString();
          final scope = value?.toString() ?? '';
          if (rid.isNotEmpty && scope.isNotEmpty) owners[rid] = scope;
        });
      }
    } catch (_) {
      // 归属索引损坏时只依赖内存兜底，不阻止页面打开。
    }
    return owners;
  }

  Future<void> _recordOwner(String receiptId, String scopeId) async {
    if (receiptId.isEmpty) return;
    _ownerFallback[receiptId] = scopeId;
    final prefs = await _tryPrefs();
    if (prefs == null) return;
    final owners = await _readOwners();
    owners[receiptId] = scopeId;
    var entries = owners.entries.toList(growable: false);
    if (entries.length > _kPendingOwnerLimit) {
      entries = entries.sublist(entries.length - _kPendingOwnerLimit);
      final kept = <String>{for (final e in entries) e.key};
      _ownerFallback.removeWhere((k, _) => !kept.contains(k));
    }
    await prefs.setString(
      _kPendingOwnerPrefsKey,
      jsonEncode(<String, String>{
        for (final e in entries) e.key: e.value,
      }),
    );
  }

  Future<List<Map<String, dynamic>>> _readQuarantine(
    SharedPreferences prefs,
    String scopeId,
  ) async {
    final raw = prefs.getString('$_kPendingQuarantineKeyPrefix$scopeId');
    if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
    try {
      final decoded = jsonDecode(raw);
      return <Map<String, dynamic>>[for (final e in asList(decoded)) asMap(e)];
    } catch (_) {
      return <Map<String, dynamic>>[];
    }
  }

  /// 凭证号是否在任一隔离区里等待核对（旧记录归属不明，不能自动重放或被再次保存）。
  Future<bool> _isQuarantined(String receiptId) async {
    if (receiptId.isEmpty) return false;
    final prefs = await _tryPrefs();
    if (prefs == null) return false;
    final keys = prefs
        .getKeys()
        .where((k) => k.startsWith(_kPendingQuarantineKeyPrefix));
    for (final key in keys) {
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        for (final e in asList(decoded)) {
          final rec = asMap(asMap(e)['record']);
          if (asString(rec['receipt_id']) == receiptId) return true;
        }
      } catch (_) {
        continue;
      }
    }
    return false;
  }

  /// 身份确认后，把旧版（按成员 id 或旧草稿键存放、归属不明）的待确认提交移入隔离区：
  /// - 只有旧 key 后缀与当前已确认成员/分区一致（或旧匿名键）时才归档，其它成员的旧 key
  ///   原样留在原处，等对应成员确认后再处理；
  /// - 旧记录不会进入待确认列表、不会被自动重放；
  /// - 数据先完整写入隔离区成功后才移除旧 key，记录本身不删除；损坏的原文也原样保留。
  Future<void> _sweepLegacyPending(
    ConfirmedIdentity id,
    String scopeId,
  ) async {
    final prefs = await _tryPrefs();
    if (prefs == null) return;
    final legacyKeys = prefs
        .getKeys()
        .where((k) => k.startsWith(_kPendingKeyPrefix))
        .toList()
      ..sort();
    if (legacyKeys.isEmpty) return;
    final quarantineKey = '$_kPendingQuarantineKeyPrefix$scopeId';
    final bucket = await _readQuarantine(prefs, scopeId);
    for (final key in legacyKeys) {
      final hint = key.substring(_kPendingKeyPrefix.length);
      final matches =
          hint == id.memberId || hint == id.scopeKey || hint == 'anonymous';
      if (!matches) continue;
      final raw = prefs.getString(key);
      if (raw == null) continue;
      final now = DateTime.now().toUtc().toIso8601String();
      var added = false;
      List<Map<String, dynamic>> records = const <Map<String, dynamic>>[];
      var parsed = false;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          records = <Map<String, dynamic>>[for (final r in decoded) asMap(r)];
          parsed = true;
        }
      } catch (_) {
        parsed = false;
      }
      if (parsed) {
        for (final r in records) {
          final rid = asString(r['receipt_id']);
          final dup = bucket.any((e) {
            if (asString(e['legacy_key']) != key) return false;
            final old = e['record'];
            if (old == null) return false;
            return rid.isNotEmpty
                ? asString(asMap(old)['receipt_id']) == rid
                : jsonEncode(old) == jsonEncode(r);
          });
          if (dup) continue;
          bucket.add(<String, dynamic>{
            'legacy_key': key,
            'owner_hint': hint,
            'quarantined_at': now,
            'record': r,
          });
          added = true;
        }
      } else if (raw.trim().isNotEmpty) {
        final dup = bucket.any(
          (e) => asString(e['legacy_key']) == key && e['raw'] == raw,
        );
        if (!dup) {
          bucket.add(<String, dynamic>{
            'legacy_key': key,
            'owner_hint': hint,
            'quarantined_at': now,
            'raw': raw,
          });
          added = true;
        }
      }
      if (added) {
        try {
          final ok = await prefs.setString(quarantineKey, jsonEncode(bucket));
          if (!ok) continue; // 写隔离区失败：旧 key 原样保留，下次再试。
        } catch (_) {
          continue;
        }
      }
      // 数据已完整落在隔离区（或已在隔离区），旧提示 key 不再承载归属。
      await prefs.remove(key);
    }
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
    // 重放前先核对账号身份与凭证号归属：身份未确认或属于另一个账号分区时拒绝发出，
    // 不发任何 HTTP 请求，也不改动服务端/本地队列。
    tracked = _guardReplay(rid)
        .then((_) => _request('POST', '$_kBase/receipts/commit', body: request))
        .then(PurchaseReceipt.fromJson)
        .whenComplete(() {
          if (identical(_inFlightCommits[rid], tracked)) {
            _inFlightCommits.remove(rid);
          }
        });
    _inFlightCommits[rid] = tracked;
    return tracked;
  }

  Future<void> _guardReplay(String rid) async {
    final scopeKey = _confirmedScopeKey;
    if (scopeKey == null) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_unconfirmed',
        message: '账号身份尚未确认，已暂停提交与重放；请等待账号身份确认后再试。',
      );
    }
    final scopeId = AccountScope.scopeIdOf(scopeKey);
    final owner = (await _readOwners())[rid];
    if (await _isQuarantined(rid)) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_quarantined',
        message: '这张小票的旧草稿归属不明，已隔离待核对；请先在待核对列表中确认归属，不会自动重放。',
      );
    }
    if (owner != null && owner != scopeId) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_mismatch',
        message: '这张小票属于另一个账号身份，不能在当前账号下提交或重放；请切回原账号。',
      );
    }
    if (_confirmedScopeKey != scopeKey) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_unconfirmed',
        message: '账号身份已变化，已暂停提交与重放；请确认账号后再试。',
      );
    }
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
    final id = _confirmedIdentity;
    final scopeKey = id?.scopeKey;
    if (id == null || scopeKey == null) {
      // 身份未确认：不读取任何分区的草稿（也不修改任何存储）。
      _pendingCache = null;
      _pendingLoadedFor = null;
      return;
    }
    if (_pendingLoadedFor == scopeKey) return;
    final scopeId = AccountScope.scopeIdOf(scopeKey);
    // 旧版未分区草稿先隔离待核对，不混入本分区列表。
    await _sweepLegacyPending(id, scopeId);
    final raw = await _pendingStore.loadAll(scopeKey);
    if (_confirmedScopeKey != scopeKey) {
      // 读取期间账号又切换/退出了：丢弃这次结果，避免旧分区数据写进新分区内存。
      _pendingCache = null;
      _pendingLoadedFor = null;
      return;
    }
    final list = <PendingReceipt>[
      for (final r in raw)
        if (asString(r['receipt_id']).isNotEmpty) PendingReceipt.fromJson(r),
    ];
    _pendingCache = list;
    _pendingLoadedFor = scopeKey;
    // 该分区已有的旧版待确认记录尚无归属索引时补登记（凭证号只属于这个分区）。
    final owners = await _readOwners();
    for (final p in list) {
      if (!owners.containsKey(p.receiptId)) {
        await _recordOwner(p.receiptId, scopeId);
      }
    }
  }

  Future<List<PendingReceipt>> listPending() async {
    await _ensurePendingLoaded();
    if (_confirmedScopeKey == null) return <PendingReceipt>[];
    final list = List<PendingReceipt>.of(_pendingCache ?? <PendingReceipt>[]);
    list.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return list;
  }

  Future<PendingReceipt?> findPending(String receiptId) async {
    await _ensurePendingLoaded();
    if (_confirmedScopeKey == null) return null;
    for (final p in _pendingCache ?? const <PendingReceipt>[]) {
      if (p.receiptId == receiptId) return p;
    }
    return null;
  }

  Future<void> putPending(PendingReceipt pending) async {
    final rid = pending.receiptId.trim();
    final scopeKey = _confirmedScopeKey;
    if (scopeKey == null) {
      // 身份未确认：暂停保存（不读也不写任何分区）。
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_unconfirmed',
        message: '账号身份尚未确认，暂不能保存待确认提交；确认账号后再试。',
      );
    }
    final scopeId = AccountScope.scopeIdOf(scopeKey);
    if (await _isQuarantined(rid)) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_quarantined',
        message: '这张小票的旧草稿归属不明，已隔离待核对；请先确认归属后再保存或重试。',
      );
    }
    final owner = (await _readOwners())[rid];
    if (owner != null && owner != scopeId) {
      // 同一个凭证号不能改投到另一个账号分区（旧页面切号后不得覆盖/重放）。
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_mismatch',
        message: '这条待确认提交属于另一个账号身份，不能在当前账号下保存；请切回原账号。',
      );
    }
    if (_confirmedScopeKey != scopeKey) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_unconfirmed',
        message: '账号身份已变化，待确认提交未保存；请确认账号后再试。',
      );
    }
    await _ensurePendingLoaded();
    if (_confirmedScopeKey != scopeKey) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_unconfirmed',
        message: '账号身份已变化，待确认提交未保存；请确认账号后再试。',
      );
    }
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
    _pendingLoadedFor = scopeKey;
    await _pendingStore.saveAll(scopeKey, <Map<String, dynamic>>[
      for (final p in list) p.toJson(),
    ]);
    await _recordOwner(rid, scopeId);
  }

  Future<void> removePending(String receiptId) async {
    final scopeKey = _confirmedScopeKey;
    if (scopeKey == null) return; // 身份未确认：不读不改任何分区。
    await _ensurePendingLoaded();
    if (_confirmedScopeKey != scopeKey) return;
    final list = <PendingReceipt>[
      for (final p in _pendingCache ?? const <PendingReceipt>[])
        if (p.receiptId != receiptId) p,
    ];
    if (list.length == (_pendingCache?.length ?? 0)) return;
    _pendingCache = list;
    _pendingLoadedFor = scopeKey;
    await _pendingStore.saveAll(scopeKey, <Map<String, dynamic>>[
      for (final p in list) p.toJson(),
    ]);
  }

  /// 当前已确认账号的隔离区旧记录（待核对，不可重放）；身份未确认时返回空。
  Future<List<QuarantinedPendingReceipt>> listQuarantinedPending() async {
    final id = _confirmedIdentity;
    if (id == null) return <QuarantinedPendingReceipt>[];
    final scopeKey = id.scopeKey;
    final scopeId = AccountScope.scopeIdOf(scopeKey);
    if (_pendingLoadedFor != scopeKey) {
      // 顺带触发一次旧记录隔离（与 listPending 的加载时机一致）。
      await _ensurePendingLoaded();
    }
    if (_confirmedScopeKey != scopeKey) return <QuarantinedPendingReceipt>[];
    final prefs = await _tryPrefs();
    if (prefs == null) return <QuarantinedPendingReceipt>[];
    final bucket = await _readQuarantine(prefs, scopeId);
    return <QuarantinedPendingReceipt>[
      for (final e in bucket) QuarantinedPendingReceipt.fromEntry(e),
    ];
  }

  /// 用户核对后，把隔离区里的某条旧记录认领到当前已确认账号的待确认列表。
  /// 返回 false 表示隔离区里没有匹配记录；身份未确认或已归属其它账号时抛
  /// [PurchaseFlowFailure]（不写入、不发送）。
  Future<bool> adoptQuarantinedPending({
    required String legacyKey,
    required String receiptId,
  }) async {
    final id = _confirmedIdentity;
    if (id == null) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_unconfirmed',
        message: '账号身份尚未确认，不能认领待核对的旧提交。',
      );
    }
    final scopeKey = id.scopeKey;
    final scopeId = AccountScope.scopeIdOf(scopeKey);
    final prefs = await _tryPrefs();
    if (prefs == null) return false;
    final bucket = await _readQuarantine(prefs, scopeId);
    var index = -1;
    for (var i = 0; i < bucket.length; i++) {
      final e = bucket[i];
      final rec = asMap(e['record']);
      if (asString(rec['receipt_id']).isEmpty) continue; // 损坏原文只能保留查看
      if (asString(e['legacy_key']) == legacyKey &&
          asString(rec['receipt_id']) == receiptId) {
        index = i;
        break;
      }
    }
    if (index < 0) return false;
    final owner = (await _readOwners())[receiptId];
    if (owner != null && owner != scopeId) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_mismatch',
        message: '这条待确认提交属于另一个账号身份，不能认领到当前账号。',
      );
    }
    final adopted = PendingReceipt.fromJson(asMap(bucket[index]['record']));
    await _ensurePendingLoaded();
    if (_confirmedScopeKey != scopeKey) {
      throw const PurchaseFlowFailure(
        statusCode: 409,
        code: 'pending_scope_unconfirmed',
        message: '账号身份已变化，未认领旧提交；请确认账号后再试。',
      );
    }
    final list = List<PendingReceipt>.of(
      _pendingCache ?? const <PendingReceipt>[],
    );
    final existing = list.indexWhere((p) => p.receiptId == receiptId);
    if (existing >= 0) {
      list[existing] = adopted;
    } else {
      list.add(adopted);
    }
    while (list.length > 20) {
      list.removeAt(0);
    }
    await _pendingStore.saveAll(scopeKey, <Map<String, dynamic>>[
      for (final p in list) p.toJson(),
    ]);
    _pendingCache = list;
    _pendingLoadedFor = scopeKey;
    await _recordOwner(receiptId, scopeId);
    bucket.removeAt(index);
    await prefs.setString(
      '$_kPendingQuarantineKeyPrefix$scopeId',
      jsonEncode(bucket),
    );
    return true;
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
