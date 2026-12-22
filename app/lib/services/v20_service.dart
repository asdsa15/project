// v2.0 资产维护 / 票据文档 + 家庭共同回忆 + 家庭公共周报 客户端服务。
//
// 契约：docs/v18/server-v20.md（服务端实现 server/src/modules/v20/*.ts）。
//
// 端点：
//   GET    /api/assets/:assetId/maintenance
//   POST   /api/assets/:assetId/maintenance-plans
//   PUT    /api/assets/maintenance-plans/:planId           （PATCH 同义）
//   DELETE /api/assets/maintenance-plans/:planId
//   POST   /api/assets/maintenance-plans/:planId/complete
//   GET    /api/assets/:assetId/documents
//   POST   /api/assets/:assetId/documents
//   DELETE /api/assets/documents/:id
//   GET    /api/family/memories/feed
//   GET    /api/reports/family/weekly?week_start=YYYY-MM-DD
//
// 设计要点：
//   - 纯 API service（不 import Flutter），可注入 `http.Client`（测试用 MockClient）；
//   - 鉴权走 `X-API-Key`（与 LifeOsApiClient.authHeaders 一致），DELETE 只带鉴权头
//     （Fastify 收到带 application/json 的空请求体会报 400）；
//   - 非 2xx 统一转成 `ApiException`（复用 api_client.dart 的 apiExceptionFromResponse），
//     页面用 [describeV20Error] 给出中文友好提示（401 / 403 / 404 / 网络错误分别处理）；
//   - 响应解析全部容错，字段缺失时给空集合 / 0，不因后端字段可选而抛 TypeError。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api_client.dart'
    show ApiException, LifeOsApiClient, apiExceptionFromResponse;

// ---------------------------------------------------------------------------
// 中文标签与枚举
// ---------------------------------------------------------------------------

/// 票据 / 说明书文档类型（顺序即表单展示顺序）。
const List<String> kAssetDocTypes = <String>[
  'invoice',
  'manual',
  'warranty',
  'repair',
];

/// doc_type → 中文标签。
const Map<String, String> kAssetDocTypeLabels = <String, String>{
  'invoice': '发票',
  'manual': '说明书',
  'warranty': '保修卡',
  'repair': '维修单',
};

/// 文档可见范围（顺序即表单展示顺序）。
const List<String> kDocVisibilities = <String>['family', 'self'];

/// visibility → 中文标签。
const Map<String, String> kDocVisibilityLabels = <String, String>{
  'family': '全家可见',
  'self': '仅自己可见',
};

/// 维护周期类型（顺序即表单展示顺序）。
const List<String> kMaintenanceScheduleTypes = <String>[
  'fixed_interval',
  'after_completion',
];

/// schedule_type → 中文标签。
const Map<String, String> kMaintenanceScheduleLabels = <String, String>{
  'fixed_interval': '固定周期',
  'after_completion': '完成后推算',
};

/// 家务交接状态（与 server/src/modules/v20/family-weekly.ts 的 HANDOFF_STATUSES 对齐）。
const List<String> kHandoffStatuses = <String>[
  'offered',
  'accepted',
  'declined',
  'withdrawn',
  'completed',
];

/// 家务交接状态 → 中文标签。
const Map<String, String> kHandoffStatusLabels = <String, String>{
  'offered': '待接受',
  'accepted': '已接受',
  'declined': '已拒绝',
  'withdrawn': '已撤回',
  'completed': '已完成',
};

String assetDocTypeLabel(String? docType) =>
    kAssetDocTypeLabels[docType?.trim() ?? ''] ?? '其他文档';

String docVisibilityLabel(String? visibility) =>
    kDocVisibilityLabels[visibility?.trim() ?? ''] ?? '仅自己可见';

String maintenanceScheduleLabel(String? scheduleType) =>
    kMaintenanceScheduleLabels[scheduleType?.trim() ?? ''] ?? '固定周期';

String handoffStatusLabel(String? status) =>
    kHandoffStatusLabels[status?.trim() ?? ''] ?? status?.trim() ?? '其他';

// ---------------------------------------------------------------------------
// 日期工具（周报 / 到期日统一按 Asia/Shanghai = UTC+8，无夏令时）
// ---------------------------------------------------------------------------

String _two(int n) => n.toString().padLeft(2, '0');

String _formatYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

