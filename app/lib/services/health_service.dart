// 健康数据域（LifeOS v1.6 · C 手环/健康接入）客户端服务 + 纯函数助手。
//
// 设计要点：
//  - 不改 api_client.dart：HealthService 复用现有 LifeOsApiClient 的 baseUrl / apiKey /
//    authHeaders 约定（X-API-Key），直接用 package:http 调 /api/health/* 五个接口；
//  - 服务端是唯一事实来源：缺失指标一律为 null（不补 0），页面显示「暂无数据」；
//  - 所有解析都走下面的纯函数（fromJson / buildHealthTrendSlots / formatSleepMinutes …），
//    便于 app/test/health_test.dart 在没有网络的情况下验证；
//  - 支持注入 http.Client（package:http/testing.dart 的 MockClient），测试无需真实网络。

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'ai_boundary_guard.dart';
import 'api_client.dart';
import 'vision_preprocess_service.dart';

/// 健康接口错误（保留服务端 error 代码，便于区分 503 llm_not_configured 等降级场景）。
class HealthServiceException implements Exception {
  final int statusCode;
  final String code;
  final String message;

  const HealthServiceException(this.statusCode, this.code, this.message);

  /// 服务端未配置视觉大模型 → 识图不可用，应引导用户手动补录 / 导入 CSV。
  bool get isLlmNotConfigured =>
      statusCode == 503 && code == 'llm_not_configured';

  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// 模型
// ---------------------------------------------------------------------------

int? _asInt(Object? v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.round() : null;
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  final d = num.tryParse(s);
  return d == null || !d.isFinite ? null : d.round();
}

String? _asString(Object? v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

Map<String, dynamic> _asMap(Object? v) =>
    v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};

/// 一天的健康数据（对应 GET /api/health/daily 的 days[i]）。
/// 缺失指标为 null；真实的 0 保留为 0。
class HealthDay {
  final String date;
  final int? steps;
  final int? restingHr;
  final int? sleepScore;
  final int? sleepMinutes;
  final String source;
  final String sourceLabel;
  final String? sourceDevice;
  final int sourcePriority;
  final String? recordedAt;
  final String updatedAt;

  const HealthDay({
    required this.date,
    this.steps,
    this.restingHr,
    this.sleepScore,
    this.sleepMinutes,
    required this.source,
    required this.sourceLabel,
    this.sourceDevice,
    this.sourcePriority = 0,
    this.recordedAt,
    this.updatedAt = '',
  });

  factory HealthDay.fromJson(Map<String, dynamic> json) {
    final source = (json['source'] ?? '').toString();
    final label = _asString(json['source_label']);
    return HealthDay(
      date: (json['date'] ?? json['metric_date'] ?? '').toString(),
      steps: _asInt(json['steps']),
      restingHr: _asInt(json['resting_hr']),
      sleepScore: _asInt(json['sleep_score']),
      sleepMinutes: _asInt(json['sleep_minutes'] ?? json['sleep_duration_min']),
      source: source,
      sourceLabel: label ?? source,
      sourceDevice: _asString(json['source_device']),
      sourcePriority: _asInt(json['source_priority']) ?? 0,
      recordedAt: _asString(json['recorded_at']),
      updatedAt: (json['updated_at'] ?? '').toString(),
    );
  }

  bool get hasAnyMetric =>
      steps != null ||
      restingHr != null ||
      sleepScore != null ||
      sleepMinutes != null;
}

/// GET /api/health/daily 的响应：只含真实存在的行，缺失日不会出现。
class HealthDailyResult {
  final String from;
  final String to;
  final List<HealthDay> days;
  final bool llmConfigured;

  const HealthDailyResult({
    required this.from,
    required this.to,
    required this.days,
    required this.llmConfigured,
  });
}

/// 导入结果里被跳过的行（解析失败、空行或冲突未更新）。
class HealthSkippedRow {
  final int row;
  final String? date;
  final String code;
  final String reason;

  const HealthSkippedRow({
    required this.row,
    this.date,
    required this.code,
    required this.reason,
  });

