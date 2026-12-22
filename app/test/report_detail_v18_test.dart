// v1.8 报告流式 / 下钻 / 追问 测试（ReportDetailPage + ReportStreamService + ReportCenterPage）。
//  ① ReportStreamService SSE 解析：facts / delta / done / error 事件、跨 chunk 行、非 2xx 抛错；
//  ② ReportDetailPage 重新生成优先流式：先渲染 facts（已保存关键数字），再逐段追加 delta，done 后刷新快照；
//  ③ 流式失败（404 / 中途 error / 未 done 提前断开）→ 回退旧 service.generate，显示降级标记；
//  ④ drilldown（key_numbers + anomalies 的 transactions 路由）点击跳转 TrendsPage，筛选条件经 RouteSettings 透传；
//  ⑤ 「追问」与每个异常项「追问」带 contextReportId + initialPrompt 打开真实 AiChatPage（当前构造：initialQuery/contextReportId）。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/pages/report_detail_page.dart';
import 'package:lifeos_app/pages/trends_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/report_service.dart';
import 'package:lifeos_app/services/report_stream_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// 测试替身
// ---------------------------------------------------------------------------

class _ReportTestState extends AppState {
  _ReportTestState() {
    serverUrl = 'http://fake.lifeos.local';
    apiKey = 'test-key';
    currentMember = <String, dynamic>{'id': 'me', 'name': '我', 'role': 'member'};
  }

  LifeOsApiClient? clientOverride;

  @override
  LifeOsApiClient get client => clientOverride ?? super.client;

  @override
  Future<void> syncAll() async {}
}

/// 供 AiChatPage 使用的假 AI API：记录 streamAiChat 调用参数（含 contextReportId）。
class _FakeAiApi extends LifeOsApiClient {
  _FakeAiApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final List<Map<String, dynamic>> chatCalls = <Map<String, dynamic>>[];
  final List<String> openedIds = <String>[];

  @override
  Future<Map<String, dynamic>> listAiConversations() async => <String, dynamic>{
        'conversations': <dynamic>[],
        'quota': <String, dynamic>{'window_hours': 5, 'window_used': 0, 'window_limit': 5000000},
        'llm_configured': true,
      };

  @override
  Future<List<Map<String, dynamic>>> getAiConversation(String id) async {
    openedIds.add(id);
    return <Map<String, dynamic>>[];
  }

  @override
  Future<Map<String, dynamic>> deleteAiConversation(String id) async => <String, dynamic>{'ok': true};

  @override
  Stream<Map<String, dynamic>> streamAiChat({
    required http.Client transport,
    String? conversationId,
    required String message,
    bool webSearch = true,
    bool usePersonalData = true,
    String contextMode = 'auto',
    List<String>? images,
    String? contextReportId,
    String? profileId,
    String? mode,
    List<Map<String, dynamic>>? documents,
    double? temperature,
    int? historyRounds,
  }) {
    chatCalls.add(<String, dynamic>{
      'conversation_id': conversationId,
      'message': message,
      'web_search': webSearch,
      'use_personal_data': usePersonalData,
      'context_mode': contextMode,
      'images': images,
      'context_report_id': contextReportId,
      'profile_id': profileId,
      'mode': mode,
      'documents': documents,
    });
    return Stream<Map<String, dynamic>>.fromIterable(<Map<String, dynamic>>[
      <String, dynamic>{'type': 'meta', 'conversation_id': 'conv_report_test'},
      <String, dynamic>{'type': 'delta', 'content': '好的，我来结合报告解读。'},
      <String, dynamic>{
        'type': 'done',
        'message_id': 'msg_test_1',
        'conversation_id': 'conv_report_test',
        'content': '好的，我来结合报告解读。',
      },
    ]);
  }
}

class _RecordingObserver extends NavigatorObserver {
  final List<Route<dynamic>> pushed = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route);
    super.didPush(route, previousRoute);
  }
}

ReportTrendsModel _emptyTrends({String granularity = 'day'}) {
  return ReportTrendsModel(
    granularity: granularity,
    anchor: '',
    timezone: 'Asia/Shanghai',
    rangeStart: '',
    rangeEnd: '',
    buckets: 0,
    points: const [],
    categories: const [],
    totalsExpense: 0,
    totalsIncome: 0,
    totalsNet: 0,
    totalsCount: 0,
    budget: const TrendBudget(
      month: '',
      hasAny: false,
      hasTotal: false,
      derivedTotal: false,
      totalBudget: null,
      totalSpent: 0,
      remaining: null,
      usedPct: null,
      overBudget: false,
      items: [],
    ),
    hasData: false,
  );
}

