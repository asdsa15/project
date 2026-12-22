// LifeOS v1.6 批次 0.8 · 记账轻量规则（txn-rules）客户端服务。
//
// 接口：/api/txn-rules（GET/POST/PUT/PATCH/DELETE）、POST /api/txn-rules/apply。
// 鉴权沿用 SharedPreferences 中的 server_url / api_key（X-API-Key），与纪念日/报告服务一致；
// 测试可注入 http.Client 与 configLoader，不连真实网络、不读真实偏好设置。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 每个 owner 最多保存的规则条数（含停用规则），与服务端 txn-rules.ts 一致。
const int kTxnRuleLimit = 20;

/// 关键词最大长度（去首尾空白后按 Unicode 码点计）。
const int kTxnRuleKeywordMax = 50;

/// 分类名最大长度。
const int kTxnRuleCategoryMax = 30;

/// 规则备注名最大长度。
const int kTxnRuleNameMax = 40;

/// 优先级取值范围（降序：数字越大越先匹配）。
const int kTxnRulePriorityMin = 0;
const int kTxnRulePriorityMax = 100000;
const int kTxnRulePriorityDefault = 100;

/// 匹配字段；第一个为默认值。
const List<String> kTxnRuleMatchFields = <String>[
  'merchant',
  'counterparty',
  'note',
  'category',
];

/// 匹配字段的中文标签。
const Map<String, String> kTxnRuleMatchFieldLabels = <String, String>{
  'merchant': '交易对方/备注（商户）',
  'counterparty': '仅交易对方',
  'note': '仅备注/商品说明',
  'category': '原分类',
};

typedef TxnRulesConfig = ({String baseUrl, String apiKey});
typedef TxnRulesConfigLoader = Future<TxnRulesConfig?> Function();

Future<TxnRulesConfig?> _loadConfigFromPrefs() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final url = (prefs.getString('server_url') ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    final key = (prefs.getString('api_key') ?? '').trim();
    if (url.isEmpty) return null;
    return (baseUrl: url, apiKey: key);
  } catch (_) {
    return null;
  }
}

/// 可读的服务端/网络异常；`message` 为中文可读文案，`code` 为服务端 error 代码（如 rule_limit_reached）。
class TxnRuleApiException implements Exception {
  const TxnRuleApiException(this.statusCode, this.message, {this.code});

  final int statusCode;
  final String message;
  final String? code;

  @override
  String toString() => message;
}