  factory HealthSkippedRow.fromJson(Map<String, dynamic> json) =>
      HealthSkippedRow(
        row: _asInt(json['row']) ?? 0,
        date: _asString(json['date']),
        code: (json['code'] ?? 'skipped').toString(),
        reason: (json['reason'] ?? '未更新').toString(),
      );
}

/// POST /api/health/import 的响应：统计 + 跳过原因。
class HealthImportSummary {
  final int total;
  final int inserted;
  final int updated;
  final int merged;
  final int skipped;
  final List<String> dates;
  final List<HealthSkippedRow> skippedRows;
  final String sourceLabel;

  const HealthImportSummary({
    required this.total,
    required this.inserted,
    required this.updated,
    required this.merged,
    required this.skipped,
    this.dates = const [],
    this.skippedRows = const [],
    this.sourceLabel = 'CSV 导入',
  });

  factory HealthImportSummary.fromJson(Map<String, dynamic> json) =>
      HealthImportSummary(
        total: _asInt(json['total']) ?? 0,
        inserted: _asInt(json['inserted']) ?? 0,
        updated: _asInt(json['updated']) ?? 0,
        merged: _asInt(json['merged']) ?? 0,
        skipped: _asInt(json['skipped']) ?? 0,
        dates: (json['dates'] as List? ?? const [])
            .map((e) => e.toString())
            .toList(),
        skippedRows: (json['skipped_rows'] as List? ?? const [])
            .whereType<Map>()
            .map((m) => HealthSkippedRow.fromJson(Map<String, dynamic>.from(m)))
            .toList(),
        sourceLabel: _asString(json['source_label']) ?? 'CSV 导入',
      );

  /// 一行中文摘要，用于结果弹窗/测试。
  String get summaryLine =>
      '共 $total 行：新增 $inserted、更新 $updated、合并补空 $merged、跳过 $skipped';
}

/// 截图识图只提取的 5 个白名单字段；不确定的一律为 null。
class HealthRecognizeFields {
  final String? date;
  final int? steps;
  final int? restingHr;
  final int? sleepScore;
  final int? sleepMinutes;

  const HealthRecognizeFields({
    this.date,
    this.steps,
    this.restingHr,
    this.sleepScore,
    this.sleepMinutes,
  });

  factory HealthRecognizeFields.fromJson(Map<String, dynamic> json) =>
      HealthRecognizeFields(
        date: _asString(json['date']),
        steps: _asInt(json['steps']),
        restingHr: _asInt(json['resting_hr']),
        sleepScore: _asInt(json['sleep_score']),
        sleepMinutes: _asInt(json['sleep_minutes']),
      );
}

/// POST /api/health/recognize 的响应（只提取、不落库）。
class HealthRecognizeResult {
  final HealthRecognizeFields fields;
  final List<String> warnings;
  final String model;
  final int? usageTotalTokens;

  const HealthRecognizeResult({
    required this.fields,
    this.warnings = const [],
    this.model = '',
    this.usageTotalTokens,
  });

  factory HealthRecognizeResult.fromJson(Map<String, dynamic> json) {
    final usage = _asMap(json['usage']);
    return HealthRecognizeResult(
      fields: HealthRecognizeFields.fromJson(_asMap(json['fields'])),
      warnings: (json['warnings'] as List? ?? const [])
          .map((e) => e.toString())
          .toList(),
      model: (json['model'] ?? '').toString(),
      usageTotalTokens: _asInt(usage['total_tokens']),
    );
  }
}

/// POST /api/health/records 的响应：本次 upsert 的结果 + 当天最新健康行。
class HealthSaveResult {
  final String action;
  final String? code;
  final String? reason;
  final String source;
  final String sourceLabel;
  final HealthDay? day;

  const HealthSaveResult({
    required this.action,
    this.code,
    this.reason,
    required this.source,
    required this.sourceLabel,
    this.day,
  });

  factory HealthSaveResult.fromJson(Map<String, dynamic> json) {
    final outcome = _asMap(json['outcome']);
    final dayRaw = json['day'];
    return HealthSaveResult(
      action: (outcome['action'] ?? '').toString(),
      code: _asString(outcome['code']),
      reason: _asString(outcome['reason']),
      source: (outcome['source'] ?? '').toString(),
      sourceLabel: _asString(outcome['source_label']) ?? '',
      day: dayRaw is Map
          ? HealthDay.fromJson(Map<String, dynamic>.from(dayRaw))
          : null,
    );
  }

