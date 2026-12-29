// v1.6 §13.3 / §13.5 / §10.6 / §13.1 客户端管理员运维服务：
// 临时提权会话、审计日志与导出、管理员诊断与 AI 只读问答、家庭意见箱、
// 每周维护报告、功能实验范围、服务端备份状态。
//
// 服务端契约（以 server/src/routes/admin-ops.ts 实际实现为准）：
//   POST   /api/admin/elevation                        {reason, purpose, target_scope?, ttl_minutes?, confirm_api_key}
//                                                      → 扁平 {id, member_id, purpose, target_scope, reason,
//                                                        issued_at, expires_at, ttl_minutes, status, ...}
//   POST   /api/admin/elevation/:id/renew              {confirm_api_key, ttl_minutes?} → {ok, elevation}
//   POST   /api/admin/elevation/:id/end                → {ok, id, status, ended_at, summary_md}
//   DELETE /api/admin/elevation/:id                    → {ok, id, status:'revoked', revoked_at, summary_md}
//   GET    /api/admin/elevation                        → {header, elevations:[...]}
//   GET    /api/admin/audit?from=&to=&module=&action=&limit=&offset=
//   GET    /api/admin/audit/export?from=&to=&module=&action=&format=md|json
//                                                      （需 X-Elevation-Id，用途 audit；md 返回纯文本）
//   GET    /api/diagnostics/health                     （管理员；含 diagnostics 聚合对象）
//   GET    /api/admin/overview                         （含 members/db_size_bytes/ai_tokens_7d/last_backup/diagnostics）
//   POST   /api/admin/diagnostics/ask  {question, useAi?}        （需 X-Elevation-Id，用途 diagnostics）
//   POST   /api/feedback {category, text, page?, action?, app_version?}（strict 白名单）
//   GET    /api/feedback?category=&status=&all=1       → {scope, feedback:[...]}
//   PATCH  /api/feedback/:id {status}                  （strict 仅 status，管理员）
//   GET    /api/admin/maintenance/weekly               → {settings, reports}
//   POST   /api/admin/maintenance/weekly/run  {week_start?, useAi?}（useAi 需 X-Elevation-Id，用途 weekly）
//   POST   /api/admin/maintenance/weekly/:id/review  {status?, notes?}
//   PATCH  /api/admin/maintenance/weekly/settings {paused}
//   GET    /api/admin/maintenance/weekly/:id/export?format=md|json（md 为纯文本）
//   GET    /api/features/experiments                   → {features, effective, config?}
//   PUT    /api/admin/features/:id/experiment  {scope(off|self|selected|family), member_ids?}
//   GET    /api/admin/backup                           → getBackupStatus 形状
//
// 安全约束：
//  - confirm_api_key 只用于二次校验请求体：绝不持久化、不写日志、不进异常文案；
//    抛出错误前会抹去本次提交的确认 Key 与明显的令牌片段；
//  - 提权会话只保存在内存 [AdminElevationStore]（不落盘），到期或撤销立即清除；
//  - 反馈与诊断请求只发送白名单字段，不发送 API Key / 原始 URL / 聊天或账单正文。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_boundary_guard.dart';
import 'app_state.dart';

/// 管理员运维接口错误：message 永远是可展示给用户的中文文案，不携带请求头/密钥。
class AdminOpsApiException implements Exception {
  AdminOpsApiException(this.statusCode, this.message, {this.code = ''});

  final int statusCode;
  final String message;
  final String code;

  bool get isUnavailable => statusCode == 404 || statusCode == 501;

  @override
  String toString() => message;
}

typedef AdminOpsConfig = ({String baseUrl, String apiKey});
typedef AdminOpsConfigLoader = Future<AdminOpsConfig?> Function();

AdminOpsConfigLoader _fixedConfigLoader(String baseUrl, String apiKey) {
  final normalized = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  final key = apiKey.trim();
  return () async => (baseUrl: normalized, apiKey: key);
}

Future<AdminOpsConfig?> _loadConfigFromPrefs() async {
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

// ---------------------------------------------------------------------------
// 解析工具（容错）
// ---------------------------------------------------------------------------

int _asInt(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

int? _asIntOrNull(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

num? _asNumOrNull(dynamic v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v.trim());
  return null;
}

bool _asBool(dynamic v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes' || s == 'on') return true;
    if (s == 'false' || s == '0' || s == 'no' || s == 'off') return false;
  }
  return fallback;
}

bool? _asBoolOrNull(dynamic v) {
  if (v == null) return null;
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1') return true;
    if (s == 'false' || s == '0') return false;
  }
  return null;
}

