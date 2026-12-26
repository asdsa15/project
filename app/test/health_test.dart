// LifeOS v1.6 · C 手环/健康数据接入 —— Flutter 侧测试。
//
// 覆盖：
//  1) health_service.dart 纯函数助手（展示格式 / 日期归一化 / 7 天趋势轴）与模型解析；
//  2) HealthService 的 HTTP 合约（MockClient：查询参数、只上送非空指标、错误码映射）；
//  3) HealthPage：三张卡、7 天趋势（CustomPaint 柱状图 + 指标切换）、缺失显示「暂无数据」而非 0、
//     加载失败重试、手动补录、CSV 导入（统计 + 跳过原因）、截图识图（只提取不落库 → 确认 → 保存）、
//     识图未配置大模型时的降级提示。
//
// 页面用注入的 _FakeHealthService 与假图片选择器，不依赖真实网络与 image_picker 平台通道。

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/health_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/health_service.dart';
import 'package:lifeos_app/widgets/health/health_metric_card.dart';
import 'package:lifeos_app/widgets/health/health_trend_chart.dart';

import 'ai_boundary_test_helpers.dart';

// ---------------------------------------------------------------------------
// 测试夹具
// ---------------------------------------------------------------------------

HealthDay _day({
  String date = '2026-12-19',
  int? steps,
  int? restingHr,
  int? sleepScore,
  int? sleepMinutes,
  String source = 'csv_import',
  String sourceLabel = 'CSV 导入',
  String? sourceDevice,
  String? recordedAt,
  String updatedAt = '2026-12-19T08:30:00',
}) => HealthDay(
  date: date,
  steps: steps,
  restingHr: restingHr,
  sleepScore: sleepScore,
  sleepMinutes: sleepMinutes,
  source: source,
  sourceLabel: sourceLabel,
  sourceDevice: sourceDevice,
  recordedAt: recordedAt,
  updatedAt: updatedAt,
);

/// 固定样例：7 天里只有 12-15、12-18、12-19 有记录（其余 4 天缺失）。
///  - 12-15：华为手环全指标；  - 12-18：真实 0 步 / 0 分钟睡眠，心率与评分缺失；
///  - 12-19：CSV 全指标（latest）。
HealthDailyResult _sampleDaily() => HealthDailyResult(
  from: '2026-12-14',
  to: '2026-12-20',
  llmConfigured: true,
  days: [
    _day(
      date: '2026-12-15',
      steps: 4321,
      restingHr: 62,
      sleepScore: 80,
      sleepMinutes: 420,
      source: 'huawei_health',
      sourceLabel: '华为运动健康',
      sourceDevice: 'HUAWEI Band 9',
    ),
    _day(
      date: '2026-12-18',
      steps: 0,
      restingHr: null,
      sleepScore: null,
      sleepMinutes: 0,
    ),
    _day(
      date: '2026-12-19',
      steps: 8532,
      restingHr: 58,
      sleepScore: 86,
      sleepMinutes: 445,
      sourceDevice: 'HUAWEI Band 9',
    ),
  ],
);

HealthDay _sampleLatest() => _day(
  date: '2026-12-19',
  steps: 8532,
  restingHr: 58,
  sleepScore: 86,
  sleepMinutes: 445,
  sourceDevice: 'HUAWEI Band 9',
  updatedAt: '2026-12-19T08:30:00',
);

class _FakeHealthService extends HealthService {
  _FakeHealthService()
    : super(LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'test-key'));

  HealthDailyResult daily = const HealthDailyResult(
    from: '2026-12-14',
    to: '2026-12-20',
    days: [],
    llmConfigured: true,
  );
  HealthDay? latest;

  HealthServiceException? fetchError;
  HealthServiceException? saveError;
  HealthServiceException? importError;
  HealthServiceException? recognizeError;

  HealthImportSummary importResult = const HealthImportSummary(
    total: 0,
    inserted: 0,
    updated: 0,
    merged: 0,
    skipped: 0,
  );
  HealthRecognizeResult? recognizeResult;

  int dailyCalls = 0;
  int latestCalls = 0;
  final List<Map<String, Object?>> savedRecords = [];
  String? lastImportedCsv;
  String? lastImportDevice;
  Uint8List? lastRecognizedBytes;
  String? lastRecognizedMime;

  @override
  Future<HealthDailyResult> fetchDaily({
    int days = 7,
    String? from,
    String? to,
  }) async {
    dailyCalls++;
    if (fetchError != null) throw fetchError!;
    return daily;
  }

  @override
  Future<HealthDay?> fetchLatest({String? onOrBefore}) async {
    latestCalls++;
    if (fetchError != null) throw fetchError!;
    return latest;
  }

  @override
  Future<HealthImportSummary> importCsv(
    String csv, {
    String? filename,
    String? device,
  }) async {
    lastImportedCsv = csv;
    lastImportDevice = device;
    if (importError != null) throw importError!;
    return importResult;
  }

  @override
  Future<HealthRecognizeResult> recognizeImage(
    List<int> bytes, {
    String mime = 'image/jpeg',
  }) async {
    lastRecognizedBytes = Uint8List.fromList(bytes);
    lastRecognizedMime = mime;
    if (recognizeError != null) throw recognizeError!;
    return recognizeResult ??
        const HealthRecognizeResult(fields: HealthRecognizeFields());
  }

  @override
  Future<HealthSaveResult> saveRecord({
    required String date,
    int? steps,
    int? restingHr,
    int? sleepScore,
    int? sleepMinutes,
    String source = 'manual',
    String? sourceDevice,
  }) async {
    savedRecords.add({
      'date': date,
      'steps': steps,
      'restingHr': restingHr,
      'sleepScore': sleepScore,
      'sleepMinutes': sleepMinutes,
      'source': source,
      'sourceDevice': sourceDevice,
    });
    if (saveError != null) throw saveError!;
    final label = source == 'screenshot_ai'
        ? '截图识图'
        : (source == 'manual' ? '手动补录' : source);
    final saved = HealthDay(
      date: date,
      steps: steps,
      restingHr: restingHr,
      sleepScore: sleepScore,
      sleepMinutes: sleepMinutes,
      source: source,
      sourceLabel: label,
      sourceDevice: sourceDevice,
      updatedAt: '2026-12-20T10:15:00',
    );
    // 模拟服务端 upsert：保存后 latest 变为这条记录（缺失字段保持 null）。
    latest = saved;
    return HealthSaveResult(
      action: 'inserted',
      source: source,
      sourceLabel: label,
      day: saved,
    );
  }
}