  /// 给用户看的一句话结果。
  String get message {
    switch (action) {
      case 'inserted':
        return '已保存（新增）';
      case 'updated':
        return '已保存并更新';
      case 'merged':
        return '已保存：只补充了原来缺失的字段';
      case 'skipped':
        return '未更新：${reason ?? (code == 'lower_priority' ? '已有更高优先级来源的数据' : '已有更新的数据')}';
      default:
        return '已提交';
    }
  }
}

// ---------------------------------------------------------------------------
// 纯函数助手（日期 / 展示格式 / 7 天轴）
// ---------------------------------------------------------------------------

String _two(int n) => n.toString().padLeft(2, '0');

/// DateTime → YYYY-MM-DD（本地日历日，不含时间）。
String formatYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

/// 只保留日期部分（本地时区）。
DateTime healthDateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 步数千分位：「8532」→「8,532」；null →「暂无数据」。
String formatStepsValue(int? steps) {
  if (steps == null) return '暂无数据';
  final neg = steps < 0;
  final digits = steps.abs().toString();
  final buf = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
    buf.write(digits[i]);
  }
  return neg ? '-$buf' : buf.toString();
}

/// 静息心率：「61」→「61」；null →「暂无数据」。
String formatHeartRateValue(int? bpm) => bpm == null ? '暂无数据' : '$bpm';

/// 睡眠评分：「88」→「88」；null →「暂无数据」。
String formatSleepScoreValue(int? score) => score == null ? '暂无数据' : '$score';

/// 睡眠时长（分钟）→ 中文可读文本；null →「暂无数据」。
/// 445 →「7 小时 25 分」；450 →「7 小时 30 分」；0 →「0 分钟」。
String formatSleepMinutes(int? minutes) {
  if (minutes == null) return '暂无数据';
  if (minutes <= 0) return '0 分钟';
  final h = minutes ~/ 60;
  final m = minutes % 60;
  if (h == 0) return '$m 分钟';
  if (m == 0) return '$h 小时';
  return '$h 小时 $m 分';
}

/// ISO 时间戳 →「YYYY-MM-DD HH:mm」；[toLocal] 为 true 时转本地时区。
/// null / 空 / 无法解析 →「暂无」或原样返回。
String formatHealthDateTime(String? iso, {bool toLocal = true}) {
  final raw = iso?.trim() ?? '';
  if (raw.isEmpty) return '暂无';
  final dt = DateTime.tryParse(raw);
  if (dt == null) return raw;
  final v = toLocal ? dt.toLocal() : dt;
  return '${v.year.toString().padLeft(4, '0')}-${_two(v.month)}-${_two(v.day)} ${_two(v.hour)}:${_two(v.minute)}';
}

/// 7 天趋势轴上的一个位置：day 为 null 表示当天「暂无数据」（不是 0）。
class HealthTrendSlot {
  /// YYYY-MM-DD
  final String date;

  /// MM-DD（图表下方短标签）
  final String label;
  final HealthDay? day;

  const HealthTrendSlot({required this.date, required this.label, this.day});

  bool get missing => day == null;
}

/// 以 [today] 为最后一天，生成连续 [length] 天（默认 7）的趋势轴（时间升序）。
/// [days] 里没有的日期 → day == null；超出窗口的行被忽略；重复日期取最后一条。
/// 缺失日不会补 0，也不会生成假的 HealthDay。
List<HealthTrendSlot> buildHealthTrendSlots({
  required List<HealthDay> days,
  required DateTime today,
  int length = 7,
}) {
  final n = length < 1 ? 1 : length;
  final byDate = <String, HealthDay>{};
  for (final d in days) {
    if (d.date.isNotEmpty) byDate[d.date] = d;
  }
  final first = DateTime(today.year, today.month, today.day - (n - 1));
  final slots = <HealthTrendSlot>[];
  for (var i = 0; i < n; i++) {
    final dt = DateTime(first.year, first.month, first.day + i);
    final key = formatYmd(dt);
    slots.add(
      HealthTrendSlot(
        date: key,
        label: '${_two(dt.month)}-${_two(dt.day)}',
        day: byDate[key],
      ),
    );
  }
  return slots;
}

