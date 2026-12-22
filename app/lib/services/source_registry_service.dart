// §10.2 S1–S4 客户端来源注册表服务：信息源 CRUD/试抓/导入/启停、垂类适配器、
// 集成状态（Miniflux/FreshRSS/Folo）、授权导入（校园/教务/车票）与今日简报核验字段。
//
// 服务端契约（`server/src/routes/sources.ts`、`routes/import.ts`、`routes/briefings.ts`）：
//   成员只读：
//     GET  /api/sources                         → { sources, vertical, integrations }
//     GET  /api/sources/vertical                → { sources: VerticalSourceMeta[] }
//   管理员（/api/admin/sources* 非管理员 403）：
//     GET    /api/admin/sources?include_disabled=1[&include_deleted=1&kind=]
//                                              → { sources, integrations }
//     GET    /api/admin/sources/integrations    → { integrations }
//     POST   /api/admin/sources                 → 201 { source } | 409 duplicate_source
//     PUT    /api/admin/sources/:id             → { source }
//     DELETE /api/admin/sources/:id             → { ok, id }
//     POST   /api/admin/sources/:id/enable      → { source }
//     POST   /api/admin/sources/:id/disable     → { source }
//     POST   /api/admin/sources/:id/test        → SourceFetchResult + { sample, source }
//     POST   /api/admin/sources/:id/refresh     → SourceFetchResult + { source }
//     POST   /api/admin/sources/import          → ImportSourcesResult（dry_run 预览）
//     POST   /api/admin/sources/vertical/:id/test → VerticalFetchResult
//   成员：
//     POST   /api/import/authorized             → 预览（默认）或 confirm=true 确认写入
//     GET    /api/briefings/today               → 简报（ai_deals 带 claim_status/claimable）
//
// 设计要点：
//   - 纯 API service（不 import Flutter）；可注入 `http.Client`（测试用 MockClient）；
//   - baseUrl/apiKey 可由 construct 传入，也可 fromState / fromPrefs 读取；
//   - 响应解析全部容错：字段缺失给空集合/默认值；旧服务端 404 由页面转成空态提示；
//   - 不发送任何集成令牌：集成凭据仅由服务端环境变量维护。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart' show ApiException, apiExceptionFromResponse;
import 'app_state.dart';

/// 来源类型（与 `server/src/lib/source-registry.ts` 的 SOURCE_KINDS 一致）。
const List<String> kSourceKinds = <String>[
  'rss',
  'rsshub',
  'searxng',
  'deals',
  'official',
  'vertical',
  'integration',
  'hotlist',
];

const Map<String, String> kSourceKindLabels = <String, String>{
  'rss': 'RSS 订阅',
  'rsshub': 'RSSHub',
  'searxng': 'SearXNG 搜索',
  'deals': '优惠订阅',
  'official': '官方发布',
  'vertical': '垂类来源',
  'integration': '集成（Miniflux / FreshRSS / Folo）',
  'hotlist': '热榜兜底',
};

String sourceKindLabel(String? kind) {
  final k = (kind ?? '').trim();
  if (k.isEmpty) return '其他';
  return kSourceKindLabels[k] ?? k;
}

/// 垂类来源授权方式 → 中文标签。
const Map<String, String> kVerticalAuthorizationLabels = <String, String>{
  'public': '公开来源（免授权）',
  'env_key': '服务端密钥（环境变量）',
  'authorized_account': '需授权账号',
  'manual': '未授权 · 仅手工记录',
};

/// 垂类来源核实/状态 → 中文标签。
const Map<String, String> kVerticalVerificationLabels = <String, String>{
  'verified': '已核实',
  'unverified': '未核实',
  'manual_only': '未授权 · 仅手工记录',
  'disabled': '已停用',
};

const Map<String, String> kVerticalStatusLabels = <String, String>{
  'available': '可用',
  'degraded_capable': '可用（可降级）',
  'unverified': '未核实',
  'manual_only': '未授权 · 仅手工记录',
  'disabled': '已停用',
};

String verticalAuthorizationLabel(String? auth) {
  final k = (auth ?? '').trim();
  if (k.isEmpty) return '未授权 · 仅手工记录';
  return kVerticalAuthorizationLabels[k] ?? k;
}

String verticalVerificationLabel(String? v) {
  final k = (v ?? '').trim();
  if (k.isEmpty) return '未核实';
  return kVerticalVerificationLabels[k] ?? k;
}

String verticalStatusLabel(String? s) {
  final k = (s ?? '').trim();
  if (k.isEmpty) return '未知';
  return kVerticalStatusLabels[k] ?? k;
}

/// AI 资讯/额度核验状态（claim_status）→ 中文标签。
const Map<String, String> kClaimStatusLabels = <String, String>{
  'verified': '已核实',
  'unverified': '未核实',
  'expired': '已过期',
  'unknown': '未知',
};

String claimStatusLabel(String? s) {
  final k = (s ?? '').trim();
  if (k.isEmpty) return '未核实';
  return kClaimStatusLabels[k] ?? k;
}

