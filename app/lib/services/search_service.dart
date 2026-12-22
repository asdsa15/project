// v2.0 全局一搜直达 + §10.2 S1/S5 联网来源卡：客户端搜索服务。
//
// 接口契约（服务端 `server/src/routes/search.ts`）：
//   1) 本地记录搜索（保持 v2.0 原契约，新增响应字段全部可选、按旧形状兜底）：
//      GET /api/search?q=<关键词>&types=<逗号分隔实体类型>&limit=<1..20>
//      200 → { query, total, items: [{ entityType, entityTypeLabel, entityId, title,
//              snippet, date, target }], availableTypes: [{ type, label }] }
//   2) §10.2 S1/S5 联网搜索来源卡（可选时间/域名策略/正文提取）：
//      GET /api/search/web?q=<关键词>&limit=<1..10>&time_range=day|week|month|year
//          &domain_allow=a.com,b.com&domain_deny=c.com&extract=1
//      200 → { query, total, items: [{ index, title, link, published_at, source, domain,
//              category, verification_status, verification_note, cross_verified,
//              corroborating_indices, provider?, summary_only?, snippet }],
//              degraded, providers: [{ provider, ok, count, elapsed_ms, error?, degraded? }],
//              provider_errors, time_range, extraction: { requested, attempted, succeeded,
//              failed, extractors_used, note } | null, notes: [string],
//              guidance: { categories, missing_reliable_evidence, how_to_verify, note } | null }
//
// 设计要点：
//   - 只走 GET，不落本地缓存：结果严格反映服务端当前可见性（family 或本人私有）。
//   - 可注入 `http.Client`，便于 widget 测试使用 MockClient 断言请求参数。
//   - 页面通过 `SearchService.fromState(state)` 从 `state.client` 的 baseUrl / apiKey 构造，
//     与现有 SharingService 等 HTTP 写法保持一致；不修改 api_client.dart / app_state.dart。
//   - 新字段全部按可选解析：旧服务端（仅本地搜索）或精简响应不会抛错。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_client.dart' show ApiException, apiExceptionFromResponse;
import 'app_state.dart';

/// 实体类型 → 中文标签（与 `server/src/db/fts.ts` 的 `FTS_ENTITY_LABELS` 对齐）。
/// 仅作服务端 `availableTypes` 缺失时的兜底；正常以服务端返回为准。
const Map<String, String> kSearchTypeLabels = <String, String>{
  'transactions': '账单',
  'todos': '待办',
  'homework': '作业',
  'trips': '行程',
  'assets': '资产',
  'pantry_items': '冰箱库存',
  'recipes': '菜谱',
  'shopping_items': '购物清单',
  'family_messages': '家庭消息',
  'price_alerts': '价格提醒',
  'price_records': '价格记录',
  'asset_documents': '资产票据',
};

/// 联网来源卡类别 → 中文标签（与 `server/src/lib/source-cards.ts` 对齐）。
const Map<String, String> kSearchSourceCategoryLabels = <String, String>{
  'official': '官方',
  'policy': '政策法规',
  'legal': '法律',
  'medical': '医疗',
  'finance': '金融财经',
  'weather': '天气',
  'academic': '学术',
  'news': '新闻',
  'tech': '科技',
  'general': '综合',
};

/// 来源核实状态 → 中文标签。
const Map<String, String> kSearchVerificationLabels = <String, String>{
  'verified': '已核实',
  'unverified': '未核实',
  'estimated': '估算/预测',
  'stale': '可能过期',
};

/// 联网搜索时间范围选项（day / week / month / year）→ 中文标签。
const Map<String, String> kSearchTimeRangeLabels = <String, String>{
  'day': '一天',
  'week': '一周',
  'month': '一月',
  'year': '一年',
};

String searchSourceCategoryLabel(String? category) {
  final key = (category ?? '').trim();
  if (key.isEmpty) return '综合';
  return kSearchSourceCategoryLabels[key] ?? key;
}

String searchVerificationLabel(String? status) {
  final key = (status ?? '').trim();
  if (key.isEmpty) return '未核实';
  return kSearchVerificationLabels[key] ?? key;
}

/// 实体类型 → 中文标签兜底列表（顺序与 FTS_ENTITY_TYPES 一致）。
List<SearchAvailableType> get kSearchFallbackTypes => kSearchTypeLabels.entries
    .map((e) => SearchAvailableType(type: e.key, label: e.value))
    .toList(growable: false);