/// 归一化手动录入的日期输入：支持 2026-12-20 / 2026/12/20 / 2026.12.20 / 2026-12-2。
/// 非法（含 2 月 30 日这类不存在的日期）返回 null。
String? normalizeHealthDateInput(String? raw) {
  final s = (raw ?? '').trim();
  final m = RegExp(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})$').firstMatch(s);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (y < 1900 || y > 2200 || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  final dt = DateTime(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return formatYmd(dt);
}

/// 识图上传/图片选择的结果（字节 + mime）。
class HealthPickedImage {
  final Uint8List bytes;
  final String mime;
  const HealthPickedImage(this.bytes, this.mime);
}

/// 图片选择器函数类型：默认真实实现使用 image_picker，测试可注入假实现。
typedef HealthImagePicker = Future<HealthPickedImage?> Function();

// ---------------------------------------------------------------------------
// 服务
// ---------------------------------------------------------------------------

/// 健康数据 HTTP 服务：对应 /api/health/daily、/latest、/records、/import、/recognize。
class HealthService {
  final LifeOsApiClient client;
  final http.Client _http;
  final Duration timeout;
  final VisionPreprocessService _preprocess;

  HealthService(
    this.client, {
    http.Client? httpClient,
    VisionPreprocessService? visionPreprocess,
    this.timeout = const Duration(seconds: 30),
  }) : _http = httpClient ?? http.Client(),
       _preprocess = visionPreprocess ?? VisionPreprocessService();

  Map<String, String> get _jsonHeaders => {
    'Content-Type': 'application/json; charset=utf-8',
    ...client.authHeaders,
  };

  String get _base => client.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  Uri _uri(String path, [Map<String, String>? query]) {
    if (_base.isEmpty) {
      throw const HealthServiceException(
        0,
        'not_configured',
        '尚未配置服务器地址，请先在设置中填写',
      );
    }
    final uri = Uri.parse('$_base$path');
    if (query == null || query.isEmpty) return uri;
    return uri.replace(queryParameters: {...uri.queryParameters, ...query});
  }

  Map<String, dynamic> _decode(http.Response res) {
    Map<String, dynamic> map = <String, dynamic>{};
    var parsedOk = true;
    try {
      final text = res.bodyBytes.isEmpty ? '' : utf8.decode(res.bodyBytes);
      final decoded = text.isEmpty ? <String, dynamic>{} : jsonDecode(text);
      if (decoded is Map) {
        map = Map<String, dynamic>.from(decoded);
      } else {
        parsedOk = false;
      }
    } catch (_) {
      parsedOk = false;
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final code = (map['error'] ?? 'request_failed').toString();
      final message =
          (map['message'] ?? map['error'] ?? '请求失败（HTTP ${res.statusCode}）')
              .toString();
      throw HealthServiceException(res.statusCode, code, message);
    }
    if (!parsedOk) {
      throw HealthServiceException(res.statusCode, 'bad_response', '服务器响应格式异常');
    }
    return map;
  }