/// 集成提供方 → 展示名。
String integrationProviderLabel(String? provider) {
  switch ((provider ?? '').trim().toLowerCase()) {
    case 'miniflux':
      return 'Miniflux';
    case 'freshrss':
      return 'FreshRSS';
    case 'folo':
      return 'Folo';
    default:
      return (provider ?? '').trim().isEmpty ? '集成' : provider!.trim();
  }
}

/// 授权导入目标资源 → 中文标签。
const Map<String, String> kAuthorizedImportTargetLabels = <String, String>{
  'trips': '行程',
  'courses': '课程',
  'exams': '考试',
  'todos': '待办',
};

String authorizedImportTargetLabel(String? target) =>
    kAuthorizedImportTargetLabels[(target ?? '').trim()] ??
    (target ?? '').trim();

/// 授权导入类型选项（与服务端 `kind` 枚举一致）。
const Map<String, String> kAuthorizedImportKindLabels = <String, String>{
  'auto': '自动识别',
  'train_ticket': '车票/行程',
  'course': '课程',
  'exam': '考试',
  'todo': '待办',
  'trip': '出行',
};

/// 授权导入来源选项（与服务端 `source` 枚举一致）。
const Map<String, String> kAuthorizedImportSourceLabels = <String, String>{
  'text': '粘贴文本',
  'email': '邮件文本',
  'screenshot': '截图识别文本',
};

bool _boolFrom(dynamic v, {bool fallback = false}) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
  }
  return fallback;
}

int _intFrom(dynamic v, {int fallback = 0}) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