/// 服务端返回的可筛选实体类型。
class SearchAvailableType {
  const SearchAvailableType({required this.type, required this.label});

  final String type;
  final String label;

  factory SearchAvailableType.fromJson(Map<String, dynamic> json) {
    final type = (json['type'] ?? '').toString().trim();
    final label = (json['label'] ?? '').toString().trim();
    return SearchAvailableType(
      type: type,
      label: label.isEmpty ? (kSearchTypeLabels[type] ?? type) : label,
    );
  }
}

/// 单个搜索提供方的聚合元数据（`providers[]`）。
class SearchProviderInfo {
  const SearchProviderInfo({
    required this.provider,
    this.ok = true,
    this.count = 0,
    this.elapsedMs = 0,
    this.error,
    this.degraded = false,
  });

  final String provider;
  final bool ok;
  final int count;
  final int elapsedMs;
  final String? error;
  final bool degraded;

  factory SearchProviderInfo.fromJson(Map<String, dynamic> json) {
    final countRaw = json['count'];
    final elapsedRaw = json['elapsed_ms'];
    final err = (json['error'] ?? '').toString().trim();
    return SearchProviderInfo(
      provider: (json['provider'] ?? '').toString().trim(),
      ok: _asBool(json['ok'], fallback: true),
      count: countRaw is num ? countRaw.toInt() : int.tryParse('$countRaw') ?? 0,
      elapsedMs:
          elapsedRaw is num ? elapsedRaw.toInt() : int.tryParse('$elapsedRaw') ?? 0,
      error: err.isEmpty ? null : err,
      degraded: _asBool(json['degraded'], fallback: false),
    );
  }
}

/// 正文提取批次元数据（`extraction`）。
class SearchExtractionMeta {
  const SearchExtractionMeta({
    this.requested = false,
    this.attempted = 0,
    this.succeeded = 0,
    this.failed = 0,
    this.extractorsUsed = const <String>[],
    this.note = '',
  });

  final bool requested;
  final int attempted;
  final int succeeded;
  final int failed;
  final List<String> extractorsUsed;
  final String note;

  /// 是否有抓取失败/未配置提取器导致只能使用摘要的情况。
  bool get hadSummaryOnlyFailure =>
      failed > 0 || (requested && attempted > 0 && extractorsUsed.isEmpty);

  factory SearchExtractionMeta.fromJson(Map<String, dynamic> json) {
    final used = json['extractors_used'];
    return SearchExtractionMeta(
      requested: _asBool(json['requested'], fallback: false),
      attempted: _asInt(json['attempted']),
      succeeded: _asInt(json['succeeded']),
      failed: _asInt(json['failed']),
      extractorsUsed: used is List
          ? used.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
          : const <String>[],
      note: (json['note'] ?? '').toString(),
    );
  }
}

/// 敏感领域缺少可靠证据时的「如何核实」指引（`guidance`）。
class SearchGuidance {
  const SearchGuidance({
    this.categories = const <String>[],
    this.missingReliableEvidence = false,
    this.howToVerify = const <String>[],
    this.note = '',
  });

  final List<String> categories;
  final bool missingReliableEvidence;
  final List<String> howToVerify;
  final String note;

  factory SearchGuidance.fromJson(Map<String, dynamic> json) {
    final rawCats = json['categories'];
    final rawHow = json['how_to_verify'];
    return SearchGuidance(
      categories: rawCats is List
          ? rawCats.map((e) => e.toString()).toList(growable: false)
          : const <String>[],
      missingReliableEvidence: _asBool(
        json['missing_reliable_evidence'],
        fallback: false,
      ),
      howToVerify: rawHow is List
          ? rawHow
                .map((e) => e.toString())
                .where((e) => e.trim().isNotEmpty)
                .toList(growable: false)
          : const <String>[],
      note: (json['note'] ?? '').toString(),
    );
  }
}

/// 单条搜索结果（兼容本地 FTS 命中与联网来源卡；不含 ownerId 等隐私字段）。
class SearchItem {
  const SearchItem({
    required this.entityType,
    required this.entityTypeLabel,
    required this.entityId,
    required this.title,
    required this.snippet,
    required this.date,
    required this.target,
    this.index,
    this.url,
    this.source,
    this.domain,
    this.category,
    this.publishedAt,
    this.verificationStatus,
    this.verificationNote,
    this.crossVerified = false,
    this.corroboratingIndices = const <int>[],
    this.provider,
    this.summaryOnly = false,
  });