  Future<Map<String, dynamic>> _get(
    String path, {
    Map<String, String>? query,
  }) async {
    try {
      final res = await _http
          .get(_uri(path, query), headers: client.authHeaders)
          .timeout(timeout);
      return _decode(res);
    } on HealthServiceException {
      rethrow;
    } on TimeoutException {
      throw const HealthServiceException(0, 'timeout', '请求超时，请检查网络后重试');
    } catch (e) {
      throw HealthServiceException(0, 'network_error', '网络异常：$e');
    }
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    Duration? timeoutOverride,
  }) async {
    try {
      final res = await _http
          .post(_uri(path), headers: _jsonHeaders, body: jsonEncode(body))
          .timeout(timeoutOverride ?? timeout);
      return _decode(res);
    } on HealthServiceException {
      rethrow;
    } on TimeoutException {
      throw const HealthServiceException(0, 'timeout', '请求超时，请检查网络后重试');
    } catch (e) {
      throw HealthServiceException(0, 'network_error', '网络异常：$e');
    }
  }

  /// 范围查询（默认近 7 天，含今天；服务端只返回真实存在的行）。
  Future<HealthDailyResult> fetchDaily({
    int days = 7,
    String? from,
    String? to,
  }) async {
    final query = <String, String>{
      if (from != null && from.isNotEmpty) 'from': from,
      if (to != null && to.isNotEmpty) 'to': to,
      if ((from == null || from.isEmpty) && (to == null || to.isEmpty))
        'days': '$days',
    };
    final json = await _get('/api/health/daily', query: query);
    final list = (json['days'] as List? ?? const [])
        .whereType<Map>()
        .map((m) => HealthDay.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    return HealthDailyResult(
      from: (json['from'] ?? '').toString(),
      to: (json['to'] ?? '').toString(),
      days: list,
      llmConfigured: json['llm_configured'] == true,
    );
  }

  /// 最新一条健康记录（不晚于 on_or_before / 今天）；没有则 null。
  Future<HealthDay?> fetchLatest({String? onOrBefore}) async {
    final json = await _get(
      '/api/health/latest',
      query: (onOrBefore != null && onOrBefore.isNotEmpty)
          ? {'on_or_before': onOrBefore}
          : null,
    );
    final raw = json['latest'];
    return raw is Map
        ? HealthDay.fromJson(Map<String, dynamic>.from(raw))
        : null;
  }

  /// 手动补录 / 截图确认后保存。未提供的指标不上送（服务端不覆盖已有值；空字段保持 null，不按 0 存）。
  Future<HealthSaveResult> saveRecord({
    required String date,
    int? steps,
    int? restingHr,
    int? sleepScore,
    int? sleepMinutes,
    String source = 'manual',
    String? sourceDevice,
  }) async {
    final body = <String, dynamic>{
      'date': date,
      'source': source,
      // 只上送非 null 指标：缺失字段不上送，服务端保留 null，不会按 0 保存。
      'steps': ?steps,
      'resting_hr': ?restingHr,
      'sleep_score': ?sleepScore,
      'sleep_minutes': ?sleepMinutes,
      if (sourceDevice != null && sourceDevice.trim().isNotEmpty)
        'source_device': sourceDevice.trim(),
    };
    final json = await _post('/api/health/records', body);
    return HealthSaveResult.fromJson(json);
  }

  /// CSV 导入（华为运动健康 / 通用列名），服务端按来源优先级 upsert 并返回统计与跳过原因。
  Future<HealthImportSummary> importCsv(
    String csv, {
    String? filename,
    String? device,
  }) async {
    final body = <String, dynamic>{
      'csv': csv,
      if (filename != null && filename.trim().isNotEmpty)
        'filename': filename.trim(),
      if (device != null && device.trim().isNotEmpty) 'device': device.trim(),
    };
    final json = await _post(
      '/api/health/import',
      body,
      timeoutOverride: const Duration(seconds: 60),
    );
    return HealthImportSummary.fromJson(json);
  }

  /// 截图识图：只提取 5 个白名单字段，不落库；用户确认后再调 [saveRecord]（source: screenshot_ai）。
  Future<HealthRecognizeResult> recognizeImage(
    List<int> bytes, {
    String mime = 'image/jpeg',
  }) async {
    final safeMime = mime == 'image/jpg' ? 'image/jpeg' : mime;
    final raw = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    // 先在本机 OCR 判定内容；失败/无法判定/命中健康等敏感内容都不上传云端。
    final precheck = await precheckClientImageForCloud(
      _preprocess,
      raw,
      kind: 'health',
      name: 'health',
      mimeType: safeMime,
    );
    if (!precheck.allowed) {
      throw HealthServiceException(
        422,
        precheck.boundary.reasonCode ?? 'client_boundary_blocked_image',
        precheck.reason ?? '图片未通过本机安全预检，不会上传云端模型。请改用手动补录。',
      );
    }
    final upload = precheck.preprocess!;
    final b64 = base64Encode(upload.bytes);
    final uploadMime = upload.mimeType;
    final json = await _post('/api/health/recognize', {
      'image_base64': 'data:$uploadMime;base64,$b64',
      'mime': uploadMime,
    }, timeoutOverride: const Duration(seconds: 90));
    return HealthRecognizeResult.fromJson(json);
  }
}