class _FakeReportService extends ReportService {
  _FakeReportService() : super(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key');

  int generateCalls = 0;
  final List<Map<String, dynamic>> generateArgs = <Map<String, dynamic>>[];
  ReportSnapshot? generateResult;
  Object? generateError;

  final List<String> snapshotRequests = <String>[];
  ReportSnapshot? snapshotResult;
  Object? snapshotError;

  @override
  Future<ReportSnapshot> generate({
    required String type,
    String? date,
    String? period,
    bool force = false,
  }) async {
    generateCalls++;
    generateArgs.add(<String, dynamic>{'type': type, 'date': date, 'period': period, 'force': force});
    if (generateError != null) throw generateError!;
    return generateResult ?? ReportSnapshot.fromJson(_fallbackSnapshotJson(type: type, period: period ?? date ?? '2025-W48'));
  }

  @override
  Future<ReportSnapshot> getSnapshot(String type, String periodKey, {int? version}) async {
    snapshotRequests.add('$type/$periodKey');
    if (snapshotError != null) throw snapshotError!;
    return snapshotResult ?? ReportSnapshot.fromJson(_fallbackSnapshotJson(type: type, period: periodKey, id: 'snap_refreshed', version: 6));
  }

  @override
  Future<ReportTrendsModel> getTrends({String granularity = 'day', String? anchor}) async {
    return _emptyTrends(granularity: granularity);
  }

  @override
  Future<ReportHistoryPage> getHistory({String? type, String? period, int limit = 30, int offset = 0, bool allVersions = false}) async {
    return ReportHistoryPage(items: const <ReportHistoryItem>[], total: 0, limit: limit, offset: offset, allVersions: allVersions);
  }
}

// ---------------------------------------------------------------------------
// 数据夹具
// ---------------------------------------------------------------------------

Map<String, dynamic> _baseSnapshotJson({bool withDrilldown = true}) => <String, dynamic>{
      'id': 'snap_9',
      'type': 'weekly',
      'period_key': '2025-W48',
      'period_start': '2025-11-24',
      'period_end': '2025-11-30',
      'timezone': 'Asia/Shanghai',
      'title': '周报 2025-W48',
      'version': 3,
      'is_current': true,
      'status': 'ok',
      'degraded': false,
      'llm_used': true,
      'created_at': '2025-11-30T10:00:00Z',
      'word_count': 300,
      'word_limit': 1200,
      'facts': <String, dynamic>{
        'finance': <String, dynamic>{'expense': 1288.5, 'income': 8000.0, 'net': 6711.5},
        'anomalies': <String, dynamic>{
          'duplicate_transactions': 2,
          if (withDrilldown)
            'drilldowns': <dynamic>[
              <String, dynamic>{'label': '疑似重复流水', 'route': 'transactions', 'filter': <String, dynamic>{'duplicate': true}},
              <String, dynamic>{'label': '预算超支项', 'route': 'budgets', 'filter': <String, dynamic>{'over_budget': true}},
            ],
        },
        'sleep': <String, dynamic>{'avg_hours': 6.8},
      },
      if (withDrilldown)
        'key_numbers_items': <dynamic>[
          <String, dynamic>{
            'label': '总支出',
            'value': '¥1288.50',
            'drilldown': <String, dynamic>{
              'route': 'transactions',
              'filter': <String, dynamic>{'type': 'expense', 'from': '2025-11-24', 'to': '2025-11-30'},
            },
          },
          <String, dynamic>{
            'label': '最大单笔',
            'value': '¥520.00',
            'drilldown': <String, dynamic>{
              'route': 'transactions',
              'filter': <String, dynamic>{'category': '餐饮', 'min_amount': 500},
            },
          },
          <String, dynamic>{'label': '睡眠均值', 'value': '6.8h'},
        ],
      if (withDrilldown)
        'anomalies_drilldowns': <dynamic>[
          <String, dynamic>{'label': '疑似重复流水', 'route': 'transactions', 'filter': <String, dynamic>{'duplicate': true}},
          <String, dynamic>{'label': '预算超支项', 'route': 'budgets', 'filter': <String, dynamic>{'over_budget': true}},
        ],
      'sections': <dynamic>[
        <String, dynamic>{'key': 'overview', 'title': '本周概览', 'content': '本周共支出 ¥1288.50，结余 ¥6711.50。'},
        <String, dynamic>{'key': 'trends', 'title': '趋势', 'content': '餐饮支出环比上升 12%。'},
      ],
    };

Map<String, dynamic> _fallbackSnapshotJson({String type = 'weekly', String period = '2025-W48', String id = 'snap_fallback', int version = 5}) => <String, dynamic>{
      'id': id,
      'type': type,
      'period_key': period,
      'period_start': '2025-11-24',
      'period_end': '2025-11-30',
      'timezone': 'Asia/Shanghai',
      'title': '回退生成周报',
      'version': version,
      'is_current': true,
      'status': 'ok',
      'degraded': false,
      'llm_used': true,
      'created_at': '2025-11-30T11:00:00Z',
      'word_count': 120,
      'word_limit': 1200,
      'facts': <String, dynamic>{
        'finance': <String, dynamic>{'expense': 3333.0, 'income': 0.0, 'net': -3333.0},
      },
      'sections': <dynamic>[
        <String, dynamic>{'key': 'overview', 'title': '本周概览', 'content': '旧 generate 回退正文'},
      ],
    };

Map<String, dynamic> _doneSnapshotJson() => <String, dynamic>{
      'id': 'snap_10',
      'type': 'weekly',
      'period_key': '2025-W48',
      'period_start': '2025-11-24',
      'period_end': '2025-11-30',
      'timezone': 'Asia/Shanghai',
      'title': '周报 2025-W48（新版）',
      'version': 4,
      'is_current': true,
      'status': 'ok',
      'degraded': false,
      'llm_used': true,
      'created_at': '2025-11-30T12:00:00Z',
      'word_count': 520,
      'word_limit': 1200,
      'facts': <String, dynamic>{
        'finance': <String, dynamic>{'expense': 2222.5, 'income': 9000.0, 'net': 6777.5},
        'anomalies': <String, dynamic>{'duplicate_transactions': 1},
        'sleep': <String, dynamic>{'avg_hours': 6.5},
      },
      'sections': <dynamic>[
        <String, dynamic>{'key': 'overview', 'title': '本周概览', 'content': '流式概览第一段。流式概览第二段。'},
        <String, dynamic>{'key': 'trends', 'title': '趋势', 'content': '趋势段落 A'},
        <String, dynamic>{'key': 'suggestions', 'title': '行动建议', 'content': '最终版建议段落。'},
      ],
    };

String _sse(String event, Object data) => 'event: $event\ndata: ${data is String ? data : jsonEncode(data)}\n\n';

Future<void> _pumpDetail(
  WidgetTester tester, {
  required AppState state,
  required _FakeReportService service,
  ReportSnapshot? snapshot,
  ReportStreamService? streamService,
  List<NavigatorObserver> observers = const <NavigatorObserver>[],
  bool passTypeAndKey = false,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(430, 3200);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      navigatorObservers: observers,
      home: ReportDetailPage(
        snapshot: snapshot,
        service: service,
        state: state,
        streamService: streamService,
        type: passTypeAndKey ? 'weekly' : null,
        periodKey: passTypeAndKey ? '2025-W48' : null,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 30));
}

Future<void> _pumpTicks(WidgetTester tester, [int ticks = 4]) async {
  for (var i = 0; i < ticks; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

Future<void> _noop() async {}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('ReportStreamService · SSE 解析', () {
    test('按 data: 行解析 facts/delta/done，忽略心跳注释，跨 chunk 行可拼接', () async {
      late http.BaseRequest seen;
      late String seenBody;
      final client = MockClient.streaming((request, bodyStream) async {
        seen = request;
        seenBody = await bodyStream.bytesToString();
        final full = ': keep-alive\n\n'
            'event: facts\n'
            'data: {"type":"facts","report_type":"weekly","period_key":"2025-W48","facts":{"finance":{"expense":2222.5}},"key_numbers_items":[{"label":"总支出","value":"¥2222.50"}],"key_numbers":"关键数字行"}\n\n'
            'data: {"type":"delta","section":"overview","section_title":"本周概览","text":"第一段"}\n\n'
            'data: {"type":"delta","section":"overview","text":"第二段"}\n\n'
            'event: done\n'
            'data: {"type":"done","snapshot_id":"snap_10","snapshot":{"id":"snap_10","version":4}}\n\n';
        final bytes = utf8.encode(full);
        // 故意在不规则位置切块（含多字节中文中间），验证跨 chunk 拼接。
        final chunks = <List<int>>[];
        var i = 0;
        for (final size in <int>[7, 31, 64, 128, 37, 256, 90]) {
          if (i >= bytes.length) break;
          final end = (i + size).clamp(0, bytes.length);
          chunks.add(bytes.sublist(i, end));
          i = end;
        }
        if (i < bytes.length) chunks.add(bytes.sublist(i));
        return http.StreamedResponse(Stream<List<int>>.fromIterable(chunks), 200, headers: <String, String>{'content-type': 'text/event-stream'});
      });
      final service = ReportStreamService(baseUrl: 'http://fake.lifeos.local/', apiKey: 'test-key', client: client);
      final events = await service.streamGenerate(type: 'weekly', period: '2025-W48', force: true).toList();

      expect(seen.method, 'POST');
      expect(seen.url.toString(), 'http://fake.lifeos.local/api/reports/generate-stream');
      expect(seen.headers.entries.any((e) => e.key.toLowerCase() == 'x-api-key' && e.value == 'test-key'), isTrue);
      expect(seen.headers.entries.any((e) => e.key.toLowerCase() == 'accept' && e.value.contains('text/event-stream')), isTrue);
      expect(jsonDecode(seenBody), <String, dynamic>{'type': 'weekly', 'period': '2025-W48', 'force': true});

      expect(events.map((e) => e.type).toList(), <String>['facts', 'delta', 'delta', 'done']);
      expect(events[0].isFacts, isTrue);
      expect(events[0].data['facts']['finance']['expense'], 2222.5);
      expect(events[0].keyNumbers, <({String label, String value})>[(label: '总支出', value: '¥2222.50')]);
      expect(events[1].isDelta, isTrue);
      expect(events[1].data['text'], '第一段');
      expect(events[2].data['text'], '第二段');
      expect(events[3].isDone, isTrue);
      expect(events[3].data['snapshot']['id'], 'snap_10');

      // 没有 key_numbers_items 时回退到 key_numbers 文本
      final client2 = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream<List<int>>.fromIterable(<List<int>>[
            utf8.encode('data: {"type":"facts","facts":{},"key_numbers":"支出 ¥1.00 · 睡眠 7h"}\n\n'),
          ]),
          200,
        );
      });
      final events2 = await ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'k', client: client2)
          .streamGenerate(type: 'daily', date: '2025-11-28')
          .toList();
      expect(events2.single.keyNumbers, hasLength(1));
      expect(events2.single.keyNumbers.first.value, '支出 ¥1.00 · 睡眠 7h');
    });