  final String entityType;
  final String entityTypeLabel;
  final String entityId;
  final String title;
  final String snippet;
  final String date;

  /// App 端深链目标页标识（transactions / todos / trips / assets / recipes /
  /// pantry / shopping / homework / family_chat / price_alerts / price_records /
  /// asset_documents / unknown；联网来源卡为 web）。
  final String target;

  /// 来源编号（联网来源卡，从 1 开始）。
  final int? index;

  /// 联网来源卡原始链接。
  final String? url;

  /// 来源名称 / 域名 / 类别。
  final String? source;
  final String? domain;
  final String? category;

  /// 发布时间（ISO 字符串）。
  final String? publishedAt;

  /// 核实状态：verified / unverified / estimated / stale。
  final String? verificationStatus;
  final String? verificationNote;
  final bool crossVerified;
  final List<int> corroboratingIndices;

  /// 提供方（searxng / legacy 等）。
  final String? provider;

  /// 正文抓取失败，仅有摘要。
  final bool summaryOnly;

  bool get isWebResult => url != null && url!.trim().isNotEmpty;

  factory SearchItem.fromJson(Map<String, dynamic> json) {
    final entityType = (json['entityType'] ?? '').toString();
    final rawLabel = (json['entityTypeLabel'] ?? '').toString().trim();
    final rawIndex = json['index'];
    final int? index = rawIndex is num
        ? rawIndex.toInt()
        : int.tryParse(rawIndex?.toString() ?? '');
    final rawUrl = (json['link'] ?? json['url'] ?? '').toString().trim();
    final rawSource = (json['source'] ?? '').toString().trim();
    final rawDomain = (json['domain'] ?? '').toString().trim();
    final rawCategory = (json['category'] ?? '').toString().trim();
    final rawPublished = (json['published_at'] ?? json['publishedAt'] ?? '')
        .toString()
        .trim();
    final rawVerification = (json['verification_status'] ?? '')
        .toString()
        .trim();
    final rawVerificationNote = (json['verification_note'] ?? '')
        .toString()
        .trim();
    final rawProvider = (json['provider'] ?? '').toString().trim();
    final rawCorrob = json['corroborating_indices'];
    final corrob = rawCorrob is List
        ? rawCorrob
              .map((e) => e is num ? e.toInt() : int.tryParse('$e'))
              .whereType<int>()
              .toList(growable: false)
        : const <int>[];
    final isWeb = rawUrl.isNotEmpty || index != null;
    final rawDate = (json['date'] ?? '').toString().trim();
    return SearchItem(
      entityType: entityType.isEmpty && isWeb ? 'web' : entityType,
      entityTypeLabel: rawLabel.isNotEmpty
          ? rawLabel
          : (entityType.isEmpty && isWeb
                ? (rawSource.isNotEmpty ? rawSource : '网页')
                : (kSearchTypeLabels[entityType] ?? entityType)),
      entityId: (json['entityId'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      snippet: (json['snippet'] ?? '').toString(),
      date: rawDate.isNotEmpty ? rawDate : rawPublished,
      target: (json['target'] ?? (isWeb ? 'web' : 'unknown')).toString(),
      index: index,
      url: rawUrl.isEmpty ? null : rawUrl,
      source: rawSource.isEmpty ? null : rawSource,
      domain: rawDomain.isEmpty ? null : rawDomain,
      category: rawCategory.isEmpty ? null : rawCategory,
      publishedAt: rawPublished.isEmpty ? null : rawPublished,
      verificationStatus: rawVerification.isEmpty ? null : rawVerification,
      verificationNote: rawVerificationNote.isEmpty
          ? null
          : rawVerificationNote,
      crossVerified: _asBool(json['cross_verified'], fallback: false),
      corroboratingIndices: corrob,
      provider: rawProvider.isEmpty ? null : rawProvider,
      summaryOnly: _asBool(json['summary_only'], fallback: false),
    );
  }
}

/// `GET /api/search`（本地记录）与 `GET /api/search/web`（联网来源卡）的统一响应。
class SearchResult {
  const SearchResult({
    required this.query,
    required this.total,
    required this.items,
    required this.availableTypes,
    this.degraded = false,
    this.providers = const <SearchProviderInfo>[],
    this.providerErrors = const <String, String>{},
    this.timeRange,
    this.extraction,
    this.notes = const <String>[],
    this.guidance,
  });

  final String query;
  final int total;
  final List<SearchItem> items;
  final List<SearchAvailableType> availableTypes;

  /// 是否已降级回退到原搜索引擎（SearXNG 失败/超时/被停用）。
  final bool degraded;

  /// 参与聚合的提供方元数据。
  final List<SearchProviderInfo> providers;

  /// 提供方错误摘要（provider → error）。
  final Map<String, String> providerErrors;

  /// 实际生效的时间范围（day/week/month/year）。
  final String? timeRange;

  /// 正文提取批次元数据（未请求时为 null）。
  final SearchExtractionMeta? extraction;

  /// 服务端附加提示（如降级、正文提取失败等）。
  final List<String> notes;

  /// 敏感领域缺可靠证据时的「如何核实」指引。
  final SearchGuidance? guidance;

  /// 是否存在只能使用摘要的命中（命中自带 summary_only 或批次提取失败）。
  bool get hasSummaryOnly =>
      items.any((it) => it.summaryOnly) ||
      (extraction?.hadSummaryOnlyFailure ?? false);

  static const SearchResult empty = SearchResult(
    query: '',
    total: 0,
    items: <SearchItem>[],
    availableTypes: <SearchAvailableType>[],
  );
}

bool _asBool(dynamic v, {required bool fallback}) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
  }
  return fallback;
}