/// 一条记账规则。
class TxnRule {
  const TxnRule({
    required this.id,
    required this.ownerId,
    this.name,
    this.matchField = 'merchant',
    required this.keyword,
    required this.category,
    this.priority = kTxnRulePriorityDefault,
    this.enabled = true,
    this.hitCount = 0,
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;
  final String ownerId;
  final String? name;
  final String matchField;
  final String keyword;
  final String category;
  final int priority;
  final bool enabled;
  final int hitCount;
  final String createdAt;
  final String updatedAt;

  static bool _parseEnabled(Object? v) => v == true || v == 1 || v == '1';

  factory TxnRule.fromJson(Map<String, dynamic> json) {
    final rawName = json['name'];
    final name = rawName is String ? rawName.trim() : '';
    return TxnRule(
      id: (json['id'] ?? '').toString(),
      ownerId: (json['owner_id'] ?? '').toString(),
      name: name.isEmpty ? null : name,
      matchField: (json['match_field'] as String?) ?? 'merchant',
      keyword: (json['keyword'] as String?) ?? '',
      category: (json['category'] as String?) ?? '',
      priority: (json['priority'] as num?)?.toInt() ?? kTxnRulePriorityDefault,
      enabled: _parseEnabled(json['enabled']),
      hitCount: (json['hit_count'] as num?)?.toInt() ?? 0,
      createdAt: (json['created_at'] as String?) ?? '',
      updatedAt: (json['updated_at'] as String?) ?? '',
    );
  }

  /// 以当前规则为底稿生成编辑表单草稿（可覆盖启用状态）。
  TxnRuleDraft toDraft({bool? enabled}) => TxnRuleDraft(
        name: name,
        matchField: matchField,
        keyword: keyword,
        category: category,
        priority: priority,
        enabled: enabled ?? this.enabled,
      );
}

/// 新增/编辑表单提交的规则草稿。
class TxnRuleDraft {
  const TxnRuleDraft({
    this.name,
    this.matchField = 'merchant',
    required this.keyword,
    required this.category,
    this.priority = kTxnRulePriorityDefault,
    this.enabled = true,
  });

  final String? name;
  final String matchField;
  final String keyword;
  final String category;
  final int priority;
  final bool enabled;

  Map<String, dynamic> toJson() {
    final n = (name ?? '').trim();
    return <String, dynamic>{
      'name': n.isEmpty ? null : n,
      'match_field': matchField,
      'keyword': keyword.trim(),
      'category': category.trim(),
      'priority': priority,
      'enabled': enabled,
    };
  }
}

/// 规则列表 + 上限使用量（`count` 含停用规则）。
class TxnRuleListResult {
  const TxnRuleListResult({required this.rules, required this.count, required this.limit});

  final List<TxnRule> rules;
  final int count;
  final int limit;

  factory TxnRuleListResult.fromJson(Map<String, dynamic> json) {
    final raw = json['rules'];
    final rules = raw is List
        ? raw.whereType<Map>().map((e) => TxnRule.fromJson(Map<String, dynamic>.from(e))).toList(growable: false)
        : const <TxnRule>[];
    return TxnRuleListResult(
      rules: rules,
      count: (json['count'] as num?)?.toInt() ?? rules.length,
      limit: (json['limit'] as num?)?.toInt() ?? kTxnRuleLimit,
    );
  }
}

/// 「立即应用」样例中的一条命中交易。
class TxnRuleApplySample {
  const TxnRuleApplySample({
    required this.transactionId,
    required this.ruleId,
    required this.keyword,
    required this.category,
    this.counterparty,
    this.note,
    this.occurredAt,
    this.amount,
  });

  final String transactionId;
  final String ruleId;
  final String keyword;
  final String category;
  final String? counterparty;
  final String? note;
  final String? occurredAt;
  final double? amount;

  factory TxnRuleApplySample.fromJson(Map<String, dynamic> json) => TxnRuleApplySample(
        transactionId: (json['transaction_id'] ?? '').toString(),
        ruleId: (json['rule_id'] ?? '').toString(),
        keyword: (json['keyword'] ?? '').toString(),
        category: (json['category'] ?? '').toString(),
        counterparty: json['counterparty'] as String?,
        note: json['note'] as String?,
        occurredAt: json['occurred_at'] as String?,
        amount: (json['amount'] as num?)?.toDouble(),
      );
}

/// POST /api/txn-rules/apply 的结果；`dryRun=true` 时 `applied` 恒为 0 且不写库。
class TxnRuleApplyResult {
  const TxnRuleApplyResult({
    required this.dryRun,
    required this.scanned,
    required this.matched,
    required this.applied,
    this.samples = const <TxnRuleApplySample>[],
  });

  final bool dryRun;
  final int scanned;
  final int matched;
  final int applied;
  final List<TxnRuleApplySample> samples;

  factory TxnRuleApplyResult.fromJson(Map<String, dynamic> json) {
    final raw = json['samples'];
    final samples = raw is List
        ? raw.whereType<Map>().map((e) => TxnRuleApplySample.fromJson(Map<String, dynamic>.from(e))).toList(growable: false)
        : const <TxnRuleApplySample>[];
    return TxnRuleApplyResult(
      dryRun: json['dry_run'] == true,
      scanned: (json['scanned'] as num?)?.toInt() ?? 0,
      matched: (json['matched'] as num?)?.toInt() ?? 0,
      applied: (json['applied'] as num?)?.toInt() ?? 0,
      samples: samples,
    );
  }
}

/// 记账规则接口抽象：页面只依赖此接口，测试注入假实现。
abstract class TxnRulesApi {
  /// 按 priority 降序（同优先级按创建顺序）返回本人全部规则与上限使用量。
  Future<TxnRuleListResult> list();

  Future<TxnRule> create(TxnRuleDraft draft);

  /// 编辑保存（PUT，提交全部可编辑字段）。
  Future<TxnRule> update(String id, TxnRuleDraft draft);

  /// 仅切换启用状态（PATCH {enabled}）。
  Future<TxnRule> setEnabled(String id, bool enabled);

  Future<void> delete(String id);

  /// dry-run 预览：只读，返回扫描数、命中数与命中样例。
  Future<TxnRuleApplyResult> previewApply();

  /// 真正写入：只给未分类的 payment 交易补分类，不覆盖已分类，并累加命中次数。
  Future<TxnRuleApplyResult> apply();

  /// v2.0 核对即学习：POST /api/txn-rules/learn（{counterparty?, merchant?, note?, category}）。
  /// 默认实现抛出「不支持」，测试替身可不覆盖；真实 [TxnRulesService] 走 HTTP。
  Future<TxnRule> learn({
    String? counterparty,
    String? merchant,
    String? note,
    required String category,
  }) async {
    throw const TxnRuleApiException(0, '当前实现不支持核对学习');
  }
}

/// 记账规则 API 客户端（http + SharedPreferences 中的 server_url / api_key）。
class TxnRulesService implements TxnRulesApi {
  TxnRulesService({
    http.Client? client,
    TxnRulesConfigLoader? configLoader,
    this.timeout = const Duration(seconds: 15),
  })  : _client = client ?? http.Client(),
        _configLoader = configLoader ?? _loadConfigFromPrefs;

  static final TxnRulesService instance = TxnRulesService();

  final http.Client _client;
  final TxnRulesConfigLoader _configLoader;
  final Duration timeout;

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
  }) async {
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.trim().isEmpty) {
      throw const TxnRuleApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
    }
    final base = cfg.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    var uri = Uri.parse('$base$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: <String, String>{...uri.queryParameters, ...query});
    }
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (cfg.apiKey.trim().isNotEmpty) 'X-API-Key': cfg.apiKey.trim(),
    };
    http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await _client.get(uri, headers: headers).timeout(timeout);
          break;
        case 'POST':
          res = await _client.post(uri, headers: headers, body: body == null ? null : jsonEncode(body)).timeout(timeout);
          break;
        case 'PUT':
          res = await _client.put(uri, headers: headers, body: body == null ? null : jsonEncode(body)).timeout(timeout);
          break;
        case 'PATCH':
          res = await _client.patch(uri, headers: headers, body: body == null ? null : jsonEncode(body)).timeout(timeout);
          break;
        case 'DELETE':
          res = await _client.delete(uri, headers: headers).timeout(timeout);
          break;
        default:
          throw TxnRuleApiException(0, '不支持的请求方法：$method');
      }
    } on TimeoutException {
      throw const TxnRuleApiException(0, '请求超时，请检查网络后重试');
    } on http.ClientException catch (e) {
      throw TxnRuleApiException(0, '无法连接服务器，请检查网络与服务器地址（${e.message}）');
    } on TxnRuleApiException {
      rethrow;
    } catch (_) {
      throw const TxnRuleApiException(0, '无法连接服务器，请检查网络与服务器地址');
    }

    dynamic decoded;
    try {
      final text = utf8.decode(res.bodyBytes);
      decoded = text.trim().isEmpty ? null : jsonDecode(text);
    } catch (_) {
      decoded = null;
    }
    final map = decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final rawMsg = map?['message'];
      final rawCode = map?['error'];
      final msg = rawMsg is String && rawMsg.trim().isNotEmpty ? rawMsg.trim() : '请求失败（HTTP ${res.statusCode}）';
      throw TxnRuleApiException(res.statusCode, msg, code: rawCode is String ? rawCode : null);
    }
    if (map == null) {
      throw TxnRuleApiException(res.statusCode, '服务器返回了无法识别的数据（HTTP ${res.statusCode}）');
    }
    return map;
  }

  TxnRule _ruleFrom(Map<String, dynamic> json) {
    final raw = json['rule'];
    if (raw is! Map) {
      throw const TxnRuleApiException(0, '服务器返回的规则数据缺少 rule 字段');
    }
    return TxnRule.fromJson(Map<String, dynamic>.from(raw));
  }

  @override
  Future<TxnRuleListResult> list() async {
    final json = await _request('GET', '/api/txn-rules');
    return TxnRuleListResult.fromJson(json);
  }

  @override
  Future<TxnRule> create(TxnRuleDraft draft) async {
    final json = await _request('POST', '/api/txn-rules', body: draft.toJson());
    return _ruleFrom(json);
  }

  @override
  Future<TxnRule> update(String id, TxnRuleDraft draft) async {
    final json = await _request('PUT', '/api/txn-rules/${Uri.encodeComponent(id)}', body: draft.toJson());
    return _ruleFrom(json);
  }

  @override
  Future<TxnRule> setEnabled(String id, bool enabled) async {
    final json = await _request('PATCH', '/api/txn-rules/${Uri.encodeComponent(id)}', body: <String, dynamic>{'enabled': enabled});
    return _ruleFrom(json);
  }

  @override
  Future<void> delete(String id) async {
    await _request('DELETE', '/api/txn-rules/${Uri.encodeComponent(id)}');
  }

  @override
  Future<TxnRuleApplyResult> previewApply() async {
    final json = await _request('POST', '/api/txn-rules/apply', query: const <String, String>{'dry_run': 'true'}, body: const <String, dynamic>{});
    return TxnRuleApplyResult.fromJson(json);
  }

  @override
  Future<TxnRuleApplyResult> apply() async {
    final json = await _request('POST', '/api/txn-rules/apply', query: const <String, String>{'dry_run': 'false'}, body: const <String, dynamic>{});
    return TxnRuleApplyResult.fromJson(json);
  }

  @override
  Future<TxnRule> learn({
    String? counterparty,
    String? merchant,
    String? note,
    required String category,
  }) async {
    final body = <String, dynamic>{
      if (counterparty != null && counterparty.trim().isNotEmpty) 'counterparty': counterparty.trim(),
      if (merchant != null && merchant.trim().isNotEmpty) 'merchant': merchant.trim(),
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      'category': category.trim(),
    };
    final json = await _request('POST', '/api/txn-rules/learn', body: body);
    return _ruleFrom(json);
  }
}