/// 把任意时刻换算成上海本地「墙上时间」（返回的 DateTime 仅取年月日时分）。
DateTime shanghaiNow([DateTime? instant]) =>
    (instant ?? DateTime.now()).toUtc().add(const Duration(hours: 8));

/// 上海时区「今天」的 YYYY-MM-DD。
String shanghaiTodayYmd([DateTime? instant]) {
  final s = shanghaiNow(instant);
  return _formatYmd(s);
}

/// 上海时区「今天所在自然周」的周一（YYYY-MM-DD）。
String mondayOfShanghaiWeek([DateTime? instant]) {
  final s = shanghaiNow(instant);
  final day = DateTime.utc(s.year, s.month, s.day);
  return _formatYmd(day.subtract(Duration(days: day.weekday - 1)));
}

/// 校验并规范化 YYYY-MM-DD；非法（格式错 / 不存在的日期如 2026-02-30）返回 null。
String? normalizeV20Ymd(String raw) {
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(raw.trim());
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  final dt = DateTime.utc(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return '${m.group(1)}-${m.group(2)}-${m.group(3)}';
}

/// 在 YYYY-MM-DD 上增减天数（按 UTC 日历计算，避免时区偏移）。
String shiftYmdDays(String ymd, int deltaDays) {
  final norm = normalizeV20Ymd(ymd);
  if (norm == null) return ymd;
  final y = int.parse(norm.substring(0, 4));
  final m = int.parse(norm.substring(5, 7));
  final d = int.parse(norm.substring(8, 10));
  return _formatYmd(DateTime.utc(y, m, d).add(Duration(days: deltaDays)));
}

/// 周报区间：周一 + 6 天 = 周日。
String weekEndYmd(String weekStart) => shiftYmdDays(weekStart, 6);

/// 周切换：上一周传 -1，下一周传 +1。
String shiftWeekStart(String weekStart, int deltaWeeks) =>
    shiftYmdDays(weekStart, deltaWeeks * 7);

/// toYmd - fromYmd 的天数差（to 早于 from 时为负）。
int daysBetweenYmd(String fromYmd, String toYmd) {
  final a = normalizeV20Ymd(fromYmd);
  final b = normalizeV20Ymd(toYmd);
  if (a == null || b == null) return 0;
  final da = DateTime.utc(
    int.parse(a.substring(0, 4)),
    int.parse(a.substring(5, 7)),
    int.parse(a.substring(8, 10)),
  );
  final db = DateTime.utc(
    int.parse(b.substring(0, 4)),
    int.parse(b.substring(5, 7)),
    int.parse(b.substring(8, 10)),
  );
  return db.difference(da).inDays;
}

/// 分 → 「¥12.50」；null → null。
String? formatCostCents(dynamic raw) {
  final cents = _asNullableInt(raw);
  if (cents == null) return null;
  return '¥${(cents / 100).toStringAsFixed(2)}';
}

// ---------------------------------------------------------------------------
// 容错解析辅助
// ---------------------------------------------------------------------------

Map<String, dynamic> _asMap(dynamic v) {
  if (v is Map) {
    final out = <String, dynamic>{};
    v.forEach((key, value) => out[key.toString()] = value);
    return out;
  }
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _asMapList(dynamic v) {
  if (v is! List) return <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[];
  for (final e in v) {
    if (e is Map) out.add(_asMap(e));
  }
  return out;
}

int? _asNullableInt(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) {
    final s = v.trim();
    if (s.isEmpty) return null;
    return int.tryParse(s) ?? double.tryParse(s)?.toInt();
  }
  return null;
}

int _asInt(dynamic v, [int fallback = 0]) => _asNullableInt(v) ?? fallback;

double _asDouble(dynamic v, [double fallback = 0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim()) ?? fallback;
  return fallback;
}

String _asString(dynamic v, [String fallback = '']) {
  if (v == null) return fallback;
  final s = v.toString();
  return s.isEmpty ? fallback : s;
}

String? _asNullableString(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

List<String> _asStringList(dynamic v) {
  if (v is! List) return <String>[];
  final out = <String>[];
  for (final e in v) {
    final s = (e ?? '').toString().trim();
    if (s.isNotEmpty) out.add(s);
  }
  return out;
}

// ---------------------------------------------------------------------------
// 响应模型
// ---------------------------------------------------------------------------

/// `GET /api/assets/:assetId/maintenance` 的解析结果。
class V20AssetMaintenance {
  /// 资产 id（响应体 `asset.id`，缺失时回退请求参数）。
  final String assetId;

  /// 资产名（响应体 `asset.name`，可能为空串）。
  final String assetName;

  /// 主计划：`next_due_date` 最早的计划（响应体 `plan`）。
  final Map<String, dynamic>? plan;

  /// 全部维护计划（按 next_due_date 升序、空值最后）。
  final List<Map<String, dynamic>> plans;

  /// 维修 / 维护历史日志（最新在前，附 `plan_title`）。
  final List<Map<String, dynamic>> logs;

  /// 最近一次到期日（响应体 `next_due_date`）。
  final String? nextDueDate;

  const V20AssetMaintenance({
    required this.assetId,
    required this.assetName,
    this.plan,
    this.plans = const <Map<String, dynamic>>[],
    this.logs = const <Map<String, dynamic>>[],
    this.nextDueDate,
  });

  factory V20AssetMaintenance.fromJson(Map<String, dynamic> json) {
    final asset = _asMap(json['asset']);
    final primary = json['plan'];
    final plans = _asMapList(json['plans']);
    final rawPrimary = primary is Map ? _asMap(primary) : null;
    return V20AssetMaintenance(
      assetId: _asString(asset['id'], _asString(json['asset_id'])),
      assetName: _asString(asset['name']),
      plan: rawPrimary ?? (plans.isNotEmpty ? plans.first : null),
      plans: plans,
      logs: _asMapList(json['logs']),
      nextDueDate: _asNullableString(json['next_due_date']),
    );
  }

  bool get isEmpty => plans.isEmpty && logs.isEmpty;

  /// 按 plan_id 找计划标题（日志里没有 plan_title 时兜底）。
  String? planTitleOf(String? planId) {
    if (planId == null || planId.isEmpty) return null;
    for (final p in plans) {
      if (p['id']?.toString() == planId) return _asNullableString(p['title']);
    }
    if (plan != null && plan!['id']?.toString() == planId) {
      return _asNullableString(plan!['title']);
    }
    return null;
  }
}

/// `POST /api/assets/maintenance-plans/:planId/complete` 的解析结果。
class V20MaintenanceCompleteResult {
  /// 新写入的维护日志（含 `done_at / cost_cents / note` 等）。
  final Map<String, dynamic> log;

  /// 更新后的计划；`plan['next_due_date']` 即服务端按 done_at + interval_days 推算的下次日期。
  final Map<String, dynamic> plan;

  const V20MaintenanceCompleteResult({required this.log, required this.plan});

  factory V20MaintenanceCompleteResult.fromJson(Map<String, dynamic> json) =>
      V20MaintenanceCompleteResult(
        log: _asMap(json['log']),
        plan: _asMap(json['plan']),
      );

  String? get nextDueDate => _asNullableString(plan['next_due_date']);
}

/// `GET /api/family/memories/feed` 的解析结果。
class V20MemoriesFeed {
  final String generatedAt;
  final String tz;

  /// 上海时区「今天」YYYY-MM-DD。
  final String date;

  /// 「那年今日」：往年的今天发生的行程 / 回忆 / 照片。
  final List<Map<String, dynamic>> onThisDay;

  /// 「年度家庭地图」：每年去过的城市 + 行程 / 回忆 / 照片数量。
  final List<Map<String, dynamic>> yearMap;

  /// 「同城今昔」：在不同年份都留下足迹的城市与其到访记录。
  final List<Map<String, dynamic>> sameCityThenNow;

  const V20MemoriesFeed({
    this.generatedAt = '',
    this.tz = 'Asia/Shanghai',
    this.date = '',
    this.onThisDay = const <Map<String, dynamic>>[],
    this.yearMap = const <Map<String, dynamic>>[],
    this.sameCityThenNow = const <Map<String, dynamic>>[],
  });

  factory V20MemoriesFeed.fromJson(Map<String, dynamic> json) =>
      V20MemoriesFeed(
        generatedAt: _asString(json['generated_at']),
        tz: _asString(json['tz'], 'Asia/Shanghai'),
        date: _asString(json['date']),
        onThisDay: _asMapList(json['on_this_day']),
        yearMap: _asMapList(json['year_map']),
        sameCityThenNow: _asMapList(json['same_city_then_now']),
      );

  bool get isEmpty =>
      onThisDay.isEmpty && yearMap.isEmpty && sameCityThenNow.isEmpty;
}

/// `GET /api/reports/family/weekly` 的解析结果。
class V20FamilyWeekly {
  final String weekStart;
  final String weekEnd;
  final String generatedAt;

  // ---- 公共支出 / 分摊 ----
  final double sharedTotal;
  final int sharedCount;

  /// `[{category, amount, count}]`（按金额降序；category 空值已由服务端归为「未分类」）。
  final List<Map<String, dynamic>> byCategory;

  /// `[{name, amount}]`（按金额降序）。
  final List<Map<String, dynamic>> splits;

  // ---- 家务交接完成率 ----
  final int handoffsTotal;
  final int handoffsCompleted;

  /// 0..1 的小数（total=0 时为 0）。
  final double completionRate;

  /// 各状态数量（offered/accepted/declined/withdrawn/completed）。
  final Map<String, int> handoffByStatus;

  // ---- 共同足迹增量（仅 family 可见） ----
  final int newTrips;
  final int newMemories;
  final int newPhotos;
  final List<String> cities;

  /// 全家可见的文字摘要。
  final List<String> highlights;

  const V20FamilyWeekly({
    this.weekStart = '',
    this.weekEnd = '',
    this.generatedAt = '',
    this.sharedTotal = 0,
    this.sharedCount = 0,
    this.byCategory = const <Map<String, dynamic>>[],
    this.splits = const <Map<String, dynamic>>[],
    this.handoffsTotal = 0,
    this.handoffsCompleted = 0,
    this.completionRate = 0,
    this.handoffByStatus = const <String, int>{},
    this.newTrips = 0,
    this.newMemories = 0,
    this.newPhotos = 0,
    this.cities = const <String>[],
    this.highlights = const <String>[],
  });

  factory V20FamilyWeekly.fromJson(Map<String, dynamic> json) {
    final expenses = _asMap(json['shared_expenses']);
    final handoffs = _asMap(json['handoffs']);
    final footprint = _asMap(json['footprint']);
    final total = _asInt(handoffs['total']);
    final completed = _asInt(handoffs['completed']);
    final rawRate = handoffs['completion_rate'];
    final rate = rawRate == null
        ? (total > 0 ? completed / total : 0.0)
        : _asDouble(rawRate);
    final byStatus = <String, int>{};
    final rawByStatus = _asMap(handoffs['by_status']);
    rawByStatus.forEach((k, v) => byStatus[k] = _asInt(v));
    return V20FamilyWeekly(
      weekStart: _asString(json['week_start']),
      weekEnd: _asString(json['week_end']),
      generatedAt: _asString(json['generated_at']),
      sharedTotal: _asDouble(expenses['total']),
      sharedCount: _asInt(expenses['count']),
      byCategory: _asMapList(expenses['by_category']),
      splits: _asMapList(expenses['splits']),
      handoffsTotal: total,
      handoffsCompleted: completed,
      completionRate: rate,
      handoffByStatus: byStatus,
      newTrips: _asInt(footprint['new_trips']),
      newMemories: _asInt(footprint['new_memories']),
      newPhotos: _asInt(footprint['new_photos']),
      cities: _asStringList(footprint['cities']),
      highlights: _asStringList(json['highlights']),
    );
  }

  /// 完成率（0..1，安全夹取）。
  double get safeCompletionRate =>
      handoffsTotal <= 0 ? 0 : completionRate.clamp(0.0, 1.0);

  /// 完成率百分比（四舍五入取整，与服务端 highlights 文案口径一致）。
  int get completionPercent => (safeCompletionRate * 100).round();

  /// 整周没有任何公共记录（支出 / 交接 / 足迹增量全为 0）。
  bool get isEmpty =>
      sharedCount == 0 &&
      handoffsTotal == 0 &&
      newTrips == 0 &&
      newMemories == 0 &&
      newPhotos == 0;
}

// ---------------------------------------------------------------------------
// 错误文案
// ---------------------------------------------------------------------------

/// 把异常转成给用户看的中文提示。
///
/// - 401：登录 / API Key 失效；
/// - 403：无权限（附服务端原因，如「仅上传者本人可删除该文档」）；
/// - 404：内容不存在或已删除；
/// - statusCode 0：网络 / 超时（message 已由 service 写成中文）；
/// - 其他（如 400 invalid_body）：直接展示服务端中文校验信息。
String describeV20Error(
  Object error, {
  String fallback = '操作失败，请稍后重试',
}) {
  if (error is ApiException) {
    final msg = error.message.trim();
    switch (error.statusCode) {
      case 401:
        return '登录状态已失效，请检查 API Key 后重试';
      case 403:
        return msg.isNotEmpty ? '没有权限：$msg' : '没有权限执行该操作';
      case 404:
        return msg.isNotEmpty ? msg : '内容不存在或已删除，请刷新后重试';
      case 0:
        return msg.isNotEmpty ? msg : '网络连接失败，请检查网络后重试';
    }
    if (msg.isNotEmpty) return msg;
    return fallback;
  }
  return fallback;
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

class V20Service {
  V20Service({
    required String baseUrl,
    required String apiKey,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 20),
  }) : baseUrl = baseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
       apiKey = apiKey.trim(),
       _http = httpClient ?? http.Client();

  /// 复用 `LifeOsApiClient` 的 `baseUrl` / `apiKey`（如 `state.client`）。
  factory V20Service.fromClient(
    LifeOsApiClient client, {
    http.Client? httpClient,
    Duration timeout = const Duration(seconds: 20),
  }) => V20Service(
    baseUrl: client.baseUrl,
    apiKey: client.apiKey,
    httpClient: httpClient,
    timeout: timeout,
  );

  /// 规范化后的服务根地址（无末尾斜杠）。
  final String baseUrl;
  final String apiKey;
  final Duration timeout;
  final http.Client _http;

  Map<String, String> get _authHeaders => <String, String>{
    if (apiKey.isNotEmpty) 'X-API-Key': apiKey,
  };

  Map<String, String> get _jsonHeaders => <String, String>{
    'Content-Type': 'application/json',
    ..._authHeaders,
  };

  Uri _buildUri(String path, Map<String, String>? query) {
    final uri = Uri.parse('$baseUrl$path');
    if (query == null || query.isEmpty) return uri;
    return uri.replace(
      queryParameters: <String, String>{...uri.queryParameters, ...query},
    );
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, String>? query,
  }) async {
    final uri = _buildUri(path, query);
    late http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await _http.get(uri, headers: _authHeaders).timeout(timeout);
        case 'POST':
          res = await _http
              .post(
                uri,
                headers: _jsonHeaders,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout);
        case 'PUT':
          res = await _http
              .put(
                uri,
                headers: _jsonHeaders,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout);
        case 'PATCH':
          res = await _http
              .patch(
                uri,
                headers: _jsonHeaders,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout);
        case 'DELETE':
          // Fastify 收到空请求体但带 Content-Type: application/json 会报 400，故 DELETE 只带鉴权头。
          res = await _http.delete(uri, headers: _authHeaders).timeout(timeout);
        default:
          throw ArgumentError('Unsupported method: $method');
      }
    } on TimeoutException {
      throw ApiException(0, '请求超时，请检查网络后重试');
    } on http.ClientException {
      throw ApiException(0, '网络连接失败，请检查网络后重试');
    } on ApiException {
      rethrow;
    } catch (_) {
      throw ApiException(0, '网络异常，请稍后重试');
    }

    var decoded = <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        final dynamic raw = jsonDecode(utf8.decode(res.bodyBytes));
        if (raw is Map) {
          decoded = <String, dynamic>{};
          raw.forEach((k, v) => decoded[k.toString()] = v);
        } else if (res.statusCode >= 200 && res.statusCode < 300) {
          throw ApiException(res.statusCode, '响应格式异常');
        }
      } on ApiException {
        rethrow;
      } catch (_) {
        if (res.statusCode >= 200 && res.statusCode < 300) {
          throw ApiException(res.statusCode, '响应格式异常');
        }
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw apiExceptionFromResponse(res.statusCode, decoded);
    }
    return decoded;
  }

  String _seg(String raw) => Uri.encodeComponent(raw.trim());

  // ---------------------------- 资产维护 ----------------------------

  /// GET `/api/assets/:assetId/maintenance`。
  Future<V20AssetMaintenance> getAssetMaintenance(String assetId) async {
    final json = await _send('GET', '/api/assets/${_seg(assetId)}/maintenance');
    return V20AssetMaintenance.fromJson(json);
  }

  /// POST `/api/assets/:assetId/maintenance-plans`（201）。返回创建出的计划。
  Future<Map<String, dynamic>> createMaintenancePlan(
    String assetId,
    Map<String, dynamic> body,
  ) async {
    final json = await _send(
      'POST',
      '/api/assets/${_seg(assetId)}/maintenance-plans',
      body: body,
    );
    return _asMap(json['plan']);
  }

  /// PUT `/api/assets/maintenance-plans/:planId`。返回更新后的计划。
  Future<Map<String, dynamic>> updateMaintenancePlan(
    String planId,
    Map<String, dynamic> body,
  ) async {
    final json = await _send(
      'PUT',
      '/api/assets/maintenance-plans/${_seg(planId)}',
      body: body,
    );
    return _asMap(json['plan']);
  }

  /// PATCH `/api/assets/maintenance-plans/:planId`（与 PUT 同义，局部更新）。
  Future<Map<String, dynamic>> patchMaintenancePlan(
    String planId,
    Map<String, dynamic> body,
  ) async {
    final json = await _send(
      'PATCH',
      '/api/assets/maintenance-plans/${_seg(planId)}',
      body: body,
    );
    return _asMap(json['plan']);
  }

  /// DELETE `/api/assets/maintenance-plans/:planId`（软删）。
  Future<void> deleteMaintenancePlan(String planId) async {
    await _send('DELETE', '/api/assets/maintenance-plans/${_seg(planId)}');
  }

  /// POST `/api/assets/maintenance-plans/:planId/complete`。
  ///
  /// [doneAt] 省略时由服务端按上海时区今天落库；[costCents] 为「分」；
  /// [note] / [doneBy] 为空则不下发。返回新日志 + 更新后的计划（含推算的 next_due_date）。
  Future<V20MaintenanceCompleteResult> completeMaintenancePlan(
    String planId, {
    String? doneAt,
    int? costCents,
    String? note,
    String? doneBy,
  }) async {
    final doneAtTrim = doneAt?.trim() ?? '';
    final noteTrim = note?.trim() ?? '';
    final doneByTrim = doneBy?.trim() ?? '';
    final body = <String, dynamic>{
      if (doneAtTrim.isNotEmpty) 'done_at': doneAtTrim,
      'cost_cents': ?costCents,
      if (noteTrim.isNotEmpty) 'note': noteTrim,
      if (doneByTrim.isNotEmpty) 'done_by': doneByTrim,
    };
    final json = await _send(
      'POST',
      '/api/assets/maintenance-plans/${_seg(planId)}/complete',
      body: body,
    );
    return V20MaintenanceCompleteResult.fromJson(json);
  }

  // ---------------------------- 票据文档 ----------------------------

  /// GET `/api/assets/:assetId/documents`（仅返回 family 可见 + 本人私有）。
  Future<List<Map<String, dynamic>>> listAssetDocuments(String assetId) async {
    final json = await _send('GET', '/api/assets/${_seg(assetId)}/documents');
    return _asMapList(json['documents']);
  }

  /// POST `/api/assets/:assetId/documents`（201）。返回创建出的文档。
  Future<Map<String, dynamic>> createAssetDocument(
    String assetId,
    Map<String, dynamic> body,
  ) async {
    final json = await _send(
      'POST',
      '/api/assets/${_seg(assetId)}/documents',
      body: body,
    );
    return _asMap(json['document']);
  }

  /// DELETE `/api/assets/documents/:id`（仅上传者本人可删，他人 403）。
  Future<void> deleteAssetDocument(String id) async {
    await _send('DELETE', '/api/assets/documents/${_seg(id)}');
  }

  // ---------------------------- 家庭回忆 ----------------------------

  /// GET `/api/family/memories/feed`。可传 [tz] / [now]（服务端调试口径，一般省略）。
  Future<V20MemoriesFeed> getFamilyMemoriesFeed({String? tz, String? now}) async {
    final json = await _send(
      'GET',
      '/api/family/memories/feed',
      query: <String, String>{
        if (tz != null && tz.trim().isNotEmpty) 'tz': tz.trim(),
        if (now != null && now.trim().isNotEmpty) 'now': now.trim(),
      },
    );
    return V20MemoriesFeed.fromJson(json);
  }

  // ---------------------------- 家庭周报 ----------------------------

  /// GET `/api/reports/family/weekly?week_start=YYYY-MM-DD`（week_start 必须是周一）。
  Future<V20FamilyWeekly> getFamilyWeeklyReport(String weekStart) async {
    final ws = weekStart.trim();
    final json = await _send(
      'GET',
      '/api/reports/family/weekly',
      query: <String, String>{'week_start': ws},
    );
    return V20FamilyWeekly.fromJson(json);
  }
}