    test('非 2xx（404 路由未开放）抛 ReportStreamException，带 statusCode 与服务端 message', () async {
      final client = MockClient.streaming((request, bodyStream) async {
        await bodyStream.drain<void>();
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode(jsonEncode(<String, dynamic>{'error': 'not_found', 'message': 'Route not found'}))),
          404,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });
      final service = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'k', client: client);
      await expectLater(
        service.streamGenerate(type: 'weekly', period: '2025-W48').toList(),
        throwsA(isA<ReportStreamException>()
            .having((e) => e.statusCode, 'statusCode', 404)
            .having((e) => e.message, 'message', contains('Route not found'))),
      );
    });

    test('event: error 事件作为最后一个事件发出（isError + code/message）后流正常结束', () async {
      final client = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream<List<int>>.fromIterable(<List<int>>[
            utf8.encode(_sse('facts', <String, dynamic>{'type': 'facts', 'facts': <String, dynamic>{}})),
            utf8.encode(_sse('error', <String, dynamic>{'type': 'error', 'code': 'llm_timeout', 'message': '模型响应超时'})),
          ]),
          200,
        );
      });
      final service = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'k', client: client);
      final events = await service.streamGenerate(type: 'weekly', period: '2025-W48').toList();
      // error 事件作为最后一个事件发出（type=error、isError=true，data 带 code/message），随后流正常结束；
      // 不在 yield 之后 throw（flutter_test 的 FakeAsync 下 async* 生成器于 yield 点之后抛出的错误不会传达给消费者）。
      // 页面侧遇到 isError 事件时记下错误，流结束后抛出并回退旧 generate，不会把 error 当成正文。
      expect(events.map((e) => e.type).toList(), <String>['facts', 'error'], reason: 'error 事件之前的 facts 已经发出');
      expect(events.last.isError, isTrue);
      expect(events.last.data['message'], '模型响应超时');
      expect(events.last.data['code'], 'llm_timeout');
    });
  });

  group('ReportDetailPage · 流式重新生成', () {
    testWidgets('先渲染 facts 关键数字，再逐段追加 delta 正文，done 后刷新为最终 snapshot', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      final controller = StreamController<List<int>>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      String? requestBody;
      String? requestPath;
      Map<String, String>? requestHeaders;
      final client = MockClient.streaming((request, bodyStream) async {
        requestPath = request.url.path;
        requestHeaders = Map<String, String>.from(request.headers);
        requestBody = await bodyStream.bytesToString();
        return http.StreamedResponse(controller.stream, 200, headers: <String, String>{'content-type': 'text/event-stream'});
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);

      await _pumpDetail(
        tester,
        state: state,
        service: fake,
        snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()),
        streamService: streamService,
      );
      // 初始展示旧快照 v3
      expect(find.textContaining('本周共支出'), findsOneWidget);
      expect(find.text('第 3 版'), findsOneWidget);
      expect(find.text('流式生成'), findsNothing);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await _pumpTicks(tester, 4);

      // 请求已发往流式接口（不是旧 generate）
      expect(requestPath, '/api/reports/generate-stream');
      expect(requestBody, isNotNull);
      expect(jsonDecode(requestBody!), <String, dynamic>{'type': 'weekly', 'period': '2025-W48', 'force': true});
      expect(requestHeaders!.entries.any((e) => e.key.toLowerCase() == 'x-api-key' && e.value == 'test-key'), isTrue);
      expect(fake.generateCalls, 0);
      expect(find.byKey(const Key('report-detail-generating')), findsOneWidget);
      expect(find.textContaining('等待关键数字'), findsOneWidget);
      expect(find.byKey(const Key('report-stream-degraded')), findsNothing);

      // -------- facts 事件：先渲染「已保存的关键数字」--------
      controller.add(utf8.encode(_sse('facts', <String, dynamic>{
        'type': 'facts',
        'report_type': 'weekly',
        'period_key': '2025-W48',
        'facts': <String, dynamic>{
          'finance': <String, dynamic>{'expense': 2222.5, 'income': 9000.0, 'net': 6777.5},
          'anomalies': <String, dynamic>{'duplicate_transactions': 1},
          'sleep': <String, dynamic>{'avg_hours': 6.5},
        },
        'key_numbers': '本周支出 ¥2222.50',
        'key_numbers_items': <dynamic>[
          <String, dynamic>{
            'label': '总支出',
            'value': '¥2222.50',
            'drilldown': <String, dynamic>{'route': 'transactions', 'filter': <String, dynamic>{'type': 'expense'}},
          },
          <String, dynamic>{'label': '睡眠均值', 'value': '6.5h'},
        ],
        'anomalies_drilldowns': <dynamic>[
          <String, dynamic>{'label': '疑似重复流水', 'route': 'transactions', 'filter': <String, dynamic>{'duplicate': true}},
        ],
      })));
      await _pumpTicks(tester, 3);

      expect(find.byKey(const Key('report-figures-card')), findsOneWidget, reason: 'facts 先到即可渲染关键数字卡片');
      expect(find.textContaining('总支出：¥2222.50'), findsOneWidget);
      expect(find.text('疑似重复流水'), findsOneWidget);
      expect(find.byKey(const Key('report-drilldown-card')), findsOneWidget);
      expect(find.textContaining('等待正文逐段返回'), findsOneWidget);
      expect(find.textContaining('本周共支出'), findsNothing, reason: '预览阶段不再展示旧快照正文');
      expect(find.textContaining('流式概览第一段'), findsNothing);
      expect(find.byKey(const Key('report-detail-generating')), findsOneWidget, reason: '尚未 done，仍在生成中');

      // -------- delta 1：overview 第一段 --------
      controller.add(utf8.encode(_sse('delta', <String, dynamic>{
        'type': 'delta',
        'section': 'overview',
        'section_title': '本周概览',
        'text': '流式概览第一段。',
      })));
      await _pumpTicks(tester, 3);
      expect(find.text('流式概览第一段。'), findsOneWidget);
      expect(find.textContaining('流式概览第二段'), findsNothing);
      expect(find.textContaining('已追加 1 个章节'), findsOneWidget);

      // -------- delta 2：同一章节追加，文本逐段增长 --------
      controller.add(utf8.encode(_sse('delta', <String, dynamic>{
        'type': 'delta',
        'section': 'overview',
        'text': '流式概览第二段。',
      })));
      await _pumpTicks(tester, 3);
      expect(find.text('流式概览第一段。流式概览第二段。'), findsOneWidget);

      // -------- delta 3：新章节，按固定章节顺序排在 overview 之后 --------
      controller.add(utf8.encode(_sse('delta', <String, dynamic>{
        'type': 'delta',
        'section': 'trends',
        'section_title': '趋势',
        'text': '趋势段落 A',
      })));
      await _pumpTicks(tester, 3);
      expect(find.byKey(const ValueKey('report-section-overview')), findsOneWidget);
      expect(find.byKey(const ValueKey('report-section-trends')), findsOneWidget);
      expect(find.text('趋势段落 A'), findsOneWidget);
      expect(find.textContaining('已追加 2 个章节'), findsOneWidget);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('report-section-overview'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('report-section-trends'))).dy),
      );
      // 仍在流式生成中（还未收到 done）
      expect(find.byKey(const Key('report-detail-generating')), findsOneWidget);
      expect(find.textContaining('最终版建议段落'), findsNothing);

      // -------- done：带最终 snapshot，刷新页面 --------
      controller.add(utf8.encode(_sse('done', <String, dynamic>{
        'type': 'done',
        'report_type': 'weekly',
        'period_key': '2025-W48',
        'snapshot_id': 'snap_10',
        'snapshot': _doneSnapshotJson(),
      })));
      await controller.close();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('report-detail-generating')), findsNothing);
      expect(find.text('流式生成'), findsOneWidget);
      expect(find.text('第 4 版'), findsOneWidget);
      expect(find.text('周报 2025-W48（新版）'), findsOneWidget);
      expect(find.text('最终版建议段落。'), findsOneWidget);
      expect(find.byKey(const ValueKey('report-section-suggestions')), findsOneWidget);
      expect(find.text('本周共支出 ¥1288.50，结余 ¥6711.50。'), findsNothing, reason: 'done 后以新快照为准');
      expect(find.byKey(const Key('report-stream-degraded')), findsNothing, reason: '流式成功且未降级，不显示降级标记');
      expect(find.byKey(const Key('report-detail-gen-error')), findsNothing);
      expect(find.textContaining('已生成新版本 v4'), findsOneWidget);
      expect(fake.generateCalls, 0, reason: '流式成功时不应再调用旧 generate');
      expect(fake.snapshotRequests, isEmpty, reason: 'done 事件已带 snapshot，直接刷新无需再拉取');
    });

    testWidgets('done 未携带 snapshot：用 done.snapshot_id + report 归一，缺失时刷新 getSnapshot', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      fake.snapshotResult = ReportSnapshot.fromJson(_doneSnapshotJson());
      final client = MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          Stream<List<int>>.fromIterable(<List<int>>[
            utf8.encode(_sse('facts', <String, dynamic>{
              'type': 'facts',
              'facts': <String, dynamic>{
                'finance': <String, dynamic>{'expense': 2222.5},
              },
            })),
            utf8.encode(_sse('delta', <String, dynamic>{'type': 'delta', 'section': 'overview', 'text': '流式概览第一段。流式概览第二段。'})),
            utf8.encode(_sse('done', <String, dynamic>{'type': 'done', 'snapshot_id': 'snap_refreshed', 'llm_used': true})),
          ]),
          200,
        );
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), streamService: streamService);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pumpAndSettle();

      expect(fake.generateCalls, 0);
      expect(fake.snapshotRequests, <String>['weekly/2025-W48'], reason: 'done 无 snapshot 时刷新最新快照');
      expect(find.text('周报 2025-W48（新版）'), findsOneWidget);
      expect(find.text('第 4 版'), findsOneWidget);
      expect(find.byKey(const Key('report-stream-degraded')), findsNothing);
    });

    testWidgets('流式接口 404：回退旧 service.generate，展示降级标记，最终展示回退快照', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      final client = MockClient.streaming((request, bodyStream) async {
        await bodyStream.drain<void>();
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode(jsonEncode(<String, dynamic>{'error': 'not_found', 'message': 'Route POST:/api/reports/generate-stream not found'}))),
          404,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), streamService: streamService);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pumpAndSettle();

      expect(fake.generateCalls, 1, reason: '流式失败后回退调用旧 generate');
      expect(fake.generateArgs.single, <String, dynamic>{'type': 'weekly', 'date': null, 'period': '2025-W48', 'force': true});
      expect(fake.snapshotRequests, isEmpty);
      // 最终展示回退生成的快照
      expect(find.text('回退生成周报'), findsOneWidget);
      expect(find.text('旧 generate 回退正文'), findsOneWidget);
      expect(find.text('第 5 版'), findsOneWidget);
      expect(find.textContaining('本周共支出'), findsNothing);
      // 降级标记（保留展示，明确告知走了回退路径）
      expect(find.byKey(const Key('report-stream-degraded')), findsOneWidget);
      expect(find.textContaining('已降级 · 流式生成降级'), findsOneWidget);
      expect(find.textContaining('已回退普通生成'), findsWidgets);
      expect(find.textContaining('Route POST:/api/reports/generate-stream not found'), findsOneWidget);
      // 不再处于 generating；没有错误；未标「流式生成」成功徽标
      expect(find.byKey(const Key('report-detail-generating')), findsNothing);
      expect(find.byKey(const Key('report-detail-gen-error')), findsNothing);
      expect(find.text('流式生成'), findsNothing);
      expect(find.textContaining('已生成新版本 v5'), findsOneWidget);
    });

    testWidgets('流式中途 error 事件：丢弃半成品预览，回退旧 generate 并显示降级标记', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      final controller = StreamController<List<int>>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      final client = MockClient.streaming((request, bodyStream) async {
        await bodyStream.drain<void>();
        return http.StreamedResponse(controller.stream, 200, headers: <String, String>{'content-type': 'text/event-stream'});
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), streamService: streamService);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await _pumpTicks(tester, 4);

      controller.add(utf8.encode(_sse('facts', <String, dynamic>{
        'type': 'facts',
        'facts': <String, dynamic>{
          'finance': <String, dynamic>{'expense': 4444.0},
        },
        'key_numbers_items': <dynamic>[
          <String, dynamic>{'label': '中途关键数字', 'value': '¥4444.00'},
        ],
      })));
      controller.add(utf8.encode(_sse('delta', <String, dynamic>{'type': 'delta', 'section': 'overview', 'text': '中途半成品段落'})));
      await _pumpTicks(tester, 4);
      expect(find.textContaining('中途关键数字：¥4444.00'), findsOneWidget);
      expect(find.text('中途半成品段落'), findsOneWidget);
      expect(fake.generateCalls, 0);

      // 服务端 error 事件 → 回退
      controller.add(utf8.encode(_sse('error', <String, dynamic>{'type': 'error', 'code': 'llm_timeout', 'message': '模型响应超时'})));
      // 服务端发完 error 事件后会立刻 end() 连接（见 server routes/reports.ts），这里同样关闭控制器。
      await controller.close();
      await tester.pumpAndSettle();

      expect(fake.generateCalls, 1, reason: '中途失败同样回退旧 generate');
      expect(find.text('中途半成品段落'), findsNothing, reason: '流式半成品预览被丢弃');
      expect(find.textContaining('中途关键数字'), findsNothing);
      expect(find.text('旧 generate 回退正文'), findsOneWidget);
      expect(find.text('第 5 版'), findsOneWidget);
      expect(find.byKey(const Key('report-stream-degraded')), findsOneWidget);
      expect(find.textContaining('模型响应超时'), findsOneWidget);
      expect(find.textContaining('已回退普通生成'), findsWidgets);
      expect(find.byKey(const Key('report-detail-gen-error')), findsNothing);
    });

    testWidgets('流式连接未收到 done 就结束：按失败处理并回退旧 generate', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      final client = MockClient.streaming((request, bodyStream) async {
        await bodyStream.drain<void>();
        return http.StreamedResponse(
          Stream<List<int>>.fromIterable(<List<int>>[
            utf8.encode(_sse('facts', <String, dynamic>{'type': 'facts', 'facts': <String, dynamic>{'finance': <String, dynamic>{'expense': 1.0}}})),
          ]),
          200,
        );
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), streamService: streamService);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pumpAndSettle();

      expect(fake.generateCalls, 1);
      expect(find.text('旧 generate 回退正文'), findsOneWidget);
      expect(find.byKey(const Key('report-stream-degraded')), findsOneWidget);
      expect(find.textContaining('流式连接提前结束'), findsOneWidget);
    });

    testWidgets('流式失败且旧 generate 也失败：显示原生成失败错误 + 降级标记，旧快照仍保留', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService()..generateError = const ReportApiException(500, '模型服务不可用');
      final client = MockClient.streaming((request, bodyStream) async {
        await bodyStream.drain<void>();
        return http.StreamedResponse(Stream<List<int>>.value(utf8.encode('{"error":"not_found","message":"no stream route"}')), 404);
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), streamService: streamService);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pumpAndSettle();

      expect(fake.generateCalls, 1);
      expect(find.byKey(const Key('report-detail-gen-error')), findsOneWidget);
      expect(find.textContaining('生成失败：模型服务不可用'), findsOneWidget);
      expect(find.byKey(const Key('report-stream-degraded')), findsOneWidget);
      expect(find.byKey(const Key('report-detail-generating')), findsNothing);
      // 旧快照内容仍在
      expect(find.text('第 3 版'), findsOneWidget);
      expect(find.textContaining('本周共支出'), findsOneWidget);
    });

    testWidgets('未注入 streamService（旧调用方）：仍走旧 generate，不出现流式降级标记', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()));

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pumpAndSettle();

      expect(fake.generateCalls, 1);
      expect(find.text('旧 generate 回退正文'), findsOneWidget);
      expect(find.byKey(const Key('report-stream-degraded')), findsNothing);
      expect(find.byKey(const Key('report-stream-status')), findsNothing);
      expect(find.textContaining('已生成新版本 v5'), findsOneWidget);
    });

    testWidgets('未传 snapshot 时按 type + periodKey 加载；流式生成后可正常刷新', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      fake.snapshotResult = ReportSnapshot.fromJson(_baseSnapshotJson());
      final controller = StreamController<List<int>>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      final client = MockClient.streaming((request, bodyStream) async {
        await bodyStream.drain<void>();
        return http.StreamedResponse(controller.stream, 200, headers: <String, String>{'content-type': 'text/event-stream'});
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);
      await _pumpDetail(tester, state: state, service: fake, passTypeAndKey: true, streamService: streamService);
      await tester.pumpAndSettle();
      expect(fake.snapshotRequests, <String>['weekly/2025-W48']);
      expect(find.textContaining('本周共支出'), findsOneWidget);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await _pumpTicks(tester, 4);
      controller.add(utf8.encode(_sse('facts', <String, dynamic>{
        'type': 'facts',
        'facts': <String, dynamic>{
          'finance': <String, dynamic>{'expense': 2222.5},
        },
      })));
      controller.add(utf8.encode(_sse('delta', <String, dynamic>{'type': 'delta', 'section': 'overview', 'text': '流式概览第一段。'})));
      controller.add(utf8.encode(_sse('done', <String, dynamic>{'type': 'done', 'snapshot': _doneSnapshotJson()})));
      await controller.close();
      await tester.pumpAndSettle();
      expect(find.text('最终版建议段落。'), findsOneWidget);
      expect(find.byKey(const Key('report-detail-generating')), findsNothing);
    });
  });

  // -------------------------------------------------------------------------
  // ④ drilldown
  // -------------------------------------------------------------------------

  group('ReportDetailPage · drilldown 下钻', () {
    testWidgets('key_numbers / anomalies 带 transactions 下钻 → 「查看明细」入口与筛选摘要', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()));

      expect(find.byKey(const Key('report-drilldown-card')), findsOneWidget);
      expect(find.text('数字明细与异常追问'), findsOneWidget);
      // key_numbers_items 两条 transactions + anomalies 一条 transactions → 3 个入口
      expect(find.byKey(const Key('report_drilldown_0')), findsOneWidget);
      expect(find.byKey(const Key('report_drilldown_1')), findsOneWidget);
      expect(find.byKey(const Key('report_drilldown_2')), findsOneWidget);
      expect(find.byKey(const Key('report_drilldown_3')), findsNothing);
      expect(find.text('查看明细'), findsNWidgets(3));
      // 行展示 label:value 与筛选摘要
      expect(find.text('总支出：¥1288.50'), findsOneWidget);
      expect(find.text('最大单笔：¥520.00'), findsOneWidget);
      expect(find.text('筛选：仅支出 · 2025-11-24 ~ 2025-11-30'), findsOneWidget);
      expect(find.text('筛选：分类：餐饮 · 金额 ≥ 500'), findsOneWidget);
      // 非 transactions 的预算异常没有下钻按钮，但有追问
      expect(find.byKey(const Key('report_anomaly_ask_0')), findsOneWidget);
      expect(find.byKey(const Key('report_anomaly_ask_1')), findsOneWidget);
      expect(find.textContaining('预算明细（暂无可跳转页面，可直接追问）'), findsOneWidget);

      // 纯函数一致性
      final entries = reportDrilldownEntries(ReportSnapshot.fromJson(_baseSnapshotJson()));
      expect(entries.map((e) => e.index).toList(), <int>[0, 1, 2]);
      expect(entries[2].isAnomaly, isTrue);
      expect(entries[2].anomalyIndex, 0);
      expect(entries[2].route, 'transactions');
      final anomalies = reportAnomalyEntries(ReportSnapshot.fromJson(_baseSnapshotJson()));
      expect(anomalies, hasLength(2));
      expect(anomalies[0].drilldown?.index, 2);
      expect(anomalies[1].drilldown, isNull);
      expect(anomalies[1].route, 'budgets');
    });

    testWidgets('点击「查看明细」→ push TrendsPage（收支视图），filter/category 经 RouteSettings 透传', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      final observer = _RecordingObserver();
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), observers: <NavigatorObserver>[observer]);

      expect(observer.pushed, hasLength(1)); // 初始路由
      await tester.tap(find.byKey(const Key('report_drilldown_1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 200));

      // 跳转到现有 TrendsPage（默认收支视图），无编译依赖改动
      expect(find.byType(TrendsPage), findsOneWidget);
      final trends = tester.widget<TrendsPage>(find.byType(TrendsPage));
      expect(trends.state, same(state));
      expect(trends.reportService, same(fake));
      expect(trends.initialView, TrendsView.finance);
      expect(find.text('趋势与预算'), findsOneWidget);

      // 路由参数：下钻的 filter 通过 RouteSettings.arguments 透传，供后续 TrendsPage.initialFilter 接入
      expect(observer.pushed, hasLength(2));
      final route = observer.pushed.last;
      expect(route.settings.name, 'report_drilldown_transactions');
      final args = route.settings.arguments as Map<String, dynamic>;
      expect(args['route'], 'transactions');
      expect(args['filter'], <String, dynamic>{'category': '餐饮', 'min_amount': 500});
      expect(args['reportId'], 'snap_9');
    });

    testWidgets('key_numbers 第一条（type=expense + from/to）下钻、以及 anomaly 的下钻入口都可点击', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      final observer = _RecordingObserver();
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), observers: <NavigatorObserver>[observer]);

      await tester.tap(find.byKey(const Key('report_drilldown_0')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(TrendsPage), findsOneWidget);
      expect((observer.pushed.last.settings.arguments as Map<String, dynamic>)['filter'], <String, dynamic>{
        'type': 'expense',
        'from': '2025-11-24',
        'to': '2025-11-30',
      });

      // 返回详情页，再点异常项的下钻（index 2）
      Navigator.of(tester.element(find.byType(TrendsPage))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('report-drilldown-card')), findsOneWidget);
      await tester.tap(find.byKey(const Key('report_drilldown_2')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(TrendsPage), findsOneWidget);
      final args = observer.pushed.last.settings.arguments as Map<String, dynamic>;
      expect(args['filter'], <String, dynamic>{'duplicate': true});
      expect(args['reportId'], 'snap_9');
    });

    testWidgets('无 drilldown 数据时不显示下钻卡片（旧快照零回归）', (tester) async {
      final state = _ReportTestState();
      final fake = _FakeReportService();
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson(withDrilldown: false)));
      expect(find.byKey(const Key('report-drilldown-card')), findsNothing);
      expect(find.text('查看明细'), findsNothing);
      expect(find.text('追问'), findsNothing);
      // 追问 AI 主按钮与 header 仍正常
      expect(find.byKey(const Key('report_ask_ai')), findsOneWidget);
      expect(find.text('数字明细与异常追问'), findsNothing);
    });
  });

  // -------------------------------------------------------------------------
  // ⑤ 追问：带 contextReportId 打开真实 AiChatPage
  // -------------------------------------------------------------------------

  group('ReportDetailPage · 追问 AI', () {
    testWidgets('主「追问 AI」按钮：contextReportId=快照 id，initialQuery 带报告上下文，发送时透传 context_report_id', (tester) async {
      final state = _ReportTestState();
      final api = _FakeAiApi();
      state.clientOverride = api;
      final fake = _FakeReportService();
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()));

      expect(find.byKey(const Key('report_ask_ai')), findsOneWidget);
      await tester.tap(find.byKey(const Key('report_ask_ai')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 300));

      // 真实 AiChatPage 已打开（当前构造：state + initialQuery + contextReportId）
      expect(find.byType(AiChatPage), findsOneWidget);
      final page = tester.widget<AiChatPage>(find.byType(AiChatPage));
      expect(page.contextReportId, 'snap_9');
      expect(page.state, same(state));
      expect(page.initialQuery, contains('请解读这份周报'));
      expect(page.initialQuery, contains('2025-W48'));
      expect(page.initialQuery, contains('关键数字与异常'));

      // initialQuery 自动发送：请求带上 context_report_id
      expect(api.chatCalls, isNotEmpty, reason: 'AiChatPage 打开后自动发送 initialQuery');
      expect(api.chatCalls.first['context_report_id'], 'snap_9');
      expect(api.chatCalls.first['message'], contains('请解读这份周报'));
      expect(find.textContaining('好的，我来结合报告解读。'), findsWidgets);
    });

    testWidgets('异常项「追问」：initialPrompt 含异常项标题与筛选摘要，contextReportId=快照 id', (tester) async {
      final state = _ReportTestState();
      final api = _FakeAiApi();
      state.clientOverride = api;
      final fake = _FakeReportService();
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()));

      expect(find.byKey(const Key('report_anomaly_ask_0')), findsOneWidget);
      expect(find.byKey(const Key('report_anomaly_ask_1')), findsOneWidget);
      await tester.tap(find.byKey(const Key('report_anomaly_ask_0')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(AiChatPage), findsOneWidget);
      final page = tester.widget<AiChatPage>(find.byType(AiChatPage));
      expect(page.contextReportId, 'snap_9');
      expect(page.initialQuery, '请解读这个异常项：疑似重复流水（疑似重复）');
      expect(api.chatCalls, isNotEmpty);
      expect(api.chatCalls.first['context_report_id'], 'snap_9');
      expect(api.chatCalls.first['message'], '请解读这个异常项：疑似重复流水（疑似重复）');
    });

    testWidgets('预算类异常（无账本下钻）也可追问，prompt 携带异常标题与筛选摘要', (tester) async {
      final state = _ReportTestState();
      final api = _FakeAiApi();
      state.clientOverride = api;
      final fake = _FakeReportService();
      // budgets filter 无摘要字段 → 仅标题；另造一条含 from/to 的预算异常验证摘要拼接
      final raw = _baseSnapshotJson();
      raw['anomalies_drilldowns'] = <dynamic>[
        <String, dynamic>{
          'label': '预算超支项',
          'route': 'budgets',
          'filter': <String, dynamic>{'from': '2025-11-01', 'to': '2025-11-30'},
        },
      ];
      raw['facts']['anomalies']['drilldowns'] = raw['anomalies_drilldowns'];
      await _pumpDetail(tester, state: state, service: fake, snapshot: ReportSnapshot.fromJson(raw));

      expect(find.byKey(const Key('report_drilldown_0')), findsOneWidget);
      expect(find.byKey(const Key('report_drilldown_1')), findsOneWidget);
      expect(find.byKey(const Key('report_drilldown_2')), findsNothing, reason: '预算异常不生成下钻按钮');
      await tester.tap(find.byKey(const Key('report_anomaly_ask_0')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 300));

      final page = tester.widget<AiChatPage>(find.byType(AiChatPage));
      expect(page.contextReportId, 'snap_9');
      expect(page.initialQuery, '请解读这个异常项：预算超支项（2025-11-01 ~ 2025-11-30）');
      expect(api.chatCalls.first['context_report_id'], 'snap_9');
    });

    testWidgets('未传 state 的旧调用方式：隐藏追问与下钻入口，不崩溃', (tester) async {
      final fake = _FakeReportService();
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(430, 3200);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(home: ReportDetailPage(snapshot: ReportSnapshot.fromJson(_baseSnapshotJson()), service: fake)),
      );
      await tester.pump();
      expect(find.byKey(const Key('report_ask_ai')), findsNothing);
      expect(find.byKey(const Key('report-drilldown-card')), findsOneWidget);
      // 下钻按钮仍在但禁用（无法导航）
      final btn = tester.widget<TextButton>(find.byKey(const Key('report_drilldown_0')));
      expect(btn.onPressed, isNull);
      expect(find.byKey(const Key('report-section-overview')), findsOneWidget);
    });
  });

  // -------------------------------------------------------------------------
  // ReportCenterPage 集成：传入 state 与流式服务
  // -------------------------------------------------------------------------

  group('ReportCenterPage · 入口并接入流式', () {
    testWidgets('生成后进入详情页，详情页带上 state 与 streamService，可直接追问', (tester) async {
      final state = _ReportTestState();
      final api = _FakeAiApi();
      state.clientOverride = api;
      final fake = _FakeReportService();
      final controller = StreamController<List<int>>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      final client = MockClient.streaming((request, bodyStream) async {
        await bodyStream.drain<void>();
        if (request.url.path.endsWith('/api/reports/generate-stream')) {
          return http.StreamedResponse(controller.stream, 200, headers: <String, String>{'content-type': 'text/event-stream'});
        }
        return http.StreamedResponse(Stream<List<int>>.value(utf8.encode('{}')), 404);
      });
      final streamService = ReportStreamService(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key', client: client);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(430, 3200);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: ReportCenterPage(state: state, reportService: fake, streamService: streamService),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));

      // 报告中心空历史
      expect(find.text('报告中心'), findsOneWidget);
      expect(find.byKey(const Key('report-center-generating')), findsNothing);

      // 点击生成 → generate() → 自动进入 ReportDetailPage（带 state 与 streamService）
      await tester.tap(find.byKey(const Key('report-generate-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 100));

      expect(fake.generateCalls, 1);
      expect(find.byType(ReportDetailPage), findsOneWidget);
      final detail = tester.widget<ReportDetailPage>(find.byType(ReportDetailPage));
      expect(detail.state, same(state));
      expect(detail.streamService, same(streamService));
      expect(detail.service, same(fake));
      // 进入详情页即可见追问按钮
      expect(find.byKey(const Key('report_ask_ai')), findsOneWidget);

      // 在详情页重新生成 → 走流式
      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await _pumpTicks(tester, 4);
      controller.add(utf8.encode(_sse('facts', <String, dynamic>{
        'type': 'facts',
        'facts': <String, dynamic>{
          'finance': <String, dynamic>{'expense': 2222.5},
        },
      })));
      controller.add(utf8.encode(_sse('delta', <String, dynamic>{'type': 'delta', 'section': 'overview', 'text': '流式概览第一段。'})));
      controller.add(utf8.encode(_sse('done', <String, dynamic>{'type': 'done', 'snapshot': _doneSnapshotJson()})));
      await controller.close();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-stream-degraded')), findsNothing);
      expect(find.text('最终版建议段落。'), findsOneWidget);
      expect(find.text('流式生成'), findsOneWidget);
    });
  });

  // 让未使用的辅助函数不产生告警
  test('noop', () async {
    await _noop();
  });
}