int _asInt(dynamic v) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? 0;
  return 0;
}

/// 全局搜索服务。`baseUrl` / `apiKey` 通常取自 `AppState.client`。
class SearchService {
  SearchService({
    required this.baseUrl,
    required this.apiKey,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 15),
  }) : _http = httpClient ?? http.Client();

  /// 从 `AppState.client`（LifeOsApiClient）读取 baseUrl / apiKey 构造。
  factory SearchService.fromState(AppState state, {http.Client? httpClient}) {
    final client = state.client;
    return SearchService(
      baseUrl: client.baseUrl,
      apiKey: client.apiKey,
      httpClient: httpClient,
    );
  }

  final String baseUrl;
  final String apiKey;
  final Duration timeout;
  final http.Client _http;

  String get cleanBaseUrl => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  Map<String, String> _headers() => <String, String>{
    'Accept': 'application/json',
    if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
  };

  /// 搜索可访问的家庭共享 + 个人记录（本地 FTS，保持 v2.0 契约）。
  ///
  /// [query] 必填且 trim 后非空（为空时直接返回 [SearchResult.empty]，不发请求）。
  /// [types] 为实体类型白名单；null / 空表示全部类型。
  /// [limit] 1..20，缺省交由服务端默认 10。
  Future<SearchResult> search({
    required String query,
    List<String>? types,
    int? limit,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return SearchResult.empty;
    final base = cleanBaseUrl;
    if (base.isEmpty) {
      throw ApiException(0, '尚未配置服务器地址');
    }
    final params = <String, String>{'q': q};
    final cleanedTypes = (types ?? const <String>[])
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (cleanedTypes.isNotEmpty) {
      params['types'] = cleanedTypes.join(',');
    }
    if (limit != null) {
      params['limit'] = limit.clamp(1, 20).toString();
    }
    final uri = Uri.parse('$base/api/search').replace(queryParameters: params);
    final decoded = await _getJson(uri);
    return _parseResult(decoded, q);
  }

  /// §10.2 S1/S5 联网搜索来源卡（`GET /api/search/web`）。
  ///
  /// [timeRange] 仅接受 day / week / month / year；为 null 时不发送。
  /// [domainAllow] / [domainDeny] 为空时不发送；非空时以逗号连接。
  /// [extract] 为 true 时发送 `extract=1`（尝试正文提取，失败仅标摘要）。
  Future<SearchResult> searchWeb({
    required String query,
    int? limit,
    String? timeRange,
    List<String>? domainAllow,
    List<String>? domainDeny,
    bool extract = false,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return SearchResult.empty;
    final base = cleanBaseUrl;
    if (base.isEmpty) {
      throw ApiException(0, '尚未配置服务器地址');
    }
    final params = <String, String>{'q': q};
    if (limit != null) {
      params['limit'] = limit.clamp(1, 10).toString();
    }
    final tr = (timeRange ?? '').trim().toLowerCase();
    if (kSearchTimeRangeLabels.containsKey(tr)) {
      params['time_range'] = tr;
    }
    final allow = _cleanDomains(domainAllow);
    if (allow.isNotEmpty) params['domain_allow'] = allow.join(',');
    final deny = _cleanDomains(domainDeny);
    if (deny.isNotEmpty) params['domain_deny'] = deny.join(',');
    if (extract) params['extract'] = '1';
    final uri = Uri.parse(
      '$base/api/search/web',
    ).replace(queryParameters: params);
    final decoded = await _getJson(uri);
    return _parseResult(decoded, q);
  }

  List<String> _cleanDomains(List<String>? raw) {
    final out = <String>[];
    for (final entry in raw ?? const <String>[]) {
      for (final part in entry.split(RegExp(r'[,\s，;；]+'))) {
        final t = part.trim();
        if (t.isNotEmpty && !out.contains(t)) out.add(t);
      }
    }
    return out;
  }

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    late http.Response res;
    try {
      res = await _http.get(uri, headers: _headers()).timeout(timeout);
    } on TimeoutException {
      throw ApiException(0, '搜索请求超时，请稍后重试');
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

    if (res.statusCode != 200) {
      throw apiExceptionFromResponse(res.statusCode, decoded);
    }
    return decoded;
  }

  SearchResult _parseResult(Map<String, dynamic> decoded, String q) {
    final rawItems = decoded['items'];
    final items = <SearchItem>[];
    if (rawItems is List) {
      for (final raw in rawItems) {
        if (raw is Map) {
          items.add(
            SearchItem.fromJson(raw.map((k, v) => MapEntry(k.toString(), v))),
          );
        }
      }
    }
    final rawTypes = decoded['availableTypes'];
    final availableTypes = <SearchAvailableType>[];
    if (rawTypes is List) {
      for (final raw in rawTypes) {
        if (raw is Map) {
          final t = SearchAvailableType.fromJson(
            raw.map((k, v) => MapEntry(k.toString(), v)),
          );
          if (t.type.isNotEmpty) availableTypes.add(t);
        }
      }
    }
    final totalRaw = decoded['total'];
    final total = totalRaw is num ? totalRaw.toInt() : items.length;

    final rawProviders = decoded['providers'];
    final providers = <SearchProviderInfo>[];
    if (rawProviders is List) {
      for (final raw in rawProviders) {
        if (raw is Map) {
          final p = SearchProviderInfo.fromJson(
            raw.map((k, v) => MapEntry(k.toString(), v)),
          );
          if (p.provider.isNotEmpty) providers.add(p);
        }
      }
    }
    final providerErrors = <String, String>{};
    final rawErrors = decoded['provider_errors'];
    if (rawErrors is Map) {
      rawErrors.forEach((k, v) {
        final msg = v.toString().trim();
        if (msg.isNotEmpty) providerErrors[k.toString()] = msg;
      });
    }
    final rawNotes = decoded['notes'];
    final notes = rawNotes is List
        ? rawNotes
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList(growable: false)
        : const <String>[];
    final rawExtraction = decoded['extraction'];
    final extraction = rawExtraction is Map
        ? SearchExtractionMeta.fromJson(
            rawExtraction.map((k, v) => MapEntry(k.toString(), v)),
          )
        : null;
    final rawGuidance = decoded['guidance'];
    final guidance = rawGuidance is Map
        ? SearchGuidance.fromJson(
            rawGuidance.map((k, v) => MapEntry(k.toString(), v)),
          )
        : null;
    final rawTimeRange = (decoded['time_range'] ?? '').toString().trim();
    return SearchResult(
      query: (decoded['query'] ?? q).toString(),
      total: total < 0 ? 0 : total,
      items: items,
      availableTypes: availableTypes,
      degraded: _asBool(decoded['degraded'], fallback: false),
      providers: providers,
      providerErrors: providerErrors,
      timeRange: rawTimeRange.isEmpty ? null : rawTimeRange,
      extraction: extraction,
      notes: notes,
      guidance: guidance,
    );
  }
}