Future<void> _pumpPage(
  WidgetTester tester,
  _FakeHealthService fake, {
  HealthImagePicker? picker,
  DateTime? today,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: HealthPage(
        service: fake,
        imagePicker: picker,
        now: () => today ?? DateTime(2026, 12, 20, 9),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// 让 SnackBar 的自动消失计时器走完，避免测试结束时残留 Timer。
Future<void> _flushSnackBars(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 6));
  await tester.pumpAndSettle();
}

String _trendLabel(WidgetTester tester, String date) =>
    tester.widget<Text>(find.byKey(Key('health-trend-value-$date'))).data!;

HealthTrendPainter _trendPainter(WidgetTester tester, String metricName) =>
    tester
            .widget<CustomPaint>(
              find.byKey(Key('health-trend-canvas-$metricName')),
            )
            .painter
        as HealthTrendPainter;

http.Response _jsonResponse(Object body, [int status = 200]) =>
    http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

void main() {
  // -------------------------------------------------------------------------
  // 1. 纯函数助手
  // -------------------------------------------------------------------------
  group('health helpers · 展示格式', () {
    test('formatStepsValue：千分位，缺失为「暂无数据」，真实 0 保留为 0', () {
      expect(formatStepsValue(null), '暂无数据');
      expect(formatStepsValue(0), '0');
      expect(formatStepsValue(999), '999');
      expect(formatStepsValue(1000), '1,000');
      expect(formatStepsValue(8532), '8,532');
      expect(formatStepsValue(1234567), '1,234,567');
    });

    test('formatHeartRateValue / formatSleepScoreValue：null 与 0 区分', () {
      expect(formatHeartRateValue(null), '暂无数据');
      expect(formatHeartRateValue(58), '58');
      expect(formatHeartRateValue(0), '0');
      expect(formatSleepScoreValue(null), '暂无数据');
      expect(formatSleepScoreValue(86), '86');
      expect(formatSleepScoreValue(0), '0');
    });

    test('formatSleepMinutes：小时/分钟可读文本', () {
      expect(formatSleepMinutes(null), '暂无数据');
      expect(formatSleepMinutes(0), '0 分钟');
      expect(formatSleepMinutes(45), '45 分钟');
      expect(formatSleepMinutes(60), '1 小时');
      expect(formatSleepMinutes(445), '7 小时 25 分');
      expect(formatSleepMinutes(1440), '24 小时');
    });

    test('formatHealthDateTime：ISO → YYYY-MM-DD HH:mm，空/非法值有兜底', () {
      expect(formatHealthDateTime(null), '暂无');
      expect(formatHealthDateTime(''), '暂无');
      expect(formatHealthDateTime('   '), '暂无');
      expect(formatHealthDateTime('not-a-date'), 'not-a-date');
      expect(
        formatHealthDateTime('2026-12-19T08:30:00', toLocal: false),
        '2026-12-19 08:30',
      );
      final local = DateTime.parse('2026-12-19T08:30:00.000Z').toLocal();
      final expected =
          '${local.year.toString().padLeft(4, '0')}-${local.month.toString().padLeft(2, '0')}-'
          '${local.day.toString().padLeft(2, '0')} ${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
      expect(formatHealthDateTime('2026-12-19T08:30:00.000Z'), expected);
    });

    test('normalizeHealthDateInput：多种分隔符/一位月日，非法日期返回 null', () {
      expect(normalizeHealthDateInput('2026-12-20'), '2026-12-20');
      expect(normalizeHealthDateInput(' 2026/12/2 '), '2026-12-02');
      expect(normalizeHealthDateInput('2026.1.5'), '2026-01-05');
      expect(normalizeHealthDateInput('2024-02-29'), '2024-02-29');
      expect(normalizeHealthDateInput('2026-02-30'), isNull);
      expect(normalizeHealthDateInput('2026-13-01'), isNull);
      expect(normalizeHealthDateInput('2026-12-20T00:00:00'), isNull);
      expect(normalizeHealthDateInput('abc'), isNull);
      expect(normalizeHealthDateInput(''), isNull);
      expect(normalizeHealthDateInput(null), isNull);
    });
  });

  group('health helpers · 7 天趋势轴', () {
    test('连续 7 天升序，缺失日 day == null（不补 0），窗口外忽略', () {
      final today = DateTime(2026, 12, 20, 23, 59);
      final slots = buildHealthTrendSlots(
        days: [
          _day(date: '2026-12-13', steps: 1), // 窗口外
          _day(date: '2026-12-19', steps: 8532, restingHr: 58),
          _day(date: '2026-12-15', steps: 4321),
          _day(date: '2026-12-19', steps: 8532, restingHr: 58), // 重复日期只保留一条
        ],
        today: today,
      );
      expect(slots.length, 7);
      expect(slots.map((s) => s.date).toList(), [
        '2026-12-14',
        '2026-12-15',
        '2026-12-16',
        '2026-12-17',
        '2026-12-18',
        '2026-12-19',
        '2026-12-20',
      ]);
      expect(slots.map((s) => s.label).toList(), [
        '12-14',
        '12-15',
        '12-16',
        '12-17',
        '12-18',
        '12-19',
        '12-20',
      ]);
      expect(slots[0].day, isNull);
      expect(slots[0].missing, isTrue);
      expect(slots[1].day?.steps, 4321);
      expect(slots[2].day, isNull);
      expect(slots[3].day, isNull);
      expect(slots[4].day, isNull);
      expect(slots[5].day?.restingHr, 58);
      expect(slots[6].day, isNull);
      expect(slots.where((s) => s.day == null).length, 5);
    });

    test('没有数据时仍是 7 个缺失槽位；跨月/跨年正确回退', () {
      final empty = buildHealthTrendSlots(
        days: const [],
        today: DateTime(2027, 1, 2),
      );
      expect(empty.map((s) => s.date).toList(), [
        '2026-12-27',
        '2026-12-28',
        '2026-12-29',
        '2026-12-30',
        '2026-12-31',
        '2027-01-01',
        '2027-01-02',
      ]);
      expect(empty.every((s) => s.day == null && s.missing), isTrue);
    });

    test('HealthTrendMetric.valueOf：缺失日/缺失指标为 null，真实 0 保留', () {
      final d = _day(date: '2026-12-18', steps: 0, sleepMinutes: 0);
      expect(HealthTrendMetric.steps.valueOf(d), 0);
      expect(HealthTrendMetric.sleepMinutes.valueOf(d), 0);
      expect(HealthTrendMetric.restingHr.valueOf(d), isNull);
      expect(HealthTrendMetric.sleepScore.valueOf(d), isNull);
      expect(HealthTrendMetric.steps.valueOf(null), isNull);
      expect(HealthTrendMetric.steps.shortLabel(null), '—');
      expect(HealthTrendMetric.steps.shortLabel(8532), '8532');
      expect(HealthTrendMetric.steps.shortLabel(12345), '1.2万');
      expect(HealthTrendMetric.sleepMinutes.shortLabel(445), '445分');
      expect(HealthTrendMetric.restingHr.shortLabel(58), '58');
    });
  });

  group('health models · JSON 解析', () {
    test('HealthDay.fromJson：null 字段保持 null；source_label 缺失回退 source；兼容别名', () {
      final d = HealthDay.fromJson({
        'metric_date': '2026-12-18',
        'steps': '7200',
        'resting_hr': null,
        'sleep_score': null,
        'sleep_duration_min': '445',
        'source': 'csv_import',
        'source_priority': 80,
        'updated_at': '2026-12-19T08:30:00.000Z',
      });
      expect(d.date, '2026-12-18');
      expect(d.steps, 7200);
      expect(d.restingHr, isNull);
      expect(d.sleepScore, isNull);
      expect(d.sleepMinutes, 445);
      expect(d.sourceLabel, 'csv_import');
      expect(d.sourcePriority, 80);
      expect(d.hasAnyMetric, isTrue);
      final empty = HealthDay.fromJson({
        'date': '2026-12-17',
        'steps': null,
        'resting_hr': null,
      });
      expect(empty.steps, isNull);
      expect(empty.hasAnyMetric, isFalse);
    });

    test(
      'HealthImportSummary.fromJson / HealthRecognizeResult.fromJson：缺失与跳过行',
      () {
        final s = HealthImportSummary.fromJson({
          'total': 6,
          'inserted': 2,
          'updated': 1,
          'merged': 1,
          'skipped': 2,
          'dates': ['2026-12-18', '2026-12-19'],
          'skipped_rows': [
            {
              'row': 4,
              'date': '2026-12-17',
              'code': 'invalid_row',
              'reason': '未找到有效指标',
            },
            {'row': 7, 'code': 'invalid_date', 'reason': '日期无法识别'},
          ],
        });
        expect(s.summaryLine, '共 6 行：新增 2、更新 1、合并补空 1、跳过 2');
        expect(s.dates, ['2026-12-18', '2026-12-19']);
        expect(s.skippedRows.length, 2);
        expect(s.skippedRows[0].row, 4);
        expect(s.skippedRows[0].date, '2026-12-17');
        expect(s.skippedRows[1].date, isNull);
        expect(s.skippedRows[1].reason, '日期无法识别');

        final r = HealthRecognizeResult.fromJson({
          'fields': {
            'date': '2026-12-18',
            'steps': null,
            'resting_hr': 60,
            'sleep_score': null,
            'sleep_minutes': '445',
          },
          'warnings': ['步数不清晰，已留空'],
          'model': 'mock-vision',
          'usage': {'total_tokens': 321},
        });
        expect(r.fields.date, '2026-12-18');
        expect(r.fields.steps, isNull);
        expect(r.fields.restingHr, 60);
        expect(r.fields.sleepScore, isNull);
        expect(r.fields.sleepMinutes, 445);
        expect(r.warnings, ['步数不清晰，已留空']);
        expect(r.usageTotalTokens, 321);
        final empty = HealthRecognizeResult.fromJson({
          'fields': {'date': null, 'steps': null},
        });
        expect(empty.fields.date, isNull);
        expect(empty.fields.steps, isNull);
        expect(empty.warnings, isEmpty);
      },
    );

    test(
      'HealthSaveResult.message：inserted / updated / merged / skipped 文案',
      () {
        HealthSaveResult res(String action, {String? reason}) =>
            HealthSaveResult(
              action: action,
              reason: reason,
              source: 'manual',
              sourceLabel: '手动补录',
            );
        expect(res('inserted').message, '已保存（新增）');
        expect(res('updated').message, '已保存并更新');
        expect(res('merged').message, '已保存：只补充了原来缺失的字段');
        expect(
          res('skipped', reason: '已有更高优先级来源的数据').message,
          '未更新：已有更高优先级来源的数据',
        );
        expect(res('skipped').message, '未更新：已有更新的数据');
      },
    );
  });

  // -------------------------------------------------------------------------
  // 2. HealthService HTTP 合约（MockClient，无真实网络）
  // -------------------------------------------------------------------------
  group('HealthService · HTTP 合约', () {
    late List<http.Request> requests;

    HealthService service(MockClientHandler handler) {
      requests = [];
      final client = MockClient((req) async {
        requests.add(req);
        return handler(req);
      });
      return HealthService(
        LifeOsApiClient(baseUrl: 'http://lifeos.test/', apiKey: 'k-123'),
        httpClient: client,
        // 识图前会做本机 OCR 预检：注入可上传的运动健康截图文字，不依赖真实 ML Kit。
        visionPreprocess: allowedVisionPreprocess('运动健康 步数 7200 睡眠 445 分钟'),
      );
    }

    test(
      'fetchDaily：GET /api/health/daily?days=7，带 X-API-Key，缺失字段解析为 null',
      () async {
        final svc = service(
          (req) async => _jsonResponse({
            'from': '2026-12-14',
            'to': '2026-12-20',
            'count': 2,
            'llm_configured': true,
            'days': [
              {
                'date': '2026-12-18',
                'steps': 0,
                'resting_hr': null,
                'sleep_score': null,
                'sleep_minutes': null,
                'source': 'csv_import',
                'source_label': 'CSV 导入',
                'source_priority': 80,
              },
              {
                'date': '2026-12-19',
                'steps': 8532,
                'resting_hr': 58,
                'sleep_score': 86,
                'sleep_minutes': 445,
                'source': 'huawei_health',
                'source_label': '华为运动健康',
                'source_device': 'HUAWEI Band 9',
                'source_priority': 100,
              },
            ],
          }),
        );
        final res = await svc.fetchDaily(days: 7);
        expect(requests.single.method, 'GET');
        expect(requests.single.url.path, '/api/health/daily');
        expect(requests.single.url.queryParameters['days'], '7');
        expect(requests.single.headers['X-API-Key'], 'k-123');
        expect(res.from, '2026-12-14');
        expect(res.to, '2026-12-20');
        expect(res.llmConfigured, isTrue);
        expect(res.days.length, 2);
        expect(res.days[0].steps, 0);
        expect(res.days[0].restingHr, isNull);
        expect(res.days[1].sleepMinutes, 445);
        expect(res.days[1].sourceDevice, 'HUAWEI Band 9');
      },
    );

    test('fetchLatest：latest 为 null 时返回 null；带 onOrBefore 透传查询参数', () async {
      final nullSvc = service(
        (req) async => _jsonResponse({'latest': null, 'llm_configured': false}),
      );
      expect(await nullSvc.fetchLatest(), isNull);
      expect(requests.single.url.queryParameters, isEmpty);

      final svc = service(
        (req) async => _jsonResponse({
          'latest': {'date': '2026-12-18', 'steps': 100, 'resting_hr': null},
          'llm_configured': false,
        }),
      );
      final latest = await svc.fetchLatest(onOrBefore: '2026-12-18');
      expect(requests.single.url.queryParameters['on_or_before'], '2026-12-18');
      expect(latest?.date, '2026-12-18');
      expect(latest?.steps, 100);
      expect(latest?.restingHr, isNull);
    });

    test('saveRecord：只上送非 null 指标（缺失不按 0 发送），source 默认 manual', () async {
      final svc = service(
        (req) async => _jsonResponse({
          'outcome': {
            'date': '2026-12-20',
            'action': 'inserted',
            'source': 'manual',
            'source_label': '手动补录',
          },
          'day': {
            'date': '2026-12-20',
            'steps': 9876,
            'resting_hr': null,
            'sleep_score': null,
            'sleep_minutes': null,
            'source': 'manual',
            'source_label': '手动补录',
          },
        }),
      );
      final res = await svc.saveRecord(date: '2026-12-20', steps: 9876);
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/api/health/records');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body['date'], '2026-12-20');
      expect(body['source'], 'manual');
      expect(body['steps'], 9876);
      expect(body.containsKey('resting_hr'), isFalse);
      expect(body.containsKey('sleep_score'), isFalse);
      expect(body.containsKey('sleep_minutes'), isFalse);
      expect(res.action, 'inserted');
      expect(res.message, '已保存（新增）');
      expect(res.day?.steps, 9876);
      expect(res.day?.restingHr, isNull);
    });

    test('importCsv：POST /api/health/import，解析统计与跳过原因', () async {
      final svc = service(
        (req) async => _jsonResponse({
          'source': 'csv_import',
          'total': 3,
          'inserted': 1,
          'updated': 0,
          'merged': 0,
          'skipped': 2,
          'dates': ['2026-12-19'],
          'skipped_rows': [
            {
              'row': 2,
              'date': null,
              'code': 'invalid_date',
              'reason': '日期无法识别',
            },
            {
              'row': 4,
              'date': '2026-12-19',
              'code': 'lower_priority',
              'reason': '已有更高优先级来源的数据',
            },
          ],
          'source_label': 'CSV 导入',
        }),
      );
      final summary = await svc.importCsv(
        '\uFEFF日期,步数\n2026-12-19,8532',
        filename: 'band9.csv',
        device: 'HUAWEI Band 9',
      );
      final req = requests.single;
      expect(req.url.path, '/api/health/import');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body['csv'], '\uFEFF日期,步数\n2026-12-19,8532');
      expect(body['filename'], 'band9.csv');
      expect(body['device'], 'HUAWEI Band 9');
      expect(summary.total, 3);
      expect(summary.inserted, 1);
      expect(summary.skipped, 2);
      expect(summary.summaryLine, '共 3 行：新增 1、更新 0、合并补空 0、跳过 2');
      expect(summary.skippedRows[0].code, 'invalid_date');
      expect(summary.skippedRows[1].reason, '已有更高优先级来源的数据');
    });

    test('recognizeImage：发送 data URL、规范化 mime、解析 5 字段与 warnings', () async {
      final svc = service(
        (req) async => _jsonResponse({
          'fields': {
            'date': '2026-12-18',
            'steps': 7200,
            'resting_hr': null,
            'sleep_score': 82,
            'sleep_minutes': 445,
          },
          'warnings': ['静息心率不清晰，已留空'],
          'model': 'mock-vision',
          'usage': {'total_tokens': 120},
          'llm_configured': true,
        }),
      );
      final result = await svc.recognizeImage([1, 2, 3, 4], mime: 'image/jpg');
      final req = requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/api/health/recognize');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(
        body['image_base64'],
        'data:image/jpeg;base64,${base64Encode([1, 2, 3, 4])}',
      );
      expect(body['mime'], 'image/jpeg');
      expect(result.fields.date, '2026-12-18');
      expect(result.fields.steps, 7200);
      expect(result.fields.restingHr, isNull);
      expect(result.fields.sleepScore, 82);
      expect(result.fields.sleepMinutes, 445);
      expect(result.warnings, ['静息心率不清晰，已留空']);
      expect(result.usageTotalTokens, 120);
    });

    test(
      '错误映射：503 llm_not_configured / 400 bad_request / 非 JSON 500 / 空服务器地址',
      () async {
        final llmSvc = service(
          (req) async => _jsonResponse({
            'error': 'llm_not_configured',
            'message': '服务端未配置大模型（LLM）：截图识图暂不可用',
          }, 503),
        );
        await expectLater(
          llmSvc.recognizeImage([1, 2, 3]),
          throwsA(
            isA<HealthServiceException>()
                .having((e) => e.statusCode, 'statusCode', 503)
                .having((e) => e.code, 'code', 'llm_not_configured')
                .having(
                  (e) => e.isLlmNotConfigured,
                  'isLlmNotConfigured',
                  isTrue,
                )
                .having((e) => e.message, 'message', contains('未配置大模型')),
          ),
        );

        final badSvc = service(
          (req) async => _jsonResponse({
            'error': 'bad_request',
            'message': 'date 必填',
          }, 400),
        );
        await expectLater(
          badSvc.saveRecord(date: ''),
          throwsA(
            isA<HealthServiceException>()
                .having((e) => e.statusCode, 'statusCode', 400)
                .having((e) => e.code, 'code', 'bad_request')
                .having((e) => e.message, 'message', 'date 必填'),
          ),
        );

        final htmlSvc = service(
          (req) async => http.Response('<html>500</html>', 500),
        );
        await expectLater(
          htmlSvc.fetchDaily(),
          throwsA(
            isA<HealthServiceException>()
                .having((e) => e.statusCode, 'statusCode', 500)
                .having((e) => e.code, 'code', 'request_failed'),
          ),
        );

        final noServer = HealthService(
          LifeOsApiClient(baseUrl: '  ', apiKey: ''),
        );
        await expectLater(
          noServer.fetchDaily(),
          throwsA(
            isA<HealthServiceException>()
                .having((e) => e.statusCode, 'statusCode', 0)
                .having((e) => e.code, 'code', 'not_configured'),
          ),
        );
      },
    );
  });

  // -------------------------------------------------------------------------
  // 3. 趋势图组件：真实 0 vs 缺失
  // -------------------------------------------------------------------------
  group('HealthTrendChart', () {
    testWidgets('真实 0 显示「0」并画最小柱，缺失日显示「—」；Painter 数据与重绘判断', (tester) async {
      final slots = buildHealthTrendSlots(
        days: [
          _day(date: '2026-12-19', steps: 0),
          _day(date: '2026-12-20', steps: 10000),
        ],
        today: DateTime(2026, 12, 20),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: HealthTrendChart(slots: slots)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('—'), findsNWidgets(5));
      expect(find.text('0'), findsOneWidget);
      expect(find.text('1.0万'), findsOneWidget);
      expect(find.byKey(const Key('health-trend-empty-hint')), findsNothing);

      final painter = _trendPainter(tester, 'steps');
      expect(painter.values, [null, null, null, null, null, 0, 10000]);
      expect(
        painter.shouldRepaint(
          HealthTrendPainter(
            values: const [null, null, null, null, null, 0, 10000],
            barColor: painter.barColor,
            gridColor: painter.gridColor,
            missingColor: painter.missingColor,
          ),
        ),
        isFalse,
      );
      expect(
        painter.shouldRepaint(
          HealthTrendPainter(
            values: const [null, null, null, null, null, 0, 9000],
            barColor: painter.barColor,
            gridColor: painter.gridColor,
            missingColor: painter.missingColor,
          ),
        ),
        isTrue,
      );
    });

    testWidgets('HealthMetricCard：缺失不显示 0，显示「暂无数据」与副行缺失文案', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              child: HealthMetricCard(
                title: '睡眠',
                icon: Icons.bedtime_rounded,
                value: null,
                unit: '分',
                secondaryLabel: '时长',
                secondaryValue: null,
              ),
            ),
          ),
        ),
      );
      expect(find.text('暂无数据'), findsOneWidget);
      expect(find.text('时长：暂无数据'), findsOneWidget);
      expect(find.textContaining('0 分'), findsNothing);
    });
  });

  // -------------------------------------------------------------------------
  // 4. HealthPage 渲染与交互
  // -------------------------------------------------------------------------
  group('HealthPage · 三卡与 7 天趋势', () {
    testWidgets('有数据：三张卡、来源与更新时间、7 天趋势柱状图与缺失「—」', (tester) async {
      final fake = _FakeHealthService()
        ..daily = _sampleDaily()
        ..latest = _sampleLatest();
      await _pumpPage(tester, fake);

      // 三张卡
      expect(find.byType(HealthMetricCard), findsNWidgets(3));
      expect(find.text('步数'), findsWidgets);
      expect(find.text('静息心率'), findsWidgets);
      expect(find.text('睡眠'), findsOneWidget);

      // 卡值：步数带千分位、静息心率、睡眠评分 + 时长
      expect(find.text('8,532'), findsOneWidget);
      expect(find.text('步'), findsOneWidget);
      expect(find.text('58'), findsOneWidget);
      expect(find.text('次/分'), findsOneWidget);
      expect(find.text('86'), findsOneWidget);
      expect(find.text('分'), findsOneWidget);
      expect(find.text('时长：7 小时 25 分'), findsOneWidget);
      expect(find.text('暂无数据'), findsNothing);

      // 最新日期 + 来源与更新时间
      expect(find.textContaining('最新健康数据 · 2026-12-19'), findsOneWidget);
      final sourceLine = tester
          .widget<Text>(find.byKey(const Key('health-source-line')))
          .data!;
      expect(sourceLine, contains('来源：CSV 导入'));
      expect(sourceLine, contains('HUAWEI Band 9'));
      expect(sourceLine, contains('更新于 2026-12-19 08:30'));

      // 7 天趋势（CustomPaint）
      expect(find.byType(HealthTrendChart), findsOneWidget);
      expect(
        find.byKey(const Key('health-trend-canvas-steps')),
        findsOneWidget,
      );
      expect(find.text('近 7 天趋势'), findsOneWidget);
      for (var d = 14; d <= 20; d++) {
        final date = '2026-12-${d.toString().padLeft(2, '0')}';
        expect(
          find.byKey(Key('health-trend-day-$date')),
          findsOneWidget,
          reason: '缺少 $date 的日期标签',
        );
      }
      // 7 个槽位：12-14, 12-15, 12-16, 12-17, 12-18, 12-19, 12-20
      expect(_trendPainter(tester, 'steps').values, [
        null,
        4321,
        null,
        null,
        0,
        8532,
        null,
      ]);
      expect(_trendLabel(tester, '2026-12-14'), '—');
      expect(_trendLabel(tester, '2026-12-15'), '4321');
      expect(_trendLabel(tester, '2026-12-16'), '—');
      expect(_trendLabel(tester, '2026-12-17'), '—');
      expect(_trendLabel(tester, '2026-12-18'), '0'); // 真实 0
      expect(_trendLabel(tester, '2026-12-19'), '8532');
      expect(_trendLabel(tester, '2026-12-20'), '—');
      expect(find.text('—'), findsNWidgets(4));
      expect(find.byKey(const Key('health-trend-empty-hint')), findsNothing);
    });

    testWidgets('趋势指标可切换：静息心率 / 睡眠评分 / 睡眠时长', (tester) async {
      final fake = _FakeHealthService()
        ..daily = _sampleDaily()
        ..latest = _sampleLatest();
      await _pumpPage(tester, fake);

      await tester.tap(find.byKey(const Key('health-trend-metric-restingHr')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('health-trend-canvas-restingHr')),
        findsOneWidget,
      );
      expect(_trendPainter(tester, 'restingHr').values, [
        null,
        62,
        null,
        null,
        null,
        58,
        null,
      ]);
      expect(_trendLabel(tester, '2026-12-15'), '62');
      expect(_trendLabel(tester, '2026-12-19'), '58');
      expect(_trendLabel(tester, '2026-12-18'), '—'); // 当天有记录但心率缺失 → 仍为缺失
      expect(find.text('—'), findsNWidgets(5));

      await tester.ensureVisible(
        find.byKey(const Key('health-trend-metric-sleepScore')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('health-trend-metric-sleepScore')));
      await tester.pumpAndSettle();
      expect(_trendPainter(tester, 'sleepScore').values, [
        null,
        80,
        null,
        null,
        null,
        86,
        null,
      ]);
      expect(_trendLabel(tester, '2026-12-15'), '80');

      await tester.ensureVisible(
        find.byKey(const Key('health-trend-metric-sleepMinutes')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('health-trend-metric-sleepMinutes')),
      );
      await tester.pumpAndSettle();
      expect(_trendPainter(tester, 'sleepMinutes').values, [
        null,
        420,
        null,
        null,
        0,
        445,
        null,
      ]);
      expect(_trendLabel(tester, '2026-12-15'), '420分');
      expect(_trendLabel(tester, '2026-12-18'), '0分');
      expect(_trendLabel(tester, '2026-12-19'), '445分');
    });

    testWidgets('完全缺失：三张卡「暂无数据」、来源暂无、7 个「—」，不出现 0', (tester) async {
      final fake = _FakeHealthService();
      await _pumpPage(tester, fake);

      expect(find.byType(HealthMetricCard), findsNWidgets(3));
      expect(find.text('暂无数据'), findsNWidgets(3));
      expect(find.text('时长：暂无数据'), findsOneWidget);
      expect(find.text('来源：暂无数据'), findsOneWidget);
      expect(find.textContaining('最新健康数据'), findsOneWidget);

      expect(_trendPainter(tester, 'steps').values, List<int?>.filled(7, null));
      for (var d = 14; d <= 20; d++) {
        expect(
          _trendLabel(tester, '2026-12-${d.toString().padLeft(2, '0')}'),
          '—',
        );
      }
      expect(find.text('—'), findsNWidgets(7));
      expect(find.byKey(const Key('health-trend-empty-hint')), findsOneWidget);
      expect(find.text('近 7 天暂无步数记录'), findsOneWidget);

      // 绝不显示 0 或 0 值文案
      expect(find.text('0'), findsNothing);
      expect(find.text('0 分钟'), findsNothing);
      expect(find.text('0分'), findsNothing);
      expect(find.text('0 小时'), findsNothing);
    });

    testWidgets('只有步数且真实为 0：步数卡显示 0，心率/睡眠仍为「暂无数据」', (tester) async {
      final fake = _FakeHealthService()
        ..daily = HealthDailyResult(
          from: '2026-12-14',
          to: '2026-12-20',
          llmConfigured: true,
          days: [
            _day(
              date: '2026-12-20',
              steps: 0,
              source: 'manual',
              sourceLabel: '手动补录',
            ),
          ],
        )
        ..latest = _day(
          date: '2026-12-20',
          steps: 0,
          source: 'manual',
          sourceLabel: '手动补录',
        );
      await _pumpPage(tester, fake);

      // 步数卡：真实 0（趋势图 12-20 的数值标签也为 0，共两处）；心率/睡眠卡为「暂无数据」
      expect(
        find.descendant(
          of: find.byKey(const Key('health-card-steps')),
          matching: find.text('0'),
        ),
        findsOneWidget,
      );
      expect(find.text('0'), findsNWidgets(2));
      expect(find.text('暂无数据'), findsNWidgets(2)); // 心率卡 + 睡眠卡主值
      expect(find.text('时长：暂无数据'), findsOneWidget);
      final sourceLine = tester
          .widget<Text>(find.byKey(const Key('health-source-line')))
          .data!;
      expect(sourceLine, contains('来源：手动补录'));
      expect(sourceLine, contains('更新于'));
      expect(_trendPainter(tester, 'steps').values, [
        null,
        null,
        null,
        null,
        null,
        null,
        0,
      ]);
      expect(_trendLabel(tester, '2026-12-20'), '0');
      expect(find.text('—'), findsNWidgets(6));
    });

    testWidgets('加载失败：显示错误横幅与重试，重试成功后加载数据', (tester) async {
      final fake = _FakeHealthService()
        ..fetchError = const HealthServiceException(
          0,
          'network_error',
          '网络异常：连接被拒绝',
        );
      await _pumpPage(tester, fake);

      expect(find.byKey(const Key('health-error')), findsOneWidget);
      expect(find.textContaining('网络异常：连接被拒绝'), findsOneWidget);
      expect(find.text('暂无数据'), findsNWidgets(3)); // 失败时仍安全显示缺失态
      expect(fake.dailyCalls, 1);

      fake.fetchError = null;
      fake.daily = _sampleDaily();
      fake.latest = _sampleLatest();
      await tester.tap(find.byKey(const Key('health-retry')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('health-error')), findsNothing);
      expect(find.text('8,532'), findsOneWidget);
      expect(find.text('58'), findsOneWidget);
      expect(fake.dailyCalls, 2);
      expect(fake.latestCalls, 2);
    });
  });

  group('HealthPage · 手动补录', () {
    testWidgets('手动补录：空提交被拦截；只填步数则其余字段为 null 不按 0 保存；保存后刷新三卡', (tester) async {
      final fake = _FakeHealthService();
      await _pumpPage(tester, fake);

      await tester.tap(find.byKey(const Key('health-manual-add')));
      await tester.pumpAndSettle();
      expect(find.text('手动补录'), findsNWidgets(2)); // 页面按钮 + 弹窗标题
      final dateField = tester.widget<TextField>(
        find.byKey(const Key('health-record-date')),
      );
      expect(dateField.controller!.text, '2026-12-20'); // 默认今天

      // 空提交 → 校验提示，不发请求
      await tester.tap(find.byKey(const Key('health-record-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health-record-error')), findsOneWidget);
      expect(find.textContaining('至少填写一项健康指标'), findsOneWidget);
      expect(fake.savedRecords, isEmpty);

      // 非法日期 / 非数字被拦截
      await tester.enterText(
        find.byKey(const Key('health-record-date')),
        '2026-02-30',
      );
      await tester.enterText(
        find.byKey(const Key('health-record-steps')),
        'abc',
      );
      await tester.tap(find.byKey(const Key('health-record-save')));
      await tester.pumpAndSettle();
      final errText = tester
          .widget<Text>(find.byKey(const Key('health-record-error')))
          .data!;
      expect(errText, contains('日期格式不正确'));
      expect(errText, contains('步数需为整数'));
      expect(fake.savedRecords, isEmpty);

      // 合法提交：只填步数
      await tester.enterText(
        find.byKey(const Key('health-record-date')),
        '2026-12-20',
      );
      await tester.enterText(
        find.byKey(const Key('health-record-steps')),
        '9876',
      );
      await tester.tap(find.byKey(const Key('health-record-save')));
      await tester.pumpAndSettle();

      expect(fake.savedRecords.length, 1);
      final saved = fake.savedRecords.single;
      expect(saved['date'], '2026-12-20');
      expect(saved['steps'], 9876);
      expect(saved['restingHr'], isNull);
      expect(saved['sleepScore'], isNull);
      expect(saved['sleepMinutes'], isNull);
      expect(saved['source'], 'manual');

      // 弹窗关闭 → 刷新 → 新数据展示：步数 9,876；心率/睡眠保持「暂无数据」
      expect(find.text('确认识图结果'), findsNothing);
      expect(find.byKey(const Key('health-record-save')), findsNothing);
      expect(find.text('9,876'), findsOneWidget);
      expect(find.text('暂无数据'), findsNWidgets(2));
      expect(find.text('时长：暂无数据'), findsOneWidget);
      final sourceLine = tester
          .widget<Text>(find.byKey(const Key('health-source-line')))
          .data!;
      expect(sourceLine, contains('来源：手动补录'));
      expect(find.text('已保存（新增）'), findsOneWidget);
      expect(fake.dailyCalls, 2); // 首次加载 + 保存后刷新
      await _flushSnackBars(tester);
      expect(find.text('已保存（新增）'), findsNothing);
    });

    testWidgets('保存被服务端拒绝（如优先级不足）：弹窗内显示原因，不关闭、不刷新', (tester) async {
      final fake = _FakeHealthService()
        ..saveError = const HealthServiceException(
          400,
          'bad_request',
          'resting_hr 需在 20–250 之间',
        );
      await _pumpPage(tester, fake);

      await tester.tap(find.byKey(const Key('health-manual-add')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('health-record-hr')), '30');
      await tester.tap(find.byKey(const Key('health-record-save')));
      await tester.pumpAndSettle();

      expect(find.text('resting_hr 需在 20–250 之间'), findsOneWidget);
      expect(
        find.byKey(const Key('health-record-save')),
        findsOneWidget,
      ); // 弹窗仍在
      expect(fake.dailyCalls, 1);

      await tester.tap(find.byKey(const Key('health-record-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health-record-save')), findsNothing);
    });
  });

  group('HealthPage · CSV 导入', () {
    final summary = const HealthImportSummary(
      total: 5,
      inserted: 1,
      updated: 2,
      merged: 0,
      skipped: 2,
      dates: ['2026-12-18', '2026-12-19'],
      skippedRows: [
        HealthSkippedRow(
          row: 4,
          date: '2026-12-17',
          code: 'invalid_row',
          reason: '未找到有效指标',
        ),
        HealthSkippedRow(row: 6, code: 'invalid_date', reason: '日期无法识别'),
      ],
    );

    testWidgets('粘贴 CSV → 导入 → 结果弹窗（统计 + 跳过原因）→ 知道了后刷新', (tester) async {
      final fake = _FakeHealthService()..importResult = summary;
      await _pumpPage(tester, fake);

      await tester.tap(find.byKey(const Key('health-import-csv')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health-import-csv-input')), findsOneWidget);

      // 空内容被拦截
      await tester.tap(find.byKey(const Key('health-import-submit')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const Key('health-import-error'))).data,
        '请先粘贴 CSV 内容',
      );
      expect(fake.lastImportedCsv, isNull);

      const csv = '\uFEFF日期,步数,静息心率\n2026-12-19,8532,58\n2026-12-18,7000, 60';
      await tester.enterText(
        find.byKey(const Key('health-import-csv-input')),
        csv,
      );
      await tester.enterText(
        find.byKey(const Key('health-import-device')),
        'band9.csv',
      );
      await tester.tap(find.byKey(const Key('health-import-submit')));
      await tester.pumpAndSettle();

      expect(fake.lastImportedCsv, csv);
      expect(fake.lastImportDevice, 'band9.csv');

      // 结果弹窗
      expect(find.text('导入完成'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('health-import-stats'))).data,
        '共 5 行：新增 1、更新 2、合并补空 0、跳过 2',
      );
      expect(find.text('涉及日期：2026-12-18、2026-12-19'), findsOneWidget);
      expect(find.text('跳过原因（2 条）'), findsOneWidget);
      expect(find.text('第 4 行（2026-12-17）：未找到有效指标'), findsOneWidget);
      expect(find.text('第 6 行：日期无法识别'), findsOneWidget);
      expect(fake.dailyCalls, 1); // 还没刷新

      // 刷新后页面展示新 latest
      fake.latest = _day(
        date: '2026-12-19',
        steps: 8532,
        restingHr: 58,
        sleepScore: 86,
        sleepMinutes: 445,
        sourceDevice: 'band9.csv',
      );
      fake.daily = _sampleDaily();
      await tester.tap(find.byKey(const Key('health-import-done')));
      await tester.pumpAndSettle();

      expect(find.text('导入完成'), findsNothing);
      expect(fake.dailyCalls, 2);
      expect(find.text('8,532'), findsOneWidget);
      expect(find.text('86'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('health-source-line'))).data!,
        contains('band9.csv'),
      );
    });

    testWidgets('导入失败：弹窗内显示服务端原因，可取消返回页面', (tester) async {
      final fake = _FakeHealthService()
        ..importError = const HealthServiceException(
          400,
          'bad_request',
          'CSV 解析失败：缺少表头',
        );
      await _pumpPage(tester, fake);

      await tester.tap(find.byKey(const Key('health-import-csv')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('health-import-csv-input')),
        'x,y\n1,2',
      );
      await tester.tap(find.byKey(const Key('health-import-submit')));
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('health-import-error'))).data,
        'CSV 解析失败：缺少表头',
      );
      expect(find.text('导入完成'), findsNothing);
      expect(fake.dailyCalls, 1);

      await tester.tap(find.byKey(const Key('health-import-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health-import-csv-input')), findsNothing);
      expect(find.byKey(const Key('health-manual-add')), findsOneWidget);
    });
  });

  group('HealthPage · 截图识图', () {
    testWidgets('识图只提取不落库 → 预填确认（null 不预填 0）→ 点保存才以 screenshot_ai 写入', (
      tester,
    ) async {
      final fake = _FakeHealthService()
        ..recognizeResult = const HealthRecognizeResult(
          fields: HealthRecognizeFields(
            date: '2026-12-18',
            steps: 7200,
            restingHr: null,
            sleepScore: 82,
            sleepMinutes: 445,
          ),
          warnings: ['静息心率不清晰，已留空'],
          model: 'mock-vision',
          usageTotalTokens: 120,
        );
      final bytes = Uint8List.fromList([1, 2, 3, 4, 5]);
      await _pumpPage(
        tester,
        fake,
        picker: () async => HealthPickedImage(bytes, 'image/png'),
      );

      await tester.tap(find.byKey(const Key('health-recognize')));
      await tester.pumpAndSettle();

      expect(fake.lastRecognizedBytes, bytes);
      expect(fake.lastRecognizedMime, 'image/png');
      expect(fake.savedRecords, isEmpty); // 识图只提取，不落库
      expect(fake.dailyCalls, 1);

      // 确认弹窗：标题 + 预填 + 警告
      expect(find.text('确认识图结果'), findsOneWidget);
      String fieldText(String key) =>
          tester.widget<TextField>(find.byKey(Key(key))).controller!.text;
      expect(fieldText('health-record-date'), '2026-12-18');
      expect(fieldText('health-record-steps'), '7200');
      expect(fieldText('health-record-hr'), ''); // 不确定字段返回 null → 留空，不预填 0
      expect(fieldText('health-record-score'), '82');
      expect(fieldText('health-record-sleep'), '445');
      expect(
        tester
            .widget<Text>(find.byKey(const Key('health-record-warnings')))
            .data,
        contains('静息心率不清晰，已留空'),
      );
      expect(fieldText('health-record-hr'), isNot('0'));

      await tester.tap(find.byKey(const Key('health-record-save')));
      await tester.pumpAndSettle();

      expect(fake.savedRecords.length, 1);
      final saved = fake.savedRecords.single;
      expect(saved['date'], '2026-12-18');
      expect(saved['steps'], 7200);
      expect(saved['restingHr'], isNull);
      expect(saved['sleepScore'], 82);
      expect(saved['sleepMinutes'], 445);
      expect(saved['source'], 'screenshot_ai');

      // 保存后刷新：睡眠评分 + 时长展示；心率保持「暂无数据」
      expect(find.text('确认识图结果'), findsNothing);
      expect(find.text('7,200'), findsOneWidget);
      expect(find.text('82'), findsOneWidget);
      expect(find.text('时长：7 小时 25 分'), findsOneWidget);
      expect(find.text('暂无数据'), findsNWidgets(1)); // 静息心率
      final sourceLine = tester
          .widget<Text>(find.byKey(const Key('health-source-line')))
          .data!;
      expect(sourceLine, contains('来源：截图识图'));
      expect(find.text('已保存（新增）'), findsOneWidget);
      expect(fake.dailyCalls, 2);
      await _flushSnackBars(tester);
    });

    testWidgets('服务端未配置大模型（503 llm_not_configured）：提示并可转到手动补录，不弹确认框', (
      tester,
    ) async {
      final fake = _FakeHealthService()
        ..recognizeError = const HealthServiceException(
          503,
          'llm_not_configured',
          '服务端未配置大模型（LLM）：截图识图暂不可用，可改用 CSV 导入或手动补录',
        );
      await _pumpPage(
        tester,
        fake,
        picker: () async =>
            HealthPickedImage(Uint8List.fromList([9, 9]), 'image/jpeg'),
      );

      await tester.tap(find.byKey(const Key('health-recognize')));
      await tester.pumpAndSettle();

      expect(fake.lastRecognizedBytes, [9, 9]);
      expect(fake.savedRecords, isEmpty);
      expect(find.text('确认识图结果'), findsNothing);
      expect(find.textContaining('未配置大模型'), findsOneWidget);
      expect(find.widgetWithText(SnackBarAction, '手动补录'), findsOneWidget);

      // 降级入口：点 SnackBar 上的「手动补录」→ 打开空白手动补录表单
      await tester.tap(find.widgetWithText(SnackBarAction, '手动补录'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health-record-save')), findsOneWidget);
      String fieldText(String key) =>
          tester.widget<TextField>(find.byKey(Key(key))).controller!.text;
      expect(fieldText('health-record-date'), '2026-12-20'); // 未使用识图预填，默认今天
      expect(fieldText('health-record-steps'), '');
      expect(fieldText('health-record-hr'), '');
      await tester.tap(find.byKey(const Key('health-record-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('health-record-save')), findsNothing);
      await _flushSnackBars(tester);
    });

    testWidgets('取消选择图片：不识图、不弹窗、不报错', (tester) async {
      final fake = _FakeHealthService();
      var pickerCalls = 0;
      await _pumpPage(
        tester,
        fake,
        picker: () async {
          pickerCalls++;
          return null;
        },
      );

      await tester.tap(find.byKey(const Key('health-recognize')));
      await tester.pumpAndSettle();

      expect(pickerCalls, 1);
      expect(fake.lastRecognizedBytes, isNull);
      expect(fake.savedRecords, isEmpty);
      expect(find.text('确认识图结果'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byKey(const Key('health-manual-add')), findsOneWidget);
    });

    testWidgets('选择图片抛异常：SnackBar 提示，不调用识图接口', (tester) async {
      final fake = _FakeHealthService();
      await _pumpPage(
        tester,
        fake,
        picker: () async => throw StateError('相册权限被拒绝'),
      );

      await tester.tap(find.byKey(const Key('health-recognize')));
      await tester.pumpAndSettle();

      expect(fake.lastRecognizedBytes, isNull);
      expect(find.textContaining('选择图片失败'), findsOneWidget);
      await _flushSnackBars(tester);
    });
  });
}