String? _strOrNull(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

String _str(dynamic v, [String fallback = '']) {
  if (v == null) return fallback;
  final s = v.toString().trim();
  return s.isEmpty ? fallback : s;
}

Map<String, dynamic> _mapOf(dynamic v) {
  if (v is Map) return Map<String, dynamic>.from(v);
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _mapList(dynamic v) {
  if (v is! List) return const <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[];
  for (final e in v) {
    if (e is Map) out.add(Map<String, dynamic>.from(e));
  }
  return out;
}

/// 从若干候选键里取第一个非空列表（均为 Map 数组）。
List<Map<String, dynamic>> _pickList(
  Map<String, dynamic> json,
  List<String> keys,
) {
  for (final k in keys) {
    final raw = json[k];
    if (raw is List) {
      final maps = _mapList(raw);
      if (maps.isNotEmpty || raw.isEmpty) return maps;
    }
  }
  return const <Map<String, dynamic>>[];
}

List<String> _stringList(dynamic v) {
  if (v == null) return const <String>[];
  if (v is List) {
    return <String>[
      for (final e in v)
        if (e != null && e.toString().trim().isNotEmpty) _describeValue(e),
    ];
  }
  final s = v.toString().trim();
  if (s.isEmpty) return const <String>[];
  return <String>[s];
}

/// 把任意 JSON 值转成一行可读文本（不包含秘密原值以外的新信息）。
String _describeValue(dynamic v) {
  if (v == null) return '—';
  if (v is String) return v.trim().isEmpty ? '—' : v.trim();
  if (v is num || v is bool) return v.toString();
  if (v is List) {
    final parts = v.map(_describeValue).where((e) => e != '—').toList();
    return parts.isEmpty ? '—' : parts.join('；');
  }
  if (v is Map) {
    // 有条目化字段时优先拼成可读短语。
    final m = Map<String, dynamic>.from(v);
    for (final pick in const [
      'text',
      'summary',
      'label',
      'title',
      'name',
      'value',
      'message',
      'detail',
    ]) {
      final s = _strOrNull(m[pick]);
      if (s != null) return s;
    }
    final parts = <String>[];
    m.forEach((k, val) {
      if (val == null) return;
      final text = _describeValue(val);
      if (text == '—') return;
      parts.add('$k=$text');
    });
    return parts.isEmpty ? '—' : parts.join('，');
  }
  return v.toString();
}

String _defaultErrorForStatus(int status) {
  if (status == 401) return '未授权：访问密钥缺失或无效，请在设置中重新连接服务器';
  if (status == 403) return '仅管理员可执行该操作（或提权用途/范围不匹配）';
  if (status == 404) return '服务端暂未提供该接口（旧版服务端）';
  if (status == 409) return '状态冲突，请刷新后重试';
  if (status == 429) return '操作过于频繁，请稍后再试';
  if (status >= 500) return '服务器暂时不可用，请稍后重试';
  return '请求失败（HTTP $status）';
}

String _sanitizeMessage(String msg, [String? secret]) {
  var out = msg;
  if (secret != null && secret.length >= 4 && out.contains(secret)) {
    out = out.replaceAll(secret, '<已脱敏>');
  }
  out = out.replaceAll(RegExp(r'\blof_[A-Za-z0-9_-]{4,}'), 'lof_<已脱敏>');
  out = out.replaceAll(RegExp(r'\bsk-[A-Za-z0-9_-]{8,}'), 'sk-<已脱敏>');
  return out;
}

// ---------------------------------------------------------------------------
// §13.3 管理员临时提权
// ---------------------------------------------------------------------------

/// 提权用途（与服务端 ELEVATION_PURPOSES 完全一致）。
class ElevationPurposes {
  const ElevationPurposes._();

  static const List<String> all = <String>[
    'diagnostics',
    'audit',
    'backup',
    'vault',
    'members',
    'announcements',
    'sources',
    'weekly',
    'restore',
  ];

  static const Map<String, String> labels = <String, String>{
    'diagnostics': '诊断',
    'audit': '审计',
    'backup': '备份',
    'vault': '保险库',
    'announcements': '公告',
    'sources': '来源',
    'weekly': '每周维护报告',
    'members': '成员',
    'restore': '恢复',
  };

  static String labelOf(String code) => labels[code] ?? code;
}

/// 提权目标范围（服务端 target_scope，按 scopeAllows 精确/前缀匹配）。
///
/// 服务端匹配规则：`all` 允许任意目标；`audit` 允许 `audit`/`audit.xxx`/`audit:xxx`；
/// `diagnostics` 仅允许诊断目标；`weekly` 仅允许每周维护目标；逗号分隔多值；`*` 允许任意。
class ElevationScopes {
  const ElevationScopes._();

  static const String all = 'all';
  static const String audit = 'audit';
  static const String diagnostics = 'diagnostics';
  static const String weekly = 'weekly';

  /// 仅 UI 使用的伪选项：选择目标成员后以成员 ID 作为 target_scope。
  static const String member = 'member';

  /// 仅 UI 使用的伪选项：填写自定义模块/范围作为 target_scope。
  static const String module = 'module';

  static const List<String> presets = <String>[all, audit, diagnostics, weekly];

  static const Map<String, String> labels = <String, String>{
    'all': '全部范围（all）',
    'audit': '审计（audit）',
    'diagnostics': '诊断（diagnostics）',
    'weekly': '每周维护（weekly）',
    'member': '指定成员',
    'module': '自定义范围',
  };

  static String labelOf(String code) =>
      labels[code] ?? (code.isEmpty ? '全部范围（all）' : code);

  /// 各用途的默认目标范围（与服务端敏感接口要求的 target 对齐）：
  /// 审计导出 target=audit（模块时为 audit.<module>），诊断=diagnostics，每周维护=weekly。
  static String defaultTargetScopeFor(String purpose) {
    switch (purpose) {
      case 'audit':
        return audit;
      case 'diagnostics':
        return diagnostics;
      case 'weekly':
        return weekly;
      default:
        return all;
    }
  }

  /// 镜像服务端 `scopeAllows`，用于在客户端提前提示用途范围不匹配。
  static bool allows(String? elevationScope, String? requestTarget) {
    final scope = (elevationScope ?? '').trim().toLowerCase();
    if (scope.isEmpty || scope == 'all') return true;
    final target = (requestTarget ?? '').trim().toLowerCase();
    if (target.isEmpty) return false;
    final tokens = scope
        .split(',')
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty);
    for (final token in tokens) {
      if (token == 'all') return true;
      if (token == target) return true;
      if (token == '*') return true;
      if (token.endsWith('.*')) {
        final prefix = token.substring(0, token.length - 1); // 保留结尾的点
        if (target == token.substring(0, token.length - 2) ||
            target.startsWith(prefix)) {
          return true;
        }
        continue;
      }
      if (target.startsWith('$token.') || target.startsWith('$token:'))
        return true;
    }
    return false;
  }
}

/// 一次管理员临时提权会话（只保存服务端返回的会话标识与元数据，不保存 API Key）。
class AdminElevationSession {
  const AdminElevationSession({
    required this.id,
    required this.purpose,
    this.targetScope = ElevationScopes.all,
    this.reason = '',
    this.ttlMinutes = 30,
    this.createdAt,
    this.expiresAt,
    this.status = 'active',
  });

  final String id;
  final String purpose;

  /// 服务端 target_scope（all / audit / diagnostics / weekly / 成员 ID / 模块等）。
  final String targetScope;
  final String reason;
  final int ttlMinutes;
  final DateTime? createdAt;
  final DateTime? expiresAt;
  final String status;

  bool isExpiredAt(DateTime now) {
    final e = expiresAt;
    if (e == null) return false;
    return !e.isAfter(now);
  }

  bool isActiveAt(DateTime now) =>
      status != 'revoked' &&
      status != 'expired' &&
      status != 'ended' &&
      !isExpiredAt(now);

  Duration remainingAt(DateTime now) {
    final e = expiresAt;
    if (e == null) return Duration.zero;
    final d = e.difference(now);
    return d.isNegative ? Duration.zero : d;
  }

  static DateTime? _parseTime(dynamic v) {
    final s = _strOrNull(v);
    if (s == null) return null;
    return DateTime.tryParse(s)?.toUtc();
  }

  factory AdminElevationSession.fromResponse(
    Map<String, dynamic> res, {
    required String purpose,
    String targetScope = ElevationScopes.all,
    String reason = '',
    int ttlMinutes = 30,
    DateTime? now,
  }) {
    final raw = res['elevation'] is Map
        ? _mapOf(res['elevation'])
        : res['session'] is Map
        ? _mapOf(res['session'])
        : res;
    final id = _str(
      raw['id'] ??
          raw['elevation_id'] ??
          raw['session_id'] ??
          raw['elevationId'],
    );
    final ttl = _asInt(raw['ttl_minutes'], ttlMinutes);
    final ref = (now ?? DateTime.now()).toUtc();
    var created = _parseTime(
      raw['issued_at'] ??
          raw['created_at'] ??
          raw['started_at'] ??
          raw['createdAt'],
    );
    created ??= ref;
    var expires = _parseTime(
      raw['expires_at'] ??
          raw['expiresAt'] ??
          raw['valid_until'] ??
          raw['expiry'],
    );
    expires ??= created.add(Duration(minutes: ttl));
    return AdminElevationSession(
      id: id,
      purpose: _str(raw['purpose'], purpose),
      targetScope: _str(
        raw['target_scope'] ?? raw['scope'],
        targetScope.isEmpty ? ElevationScopes.all : targetScope,
      ),
      reason: _str(raw['reason'], reason),
      ttlMinutes: ttl,
      createdAt: created,
      expiresAt: expires,
      status: _str(raw['status'], 'active'),
    );
  }
}

/// 内存提权会话存储：不落盘；到期自动清除，撤销/结束立即清除。
class AdminElevationStore extends ChangeNotifier {
  AdminElevationStore({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  static final AdminElevationStore instance = AdminElevationStore();

  final DateTime Function() _clock;
  AdminElevationSession? _session;

  DateTime now() => _clock().toUtc();

  /// 当前有效会话；若已过期则自动清除并返回 null。
  AdminElevationSession? get session {
    final s = _session;
    if (s == null) return null;
    if (!s.isActiveAt(now())) {
      _session = null;
      return null;
    }
    return s;
  }

  /// 纯读取（不触发清理副作用），用于倒计时显示。
  AdminElevationSession? get rawSession => _session;

  void setSession(AdminElevationSession? s) {
    _session = s;
    notifyListeners();
  }

  /// 清除已过期/已结束会话；返回是否发生了清除（供 UI 提示）。
  bool purgeExpired() {
    final s = _session;
    if (s == null) return false;
    if (!s.isActiveAt(now())) {
      _session = null;
      notifyListeners();
      return true;
    }
    return false;
  }

  void clear() {
    if (_session == null) return;
    _session = null;
    notifyListeners();
  }

  /// 当前会话是否满足指定用途（用于审计导出 / AI 诊断权限提示）。
  bool hasPurpose(String purpose) {
    final s = session;
    return s != null && s.purpose == purpose;
  }
}

/// 结束提权会话的结果（含脱敏 Markdown 审计摘要）。
class ElevationEndResult {
  const ElevationEndResult({required this.markdown, this.fromServer = true});

  final String markdown;
  final bool fromServer;
}

// ---------------------------------------------------------------------------
// §13.3 审计日志
// ---------------------------------------------------------------------------

class AdminAuditEntry {
  const AdminAuditEntry({
    required this.id,
    this.at = '',
    this.operator = '',
    this.operatorId = '',
    this.module = '',
    this.purpose = '',
    this.scope = '',
    this.summary = '',
    this.result = '',
    this.aiBasis = '',
    this.actions = '',
    this.todo = '',
    this.raw = const <String, dynamic>{},
  });

  final String id;
  final String at;
  final String operator;
  final String operatorId;
  final String module;
  final String purpose;
  final String scope;
  final String summary;
  final String result;
  final String aiBasis;
  final String actions;
  final String todo;
  final Map<String, dynamic> raw;

  bool get isFailure {
    final r = result.toLowerCase();
    return r.contains('fail') ||
        r.contains('error') ||
        r.contains('deny') ||
        r.contains('失败') ||
        r.contains('拒绝') ||
        r.contains('错误');
  }

  bool get isSuccess {
    if (isFailure) return false;
    final r = result.toLowerCase();
    return r.contains('ok') ||
        r.contains('success') ||
        r.contains('成功') ||
        r.contains('allowed') ||
        r.contains('完成') ||
        r.isEmpty;
  }

  String get resultLabel {
    final r = result.trim();
    if (r.isEmpty) return '成功';
    if (isFailure) return '失败：$r';
    return r;
  }

  factory AdminAuditEntry.fromJson(Map<String, dynamic> json) {
    return AdminAuditEntry(
      id: _str(json['id'] ?? json['audit_id'] ?? json['seq']),
      at: _str(
        json['created_at'] ??
            json['at'] ??
            json['time'] ??
            json['timestamp'] ??
            json['ts'],
      ),
      operator: _str(
        json['operator_name'] ??
            json['operator'] ??
            json['actor'] ??
            json['member_name'] ??
            json['member_id'],
      ),
      operatorId: _str(
        json['operator_id'] ?? json['actor_id'] ?? json['member_id'],
      ),
      module: _str(
        json['module'] ??
            json['target_module'] ??
            json['resource'] ??
            json['category'],
      ),
      purpose: _str(json['purpose'] ?? json['action'] ?? json['kind']),
      scope: _str(
        json['target_scope'] ??
            json['scope'] ??
            json['target'] ??
            json['target_member_id'] ??
            json['resource_scope'],
      ),
      summary: _str(
        json['summary'] ??
            json['detail'] ??
            json['description'] ??
            json['message'],
      ),
      result: _str(json['result'] ?? json['status'] ?? json['outcome']),
      aiBasis: _str(json['ai_basis'] ?? json['ai'] ?? json['ai_basis_text']),
      actions: _str(
        json['change_summary'] ??
            json['actions'] ??
            json['changes'] ??
            json['mutation'],
      ),
      todo: _str(json['todo'] ?? json['follow_up'] ?? json['next_steps']),
      raw: json,
    );
  }
}

class AdminAuditResult {
  const AdminAuditResult({
    required this.entries,
    this.total,
    this.hasMore = false,
  });

  final List<AdminAuditEntry> entries;
  final int? total;
  final bool hasMore;
}

// ---------------------------------------------------------------------------
// §13.3 管理员诊断
// ---------------------------------------------------------------------------

class AdminSlowRoute {
  const AdminSlowRoute({
    this.method = '',
    this.path = '',
    this.avgMs,
    this.maxMs,
    this.count,
    this.errors,
  });

  final String method;
  final String path;
  final num? avgMs;
  final num? maxMs;
  final int? count;
  final int? errors;

  String get label {
    final m = method.isEmpty ? 'GET' : method;
    final p = path.isEmpty ? '—' : path;
    final parts = <String>[
      '$m $p',
      if (avgMs != null) '平均 ${avgMs!.toStringAsFixed(0)}ms',
      if (maxMs != null) '最慢 ${maxMs!.toStringAsFixed(0)}ms',
      if (count != null) '次数 $count',
      if (errors != null && errors! > 0) '错误 $errors',
    ];
    return parts.join(' · ');
  }

  factory AdminSlowRoute.fromJson(Map<String, dynamic> json) => AdminSlowRoute(
    method: _str(json['method']).toUpperCase(),
    path: _str(
      json['path'] ?? json['route'] ?? json['path_template'] ?? json['url'],
    ),
    avgMs: _asNumOrNull(
      json['avg_ms'] ?? json['average_ms'] ?? json['mean_ms'] ?? json['avg'],
    ),
    maxMs: _asNumOrNull(
      json['max_ms'] ??
          json['p95_ms_approx'] ??
          json['p95_ms'] ??
          json['duration_ms'] ??
          json['p95'] ??
          json['max'],
    ),
    count: _asIntOrNull(json['count'] ?? json['requests'] ?? json['calls']),
    errors: _asIntOrNull(
      json['errors'] ??
          json['errors_5xx'] ??
          json['error_count'] ??
          json['failures'],
    ),
  );
}

/// 管理员诊断快照（`/api/diagnostics/health` + `/api/admin/overview` 附加字段，全部可选）。
class AdminDiagnosticsSnapshot {
  const AdminDiagnosticsSnapshot({
    this.available = false,
    this.source = '',
    this.status = '',
    this.db = '',
    this.version = '',
    this.instance = '',
    this.members,
    this.uptimeMs,
    this.dbSizeBytes,
    this.uploadsSizeBytes,
    this.diskFreeBytes,
    this.diskTotalBytes,
    this.failedResources = const <String>[],
    this.slowRoutes = const <AdminSlowRoute>[],
    this.errorCount,
    this.paymentFailed,
    this.paymentTotal,
    this.paymentParseFailed,
    this.paymentParseFailureRate,
    this.aiTokens7d,
    this.aiCalls7d,
    this.aiDegradations,
    this.feedbackTotal,
    this.feedbackPending,
    this.feedbackByCategory = const <String, int>{},
    this.scheduledJobs = const <String>[],
    this.backup,
    this.lastBackup,
    this.extra = const <String, dynamic>{},
  });

  final bool available;
  final String source;
  final String status;
  final String db;
  final String version;
  final String instance;
  final int? members;
  final int? uptimeMs;
  final int? dbSizeBytes;
  final int? uploadsSizeBytes;
  final int? diskFreeBytes;
  final int? diskTotalBytes;
  final List<String> failedResources;
  final List<AdminSlowRoute> slowRoutes;
  final int? errorCount;
  final int? paymentFailed;
  final int? paymentTotal;
  final int? paymentParseFailed;
  final num? paymentParseFailureRate;
  final int? aiTokens7d;
  final int? aiCalls7d;
  final int? aiDegradations;
  final int? feedbackTotal;
  final int? feedbackPending;
  final Map<String, int> feedbackByCategory;
  final List<String> scheduledJobs;
  final ServerBackupStatus? backup;
  final ServerBackupInfo? lastBackup;
  final Map<String, dynamic> extra;

  /// 使用另一份快照补齐本快照缺失的字段。
  AdminDiagnosticsSnapshot mergedWith(AdminDiagnosticsSnapshot other) {
    return AdminDiagnosticsSnapshot(
      available: available || other.available,
      source: source.isNotEmpty ? source : other.source,
      status: status.isNotEmpty ? status : other.status,
      db: db.isNotEmpty ? db : other.db,
      version: version.isNotEmpty ? version : other.version,
      instance: instance.isNotEmpty ? instance : other.instance,
      members: members ?? other.members,
      uptimeMs: uptimeMs ?? other.uptimeMs,
      dbSizeBytes: dbSizeBytes ?? other.dbSizeBytes,
      uploadsSizeBytes: uploadsSizeBytes ?? other.uploadsSizeBytes,
      diskFreeBytes: diskFreeBytes ?? other.diskFreeBytes,
      diskTotalBytes: diskTotalBytes ?? other.diskTotalBytes,
      failedResources: failedResources.isNotEmpty
          ? failedResources
          : other.failedResources,
      slowRoutes: slowRoutes.isNotEmpty ? slowRoutes : other.slowRoutes,
      errorCount: errorCount ?? other.errorCount,
      paymentFailed: paymentFailed ?? other.paymentFailed,
      paymentTotal: paymentTotal ?? other.paymentTotal,
      paymentParseFailed: paymentParseFailed ?? other.paymentParseFailed,
      paymentParseFailureRate:
          paymentParseFailureRate ?? other.paymentParseFailureRate,
      aiTokens7d: aiTokens7d ?? other.aiTokens7d,
      aiCalls7d: aiCalls7d ?? other.aiCalls7d,
      aiDegradations: aiDegradations ?? other.aiDegradations,
      feedbackTotal: feedbackTotal ?? other.feedbackTotal,
      feedbackPending: feedbackPending ?? other.feedbackPending,
      feedbackByCategory: feedbackByCategory.isNotEmpty
          ? feedbackByCategory
          : other.feedbackByCategory,
      scheduledJobs: scheduledJobs.isNotEmpty
          ? scheduledJobs
          : other.scheduledJobs,
      backup: backup ?? other.backup,
      lastBackup: lastBackup ?? other.lastBackup,
      extra: <String, dynamic>{...other.extra, ...extra},
    );
  }

  static List<String> _parseFailedResources(dynamic raw) {
    if (raw is List) {
      return <String>[
        for (final e in raw)
          if (e != null && _describeValue(e) != '—')
            e is Map
                ? _str(
                    e['name'] ??
                        e['id'] ??
                        e['resource'] ??
                        e['message'] ??
                        '未知资源',
                  )
                : e.toString(),
      ];
    }
    if (raw is Map) {
      return <String>[
        for (final entry in raw.entries)
          if (_asBool(entry.value) || _strOrNull(entry.value) != null)
            '${entry.key}${entry.value is String ? '：${entry.value}' : ''}',
      ];
    }
    return const <String>[];
  }

  static Map<String, int> _parseFeedbackCounts(dynamic raw) {
    final out = <String, int>{};
    if (raw is Map) {
      raw.forEach((k, v) {
        final n = _asIntOrNull(v);
        if (n != null) out[k.toString()] = n;
      });
    }
    return out;
  }

  static ({int? total, int? failed, int? parseFailed, num? rate})
  _paymentFields(Map<String, dynamic> payment) {
    final total = _asIntOrNull(payment['total'] ?? payment['count']);
    final failed = _asIntOrNull(
      payment['failed'] ?? payment['failure_count'] ?? payment['pending'],
    );
    final parseFailed = _asIntOrNull(
      payment['parse_failed'] ??
          payment['parse_failures'] ??
          payment['parse_issues'] ??
          payment['pending_needs_amount'],
    );
    var rate = _asNumOrNull(
      payment['parse_failure_rate'] ??
          payment['failure_rate'] ??
          payment['parse_failed_rate'],
    );
    if (rate == null && parseFailed != null && total != null && total > 0) {
      rate = parseFailed / total;
    }
    return (total: total, failed: failed, parseFailed: parseFailed, rate: rate);
  }

  static ({int? tokens7d, int? calls7d, int? degradations}) _aiFields(
    Map<String, dynamic> ai,
    Map<String, dynamic> root,
  ) {
    return (
      tokens7d: _asIntOrNull(
        ai['tokens_7d'] ??
            ai['ai_messages_tokens_7d'] ??
            ai['tokens'] ??
            root['ai_tokens_7d'],
      ),
      calls7d: _asIntOrNull(
        ai['llm_calls_7d'] ??
            ai['calls_7d'] ??
            ai['calls'] ??
            ai['requests_7d'] ??
            ai['window_calls'],
      ),
      degradations: _asIntOrNull(
        ai['llm_fallbacks_7d'] ??
            ai['llm_degraded_7d'] ??
            ai['degradations'] ??
            ai['degraded'] ??
            ai['fallback_count'],
      ),
    );
  }

  static ({int? total, int? pending}) _feedbackFields(Map<String, dynamic> fb) {
    return (
      total: _asIntOrNull(fb['total'] ?? fb['count']),
      pending: _asIntOrNull(fb['open'] ?? fb['pending']),
    );
  }

  static AdminDiagnosticsSnapshot fromHealthJson(Map<String, dynamic> json) {
    final diag = _mapOf(json['diagnostics']);
    final diagMetrics = _mapOf(diag['metrics']);
    final diagWindow = _mapOf(diagMetrics['window']);
    final topMetrics = _mapOf(json['metrics']); // 旧版顶层 metrics（如 /metrics 端点说明）
    final slowSource = diagMetrics.isNotEmpty
        ? (diagMetrics['slowest'] ??
              diagMetrics['slowest_routes'] ??
              diagMetrics['routes'])
        : (json['slowest_routes'] ?? json['slow_routes'] ?? json['slowest']);
    final failedRaw =
        json['failed_resources'] ?? json['failed'] ?? json['failing'];
    final paymentMap = _mapOf(
      diag['payments'] ??
          json['payment'] ??
          json['payments'] ??
          json['payment_stats'],
    );
    final aiMap = _mapOf(
      diag['ai'] ?? json['ai'] ?? json['ai_usage'] ?? json['ai_stats'],
    );
    final feedbackMap = _mapOf(
      diag['feedback'] ??
          json['feedback'] ??
          json['feedback_counts'] ??
          json['inbox'],
    );
    final storage = _mapOf(diag['storage']);
    final backupRaw = json['backup'] is Map ? json['backup'] : diag['backup'];
    ServerBackupStatus? backup;
    if (backupRaw is Map) {
      backup = ServerBackupStatus.fromJson(
        Map<String, dynamic>.from(backupRaw),
      );
    }
    final lastRaw = json['last_backup'];
    ServerBackupInfo? last;
    if (lastRaw is Map) {
      last = ServerBackupInfo.fromJson(Map<String, dynamic>.from(lastRaw));
    } else if (backup?.lastBackup != null) {
      last = backup!.lastBackup;
    }
    final jobsRaw = json['scheduled_jobs'] ?? json['jobs'] ?? json['cron'];
    final errorsRaw =
        json['error_count'] ?? json['errors_count'] ?? json['errors'];
    int? errorCount;
    if (errorsRaw is List) {
      errorCount = errorsRaw.length;
    } else if (errorsRaw is Map) {
      errorCount = _asIntOrNull(errorsRaw['count'] ?? errorsRaw['total']);
    } else {
      errorCount = _asIntOrNull(errorsRaw);
    }
    errorCount ??= _asIntOrNull(diagMetrics['errors_5xx_total']);
    final pay = _paymentFields(paymentMap);
    final ai = _aiFields(aiMap, json);
    final fb = _feedbackFields(feedbackMap);
    return AdminDiagnosticsSnapshot(
      available: true,
      source: 'health',
      status: _str(json['status']),
      db: _str(json['db']),
      version: _str(json['version']),
      instance: _str(json['instance']),
      members: _asIntOrNull(json['members'] ?? json['member_count']),
      uptimeMs: _asIntOrNull(
        json['uptime_ms'] ?? json['uptime'] ?? diagWindow['uptime_ms'],
      ),
      dbSizeBytes: _asIntOrNull(
        json['db_size_bytes'] ?? json['db_size'] ?? storage['db_size_bytes'],
      ),
      uploadsSizeBytes: _asIntOrNull(
        json['uploads_size_bytes'] ??
            json['uploads_size'] ??
            storage['uploads_size_bytes'],
      ),
      diskFreeBytes: _asIntOrNull(
        json['disk_free_bytes'] ??
            json['disk_free'] ??
            storage['disk_free_bytes'],
      ),
      diskTotalBytes: _asIntOrNull(
        json['disk_total_bytes'] ??
            json['disk_total'] ??
            storage['disk_total_bytes'],
      ),
      failedResources: _parseFailedResources(failedRaw),
      slowRoutes: _mapList(slowSource)
          .map(AdminSlowRoute.fromJson)
          .toList(growable: false),
      errorCount: errorCount,
      paymentFailed: pay.failed,
      paymentTotal: pay.total,
      paymentParseFailed: pay.parseFailed,
      paymentParseFailureRate: pay.rate,
      aiTokens7d: ai.tokens7d,
      aiCalls7d: ai.calls7d,
      aiDegradations: ai.degradations,
      feedbackTotal: fb.total,
      feedbackPending: fb.pending,
      feedbackByCategory: _parseFeedbackCounts(
        feedbackMap['by_category'] ?? feedbackMap,
      ),
      scheduledJobs: _stringList(jobsRaw),
      backup: backup,
      lastBackup: last,
      extra: <String, dynamic>{
        if (json['telemetry'] != null) 'telemetry': json['telemetry'],
        if (diag['telemetry_flags'] != null)
          'telemetry_flags': diag['telemetry_flags'],
        if (diag['express'] != null) 'express': diag['express'],
        if (json['generation'] != null) 'generation': json['generation'],
        if (topMetrics.isNotEmpty) 'metrics': topMetrics,
        if (diag.isNotEmpty) 'diagnostics': diag,
      },
    );
  }

  /// `/api/admin/overview` 的附加字段（members/db_size_bytes/ai_tokens_7d/last_backup/diagnostics）。
  static AdminDiagnosticsSnapshot fromOverviewJson(Map<String, dynamic> json) {
    final diag = _mapOf(json['diagnostics']);
    final diagMetrics = _mapOf(diag['metrics']);
    final topMetrics = _mapOf(json['metrics']);
    final failedRaw =
        json['failed_resources'] ?? json['failed'] ?? json['failing'];
    final slowSource = diagMetrics.isNotEmpty
        ? (diagMetrics['slowest'] ??
              diagMetrics['slowest_routes'] ??
              diagMetrics['routes'])
        : (json['slowest_routes'] ??
              json['slow_routes'] ??
              topMetrics['slowest_routes'] ??
              json['slowest']);
    final paymentMap = _mapOf(
      diag['payments'] ??
          json['payment'] ??
          json['payments'] ??
          json['payment_stats'],
    );
    final aiMap = _mapOf(
      diag['ai'] ?? json['ai'] ?? json['ai_usage'] ?? json['ai_stats'],
    );
    final feedbackMap = _mapOf(
      diag['feedback'] ??
          json['feedback'] ??
          json['feedback_counts'] ??
          json['inbox'],
    );
    final storage = _mapOf(diag['storage']);
    final jobsRaw = json['scheduled_jobs'] ?? json['jobs'] ?? json['cron'];
    Map<String, dynamic>? lastMap;
    if (json['last_backup'] is Map) {
      lastMap = Map<String, dynamic>.from(json['last_backup'] as Map);
    } else {
      final diagBackup = _mapOf(diag['backup']);
      if (diagBackup['last_backup'] is Map) {
        lastMap = Map<String, dynamic>.from(diagBackup['last_backup'] as Map);
      }
    }
    final last = lastMap != null ? ServerBackupInfo.fromJson(lastMap) : null;
    ServerBackupStatus? backup;
    if (diag['backup'] is Map) {
      backup = ServerBackupStatus.fromJson(
        Map<String, dynamic>.from(diag['backup'] as Map),
      );
    }
    final membersRaw = json['members'];
    int? members;
    if (membersRaw is Map) {
      members = _asIntOrNull(membersRaw['total']);
    } else {
      members = _asIntOrNull(membersRaw);
    }
    final pay = _paymentFields(paymentMap);
    final ai = _aiFields(aiMap, json);
    final fb = _feedbackFields(feedbackMap);
    final errorCount =
        _asIntOrNull(json['error_count'] ?? json['errors_count']) ??
        _asIntOrNull(diagMetrics['errors_5xx_total']);
    return AdminDiagnosticsSnapshot(
      available: true,
      source: 'overview',
      status: _str(json['status'], 'ok'),
      db: _str(json['db']),
      version: _str(json['version']),
      instance: _str(json['instance']),
      members: members,
      dbSizeBytes: _asIntOrNull(
        json['db_size_bytes'] ?? storage['db_size_bytes'],
      ),
      uploadsSizeBytes: _asIntOrNull(
        json['uploads_size_bytes'] ?? storage['uploads_size_bytes'],
      ),
      diskFreeBytes: _asIntOrNull(
        json['disk_free_bytes'] ?? storage['disk_free_bytes'],
      ),
      diskTotalBytes: _asIntOrNull(
        json['disk_total_bytes'] ?? storage['disk_total_bytes'],
      ),
      failedResources: _parseFailedResources(failedRaw),
      slowRoutes: _mapList(slowSource)
          .map(AdminSlowRoute.fromJson)
          .toList(growable: false),
      errorCount: errorCount,
      paymentFailed: pay.failed,
      paymentTotal: pay.total,
      paymentParseFailed: pay.parseFailed,
      paymentParseFailureRate: pay.rate,
      aiTokens7d: ai.tokens7d,
      aiCalls7d: ai.calls7d,
      aiDegradations: ai.degradations,
      feedbackTotal: fb.total,
      feedbackPending: fb.pending,
      feedbackByCategory: _parseFeedbackCounts(
        feedbackMap['by_category'] ?? feedbackMap,
      ),
      scheduledJobs: _stringList(jobsRaw),
      backup: backup,
      lastBackup: last,
      extra: <String, dynamic>{
        if (json['backup'] is Map) 'backup': json['backup'],
        if (diag.isNotEmpty) 'diagnostics': diag,
      },
    );
  }
}

/// AI 只读诊断回答（`POST /api/admin/diagnostics/ask`）。
///
/// 服务端响应：{question, topic, supported, evidence_status(ok|insufficient|unsupported),
/// answer, evidence[], summary, ai_used, ai_summary, ai_error, elevation_id, generated_at}
class AdminDiagnosticAnswer {
  const AdminDiagnosticAnswer({
    required this.question,
    required this.answer,
    this.evidence = const <String>[],
    this.uncertainty = '',
    this.insufficientEvidence = false,
    this.readOnly = true,
    this.aiBasis = '',
    this.topic = '',
    this.evidenceStatus = '',
    this.aiUsed = false,
    this.aiError = '',
  });

  final String question;
  final String answer;
  final List<String> evidence;
  final String uncertainty;
  final bool insufficientEvidence;
  final bool readOnly;
  final String aiBasis;
  final String topic;
  final String evidenceStatus;
  final bool aiUsed;
  final String aiError;

  factory AdminDiagnosticAnswer.fromJson(
    Map<String, dynamic> json, {
    String question = '',
  }) {
    final answerRaw =
        json['answer'] ?? json['reply'] ?? json['text'] ?? json['message'];
    final evidenceRaw =
        json['evidence'] ?? json['citations'] ?? json['sources'];
    final evidenceStatus = _str(json['evidence_status']).toLowerCase();
    final supported = _asBoolOrNull(json['supported']);
    final insufficient =
        _asBool(
          json['insufficient_evidence'] ??
              json['insufficient'] ??
              json['no_data'] ??
              json['unknown'],
        ) ||
        evidenceStatus == 'insufficient' ||
        evidenceStatus == 'unsupported' ||
        supported == false;
    var uncertainty = _str(
      json['uncertainty'] ??
          json['uncertain'] ??
          json['confidence_note'] ??
          json['caveat'],
    );
    if (uncertainty.isEmpty) {
      if (evidenceStatus == 'insufficient') {
        uncertainty = '服务器标注证据不足，未猜测原因';
      } else if (evidenceStatus == 'unsupported' || supported == false) {
        uncertainty = '问题不在支持的只读诊断范围内（证据不足）';
      }
    }
    final aiError = _str(json['ai_error']);
    final aiSummary = _str(json['ai_summary']);
    final aiBasis = _str(
      json['ai_basis'] ??
          json['basis'] ??
          (aiSummary.isNotEmpty ? aiSummary : json['model']),
    );
    return AdminDiagnosticAnswer(
      question: _str(json['question'], question),
      answer: _describeValue(answerRaw),
      evidence: _stringList(evidenceRaw),
      uncertainty: uncertainty,
      insufficientEvidence: insufficient,
      readOnly: _asBool(json['read_only'] ?? json['readonly'], true),
      aiBasis: aiBasis,
      topic: _str(json['topic']),
      evidenceStatus: evidenceStatus,
      aiUsed: _asBool(json['ai_used']),
      aiError: aiError,
    );
  }
}

// ---------------------------------------------------------------------------
// §13.5 家庭意见箱
// ---------------------------------------------------------------------------

/// 意见箱四分类：故障 / 想法 / 好用 / 希望更方便（服务端代码 fault/idea/good/need_convenience）。
class FamilyFeedbackCategories {
  const FamilyFeedbackCategories._();

  static const String fault = 'fault';
  static const String idea = 'idea';
  static const String good = 'good';
  static const String needConvenience = 'need_convenience';

  static const List<String> all = <String>[fault, idea, good, needConvenience];

  static const Map<String, String> labels = <String, String>{
    'fault': '故障',
    'idea': '想法',
    'good': '好用',
    'need_convenience': '希望更方便',
  };

  static String labelOf(String codeOrLabel) {
    final raw = codeOrLabel.trim();
    if (labels.containsKey(raw)) return labels[raw]!;
    for (final entry in labels.entries) {
      if (entry.value == raw) return entry.value;
    }
    return raw.isEmpty ? '故障' : raw;
  }

  static String codeOf(String codeOrLabel) {
    final raw = codeOrLabel.trim();
    if (labels.containsKey(raw)) return raw;
    for (final entry in labels.entries) {
      if (entry.value == raw) return entry.key;
    }
    return fault;
  }
}

/// 意见箱状态（服务端枚举 open / triaged / done / wontfix）：待处理 / 已审阅 / 已完成 / 不处理。
class FamilyFeedbackStatuses {
  const FamilyFeedbackStatuses._();

  static const String open = 'open';
  static const String triaged = 'triaged';
  static const String done = 'done';
  static const String wontfix = 'wontfix';

  static const List<String> all = <String>[open, triaged, done, wontfix];

  static const Map<String, String> labels = <String, String>{
    'open': '待处理',
    'triaged': '已审阅',
    'done': '已完成',
    'wontfix': '不处理',
  };

  static String labelOf(String codeOrLabel) {
    final raw = codeOrLabel.trim();
    final lower = raw.toLowerCase();
    if (labels.containsKey(lower)) return labels[lower]!;
    for (final entry in labels.entries) {
      if (entry.value == raw) return entry.value;
    }
    switch (lower) {
      case 'pending':
      case 'new':
      case 'todo':
        return labels[open]!;
      case 'reviewed':
        return labels[triaged]!;
      case 'resolved':
      case 'completed':
      case 'fixed':
        return labels[done]!;
      case 'rejected':
      case 'ignored':
      case 'declined':
      case 'invalid':
        return labels[wontfix]!;
    }
    return raw.isEmpty ? labels[open]! : raw;
  }

  static String codeOf(String codeOrLabel) {
    final raw = codeOrLabel.trim();
    final lower = raw.toLowerCase();
    if (labels.containsKey(lower)) return lower;
    for (final entry in labels.entries) {
      if (entry.value == raw) return entry.key;
    }
    switch (lower) {
      case 'pending':
      case 'new':
      case 'todo':
        return open;
      case 'reviewed':
        return triaged;
      case 'resolved':
      case 'completed':
      case 'fixed':
        return done;
      case 'rejected':
      case 'ignored':
      case 'declined':
      case 'invalid':
        return wontfix;
    }
    return open;
  }
}

class FamilyFeedbackItem {
  const FamilyFeedbackItem({
    required this.id,
    this.ownerId = '',
    this.ownerName = '',
    this.category = 'fault',
    this.text = '',
    this.status = 'open',
    this.createdAt = '',
    this.updatedAt = '',
    this.page = '',
    this.action = '',
    this.appVersion = '',
  });

  final String id;
  final String ownerId;
  final String ownerName;
  final String category;
  final String text;
  final String status;
  final String createdAt;
  final String updatedAt;
  final String page;
  final String action;
  final String appVersion;

  String get categoryLabel => FamilyFeedbackCategories.labelOf(category);
  String get statusLabel => FamilyFeedbackStatuses.labelOf(status);
  String get statusCode => FamilyFeedbackStatuses.codeOf(status);

  FamilyFeedbackItem copyWith({String? status, String? updatedAt}) {
    return FamilyFeedbackItem(
      id: id,
      ownerId: ownerId,
      ownerName: ownerName,
      category: category,
      text: text,
      status: status ?? this.status,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      page: page,
      action: action,
      appVersion: appVersion,
    );
  }

  factory FamilyFeedbackItem.fromJson(Map<String, dynamic> json) {
    final categoryRaw = _str(json['category'] ?? json['group'] ?? json['type']);
    final statusRaw = _str(json['status'] ?? json['state']);
    return FamilyFeedbackItem(
      id: _str(json['id'] ?? json['feedback_id'] ?? json['_id']),
      ownerId: _str(
        json['owner_id'] ??
            json['member_id'] ??
            json['author_id'] ??
            json['created_by'],
      ),
      ownerName: _str(
        json['owner_name'] ??
            json['member_name'] ??
            json['author_name'] ??
            json['name'],
      ),
      category: FamilyFeedbackCategories.codeOf(categoryRaw),
      text: _str(
        json['text'] ?? json['content'] ?? json['body'] ?? json['message'],
      ),
      status: FamilyFeedbackStatuses.codeOf(statusRaw),
      createdAt: _str(json['created_at'] ?? json['at'] ?? json['time']),
      updatedAt: _str(json['updated_at']),
      page: _str(json['page']),
      action: _str(json['action']),
      appVersion: _str(json['app_version'] ?? json['version']),
    );
  }
}

// ---------------------------------------------------------------------------
// §13.5 每周维护报告
// ---------------------------------------------------------------------------

/// 周报确定性统计（字段名容错，原样保留 raw 以便展示未知字段）。
class WeeklyMaintenanceStats {
  const WeeklyMaintenanceStats({
    this.anomalies = '—',
    this.slowestSample = '—',
    this.backlog = '—',
    this.capacity = '—',
    this.cost = '—',
    this.duplicateFeedback = '—',
    this.sufficient = true,
    this.sampleCount,
    this.raw = const <String, dynamic>{},
  });

  final String anomalies;
  final String slowestSample;
  final String backlog;
  final String capacity;
  final String cost;
  final String duplicateFeedback;
  final bool sufficient;
  final int? sampleCount;
  final Map<String, dynamic> raw;

  static String _pick(Map<String, dynamic> m, List<String> keys) {
    for (final k in keys) {
      if (m.containsKey(k) && m[k] != null) {
        final text = _describeValue(m[k]);
        if (text != '—') return text;
      }
    }
    return '—';
  }

  static String _anomaliesText(Map<String, dynamic> json) {
    final a = json['anomalies'];
    if (a is Map) {
      final m = Map<String, dynamic>.from(a);
      final count =
          _asIntOrNull(m['count']) ?? _asIntOrNull(m['http_5xx_process']) ?? 0;
      final details = <String>[
        if (m['http_5xx_process'] != null) '进程 5xx ${m['http_5xx_process']}',
        if (m['audit_failures_week'] != null)
          '审计失败 ${m['audit_failures_week']}',
        if (m['payment_pending_needs_amount'] != null)
          '支付待补 ${m['payment_pending_needs_amount']}',
        if (m['backup_last_status'] != null) '备份 ${m['backup_last_status']}',
      ];
      return details.isEmpty ? '$count' : '$count（${details.join('，')}）';
    }
    return _pick(json, const [
      'anomaly_count',
      'anomalies',
      'anomaly',
      'errors',
    ]);
  }

  static String _slowestText(Map<String, dynamic> json) {
    final raw = json['slowest'];
    if (raw is List && raw.isNotEmpty) {
      final parts = <String>[];
      for (final r in raw.take(3)) {
        if (r is Map) {
          final m = Map<String, dynamic>.from(r);
          final method = _str(m['method']);
          final route = _str(m['route'] ?? m['path'] ?? m['path_template']);
          final p95 = m['p95_ms_approx'] ?? m['p95_ms'] ?? m['max_ms'];
          final avg = m['avg_ms'];
          final head = '$method $route'.trim();
          if (head.isEmpty) continue;
          if (p95 != null) {
            parts.add('$head p95≈${p95}ms');
          } else if (avg != null) {
            parts.add('$head 平均 ${avg}ms');
          } else {
            parts.add(head);
          }
        } else {
          final text = _describeValue(r);
          if (text != '—') parts.add(text);
        }
      }
      if (parts.isNotEmpty) return parts.join('；');
    }
    return _pick(json, const [
      'slowest_sample',
      'slowest_request',
      'slowest_route',
      'slowest',
    ]);
  }

  static String _backlogText(Map<String, dynamic> json) {
    final b = json['backlog'];
    if (b is Map) {
      final m = Map<String, dynamic>.from(b);
      final parts = <String>[
        if (m['payment_pending'] != null) '待处理支付 ${m['payment_pending']}',
        if (m['payment_pending_needs_amount'] != null)
          '待补金额 ${m['payment_pending_needs_amount']}',
        if (m['feedback_open'] != null) '意见待处理 ${m['feedback_open']}',
        if (m['feedback_triaged'] != null) '意见已归类 ${m['feedback_triaged']}',
        if (m['backup_last_failed'] != null)
          '备份失败 ${_asBool(m['backup_last_failed']) ? '是' : '否'}',
        if (m['backup_overdue'] != null)
          '备份超时 ${m['backup_overdue'] is bool ? (_asBool(m['backup_overdue']) ? '是' : '否') : m['backup_overdue']}',
      ];
      if (parts.isNotEmpty) return parts.join('，');
    }
    return _pick(json, const ['backlog', 'backlog_count', 'pending', 'queue']);
  }

  static String _capacityText(Map<String, dynamic> json) {
    final c = json['capacity'];
    if (c is Map) {
      final m = Map<String, dynamic>.from(c);
      final parts = <String>[
        if (m['db_size_bytes'] != null)
          '数据库 ${formatOpsBytes(_asIntOrNull(m['db_size_bytes']))}',
        if (m['uploads_size_bytes'] != null)
          '附件 ${formatOpsBytes(_asIntOrNull(m['uploads_size_bytes']))}',
        if (m['disk_used_pct'] != null) '磁盘已用 ${m['disk_used_pct']}%',
        if (m['backup_count'] != null || m['backup_effective_keep'] != null)
          '备份 ${m['backup_count'] ?? '—'} 份（有效保留 ${m['backup_effective_keep'] ?? '—'} 份）',
        if (m['backup_next_run_at'] != null)
          '下次备份 ${m['backup_next_run_at']}${m['backup_timezone'] == null ? '' : '（${m['backup_timezone']}）'}',
      ];
      if (parts.isNotEmpty) return parts.join('，');
      return '—';
    }
    return _pick(json, const ['capacity', 'storage', 'disk', 'usage']);
  }

  static String _costText(Map<String, dynamic> json) {
    if (json.containsKey('costs')) {
      final costs = json['costs'];
      if (costs is Map) {
        final m = Map<String, dynamic>.from(costs);
        final parts = <String>[
          if (m['ai_tokens_week'] != null) '本周 tokens ${m['ai_tokens_week']}',
          if (m['ai_calls_week'] != null) 'AI 调用 ${m['ai_calls_week']} 次',
          if (m['llm_calls_week'] != null) 'LLM 调用 ${m['llm_calls_week']} 次',
          if (m['llm_failures_week'] != null) '失败 ${m['llm_failures_week']}',
          if (m['llm_fallbacks_week'] != null) '降级 ${m['llm_fallbacks_week']}',
        ];
        if (parts.isNotEmpty) return parts.join('，');
        return _strOrNull(m['note']) ?? '—';
      }
      if (costs == null) return '—';
    }
    return _pick(json, const ['cost', 'fees', 'fee', 'ai_cost', 'spend']);
  }

  static String _duplicateFeedbackText(Map<String, dynamic> json) {
    final fb = json['feedback'];
    if (fb is Map) {
      final repeated = fb['repeated'];
      if (repeated is List) {
        if (repeated.isEmpty) return '未发现';
        final parts = <String>[];
        for (final r in repeated.take(5)) {
          if (r is Map) {
            final m = Map<String, dynamic>.from(r);
            parts.add(
              '[${m['category'] ?? '—'}] ×${m['count'] ?? 0}：${m['text_sample'] ?? ''}',
            );
          }
        }
        if (parts.isNotEmpty) return parts.join('；');
      }
    }
    return _pick(json, const [
      'duplicate_feedback',
      'duplicates',
      'duplicate',
      'repeated_feedback',
    ]);
  }

  factory WeeklyMaintenanceStats.fromJson(Map<String, dynamic> json) {
    final sample = _mapOf(json['sample']);
    final sufficientRaw =
        json['sufficient'] ??
        json['has_enough_sample'] ??
        json['sample_sufficient'] ??
        (sample.isNotEmpty ? sample['sufficient'] : null);
    final insufficient =
        _asBool(json['insufficient'] ?? json['sample_insufficient']) ||
        (sample.isNotEmpty &&
            sample['sufficient'] != null &&
            !_asBool(sample['sufficient'], true));
    return WeeklyMaintenanceStats(
      anomalies: _anomaliesText(json),
      slowestSample: _slowestText(json),
      backlog: _backlogText(json),
      capacity: _capacityText(json),
      cost: _costText(json),
      duplicateFeedback: _duplicateFeedbackText(json),
      sufficient: sufficientRaw == null
          ? !insufficient
          : (_asBool(sufficientRaw) && !insufficient),
      sampleCount: _asIntOrNull(
        sample['feedback_week_count'] ??
            json['sample_count'] ??
            json['samples'] ??
            json['total_samples'],
      ),
      raw: json,
    );
  }
}

/// AI 建议（仅基于脱敏统计与主动反馈生成；原因假设/证据/最小验证/已有功能/下周建议）。
class WeeklyAiAdvice {
  const WeeklyAiAdvice({
    this.summary = '',
    this.hypotheses = const <String>[],
    this.evidence = const <String>[],
    this.minimalVerification = const <String>[],
    this.existingFeatures = const <String>[],
    this.nextWeek = const <String>[],
    this.error = '',
  });

  final String summary;
  final List<String> hypotheses;
  final List<String> evidence;
  final List<String> minimalVerification;
  final List<String> existingFeatures;
  final List<String> nextWeek;
  final String error;

  bool get isEmpty =>
      summary.isEmpty &&
      hypotheses.isEmpty &&
      evidence.isEmpty &&
      minimalVerification.isEmpty &&
      existingFeatures.isEmpty &&
      nextWeek.isEmpty;

  static List<String> _pickList(Map<String, dynamic> m, List<String> keys) {
    for (final k in keys) {
      if (m.containsKey(k) && m[k] != null) {
        final list = _stringList(m[k]);
        if (list.isNotEmpty) return list;
      }
    }
    return const <String>[];
  }

  factory WeeklyAiAdvice.fromJson(Map<String, dynamic> json) {
    return WeeklyAiAdvice(
      summary: _str(json['summary'] ?? json['overview']),
      hypotheses: _pickList(json, const [
        'causes',
        'hypotheses',
        'hypothesis',
        'possible_causes',
      ]),
      evidence: _pickList(json, const ['evidence', 'evidences', 'facts']),
      minimalVerification: _pickList(json, const [
        'minimal_validation',
        'minimal_verification',
        'verification',
        'minimal_test',
        'experiments',
      ]),
      existingFeatures: _pickList(json, const [
        'existing_features',
        'existing',
        'reuse',
        'existing_capabilities',
      ]),
      nextWeek: _pickList(json, const [
        'next_week_suggestions',
        'next_week',
        'next_steps',
        'suggestions',
        'recommendations',
      ]),
      error: _str(json['error'] ?? json['ai_error']),
    );
  }
}

class WeeklyMaintenanceReport {
  const WeeklyMaintenanceReport({
    required this.id,
    this.periodStart = '',
    this.periodEnd = '',
    this.createdAt = '',
    this.reviewStatus = 'pending',
    this.reviewNote = '',
    this.useAi = false,
    this.sufficient = true,
    this.stats,
    this.ai,
    this.aiError = '',
    this.markdown = '',
    this.raw = const <String, dynamic>{},
  });

  final String id;
  final String periodStart;
  final String periodEnd;
  final String createdAt;
  final String reviewStatus;
  final String reviewNote;
  final bool useAi;
  final bool sufficient;
  final WeeklyMaintenanceStats? stats;
  final WeeklyAiAdvice? ai;
  final String aiError;
  final String markdown;
  final Map<String, dynamic> raw;

  bool get hasStats => stats != null;
  bool get hasAi => ai != null && !ai!.isEmpty;

  WeeklyMaintenanceReport copyWith({String? reviewStatus, String? reviewNote}) {
    return WeeklyMaintenanceReport(
      id: id,
      periodStart: periodStart,
      periodEnd: periodEnd,
      createdAt: createdAt,
      reviewStatus: reviewStatus ?? this.reviewStatus,
      reviewNote: reviewNote ?? this.reviewNote,
      useAi: useAi,
      sufficient: sufficient,
      stats: stats,
      ai: ai,
      aiError: aiError,
      markdown: markdown,
      raw: raw,
    );
  }

  factory WeeklyMaintenanceReport.fromJson(Map<String, dynamic> json) {
    final statsRaw =
        json['stats'] ?? json['statistics'] ?? json['deterministic'];
    final stats = statsRaw is Map
        ? WeeklyMaintenanceStats.fromJson(Map<String, dynamic>.from(statsRaw))
        : null;
    final aiRaw = json['ai'] ?? json['ai_advice'] ?? json['suggestions'];
    final aiMap = aiRaw is Map ? Map<String, dynamic>.from(aiRaw) : null;
    final ai = aiMap != null ? WeeklyAiAdvice.fromJson(aiMap) : null;
    final aiError = _str(
      json['ai_error'] ??
          json['ai_fallback'] ??
          aiMap?['error'] ??
          (json['ai_failed'] != null && _asBool(json['ai_failed'])
              ? 'AI 生成失败'
              : ''),
    );
    final sufficientRaw = json['sufficient'] ?? json['stats_sufficient'];
    var sufficient = stats?.sufficient ?? true;
    if (sufficientRaw != null) {
      sufficient = _asBool(sufficientRaw) && !_asBool(json['insufficient']);
    } else if (json['insufficient'] != null) {
      sufficient = !_asBool(json['insufficient']);
    }
    final statusRaw = _str(
      json['review_status'] ?? json['review_state'] ?? json['status'],
    ).toLowerCase();
    final reviewStatus = statusRaw == 'reviewed'
        ? 'reviewed'
        : (statusRaw.isEmpty || statusRaw == 'draft' || statusRaw == 'pending'
              ? 'pending'
              : statusRaw);
    return WeeklyMaintenanceReport(
      id: _str(json['id'] ?? json['report_id']),
      periodStart: _str(
        json['week_start'] ??
            json['period_start'] ??
            json['from'] ??
            json['period'],
      ),
      periodEnd: _str(json['week_end'] ?? json['period_end'] ?? json['to']),
      createdAt: _str(json['generated_at'] ?? json['created_at'] ?? json['at']),
      reviewStatus: reviewStatus,
      reviewNote: _str(json['notes'] ?? json['review_note'] ?? json['note']),
      useAi: _asBool(
        json['ai_used'] ??
            json['use_ai'] ??
            json['ai_enabled'] ??
            json['with_ai'],
      ),
      sufficient: sufficient,
      stats: stats,
      ai: ai,
      aiError: aiError,
      markdown: _str(json['markdown'] ?? json['report_markdown']),
      raw: json,
    );
  }
}

class WeeklyMaintenanceList {
  const WeeklyMaintenanceList({
    this.reports = const <WeeklyMaintenanceReport>[],
    this.paused = false,
    this.nextRunAt = '',
    this.timezone = 'Asia/Shanghai',
  });

  final List<WeeklyMaintenanceReport> reports;
  final bool paused;
  final String nextRunAt;
  final String timezone;
}

/// 客户端生成周报 Markdown（服务端未提供 markdown 时回退；明确区分确定性统计与 AI 建议）。
String buildWeeklyReportMarkdown(WeeklyMaintenanceReport r) {
  final b = StringBuffer()
    ..writeln('# 每周维护报告${r.id.isEmpty ? '' : '（${r.id}）'}')
    ..writeln()
    ..writeln(
      '- 周期：${r.periodStart.isEmpty ? '—' : r.periodStart} ~ ${r.periodEnd.isEmpty ? '—' : r.periodEnd}',
    )
    ..writeln('- 生成时间：${r.createdAt.isEmpty ? '—' : r.createdAt}')
    ..writeln(
      '- 人工审阅：${_reviewStatusLabel(r.reviewStatus)}${r.reviewNote.isEmpty ? '' : ' · 备注：${r.reviewNote}'}',
    )
    ..writeln()
    ..writeln('## 确定性统计');
  if (!r.sufficient) {
    b.writeln('> 样本不足：以下统计仅作参考。');
  }
  final s = r.stats;
  if (s == null) {
    b.writeln('- （服务端未提供统计）');
  } else {
    b
      ..writeln('- 异常次数：${s.anomalies}')
      ..writeln('- 最慢样本：${s.slowestSample}')
      ..writeln('- 积压：${s.backlog}')
      ..writeln('- 容量：${s.capacity}')
      ..writeln('- 费用：${s.cost}')
      ..writeln('- 重复反馈：${s.duplicateFeedback}');
  }
  b
    ..writeln()
    ..writeln('## AI 建议（仅基于脱敏统计与主动反馈）');
  if (r.aiError.isNotEmpty) {
    b.writeln('> AI 建议生成失败：${r.aiError}（已回退到确定性统计）');
  }
  final ai = r.ai;
  if (ai == null || ai.isEmpty) {
    b.writeln('- （无 AI 建议）');
  } else {
    if (ai.summary.isNotEmpty) b.writeln(ai.summary);
    void section(String title, List<String> items) {
      b.writeln();
      b.writeln('### $title');
      if (items.isEmpty) {
        b.writeln('- —');
      } else {
        for (final it in items) {
          b.writeln('- $it');
        }
      }
    }

    section('原因假设', ai.hypotheses);
    section('证据', ai.evidence);
    section('最小验证', ai.minimalVerification);
    section('已有功能', ai.existingFeatures);
    section('下周建议', ai.nextWeek);
  }
  b
    ..writeln()
    ..writeln('> 报告不自动改动排期与业务：仅作人工参考，需人工审阅后自行决定。');
  return b.toString().trimRight();
}

String _reviewStatusLabel(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'reviewed':
    case '已审阅':
      return '已审阅';
    case 'follow_up':
    case 'followup':
    case '需跟进':
      return '需跟进';
    case 'pending':
    case 'draft':
    case '':
      return '待审阅';
    default:
      return raw.trim();
  }
}

String weeklyReviewStatusLabel(String raw) => _reviewStatusLabel(raw);

// ---------------------------------------------------------------------------
// §10.6 功能实验范围
// ---------------------------------------------------------------------------

/// 本轮新增写能力（未配置默认关闭；须管理员显式开启）。
const Set<String> kWriteFeatureExperimentIds = <String>{
  'purchase_flow.write',
  'receipt.write',
  'import.commit',
  'payment_events.write',
  'ai.write',
};

/// 已知功能实验 ID 的中文名称。
const Map<String, String> kFeatureExperimentLabels = <String, String>{
  'purchase_flow.write': '采购共享',
  'receipt.write': '小票入账',
  'import.commit': '账单导入',
  'payment_events.write': '支付核对',
  'ai.write': 'AI 收件箱',
  'sources.fetch': '外部数据源抓取',
  'ai.web': 'AI 联网搜索',
  'search.external': '外部搜索',
  'briefing.external': '外部简报',
  'offsite': '异地访问',
  'weekly_ai': '每周维护 AI 分析',
};

/// 写能力被 `403 feature_disabled` 拒绝时的业务动作说明。
const Map<String, String> kWriteFeatureActionLabels = <String, String>{
  'purchase_flow.write': '采购共享授权',
  'receipt.write': '小票关联入账',
  'import.commit': '账单关联预检/提交',
  'payment_events.write': '支付事件关联核对',
  'ai.write': 'AI 收件箱关联记账',
};

/// 将 `403 feature_disabled` 的 `feature_id` 映射为清晰的中文提示。
/// 仅用于 `feature_disabled`，不得用于鉴权过期/其他 403/断网。
String formatFeatureDisabledMessage(
  String featureId, {
  required bool isAdmin,
  String? retainedHint,
  String? fallbackHint,
}) {
  final id = featureId.trim();
  final action = kWriteFeatureActionLabels[id] ??
      kFeatureExperimentLabels[id] ??
      (id.isEmpty ? '该能力' : id);
  final parts = <String>['$action未对你开放'];
  if (retainedHint != null && retainedHint.trim().isNotEmpty) {
    parts.add(retainedHint.trim());
  }
  if (isAdmin) {
    parts.add('管理员可在「运维 → 功能实验范围」开启（$id）');
  } else if (fallbackHint != null && fallbackHint.trim().isNotEmpty) {
    parts.add(fallbackHint.trim());
  } else {
    parts.add('可继续使用只读查看或常规手工操作');
  }
  return parts.join('，');
}

class FeatureExperiment {
  const FeatureExperiment({
    required this.id,
    this.label = '',
    this.scope = 'family',
    this.memberIds = const <String>[],
    this.updatedAt = '',
    this.updatedBy = '',
    this.description = '',
    this.configured = true,
    this.defaultEnabled,
    this.effectiveEnabled,
    this.scopeKnown = true,
    this.hasConfig = true,
  });

  final String id;
  final String label;

  /// 已解析的范围：off / self / selected / family；未知或缺字段时为空字符串（不预选全家）。
  final String scope;
  final List<String> memberIds;
  final String updatedAt;
  final String updatedBy;
  final String description;

  /// 服务端是否有显式实验配置；false = 未配置（走 default_enabled 策略）。
  final bool configured;

  /// 未配置时的服务端默认策略（存量为 true，新增写能力为 false，旧接口可能为 null）。
  final bool? defaultEnabled;

  /// 当前请求者实际是否可用（以服务端 effective[id] 为准；缺失时为 null）。
  final bool? effectiveEnabled;

  /// 是否明确知道生效范围；false 时显示“待核实 · 刷新”，不预选全家。
  final bool scopeKnown;

  /// 是否收到服务端管理员视角 config；旧接口仅有 effective 时为 false（只展示本人结果）。
  final bool hasConfig;

  bool get isWriteFeature => kWriteFeatureExperimentIds.contains(id);

  String get displayLabel {
    if (label.isNotEmpty) return label;
    return kFeatureExperimentLabels[id] ?? id;
  }

  /// 已生效范围文案（区分默认关闭/默认开启/仅设置者/指定成员/全家/待核实）。
  String get effectiveScopeLabel {
    if (!scopeKnown) return '待核实';
    if (!hasConfig) {
      if (effectiveEnabled == true) return '仅知本人可用';
      if (effectiveEnabled == false) return '仅知本人不可用';
      return '待核实';
    }
    if (!configured) {
      if (defaultEnabled == false) return '默认关闭';
      if (defaultEnabled == true) return '默认开启';
      if (effectiveEnabled == false) return '默认关闭';
      if (effectiveEnabled == true) return '默认开启';
      return '待核实';
    }
    switch (scope) {
      case 'off':
        return '关闭';
      case 'self':
        return '仅设置者';
      case 'selected':
        return memberIds.isEmpty ? '指定成员' : '指定成员（${memberIds.length} 人）';
      case 'family':
        return '全家';
      default:
        return '待核实';
    }
  }

  /// 当前请求者本人是否可用的文案。
  String get selfStatusLabel {
    if (effectiveEnabled == true) return '我可用';
    if (effectiveEnabled == false) return '我不可用';
    return '待核实';
  }

  /// 严格解析范围枚举；空值或未知范围返回 null（不静默归为 family）。
  static String? normalizeScopeOrNull(dynamic raw) {
    final s = _str(raw).toLowerCase();
    switch (s) {
      case 'off':
      case 'disabled':
      case 'none':
      case '关闭':
        return 'off';
      case 'self':
      case 'me':
      case 'admin':
      case '仅自己':
      case '仅设置者':
        return 'self';
      case 'selected':
      case 'members':
      case 'member':
      case 'specific':
      case '指定成员':
        return 'selected';
      case 'family':
      case 'all':
      case 'everyone':
      case '全家':
        return 'family';
      default:
        return null;
    }
  }

  /// 归一为服务端实验范围枚举：off / self / selected / family（缺省兼容旧调用返回 family）。
  static String normalizeScope(dynamic raw) =>
      normalizeScopeOrNull(raw) ?? 'family';

  static String scopeLabel(String scope) {
    switch (normalizeScopeOrNull(scope)) {
      case 'self':
        return '仅自己';
      case 'selected':
        return '指定成员';
      case 'family':
        return '全家';
      case 'off':
        return '关闭';
      default:
        return '待核实';
    }
  }

  FeatureExperiment copyWith({
    String? scope,
    List<String>? memberIds,
    bool? configured,
    bool? defaultEnabled,
    bool? effectiveEnabled,
    bool? scopeKnown,
    bool? hasConfig,
    String? updatedBy,
    String? updatedAt,
  }) => FeatureExperiment(
    id: id,
    label: label,
    scope: scope ?? this.scope,
    memberIds: memberIds ?? this.memberIds,
    updatedAt: updatedAt ?? this.updatedAt,
    updatedBy: updatedBy ?? this.updatedBy,
    description: description,
    configured: configured ?? this.configured,
    defaultEnabled: defaultEnabled ?? this.defaultEnabled,
    effectiveEnabled: effectiveEnabled ?? this.effectiveEnabled,
    scopeKnown: scopeKnown ?? this.scopeKnown,
    hasConfig: hasConfig ?? this.hasConfig,
  );

  factory FeatureExperiment.fromJson(
    Map<String, dynamic> json, {
    String fallbackId = '',
    bool? effectiveEnabled,
    bool hasConfig = true,
  }) {
    final id = _str(
      json['id'] ?? json['feature_id'] ?? json['key'] ?? json['feature'],
      fallbackId,
    );
    final scopeRaw =
        json['scope'] ?? json['experiment_scope'] ?? json['rollout'];
    final parsedScope = normalizeScopeOrNull(scopeRaw);
    final configured = json['configured'] == null
        ? true
        : _asBool(json['configured'], true);
    final defaultEnabled = _asBoolOrNull(
      json['default_enabled'] ?? json['defaultEnabled'],
    );
    final effective =
        effectiveEnabled ??
        _asBoolOrNull(json['effective'] ?? json['enabled']);

    String resolvedScope = '';
    bool scopeKnown = false;
    if (configured) {
      if (parsedScope != null) {
        resolvedScope = parsedScope;
        scopeKnown = true;
      }
    } else {
      if (defaultEnabled != null) {
        resolvedScope = defaultEnabled ? 'family' : 'off';
        scopeKnown = true;
      } else if (effective != null) {
        resolvedScope = effective ? 'family' : 'off';
        scopeKnown = true;
      }
    }

    final membersRaw =
        json['member_ids'] ?? json['members'] ?? json['target_member_ids'];
    final memberIds = membersRaw is List
        ? <String>[
            for (final e in membersRaw)
              if (e != null && e.toString().trim().isNotEmpty)
                e.toString().trim(),
          ]
        : const <String>[];
    return FeatureExperiment(
      id: id,
      label: _str(json['label'] ?? json['name'] ?? json['title']),
      scope: resolvedScope,
      memberIds: memberIds,
      updatedAt: _str(json['updated_at'] ?? json['updatedAt']),
      updatedBy: _str(json['updated_by'] ?? json['updatedBy']),
      description: _str(json['description'] ?? json['summary']),
      configured: configured,
      defaultEnabled: defaultEnabled,
      effectiveEnabled: effective,
      scopeKnown: scopeKnown,
      hasConfig: hasConfig,
    );
  }
}

// ---------------------------------------------------------------------------
// §13.1 服务端备份状态
// ---------------------------------------------------------------------------

class ServerBackupInfo {
  const ServerBackupInfo({
    required this.name,
    this.batch = '',
    this.createdAt = '',
    this.verified,
    this.validManifest,
    this.sizeBytes = 0,
    this.uploadsFiles,
    this.uploadsBytes,
    this.path = '',
  });

  final String name;
  final String batch;
  final String createdAt;
  final bool? verified;
  final bool? validManifest;
  final int sizeBytes;
  final int? uploadsFiles;
  final int? uploadsBytes;
  final String path;

  bool get isVerified => verified == true || validManifest == true;

  factory ServerBackupInfo.fromJson(Map<String, dynamic> json) =>
      ServerBackupInfo(
        name: _str(json['name'] ?? json['batch'] ?? json['file']),
        batch: _str(json['batch'] ?? json['name']),
        createdAt: _str(json['created_at'] ?? json['at'] ?? json['time']),
        verified: _asBoolOrNull(json['verified']),
        validManifest: _asBoolOrNull(json['valid_manifest'] ?? json['ok']),
        sizeBytes: _asInt(json['size_bytes']),
        uploadsFiles: _asIntOrNull(
          json['uploads_files'] ?? json['uploads_file_count'],
        ),
        uploadsBytes: _asIntOrNull(
          json['uploads_bytes'] ?? json['uploads_total_bytes'],
        ),
        path: _str(json['path'] ?? json['dir']),
      );
}

class ServerBackupAttempt {
  const ServerBackupAttempt({
    this.status = '',
    this.at = '',
    this.successAt = '',
    this.error = '',
    this.successCount,
    this.errorCount,
  });

  final String status;
  final String at;
  final String successAt;
  final String error;
  final int? successCount;
  final int? errorCount;

  factory ServerBackupAttempt.fromJson(Map<String, dynamic> json) =>
      ServerBackupAttempt(
        status: _str(json['status']),
        at: _str(json['at'] ?? json['last_run_at']),
        successAt: _str(json['success_at'] ?? json['last_success_at']),
        error: _str(json['error'] ?? json['last_error']),
        successCount: _asIntOrNull(json['success_count']),
        errorCount: _asIntOrNull(json['error_count']),
      );
}

class ServerBackupStatus {
  const ServerBackupStatus({
    this.timezone = 'Asia/Shanghai',
    this.schedule = '',
    this.nextRunAt = '',
    this.nextRunLocal = '',
    this.effectiveKeep = 7,
    this.keepSource = '',
    this.defaultKeep = 7,
    this.legacyDefaultKeep = 14,
    this.dbPath = '',
    this.uploadsDir = '',
    this.backupDir = '',
    this.count = 0,
    this.lastBackup,
    this.lastAttempt,
  });

  final String timezone;
  final String schedule;
  final String nextRunAt;
  final String nextRunLocal;
  final int effectiveKeep;
  final String keepSource;
  final int defaultKeep;
  final int legacyDefaultKeep;
  final String dbPath;
  final String uploadsDir;
  final String backupDir;
  final int count;
  final ServerBackupInfo? lastBackup;
  final ServerBackupAttempt? lastAttempt;

  /// 保留份数来源说明：override/env/legacy_env/default。
  String get keepSourceLabel {
    switch (keepSource.trim().toLowerCase()) {
      case 'override':
        return '显式配置';
      case 'env':
      case 'environment':
        return '环境变量';
      case 'legacy_env':
        return '旧环境变量（默认 14）';
      case 'config':
      case 'configured':
        return '配置';
      case 'legacy':
        return '旧配置默认 14';
      case 'default':
        return '新实例默认 7';
      case '':
        return '默认';
      default:
        return keepSource;
    }
  }

  factory ServerBackupStatus.fromJson(Map<String, dynamic> json) {
    ServerBackupInfo? last;
    final lastRaw =
        json['last_backup'] ?? json['latest_backup'] ?? json['latest'];
    if (lastRaw is Map) {
      last = ServerBackupInfo.fromJson(Map<String, dynamic>.from(lastRaw));
    }
    ServerBackupAttempt? attempt;
    final attemptRaw = json['last_attempt'] ?? json['attempt'];
    if (attemptRaw is Map) {
      attempt = ServerBackupAttempt.fromJson(
        Map<String, dynamic>.from(attemptRaw),
      );
    }
    return ServerBackupStatus(
      timezone: _str(json['timezone'] ?? json['tz'], 'Asia/Shanghai'),
      schedule: _str(json['schedule'] ?? json['cron']),
      nextRunAt: _str(json['next_run_at'] ?? json['nextRunAt']),
      nextRunLocal: _str(json['next_run_local'] ?? json['next_run_local_text']),
      effectiveKeep: _asInt(
        json['effective_keep'] ?? json['keep'] ?? json['keep_count'],
        7,
      ),
      keepSource: _str(json['keep_source'] ?? json['keepSource']),
      defaultKeep: _asInt(json['default_keep'], 7),
      legacyDefaultKeep: _asInt(json['legacy_default_keep'], 14),
      dbPath: _str(json['db_path']),
      uploadsDir: _str(json['uploads_dir']),
      backupDir: _str(json['backup_dir'] ?? json['dir']),
      count: _asInt(json['count'] ?? json['backup_count']),
      lastBackup: last,
      lastAttempt: attempt,
    );
  }
}

String formatOpsBytes(int? bytes) {
  if (bytes == null || bytes < 0) return '—';
  final b = bytes.toDouble();
  if (b < 1024) return '$bytes B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024)
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

// ---------------------------------------------------------------------------
// 服务
// ---------------------------------------------------------------------------

/// 管理员运维 API 客户端（提权/审计/诊断/意见箱/周报/实验/备份状态）。
class AdminOpsService {
  AdminOpsService({
    http.Client? client,
    AdminOpsConfigLoader? configLoader,
    String? baseUrl,
    String? apiKey,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _configLoader = baseUrl != null
           ? _fixedConfigLoader(baseUrl, apiKey ?? '')
           : (configLoader ?? _loadConfigFromPrefs);

  /// 从 AppState 现读服务器地址与访问密钥（不注入 client 时不主动关闭外部 client）。
  factory AdminOpsService.fromState(AppState state, {http.Client? client}) {
    Future<AdminOpsConfig?> loader() async => (
      baseUrl: state.serverUrl.trim().replaceAll(RegExp(r'/+$'), ''),
      apiKey: state.apiKey.trim(),
    );
    return AdminOpsService(client: client, configLoader: loader);
  }

  final http.Client _client;
  final bool _ownsClient;
  final AdminOpsConfigLoader _configLoader;
  final Duration timeout;

  void close() {
    if (_ownsClient) _client.close();
  }

  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? elevationId,
    String? confirmSecret,
  }) async {
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) {
      throw AdminOpsApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
    }
    final uri = Uri.parse('${cfg.baseUrl}$path');
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (cfg.apiKey.isNotEmpty) 'X-API-Key': cfg.apiKey,
      if (elevationId != null && elevationId.isNotEmpty)
        'X-Elevation-Id': elevationId,
    };
    try {
      switch (method) {
        case 'GET':
          return await _client.get(uri, headers: headers).timeout(timeout);
        case 'POST':
          return await _client
              .post(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout);
        case 'PUT':
          return await _client
              .put(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout);
        case 'PATCH':
          return await _client
              .patch(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout);
        case 'DELETE':
          return await _client.delete(uri, headers: headers).timeout(timeout);
        default:
          throw AdminOpsApiException(0, '不支持的请求方式');
      }
    } on TimeoutException {
      throw AdminOpsApiException(0, '请求超时，请检查服务器连接后重试');
    } on SocketException {
      throw AdminOpsApiException(0, '无法连接服务器，请检查网络后重试');
    } on http.ClientException {
      throw AdminOpsApiException(0, '网络请求失败，请检查服务器连接后重试');
    } catch (e) {
      if (e is AdminOpsApiException) rethrow;
      throw AdminOpsApiException(0, _sanitizeMessage('请求失败：$e', confirmSecret));
    }
  }

  Map<String, dynamic> _decodeJson(http.Response res) {
    if (res.bodyBytes.isEmpty) return const <String, dynamic>{};
    try {
      final raw = jsonDecode(utf8.decode(res.bodyBytes));
      if (raw is Map) return Map<String, dynamic>.from(raw);
      return <String, dynamic>{'data': raw};
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  Never _throwFor(
    http.Response res,
    Map<String, dynamic> decoded, [
    String? confirmSecret,
  ]) {
    final code = _str(decoded['error'] ?? decoded['code']);
    final msg = _str(
      decoded['message'] ?? decoded['error'] ?? decoded['detail'],
    );
    throw AdminOpsApiException(
      res.statusCode,
      _sanitizeMessage(
        msg.isNotEmpty ? msg : _defaultErrorForStatus(res.statusCode),
        confirmSecret,
      ),
      code: code,
    );
  }

  Future<Map<String, dynamic>> _json(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? elevationId,
    String? confirmSecret,
  }) async {
    final res = await _send(
      method,
      path,
      body: body,
      elevationId: elevationId,
      confirmSecret: confirmSecret,
    );
    final decoded = _decodeJson(res);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      _throwFor(res, decoded, confirmSecret);
    }
    return decoded;
  }

  Future<String> _text(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? elevationId,
  }) async {
    final res = await _send(method, path, body: body, elevationId: elevationId);
    final text = utf8.decode(res.bodyBytes, allowMalformed: true);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final decoded = _decodeJson(res);
      _throwFor(res, decoded);
    }
    return text;
  }

  // ----- 提权 -----

  /// 开启临时提权会话（二次校验：confirm_api_key 只出现在本次请求体，不保存/不记录）。
  ///
  /// 严格请求体：{reason, purpose, target_scope?, ttl_minutes?, confirm_api_key}（无 scope/target 字段）。
  Future<AdminElevationSession> startElevation({
    required String purpose,
    String targetScope = ElevationScopes.all,
    required String reason,
    required String confirmApiKey,
    int ttlMinutes = 30,
  }) async {
    final cleanReason = reason.trim();
    if (cleanReason.isEmpty) throw AdminOpsApiException(400, '请填写提权原因');
    if (confirmApiKey.trim().isEmpty)
      throw AdminOpsApiException(400, '请重新输入 API Key 完成二次校验');
    if (!ElevationPurposes.all.contains(purpose))
      throw AdminOpsApiException(400, '请选择提权用途');
    final ttl = ttlMinutes.clamp(1, 30);
    final scope = targetScope.trim().toLowerCase().isEmpty
        ? ElevationScopes.all
        : targetScope.trim().toLowerCase();
    final res = await _json(
      'POST',
      '/api/admin/elevation',
      body: <String, dynamic>{
        'reason': cleanReason,
        'purpose': purpose,
        'target_scope': scope,
        'ttl_minutes': ttl,
        'confirm_api_key': confirmApiKey.trim(),
      },
      confirmSecret: confirmApiKey.trim(),
    );
    final session = AdminElevationSession.fromResponse(
      res,
      purpose: purpose,
      targetScope: scope,
      reason: cleanReason,
      ttlMinutes: ttl,
    );
    if (session.id.isEmpty) {
      throw AdminOpsApiException(0, '服务器未返回提权会话标识');
    }
    return session;
  }

  /// 续期（再次二次校验 API Key）；未在响应中返回的元数据沿用 [current]。
  /// 严格请求体：{confirm_api_key, ttl_minutes?}；响应 {ok:true, elevation:{...}}。
  Future<AdminElevationSession> renewElevation(
    String id, {
    required String confirmApiKey,
    int ttlMinutes = 30,
    AdminElevationSession? current,
  }) async {
    if (confirmApiKey.trim().isEmpty)
      throw AdminOpsApiException(400, '请重新输入 API Key 完成二次校验');
    final ttl = ttlMinutes.clamp(1, 30);
    final res = await _json(
      'POST',
      '/api/admin/elevation/${Uri.encodeComponent(id)}/renew',
      body: <String, dynamic>{
        'confirm_api_key': confirmApiKey.trim(),
        'ttl_minutes': ttl,
      },
      confirmSecret: confirmApiKey.trim(),
    );
    final parsed = AdminElevationSession.fromResponse(
      res,
      purpose: current?.purpose ?? '',
      targetScope: current?.targetScope ?? ElevationScopes.all,
      reason: current?.reason ?? '',
      ttlMinutes: ttl,
    );
    return AdminElevationSession(
      id: parsed.id.isEmpty ? id : parsed.id,
      purpose: parsed.purpose.isEmpty
          ? (current?.purpose ?? '')
          : parsed.purpose,
      targetScope: parsed.targetScope.isEmpty
          ? (current?.targetScope ?? ElevationScopes.all)
          : parsed.targetScope,
      reason: parsed.reason.isEmpty ? (current?.reason ?? '') : parsed.reason,
      ttlMinutes: parsed.ttlMinutes,
      createdAt: current?.createdAt ?? parsed.createdAt,
      expiresAt: parsed.expiresAt,
      status: parsed.status,
    );
  }

  /// 结束会话并生成脱敏审计摘要（POST /:id/end → {ok, id, status, ended_at, summary_md}；
  /// 服务端缺失摘要时回退客户端生成的会话摘要）。
  Future<ElevationEndResult> endElevation(
    AdminElevationSession session, {
    String? elevationReason,
  }) async {
    final id = session.id;
    final res = await _json(
      'POST',
      '/api/admin/elevation/${Uri.encodeComponent(id)}/end',
      body: const <String, dynamic>{},
    );
    var markdown = _extractSummaryMarkdown(res);
    final fromServer = markdown.isNotEmpty;
    if (markdown.isEmpty) {
      markdown = _fallbackElevationMarkdown(session);
    }
    return ElevationEndResult(markdown: markdown, fromServer: fromServer);
  }

  String _extractSummaryMarkdown(Map<String, dynamic> res) {
    for (final key in const [
      'summary_md',
      'summary_markdown',
      'markdown',
      'summary',
      'audit_summary',
      'report',
    ]) {
      final raw = res[key];
      if (raw is String && raw.trim().isNotEmpty) return raw.trim();
      if (raw is Map) {
        final m = Map<String, dynamic>.from(raw);
        for (final k2 in const [
          'markdown',
          'summary_markdown',
          'summary_md',
          'text',
          'content',
        ]) {
          final s = _strOrNull(m[k2]);
          if (s != null) return s;
        }
      }
    }
    return '';
  }

  String _fallbackElevationMarkdown(AdminElevationSession s) {
    String two(int v) => v.toString().padLeft(2, '0');
    final created = s.createdAt?.toLocal();
    final expires = s.expiresAt?.toLocal();
    String t(DateTime? d) => d == null
        ? '—'
        : '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
    return [
      '# 管理员临时提权会话摘要（客户端生成）',
      '',
      '- 会话：${s.id}',
      '- 用途：${ElevationPurposes.labelOf(s.purpose)}（${s.purpose}）',
      '- 范围：${ElevationScopes.labelOf(s.targetScope)}',
      '- 原因：${s.reason.isEmpty ? '—' : s.reason}',
      '- 开始：${t(created)}',
      '- 到期：${t(expires)}（TTL ${s.ttlMinutes} 分钟）',
      '- 说明：服务端未返回审计摘要，本摘要由客户端按会话元数据生成；不含 API Key 或成员私人数据。',
    ].join('\n');
  }

  /// 立即撤销会话（DELETE /api/admin/elevation/:id → {ok, id, status:'revoked', revoked_at, summary_md}）。
  Future<ElevationEndResult> revokeElevation(String id) async {
    final res = await _json(
      'DELETE',
      '/api/admin/elevation/${Uri.encodeComponent(id)}',
    );
    final markdown = _extractSummaryMarkdown(res);
    return ElevationEndResult(
      markdown: markdown,
      fromServer: markdown.isNotEmpty,
    );
  }

  // ----- 审计 -----

  /// 审计查询：GET /api/admin/audit?from&to&module&action&limit&offset
  /// → {entries, limit, offset, count}。服务端不支持按 result 过滤（由页面本地筛选）。
  Future<AdminAuditResult> listAudit({
    String? fromIso,
    String? toIso,
    String? module,
    String? action,
    int limit = 50,
    int offset = 0,
    String? elevationId,
  }) async {
    final q = <String, String>{
      if (fromIso != null && fromIso.trim().isNotEmpty) 'from': fromIso.trim(),
      if (toIso != null && toIso.trim().isNotEmpty) 'to': toIso.trim(),
      if (module != null && module.trim().isNotEmpty) 'module': module.trim(),
      if (action != null && action.trim().isNotEmpty) 'action': action.trim(),
      'limit': '$limit',
      if (offset > 0) 'offset': '$offset',
    };
    final query = q.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final res = await _json(
      'GET',
      '/api/admin/audit?$query',
      elevationId: elevationId,
    );
    final raw = _pickList(res, const [
      'entries',
      'audit',
      'items',
      'logs',
      'records',
      'data',
    ]);
    final entries = raw
        .map(AdminAuditEntry.fromJson)
        .where(
          (e) => e.id.isNotEmpty || e.summary.isNotEmpty || e.at.isNotEmpty,
        )
        .toList(growable: false);
    return AdminAuditResult(
      entries: entries,
      total: _asIntOrNull(res['total'] ?? res['count']),
      hasMore: _asBool(res['has_more'] ?? res['hasMore']),
    );
  }

  /// 导出审计（需要有效的用途为 audit 的提权会话；自动带 X-Elevation-Id）。
  ///
  /// 契约：GET /api/admin/audit/export?from&to&module&action&format=md|json。
  /// format=md 默认，返回纯文本 Markdown（不 jsonDecode）；format=json 返回 JSON 对象。
  Future<String> exportAudit({
    required String format,
    required String elevationId,
    String? fromIso,
    String? toIso,
    String? module,
    String? action,
  }) async {
    if (elevationId.trim().isEmpty) {
      throw AdminOpsApiException(403, '导出审计需要先开启用途为「审计」的临时提权');
    }
    final fmt = format.trim().toLowerCase() == 'json' ? 'json' : 'md';
    final q = <String, String>{
      'format': fmt,
      if (fromIso != null && fromIso.trim().isNotEmpty) 'from': fromIso.trim(),
      if (toIso != null && toIso.trim().isNotEmpty) 'to': toIso.trim(),
      if (module != null && module.trim().isNotEmpty) 'module': module.trim(),
      if (action != null && action.trim().isNotEmpty) 'action': action.trim(),
    };
    final query = q.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final raw = await _text(
      'GET',
      '/api/admin/audit/export?$query',
      elevationId: elevationId,
    );
    if (fmt == 'json') {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final m = Map<String, dynamic>.from(decoded);
          return const JsonEncoder.withIndent('  ').convert(m);
        }
        if (decoded is List)
          return const JsonEncoder.withIndent('  ').convert(decoded);
      } catch (_) {
        // 非 JSON 时原样返回
      }
      return raw;
    }
    // md：服务端返回纯文本 Markdown，不做 JSON 解码。
    return raw;
  }

  // ----- 诊断 -----

  /// 获取管理员诊断快照：先 `/api/diagnostics/health`，再合并 `/api/admin/overview` 附加字段。
  /// 旧服务端 404/403 时优雅降级（两个都失败才抛出首个错误）。
  Future<AdminDiagnosticsSnapshot> fetchDiagnostics({
    String? elevationId,
  }) async {
    AdminDiagnosticsSnapshot? snap;
    AdminOpsApiException? firstError;
    try {
      final health = await _json(
        'GET',
        '/api/diagnostics/health',
        elevationId: elevationId,
      );
      snap = AdminDiagnosticsSnapshot.fromHealthJson(health);
    } on AdminOpsApiException catch (e) {
      firstError = e;
    }
    try {
      final overview = await _json(
        'GET',
        '/api/admin/overview',
        elevationId: elevationId,
      );
      final add = AdminDiagnosticsSnapshot.fromOverviewJson(overview);
      snap = snap == null ? add : snap.mergedWith(add);
    } on AdminOpsApiException catch (e) {
      firstError ??= e;
    }
    if (snap == null) {
      throw firstError ?? AdminOpsApiException(0, '无法获取管理员诊断数据');
    }
    return snap;
  }

  /// AI 只读诊断问答（需要有效的用途为 diagnostics 的提权会话；带 X-Elevation-Id）。
  /// 严格请求体：{question, useAi?}（useAi 仅显式 true 时发送）。
  Future<AdminDiagnosticAnswer> askDiagnostics({
    required String question,
    required String elevationId,
    bool useAi = false,
  }) async {
    final q = question.trim();
    if (q.isEmpty) throw AdminOpsApiException(400, '请先输入要询问的问题');
    if (elevationId.trim().isEmpty) {
      throw AdminOpsApiException(403, 'AI 诊断需要先开启用途为「诊断」的临时提权');
    }
    // 方案 §6.2：带 useAi 的诊断问答会进入云端大模型；在最终请求体之前检查敏感内容，
    // 命中则直接拒绝（不发起请求），并脱敏取件码/手机号。拦截只影响 AI 问答，不影响
    // 常规诊断及其他提权操作。
    final guard = checkClientOutboundBoundary(q);
    if (guard.blocked) {
      throw AdminOpsApiException(
        422,
        guard.reason ?? '问题包含受限内容，不会发送给云端模型；已拦截。',
        code: guard.reasonCode ?? '',
      );
    }
    final safeQuestion = scrubClientPickupCredentials(q);
    final res = await _json(
      'POST',
      '/api/admin/diagnostics/ask',
      body: <String, dynamic>{
        'question': safeQuestion,
        if (useAi) 'useAi': true,
      },
      elevationId: elevationId,
    );
    return AdminDiagnosticAnswer.fromJson(res, question: q);
  }

  // ----- 家庭意见箱 -----

  /// 提交意见到家庭意见箱（POST /api/feedback，strict 白名单：category/text/page/action/app_version）。
  Future<FamilyFeedbackItem> submitFamilyFeedback({
    required String category,
    required String text,
    String page = '',
    String action = '',
    String appVersion = '',
  }) async {
    final cleanText = text.trim();
    if (cleanText.isEmpty) throw AdminOpsApiException(400, '请填写意见内容');
    final code = FamilyFeedbackCategories.codeOf(category);
    final res = await _json(
      'POST',
      '/api/feedback',
      body: <String, dynamic>{
        'category': code,
        'text': cleanText,
        if (page.trim().isNotEmpty) 'page': page.trim(),
        if (action.trim().isNotEmpty) 'action': action.trim(),
        if (appVersion.trim().isNotEmpty) 'app_version': appVersion.trim(),
      },
    );
    final raw = res['item'] is Map
        ? _mapOf(res['item'])
        : res['feedback'] is Map
        ? _mapOf(res['feedback'])
        : res;
    return FamilyFeedbackItem.fromJson({
      ...raw,
      'id': raw['id'] ?? res['id'] ?? res['feedback_id'] ?? '',
      'category': raw['category'] ?? code,
      'text': raw['text'] ?? cleanText,
      'status': raw['status'] ?? FamilyFeedbackStatuses.open,
      'created_at': raw['created_at'] ?? '',
    });
  }

  /// 意见箱列表：GET /api/feedback?category&status&all=1 → {scope:'own'|'all', feedback:[...]}。
  /// 管理员传 [all] = true 查看全部；普通成员服务端始终只返回本人反馈。
  Future<List<FamilyFeedbackItem>> listFamilyFeedback({
    String? category,
    String? status,
    bool all = false,
  }) async {
    final q = <String, String>{
      if (category != null && category.trim().isNotEmpty)
        'category': FamilyFeedbackCategories.codeOf(category),
      if (status != null && status.trim().isNotEmpty)
        'status': FamilyFeedbackStatuses.codeOf(status),
      if (all) 'all': '1',
    };
    final query = q.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final path = query.isEmpty ? '/api/feedback' : '/api/feedback?$query';
    final res = await _json('GET', path);
    final raw = _pickList(res, const [
      'feedback',
      'items',
      'list',
      'submissions',
      'entries',
      'data',
    ]);
    return raw
        .map(FamilyFeedbackItem.fromJson)
        .where((e) => e.id.isNotEmpty || e.text.isNotEmpty)
        .toList(growable: false);
  }

  /// 管理员更新意见状态（PATCH /api/feedback/:id，strict 仅 {status}；不接受备注字段）。
  Future<FamilyFeedbackItem?> updateFamilyFeedback(
    String id, {
    required String status,
  }) async {
    if (id.trim().isEmpty) throw AdminOpsApiException(400, '缺少意见标识');
    final code = FamilyFeedbackStatuses.codeOf(status);
    final res = await _json(
      'PATCH',
      '/api/feedback/${Uri.encodeComponent(id)}',
      body: <String, dynamic>{'status': code},
    );
    final raw = res['item'] is Map
        ? _mapOf(res['item'])
        : res['feedback'] is Map
        ? _mapOf(res['feedback'])
        : res;
    if (raw.isEmpty) return null;
    final item = FamilyFeedbackItem.fromJson({...raw, 'id': raw['id'] ?? id});
    return item.id.isEmpty &&
            item.status == FamilyFeedbackStatuses.open &&
            item.text.isEmpty
        ? null
        : item;
  }

  // ----- 每周维护报告 -----

  /// GET /api/admin/maintenance/weekly → {settings:{paused, updated_by, updated_at}, reports:[views]}。
  Future<WeeklyMaintenanceList> listWeeklyReports() async {
    final res = await _json('GET', '/api/admin/maintenance/weekly');
    final raw = _pickList(res, const [
      'reports',
      'items',
      'weekly',
      'list',
      'data',
    ]);
    final reports = raw
        .map(WeeklyMaintenanceReport.fromJson)
        .where(
          (r) => r.id.isNotEmpty || r.createdAt.isNotEmpty || r.stats != null,
        )
        .toList(growable: false);
    final settings = _mapOf(res['settings']);
    final pausedRaw =
        settings['paused'] ??
        res['paused'] ??
        res['is_paused'] ??
        res['schedule_paused'] ??
        res['weekly_paused'];
    var paused = _asBool(pausedRaw);
    if (pausedRaw == null) {
      if (settings['enabled'] != null) {
        paused = !_asBool(settings['enabled'], true);
      } else if (res['enabled'] != null) {
        paused = !_asBool(res['enabled'], true);
      }
    }
    return WeeklyMaintenanceList(
      reports: reports,
      paused: paused,
      nextRunAt: _str(
        settings['next_run_at'] ?? res['next_run_at'] ?? res['nextRunAt'],
      ),
      timezone: _str(
        settings['timezone'] ?? res['timezone'] ?? res['tz'],
        'Asia/Shanghai',
      ),
    );
  }

  /// POST /api/admin/maintenance/weekly/run，strict 请求体 {week_start?, useAi?}。
  /// useAi=true 必须带用途 weekly 的 X-Elevation-Id（target=weekly）。
  Future<WeeklyMaintenanceReport?> generateWeeklyReport({
    bool useAi = false,
    String? elevationId,
  }) async {
    final elev = (elevationId ?? '').trim();
    if (useAi && elev.isEmpty) {
      throw AdminOpsApiException(403, 'AI 分析需要先开启用途为「每周维护报告」的临时提权');
    }
    final res = await _json(
      'POST',
      '/api/admin/maintenance/weekly/run',
      body: <String, dynamic>{'useAi': useAi},
      elevationId: useAi ? elev : null,
    );
    final raw = res['report'] is Map
        ? _mapOf(res['report'])
        : res['weekly'] is Map
        ? _mapOf(res['weekly'])
        : res;
    if (raw.isEmpty) return null;
    final report = WeeklyMaintenanceReport.fromJson({
      ...raw,
      if (raw['stats'] == null && res['stats'] is Map) 'stats': res['stats'],
      if (raw['ai'] == null && res['ai'] is Map) 'ai': res['ai'],
      if (raw['sufficient'] == null && res['sufficient'] != null)
        'sufficient': res['sufficient'],
      if (raw['ai_error'] == null && res['ai_error'] != null)
        'ai_error': res['ai_error'],
    });
    return report;
  }

  /// 人工审阅：POST /api/admin/maintenance/weekly/:id/review，strict {status?:'draft'|'reviewed', notes?}。
  Future<WeeklyMaintenanceReport?> updateWeeklyReport(
    String id, {
    String? reviewStatus,
    String? reviewNote,
  }) async {
    final body = <String, dynamic>{
      if (reviewStatus != null)
        'status': reviewStatus.trim().toLowerCase() == 'reviewed'
            ? 'reviewed'
            : 'draft',
      if (reviewNote != null)
        'notes': reviewNote.trim().isEmpty ? null : reviewNote.trim(),
    };
    final res = await _json(
      'POST',
      '/api/admin/maintenance/weekly/${Uri.encodeComponent(id)}/review',
      body: body,
    );
    final raw = res['report'] is Map ? _mapOf(res['report']) : res;
    if (raw.isEmpty) return null;
    return WeeklyMaintenanceReport.fromJson({...raw, 'id': raw['id'] ?? id});
  }

  /// 暂停/恢复每周维护的 AI 分析：PATCH /api/admin/maintenance/weekly/settings {paused}。
  Future<bool> setWeeklyPaused(bool paused) async {
    final res = await _json(
      'PATCH',
      '/api/admin/maintenance/weekly/settings',
      body: <String, dynamic>{'paused': paused},
    );
    final settings = _mapOf(res['settings']);
    final raw =
        settings['paused'] ??
        res['paused'] ??
        res['is_paused'] ??
        res['schedule_paused'];
    if (raw != null) return _asBool(raw);
    if (res['enabled'] != null) return !_asBool(res['enabled'], true);
    return paused;
  }

  /// 导出周报：GET /api/admin/maintenance/weekly/:id/export?format=md|json。
  /// md 返回纯文本 Markdown（不 jsonDecode）；json 返回 {report, exported_at}。
  Future<String> exportWeeklyReport(String id, {String format = 'md'}) async {
    if (id.trim().isEmpty) throw AdminOpsApiException(400, '缺少周报标识');
    final fmt = format.trim().toLowerCase() == 'json' ? 'json' : 'md';
    final raw = await _text(
      'GET',
      '/api/admin/maintenance/weekly/${Uri.encodeComponent(id)}/export?format=$fmt',
    );
    if (fmt == 'json') {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return const JsonEncoder.withIndent('  ')
              .convert(Map<String, dynamic>.from(decoded));
        }
        if (decoded is List)
          return const JsonEncoder.withIndent('  ').convert(decoded);
      } catch (_) {
        // 非 JSON 时原样返回
      }
      return raw;
    }
    return raw;
  }

  // ----- 功能实验范围 -----

  /// GET /api/features/experiments → {member_id, role, features:[ids], effective:{id:bool},
  /// config?:[{feature_id, configured, default_enabled, scope, member_ids, updated_by, updated_at}], note}。
  Future<List<FeatureExperiment>> listExperiments() async {
    final res = await _json('GET', '/api/features/experiments');
    final out = <FeatureExperiment>[];
    final effectiveRaw = _mapOf(res['effective']);
    final effectiveMap = <String, bool?>{
      for (final entry in effectiveRaw.entries)
        entry.key: _asBoolOrNull(entry.value),
    };
    final config = res['config'];
    if (config is List) {
      for (final e in config) {
        if (e is Map) {
          final m = Map<String, dynamic>.from(e);
          final id = _str(
            m['id'] ?? m['feature_id'] ?? m['key'] ?? m['feature'],
          );
          final exp = FeatureExperiment.fromJson(
            m,
            effectiveEnabled: effectiveMap[id],
            hasConfig: true,
          );
          if (exp.id.isNotEmpty) out.add(exp);
        }
      }
    }
    final featuresRaw = res['features'];
    if (featuresRaw is List) {
      final existing = out.map((e) => e.id).toSet();
      for (final f in featuresRaw) {
        if (f is String && f.trim().isNotEmpty) {
          final id = f.trim();
          if (existing.contains(id)) continue;
          final eff = effectiveMap[id];
          out.add(
            FeatureExperiment(
              id: id,
              scope: eff == null ? '' : (eff ? 'family' : 'off'),
              configured: false,
              defaultEnabled: null,
              effectiveEnabled: eff,
              scopeKnown: eff != null,
              hasConfig: false,
            ),
          );
          existing.add(id);
        } else if (f is Map) {
          final m = Map<String, dynamic>.from(f);
          final id = _str(
            m['id'] ?? m['feature_id'] ?? m['key'] ?? m['feature'],
          );
          final exp = FeatureExperiment.fromJson(
            m,
            effectiveEnabled: effectiveMap[id],
            hasConfig: true,
          );
          if (exp.id.isNotEmpty && !existing.contains(exp.id)) {
            out.add(exp);
            existing.add(exp.id);
          }
        }
      }
    }
    if (out.isEmpty) {
      // 兼容旧服务端：experiments 列表 / 映射，或仅含 effective 映射
      final container = res['experiments'] ?? res['items'] ?? res['data'];
      if (container is List) {
        for (final e in container) {
          if (e is Map) {
            final m = Map<String, dynamic>.from(e);
            final id = _str(
              m['id'] ?? m['feature_id'] ?? m['key'] ?? m['feature'],
            );
            final exp = FeatureExperiment.fromJson(
              m,
              effectiveEnabled: effectiveMap[id],
              hasConfig: true,
            );
            if (exp.id.isNotEmpty) out.add(exp);
          } else if (e is String && e.trim().isNotEmpty) {
            final id = e.trim();
            final eff = effectiveMap[id];
            out.add(
              FeatureExperiment(
                id: id,
                scope: eff == null ? '' : (eff ? 'family' : 'off'),
                configured: false,
                effectiveEnabled: eff,
                scopeKnown: eff != null,
                hasConfig: false,
              ),
            );
          }
        }
      } else if (container is Map) {
        Map<String, dynamic>.from(container).forEach((id, v) {
          if (v is Map) {
            out.add(
              FeatureExperiment.fromJson(
                Map<String, dynamic>.from(v),
                fallbackId: id,
                effectiveEnabled: effectiveMap[id],
                hasConfig: true,
              ),
            );
          } else if (v is String) {
            final parsed = FeatureExperiment.normalizeScopeOrNull(v);
            out.add(
              FeatureExperiment(
                id: id,
                scope: parsed ?? '',
                effectiveEnabled: effectiveMap[id],
                scopeKnown: parsed != null,
                hasConfig: true,
              ),
            );
          }
        });
      } else if (effectiveMap.isNotEmpty) {
        effectiveMap.forEach((id, eff) {
          out.add(
            FeatureExperiment(
              id: id,
              scope: eff == null ? '' : (eff ? 'family' : 'off'),
              configured: false,
              effectiveEnabled: eff,
              scopeKnown: eff != null,
              hasConfig: false,
            ),
          );
        });
      }
    }
    return out;
  }

  /// 更新功能实验范围：PUT /api/admin/features/:id/experiment，
  /// strict 请求体 {scope: off|self|selected|family, member_ids?（仅 selected 时携带）}。
  Future<FeatureExperiment> updateExperiment(
    String featureId, {
    required String scope,
    List<String> memberIds = const <String>[],
  }) async {
    if (featureId.trim().isEmpty) throw AdminOpsApiException(400, '缺少功能标识');
    final normalized = FeatureExperiment.normalizeScopeOrNull(scope);
    if (normalized == null) {
      throw AdminOpsApiException(400, '无效的实验范围：$scope');
    }
    if (normalized == 'selected' && memberIds.isEmpty) {
      throw AdminOpsApiException(400, 'scope=selected 时至少选择一个家庭成员');
    }
    final body = <String, dynamic>{
      'scope': normalized,
      if (normalized == 'selected') 'member_ids': memberIds,
    };
    final res = await _json(
      'PUT',
      '/api/admin/features/${Uri.encodeComponent(featureId)}/experiment',
      body: body,
    );
    final raw = res['experiment'] is Map
        ? _mapOf(res['experiment'])
        : res['feature'] is Map
        ? _mapOf(res['feature'])
        : res;
    return FeatureExperiment.fromJson({
      ...raw,
      'configured': true,
      'scope': raw['scope'] ?? normalized,
      if (raw['member_ids'] == null && normalized == 'selected')
        'member_ids': body['member_ids'],
    }, fallbackId: featureId);
  }

  // ----- 服务端备份状态 -----

  Future<ServerBackupStatus> getServerBackupStatus() async {
    final res = await _json('GET', '/api/admin/backup');
    final raw = res['backup'] is Map ? _mapOf(res['backup']) : res;
    return ServerBackupStatus.fromJson(raw);
  }
}

/// 本地导出目录写入（审计导出 / 周报 Markdown；仅由用户主动触发）。
class AdminOpsExport {
  const AdminOpsExport._();

  static Future<File> saveTextFile(
    String fileName,
    String content, {
    String? directory,
  }) async {
    var dirPath = (directory ?? '').trim();
    if (dirPath.isEmpty) {
      Directory? base;
      try {
        base = await getApplicationDocumentsDirectory();
      } catch (_) {
        base = null;
      }
      base ??= Directory.systemTemp;
      dirPath = '${base.path}${Platform.pathSeparator}LifeOSExports';
    }
    final dir = Directory(dirPath);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final sep = Platform.pathSeparator;
    final safeName = fileName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    var file = File('${dir.path}$sep$safeName');
    if (file.existsSync()) {
      final dot = safeName.lastIndexOf('.');
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final next = dot > 0
          ? '${safeName.substring(0, dot)}_$stamp${safeName.substring(dot)}'
          : '${safeName}_$stamp';
      file = File('${dir.path}$sep$next');
    }
    file.writeAsStringSync(content, flush: true);
    return file;
  }
}