String? _strOrNull(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

Map<String, dynamic> _asMap(dynamic raw) {
  if (raw is Map) return raw.map((k, v) => MapEntry(k.toString(), v));
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _asMapList(dynamic raw) {
  if (raw is! List) return const <Map<String, dynamic>>[];
  return raw.whereType<Map>().map(_asMap).toList(growable: false);
}

/// 来源注册表条目（对应服务端 `SourcePublic`）。
class SourceEntry {
  const SourceEntry({
    required this.id,
    required this.kind,
    required this.name,
    this.url,
    this.category,
    this.enabled = true,
    this.priority = 0,
    this.refreshIntervalMin = 60,
    this.cacheTtlMin = 30,
    this.requiresAuth = false,
    this.costNote,
    this.expireAt,
    this.expired = false,
    this.lastFetchAt,
    this.lastStatus,
    this.lastError,
    this.lastItemCount = 0,
    this.lastGoodAt,
    this.consecutiveFailures = 0,
    this.config,
    this.createdAt = '',
    this.updatedAt = '',
    this.deletedAt,
  });

  final String id;
  final String kind;
  final String name;
  final String? url;
  final String? category;
  final bool enabled;
  final int priority;
  final int refreshIntervalMin;
  final int cacheTtlMin;
  final bool requiresAuth;
  final String? costNote;
  final String? expireAt;

  /// 服务端计算的过期标记（expire_at 早于今天）。
  final bool expired;
  final String? lastFetchAt;
  final String? lastStatus;
  final String? lastError;
  final int lastItemCount;
  final String? lastGoodAt;
  final int consecutiveFailures;
  final Map<String, dynamic>? config;
  final String createdAt;
  final String updatedAt;
  final String? deletedAt;

  bool get isFailed =>
      lastStatus == 'failed' || consecutiveFailures > 0 || lastError != null;

  bool get isExpired {
    if (expired) return true;
    final exp = expireAt;
    if (exp == null || exp.isEmpty) return false;
    final today = DateTime.now().toUtc().add(const Duration(hours: 8));
    final ymd =
        '${today.year.toString().padLeft(4, '0')}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
    return exp.compareTo(ymd) < 0;
  }

  factory SourceEntry.fromJson(Map<String, dynamic> json) {
    final rawConfig = json['config'];
    return SourceEntry(
      id: (json['id'] ?? '').toString(),
      kind: (json['kind'] ?? 'rss').toString(),
      name: (json['name'] ?? '').toString(),
      url: _strOrNull(json['url']),
      category: _strOrNull(json['category']),
      enabled: _boolFrom(json['enabled'], fallback: true),
      priority: _intFrom(json['priority']),
      refreshIntervalMin: _intFrom(json['refresh_interval_min'], fallback: 60),
      cacheTtlMin: _intFrom(json['cache_ttl_min'], fallback: 30),
      requiresAuth: _boolFrom(json['requires_auth'], fallback: false),
      costNote: _strOrNull(json['cost_note']),
      expireAt: _strOrNull(json['expire_at']),
      expired: _boolFrom(json['expired'], fallback: false),
      lastFetchAt: _strOrNull(json['last_fetch_at']),
      lastStatus: _strOrNull(json['last_status']),
      lastError: _strOrNull(json['last_error']),
      lastItemCount: _intFrom(json['last_item_count']),
      lastGoodAt: _strOrNull(json['last_good_at']),
      consecutiveFailures: _intFrom(json['consecutive_failures']),
      config: rawConfig is Map ? _asMap(rawConfig) : null,
      createdAt: (json['created_at'] ?? '').toString(),
      updatedAt: (json['updated_at'] ?? '').toString(),
      deletedAt: _strOrNull(json['deleted_at']),
    );
  }
}

/// 新增/编辑来源表单载荷（与 `sourceBodySchema` 字段一致）。
class SourceDraft {
  const SourceDraft({
    required this.kind,
    required this.name,
    this.url,
    this.category,
    this.enabled = true,
    this.priority = 0,
    this.refreshIntervalMin = 60,
    this.cacheTtlMin = 30,
    this.requiresAuth = false,
    this.costNote,
    this.expireAt,
  });

  final String kind;
  final String name;
  final String? url;
  final String? category;
  final bool enabled;
  final int priority;
  final int refreshIntervalMin;
  final int cacheTtlMin;
  final bool requiresAuth;
  final String? costNote;
  final String? expireAt;

  factory SourceDraft.fromEntry(SourceEntry e) => SourceDraft(
    kind: e.kind,
    name: e.name,
    url: e.url,
    category: e.category,
    enabled: e.enabled,
    priority: e.priority,
    refreshIntervalMin: e.refreshIntervalMin,
    cacheTtlMin: e.cacheTtlMin,
    requiresAuth: e.requiresAuth,
    costNote: e.costNote,
    expireAt: e.expireAt,
  );

  Map<String, dynamic> toJson() {
    String? blankToNull(String? v) {
      final t = v?.trim() ?? '';
      return t.isEmpty ? null : t;
    }

    return <String, dynamic>{
      'kind': kind,
      'name': name.trim(),
      'url': blankToNull(url),
      'category': blankToNull(category),
      'enabled': enabled,
      'priority': priority,
      'refresh_interval_min': refreshIntervalMin,
      'cache_ttl_min': cacheTtlMin,
      'requires_auth': requiresAuth,
      'cost_note': blankToNull(costNote),
      'expire_at': blankToNull(expireAt),
    };
  }
}

/// 垂类来源元数据（对应服务端 `VerticalSourceMeta`）。
class VerticalSourceMeta {
  const VerticalSourceMeta({
    required this.id,
    required this.name,
    this.category = '',
    this.provider = '',
    this.module = '',
    this.authorization = '',
    this.costNote = '',
    this.refreshIntervalMin = 0,
    this.cacheTtlMin = 0,
    this.expirePolicy = '',
    this.configured = false,
    this.verified = false,
    this.verificationStatus = '',
    this.status = '',
    this.note = '',
  });

  final String id;
  final String name;
  final String category;
  final String provider;
  final String module;
  final String authorization;
  final String costNote;
  final int refreshIntervalMin;
  final int cacheTtlMin;
  final String expirePolicy;
  final bool configured;
  final bool verified;
  final String verificationStatus;
  final String status;
  final String note;

  /// 未授权/仅手工记录（不得展示编造数据）。
  bool get manualOnly =>
      authorization == 'manual' ||
      verificationStatus == 'manual_only' ||
      status == 'manual_only';

  factory VerticalSourceMeta.fromJson(Map<String, dynamic> json) =>
      VerticalSourceMeta(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        category: (json['category'] ?? '').toString(),
        provider: (json['provider'] ?? '').toString(),
        module: (json['module'] ?? '').toString(),
        authorization: (json['authorization'] ?? '').toString(),
        costNote: (json['cost_note'] ?? '').toString(),
        refreshIntervalMin: _intFrom(json['refresh_interval_min']),
        cacheTtlMin: _intFrom(json['cache_ttl_min']),
        expirePolicy: (json['expire_policy'] ?? '').toString(),
        configured: _boolFrom(json['configured']),
        verified: _boolFrom(json['verified']),
        verificationStatus: (json['verification_status'] ?? '').toString(),
        status: (json['status'] ?? '').toString(),
        note: (json['note'] ?? '').toString(),
      );
}

/// 集成提供方状态（只读；凭据由服务端环境变量维护）。
class IntegrationStatus {
  const IntegrationStatus({
    required this.provider,
    this.configured = false,
    this.enabled = false,
    this.note = '',
  });

  final String provider;
  final bool configured;
  final bool enabled;
  final String note;

  factory IntegrationStatus.fromJson(Map<String, dynamic> json) =>
      IntegrationStatus(
        provider: (json['provider'] ?? '').toString(),
        configured: _boolFrom(json['configured']),
        enabled: _boolFrom(json['enabled']),
        note: (json['note'] ?? '').toString(),
      );
}

/// 来源试抓/刷新后的单条预览。
class SourceItemPreview {
  const SourceItemPreview({
    required this.title,
    this.link,
    this.source = '',
    this.publishedAt,
    this.summary = '',
  });

  final String title;
  final String? link;
  final String source;
  final String? publishedAt;
  final String summary;

  factory SourceItemPreview.fromJson(Map<String, dynamic> json) =>
      SourceItemPreview(
        title: (json['title'] ?? '').toString(),
        link: _strOrNull(json['link'] ?? json['url']),
        source: (json['source'] ?? '').toString(),
        publishedAt: _strOrNull(json['published_at']),
        summary: (json['summary'] ?? '').toString(),
      );
}

/// 试抓/刷新结果（对应服务端 `SourceFetchResult` + sample/source）。
class SourceTestResult {
  const SourceTestResult({
    required this.sourceId,
    required this.sourceName,
    required this.ok,
    required this.skipped,
    required this.status,
    this.items = const <SourceItemPreview>[],
    this.sample = const <SourceItemPreview>[],
    this.stale = false,
    this.fromCache = false,
    this.cachedAt,
    this.elapsedMs = 0,
    this.fetchedAt = '',
    this.error,
    this.alerted = false,
    this.source,
  });

  final String sourceId;
  final String sourceName;
  final bool ok;
  final bool skipped;

  /// ok / failed / skipped / disabled。
  final String status;
  final List<SourceItemPreview> items;
  final List<SourceItemPreview> sample;
  final bool stale;
  final bool fromCache;
  final String? cachedAt;
  final int elapsedMs;
  final String fetchedAt;
  final String? error;
  final bool alerted;

  /// 试抓后服务端回传的更新后来源。
  final SourceEntry? source;

  factory SourceTestResult.fromJson(Map<String, dynamic> json) {
    final rawItems = _asMapList(json['items'])
        .map(SourceItemPreview.fromJson)
        .toList(growable: false);
    final rawSample = _asMapList(json['sample'])
        .map(SourceItemPreview.fromJson)
        .toList(growable: false);
    final rawSource = json['source'];
    return SourceTestResult(
      sourceId: (json['source_id'] ?? '').toString(),
      sourceName: (json['source_name'] ?? '').toString(),
      ok: _boolFrom(json['ok']),
      skipped: _boolFrom(json['skipped']),
      status: (json['status'] ?? '').toString(),
      items: rawItems,
      sample: rawSample.isNotEmpty ? rawSample : rawItems.take(3).toList(),
      stale: _boolFrom(json['stale']),
      fromCache: _boolFrom(json['from_cache']),
      cachedAt: _strOrNull(json['cached_at']),
      elapsedMs: _intFrom(json['elapsed_ms']),
      fetchedAt: (json['fetched_at'] ?? '').toString(),
      error: _strOrNull(json['error']),
      alerted: _boolFrom(json['alerted']),
      source: rawSource is Map ? SourceEntry.fromJson(_asMap(rawSource)) : null,
    );
  }
}

/// 导入预览中「将要导入」的候选。
class SourceImportCandidate {
  const SourceImportCandidate({
    required this.name,
    required this.url,
    this.kind = '',
    this.category,
  });

  final String name;
  final String url;
  final String kind;
  final String? category;

  factory SourceImportCandidate.fromJson(Map<String, dynamic> json) =>
      SourceImportCandidate(
        name: (json['name'] ?? '').toString(),
        url: (json['url'] ?? '').toString(),
        kind: (json['kind'] ?? '').toString(),
        category: _strOrNull(json['category']),
      );
}

/// 导入时被跳过的重复项。
class SourceImportIssue {
  const SourceImportIssue({
    required this.name,
    required this.url,
    required this.reason,
    this.existingId,
  });

  final String name;
  final String url;
  final String reason;
  final String? existingId;

  bool get isDuplicateInPayload => reason == 'duplicate_in_payload';

  factory SourceImportIssue.fromJson(Map<String, dynamic> json) =>
      SourceImportIssue(
        name: (json['name'] ?? '').toString(),
        url: (json['url'] ?? '').toString(),
        reason: (json['reason'] ?? '').toString(),
        existingId: _strOrNull(json['existing_id']),
      );
}

/// 导入时的错误项。
class SourceImportError {
  const SourceImportError({this.name, this.url, required this.error});

  final String? name;
  final String? url;
  final String error;

  factory SourceImportError.fromJson(Map<String, dynamic> json) =>
      SourceImportError(
        name: _strOrNull(json['name']),
        url: _strOrNull(json['url']),
        error: (json['error'] ?? '').toString(),
      );
}

/// 导入结果（对应服务端 `ImportSourcesResult`）。
class SourceImportResult {
  const SourceImportResult({
    this.preview = false,
    this.total = 0,
    this.imported = const <SourceEntry>[],
    this.wouldImport = const <SourceImportCandidate>[],
    this.duplicates = const <SourceImportIssue>[],
    this.errors = const <SourceImportError>[],
  });

  final bool preview;
  final int total;
  final List<SourceEntry> imported;
  final List<SourceImportCandidate> wouldImport;
  final List<SourceImportIssue> duplicates;
  final List<SourceImportError> errors;

  int get acceptedCount => preview ? wouldImport.length : imported.length;
  int get skippedCount => duplicates.length;
  int get errorCount => errors.length;

  factory SourceImportResult.fromJson(Map<String, dynamic> json) =>
      SourceImportResult(
        preview: _boolFrom(json['preview']),
        total: _intFrom(json['total']),
        imported: _asMapList(json['imported'])
            .map(SourceEntry.fromJson)
            .toList(growable: false),
        wouldImport: _asMapList(json['would_import'])
            .map(SourceImportCandidate.fromJson)
            .toList(growable: false),
        duplicates: _asMapList(
          json['duplicates'],
        ).map(SourceImportIssue.fromJson).toList(growable: false),
        errors: _asMapList(
          json['errors'],
        ).map(SourceImportError.fromJson).toList(growable: false),
      );
}

/// 授权导入解析出的单条结构化条目（对应 `ParsedImportItem`）。
class AuthorizedImportItem {
  const AuthorizedImportItem({
    required this.kind,
    required this.target,
    this.confidence = '',
    this.verifiedStatus = '',
    this.fields = const <String, dynamic>{},
    this.previewText = '',
    this.dedupeKey = '',
    this.duplicate = false,
    this.existingId,
    this.status = '',
    this.id,
  });

  final String kind;
  final String target;
  final String confidence;
  final String verifiedStatus;
  final Map<String, dynamic> fields;
  final String previewText;
  final String dedupeKey;
  final bool duplicate;
  final String? existingId;

  /// 确认导入后的结果状态：created / duplicate。
  final String status;
  final String? id;

  bool get verified => verifiedStatus == 'verified';

  factory AuthorizedImportItem.fromJson(Map<String, dynamic> json) =>
      AuthorizedImportItem(
        kind: (json['kind'] ?? '').toString(),
        target: (json['target'] ?? '').toString(),
        confidence: (json['confidence'] ?? '').toString(),
        verifiedStatus: (json['verified_status'] ?? '').toString(),
        fields: json['fields'] is Map
            ? _asMap(json['fields'])
            : const <String, dynamic>{},
        previewText: (json['preview_text'] ?? '').toString(),
        dedupeKey: (json['dedupe_key'] ?? '').toString(),
        duplicate: _boolFrom(json['duplicate']),
        existingId: _strOrNull(json['existing_id']),
        status: (json['status'] ?? '').toString(),
        id: _strOrNull(json['id']),
      );
}

/// 授权导入预览/确认结果（对应 `previewAuthorizedImport` / `applyAuthorizedImport`）。
class AuthorizedImportResult {
  const AuthorizedImportResult({
    this.preview = false,
    this.applied = false,
    this.source = '',
    this.kind = '',
    this.items = const <AuthorizedImportItem>[],
    this.rawItems = const <Map<String, dynamic>>[],
    this.warnings = const <String>[],
    this.created = 0,
    this.duplicates = 0,
    this.errors = const <String>[],
  });

  final bool preview;
  final bool applied;
  final String source;
  final String kind;
  final List<AuthorizedImportItem> items;
  final List<Map<String, dynamic>> rawItems;
  final List<String> warnings;
  final int created;
  final int duplicates;

  /// 逐条失败说明（服务端 errors: [{index, error}] 转成可读文本）。
  final List<String> errors;

  factory AuthorizedImportResult.fromJson(Map<String, dynamic> json) {
    final rawItemMaps = _asMapList(json['items']);
    final warningsRaw = json['warnings'];
    final errorsRaw = json['errors'];
    final errors = <String>[];
    if (errorsRaw is List) {
      var idx = 0;
      for (final e in errorsRaw) {
        if (e is Map) {
          final m = _asMap(e);
          final index = _intFrom(m['index'], fallback: idx);
          final msg = (m['error'] ?? '').toString().trim();
          errors.add('第 ${index + 1} 条：${msg.isEmpty ? '导入失败' : msg}');
        } else {
          errors.add(e.toString());
        }
        idx++;
      }
    }
    return AuthorizedImportResult(
      preview: _boolFrom(json['preview']),
      applied: _boolFrom(json['applied']),
      source: (json['source'] ?? '').toString(),
      kind: (json['kind'] ?? '').toString(),
      items: rawItemMaps
          .map(AuthorizedImportItem.fromJson)
          .toList(growable: false),
      rawItems: rawItemMaps,
      warnings: warningsRaw is List
          ? warningsRaw.map((e) => e.toString()).toList(growable: false)
          : const <String>[],
      created: _intFrom(json['created']),
      duplicates: _intFrom(json['duplicates']),
      errors: errors,
    );
  }
}

/// 垂类安全试抓结果（对应服务端 `VerticalFetchResult`）。
class VerticalTestResult {
  const VerticalTestResult({
    required this.id,
    required this.ok,
    this.skipped = false,
    this.status = '',
    this.verificationStatus = '',
    this.items = const <Map<String, String>>[],
    this.note = '',
    this.error,
    this.fetchedAt = '',
  });

  final String id;
  final bool ok;
  final bool skipped;
  final String status;
  final String verificationStatus;
  final List<Map<String, String>> items;
  final String note;
  final String? error;
  final String fetchedAt;

  factory VerticalTestResult.fromJson(Map<String, dynamic> json) {
    final outItems = <Map<String, String>>[];
    for (final m in _asMapList(json['items'])) {
      outItems.add(<String, String>{
        'title': (m['title'] ?? '').toString(),
        'value': (m['value'] ?? '').toString(),
      });
    }
    return VerticalTestResult(
      id: (json['id'] ?? '').toString(),
      ok: _boolFrom(json['ok']),
      skipped: _boolFrom(json['skipped']),
      status: (json['status'] ?? '').toString(),
      verificationStatus: (json['verification_status'] ?? '').toString(),
      items: outItems,
      note: (json['note'] ?? '').toString(),
      error: _strOrNull(json['error']),
      fetchedAt: (json['fetched_at'] ?? '').toString(),
    );
  }
}

/// 今日简报中的资讯/额度条目（含核实字段）。
class BriefingNewsItem {
  const BriefingNewsItem({
    required this.title,
    this.summary = '',
    this.url,
    this.source = '',
    this.publishedAt,
    this.claimStatus = 'unverified',
    this.claimable = false,
    this.region,
    this.expiresAt,
    this.verificationReason = '',
    this.fromAiDeals = false,
  });

  final String title;
  final String summary;
  final String? url;
  final String source;
  final String? publishedAt;

  /// verified / unverified / expired / unknown。
  final String claimStatus;

  /// 仅服务端同时给出 verified + claimable=true 时才为 true。
  final bool claimable;
  final String? region;
  final String? expiresAt;
  final String verificationReason;
  final bool fromAiDeals;

  /// 只有 verified 且 claimable=true 才允许显示「可领取」。
  bool get showClaimable => claimStatus == 'verified' && claimable;

  String get statusLabel => claimStatusLabel(claimStatus);

  factory BriefingNewsItem.fromJson(
    Map<String, dynamic> json, {
    required bool fromAiDeals,
    String groupLabel = '',
  }) {
    final statusRaw = _strOrNull(json['claim_status']);
    final status = statusRaw ?? 'unverified';
    final claimableRaw = _boolFrom(json['claimable']);
    final url = _strOrNull(json['url'] ?? json['link'] ?? json['source_url']);
    return BriefingNewsItem(
      title: (json['title'] ?? '').toString(),
      summary: (json['summary'] ?? json['snippet'] ?? '').toString(),
      url: url,
      source: (json['source'] ?? json['tag'] ?? groupLabel).toString(),
      publishedAt: _strOrNull(json['published_at'] ?? json['pubDate']),
      claimStatus: status,
      claimable: status == 'verified' && claimableRaw,
      region: _strOrNull(json['region']),
      expiresAt: _strOrNull(json['expires_at']),
      verificationReason: (json['verification_reason'] ?? '').toString(),
      fromAiDeals: fromAiDeals,
    );
  }
}

/// `GET /api/briefings/today` 的核验视图。
class BriefingVerificationFeed {
  const BriefingVerificationFeed({
    this.date = '',
    this.hasBriefing = false,
    this.items = const <BriefingNewsItem>[],
  });

  final String date;
  final bool hasBriefing;
  final List<BriefingNewsItem> items;

  factory BriefingVerificationFeed.fromJson(Map<String, dynamic> json) {
    final today = (json['today'] ?? '').toString();
    final briefingRaw = json['briefing'];
    final items = <BriefingNewsItem>[];
    if (briefingRaw is Map) {
      final briefing = _asMap(briefingRaw);
      for (final m in _asMapList(briefing['ai_deals'])) {
        items.add(BriefingNewsItem.fromJson(m, fromAiDeals: true));
      }
      for (final m in _asMapList(briefing['news_summary'])) {
        items.add(BriefingNewsItem.fromJson(m, fromAiDeals: false));
      }
      for (final group in _asMapList(briefing['topic_focus'])) {
        final label = (group['topic'] ?? '').toString();
        for (final m in _asMapList(group['items'])) {
          items.add(
            BriefingNewsItem.fromJson(
              m,
              fromAiDeals: false,
              groupLabel: label,
            ),
          );
        }
      }
    }
    return BriefingVerificationFeed(
      date: today,
      hasBriefing: briefingRaw is Map,
      items: items,
    );
  }
}

/// 成员只读/管理员来源视图的统一结果。
class SourceRegistrySnapshot {
  const SourceRegistrySnapshot({
    this.sources = const <SourceEntry>[],
    this.vertical = const <VerticalSourceMeta>[],
    this.integrations = const <IntegrationStatus>[],
    this.fromAdminApi = false,
  });

  final List<SourceEntry> sources;
  final List<VerticalSourceMeta> vertical;
  final List<IntegrationStatus> integrations;
  final bool fromAdminApi;
}

/// 来源注册表服务。`baseUrl` / `apiKey` 通常取自 `AppState.client` 或 SharedPreferences。
class SourceRegistryService {
  SourceRegistryService({
    required this.baseUrl,
    required this.apiKey,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 20),
  }) : _http = httpClient ?? http.Client();

  /// 从 `AppState.client` 读取 baseUrl / apiKey 构造。
  factory SourceRegistryService.fromState(
    AppState state, {
    http.Client? httpClient,
  }) {
    final client = state.client;
    return SourceRegistryService(
      baseUrl: client.baseUrl,
      apiKey: client.apiKey,
      httpClient: httpClient,
    );
  }

  /// 从 SharedPreferences（`server_url` / `api_key`，与其他服务一致）读取并构造。
  static Future<SourceRegistryService> fromPrefs({
    http.Client? httpClient,
  }) async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      prefs = null;
    }
    return SourceRegistryService(
      baseUrl: prefs?.getString('server_url') ?? '',
      apiKey: prefs?.getString('api_key') ?? '',
      httpClient: httpClient,
    );
  }

  final String baseUrl;
  final String apiKey;
  final Duration timeout;
  final http.Client _http;

  String get cleanBaseUrl => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  Map<String, String> _headers({bool jsonBody = false}) => <String, String>{
    'Accept': 'application/json',
    if (jsonBody) 'Content-Type': 'application/json',
    if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
  };

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = cleanBaseUrl;
    if (base.isEmpty) {
      throw ApiException(0, '尚未配置服务器地址');
    }
    final parsed = Uri.parse('$base$path');
    if (query == null || query.isEmpty) return parsed;
    return parsed.replace(queryParameters: query);
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
  }) async {
    final uri = _uri(path, query);
    final hasBody = body != null;
    final headers = _headers(jsonBody: hasBody);
    http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await _http.get(uri, headers: headers).timeout(timeout);
        case 'POST':
          res = await _http
              .post(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout);
        case 'PUT':
          res = await _http
              .put(uri, headers: headers, body: jsonEncode(body ?? const {}))
              .timeout(timeout);
        case 'DELETE':
          res = await _http.delete(uri, headers: headers).timeout(timeout);
        default:
          throw ArgumentError.value(method, 'method');
      }
    } on TimeoutException {
      throw ApiException(0, '请求超时，请稍后重试');
    } on http.ClientException {
      throw ApiException(0, '网络连接失败，请检查网络后重试');
    }

    dynamic rawDecoded = <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        rawDecoded = jsonDecode(utf8.decode(res.bodyBytes));
      } catch (_) {
        rawDecoded = <String, dynamic>{};
      }
    }
    final decoded = rawDecoded is Map
        ? rawDecoded.map((k, v) => MapEntry(k.toString(), v))
        : <String, dynamic>{};
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw apiExceptionFromResponse(res.statusCode, decoded);
    }
    return decoded;
  }

  /// 成员只读：已启用且未过期的来源 + 垂类元数据 + 集成状态。
  Future<SourceRegistrySnapshot> fetchMemberSources() async {
    final decoded = await _send('GET', '/api/sources');
    return SourceRegistrySnapshot(
      sources: _asMapList(
        decoded['sources'],
      ).map(SourceEntry.fromJson).toList(growable: false),
      vertical: _asMapList(
        decoded['vertical'],
      ).map(VerticalSourceMeta.fromJson).toList(growable: false),
      integrations: _asMapList(
        decoded['integrations'],
      ).map(IntegrationStatus.fromJson).toList(growable: false),
    );
  }

  /// 管理员：全部来源（默认含停用）。
  Future<SourceRegistrySnapshot> fetchAdminSources({
    bool includeDisabled = true,
    bool includeDeleted = false,
    String? kind,
  }) async {
    final query = <String, String>{
      'include_disabled': includeDisabled ? '1' : '0',
      if (includeDeleted) 'include_deleted': '1',
      if (kind != null && kind.trim().isNotEmpty) 'kind': kind.trim(),
    };
    final decoded = await _send(
      'GET',
      '/api/admin/sources',
      query: query,
    );
    return SourceRegistrySnapshot(
      sources: _asMapList(
        decoded['sources'],
      ).map(SourceEntry.fromJson).toList(growable: false),
      vertical: const <VerticalSourceMeta>[],
      integrations: _asMapList(
        decoded['integrations'],
      ).map(IntegrationStatus.fromJson).toList(growable: false),
      fromAdminApi: true,
    );
  }

  Future<List<VerticalSourceMeta>> fetchVerticalSources() async {
    final decoded = await _send('GET', '/api/sources/vertical');
    return _asMapList(
      decoded['sources'],
    ).map(VerticalSourceMeta.fromJson).toList(growable: false);
  }

  Future<List<IntegrationStatus>> fetchIntegrations() async {
    final decoded = await _send('GET', '/api/admin/sources/integrations');
    return _asMapList(
      decoded['integrations'],
    ).map(IntegrationStatus.fromJson).toList(growable: false);
  }

  /// 新增来源（`POST /api/admin/sources`）。重复 URL 返回 409（ApiException.code=duplicate_source）。
  Future<SourceEntry> createSource(SourceDraft draft) async {
    final decoded = await _send(
      'POST',
      '/api/admin/sources',
      body: draft.toJson(),
    );
    return SourceEntry.fromJson(_asMap(decoded['source']));
  }

  /// 局部更新来源（`PUT /api/admin/sources/:id`）；也用于优先级调整/恢复等。
  Future<SourceEntry> updateSource(
    String id,
    Map<String, dynamic> patch,
  ) async {
    final decoded = await _send(
      'PUT',
      '/api/admin/sources/${Uri.encodeComponent(id)}',
      body: patch,
    );
    return SourceEntry.fromJson(_asMap(decoded['source']));
  }

  /// 软删除来源（`DELETE /api/admin/sources/:id`）。
  Future<void> deleteSource(String id) async {
    await _send('DELETE', '/api/admin/sources/${Uri.encodeComponent(id)}');
  }

  /// 启用/停用（`POST /api/admin/sources/:id/enable|disable`）。
  Future<SourceEntry> setSourceEnabled(String id, bool enabled) async {
    final decoded = await _send(
      'POST',
      '/api/admin/sources/${Uri.encodeComponent(id)}/${enabled ? 'enable' : 'disable'}',
      body: const <String, dynamic>{},
    );
    return SourceEntry.fromJson(_asMap(decoded['source']));
  }

  /// 试抓（`POST /api/admin/sources/:id/test`）。
  Future<SourceTestResult> testSource(String id, {int? timeoutMs}) async {
    final decoded = await _send(
      'POST',
      '/api/admin/sources/${Uri.encodeComponent(id)}/test',
      body: <String, dynamic>{'timeout_ms': ?timeoutMs},
    );
    return SourceTestResult.fromJson(decoded);
  }

  /// 刷新启用来源（`POST /api/admin/sources/:id/refresh`）。
  Future<SourceTestResult> refreshSource(String id) async {
    final decoded = await _send(
      'POST',
      '/api/admin/sources/${Uri.encodeComponent(id)}/refresh',
      body: const <String, dynamic>{},
    );
    return SourceTestResult.fromJson(decoded);
  }

  /// 导入 OPML/JSON 来源（`POST /api/admin/sources/import`，dryRun=true 仅预览）。
  Future<SourceImportResult> importSources({
    String? opml,
    List<Map<String, dynamic>>? sources,
    bool dryRun = false,
    String? defaultKind,
    String? category,
  }) async {
    final body = <String, dynamic>{
      if (opml != null && opml.trim().isNotEmpty) 'opml': opml,
      if (sources != null && sources.isNotEmpty) 'sources': sources,
      'dry_run': dryRun,
      if (defaultKind != null && defaultKind.trim().isNotEmpty)
        'default_kind': defaultKind.trim(),
      if (category != null && category.trim().isNotEmpty)
        'category': category.trim(),
    };
    final decoded = await _send(
      'POST',
      '/api/admin/sources/import',
      body: body,
    );
    return SourceImportResult.fromJson(decoded);
  }

  /// 垂类安全试抓（`POST /api/admin/sources/vertical/:id/test`）。
  Future<VerticalTestResult> testVerticalSource(String id) async {
    final decoded = await _send(
      'POST',
      '/api/admin/sources/vertical/${Uri.encodeComponent(id)}/test',
      body: const <String, dynamic>{},
    );
    return VerticalTestResult.fromJson(decoded);
  }

  /// 授权导入预览（`POST /api/import/authorized`，默认预览不落库）。
  Future<AuthorizedImportResult> previewAuthorizedImport({
    required String text,
    String kind = 'auto',
    String source = 'text',
  }) async {
    final decoded = await _send(
      'POST',
      '/api/import/authorized',
      body: <String, dynamic>{
        'kind': kind,
        'source': source,
        'text': text,
        'preview': true,
      },
    );
    return AuthorizedImportResult.fromJson(decoded);
  }

  /// 授权导入确认写入（`confirm=true`；可提交预览返回的 items 避免重复解析）。
  Future<AuthorizedImportResult> confirmAuthorizedImport({
    required String text,
    String kind = 'auto',
    String source = 'text',
    List<Map<String, dynamic>>? items,
  }) async {
    final decoded = await _send(
      'POST',
      '/api/import/authorized',
      body: <String, dynamic>{
        'kind': kind,
        'source': source,
        'text': text,
        'confirm': true,
        if (items != null && items.isNotEmpty) 'items': items,
      },
    );
    return AuthorizedImportResult.fromJson(decoded);
  }

  /// 今日简报的资讯/额度核验视图（`GET /api/briefings/today`）。
  Future<BriefingVerificationFeed> fetchTodayBriefing() async {
    final decoded = await _send('GET', '/api/briefings/today');
    return BriefingVerificationFeed.fromJson(decoded);
  }
}
