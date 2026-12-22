// v2.3 §10.2 S1/S5：搜索服务与全局搜索页（联网来源卡、降级、仅摘要、核实状态、时间/域名筛选）。
import 'dart:convert';

// 与项目其余测试保持一致使用 flutter/material。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/global_search_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/search_service.dart';

class _FakeAppState extends AppState {
  _FakeAppState();

  final LifeOsApiClient _silent = LifeOsApiClient(
    baseUrl: 'http://127.0.0.1:9',
    apiKey: 'test-api-key',
  );

  @override
  LifeOsApiClient get client => _silent;
}

http.Response _json(int status, Map<String, dynamic> body) =>
    http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

Map<String, dynamic> _localItem({
  String type = 'todos',
  String label = '待办',
  String id = 't1',
  String title = '周末整理清单',
  String target = 'todos',
}) => <String, dynamic>{
  'entityType': type,
  'entityTypeLabel': label,
  'entityId': id,
  'title': title,
  'snippet': '摘要',
  'date': '2026-12-20',
  'target': target,
};

Map<String, dynamic> _localOk(String q, List<Map<String, dynamic>> items) =>
    <String, dynamic>{
      'query': q,
      'total': items.length,
      'items': items,
      'availableTypes': const <Map<String, String>>[
        {'type': 'todos', 'label': '待办'},
        {'type': 'transactions', 'label': '账单'},
      ],
    };

Map<String, dynamic> _webOk(
  String q, {
  List<Map<String, dynamic>>? items,
  bool degraded = false,
  List<Map<String, dynamic>>? providers,
  Map<String, String>? providerErrors,
  Map<String, dynamic>? extraction,
  List<String>? notes,
  Map<String, dynamic>? guidance,
}) => <String, dynamic>{
  'query': q,
  'total': items?.length ?? 0,
  'items': items ?? const <Map<String, dynamic>>[],
  'degraded': degraded,
  'providers': providers ?? const <Map<String, dynamic>>[],
  'provider_errors': providerErrors ?? const <String, String>{},
  'time_range': null,
  'extraction': extraction,
  'notes': notes ?? const <String>[],
  'guidance': guidance,
};

Map<String, dynamic> _webItem1() => <String, dynamic>{
  'index': 1,
  'title': '政策原文',
  'link': 'https://www.gov.cn/a/1',
  'published_at': '2026-12-20T00:00:00Z',
  'source': 'gov.cn',
  'domain': 'www.gov.cn',
  'category': 'policy',
  'verification_status': 'verified',
  'verification_note': '官方/教育或权威数据源域名',
  'cross_verified': true,
  'corroborating_indices': <int>[2],
  'provider': 'searxng',
  'summary_only': true,
  'snippet': '政策原文摘要内容',
};

Map<String, dynamic> _webItem2() => <String, dynamic>{
  'index': 2,
  'title': '网友解读',
  'link': 'https://example.com/b/2',
  'published_at': '2026-12-19T00:00:00Z',
  'source': 'example.com',
  'domain': 'example.com',
  'category': 'news',
  'verification_status': 'unverified',
  'verification_note': '来源未经权威渠道核实，请结合原文判断',
  'cross_verified': false,
  'corroborating_indices': const <int>[],
  'provider': 'legacy',
  'snippet': '未核实摘要',
};

class _Harness {
  final List<http.Request> requests = <http.Request>[];
  bool webFails = false;

  late final MockClient client = MockClient((request) async {
    requests.add(request);
    final path = request.url.path;
    final q = request.url.queryParameters['q'] ?? '';
    if (path == '/api/search') {
      return _json(200, _localOk(q, <Map<String, dynamic>>[_localItem()]));
    }
    if (path == '/api/search/web') {
      if (webFails) {
        return _json(500, <String, dynamic>{
          'error': 'internal_error',
          'message': '联网搜索暂时不可用',
        });
      }
      if (q == '空') return _json(200, _webOk(q));
      return _json(
        200,
        _webOk(
          q,
          items: <Map<String, dynamic>>[_webItem1(), _webItem2()],
          degraded: true,
          providers: <Map<String, dynamic>>[
            {
              'provider': 'searxng',
              'ok': false,
              'count': 0,
              'elapsed_ms': 12,
              'error': 'timeout',
              'degraded': true,
            },
            {
              'provider': 'legacy',
              'ok': true,
              'count': 2,
              'elapsed_ms': 30,
            },
          ],
          providerErrors: <String, String>{'searxng': 'timeout'},
          extraction: <String, dynamic>{
            'requested': true,
            'attempted': 2,
            'succeeded': 1,
            'failed': 1,
            'extractors_used': <String>['trafilatura'],
            'note': '部分正文提取失败，已保留原搜索摘要',
          },
          notes: <String>[
            'searxng 已降级回退现有搜索引擎',
            '部分或全部正文提取失败，已保留原搜索摘要',
          ],
          guidance: <String, dynamic>{
            'categories': <String>['policy'],
            'missing_reliable_evidence': true,
            'how_to_verify': <String>['查看政府官网原文', '核对发布日期与地区'],
            'note': '缺少可靠证据：以下为核实方法，不构成结论或建议',
          },
        ),
      );
    }
    return _json(404, <String, dynamic>{'error': 'not_found'});
  });

  SearchService service() => SearchService(
    baseUrl: 'http://search.test/',
    apiKey: 'test-api-key',
    httpClient: client,
  );

  List<http.Request> get webRequests =>
      requests.where((r) => r.url.path == '/api/search/web').toList();
}

Widget _wrap(GlobalSearchPage page) =>
    MaterialApp(theme: ThemeData(useMaterial3: true), home: page);

Future<_Harness> _pumpPage(WidgetTester tester) async {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final harness = _Harness();
  final state = _FakeAppState();
  addTearDown(state.dispose);
  await tester.pumpWidget(
    _wrap(GlobalSearchPage(state: state, service: harness.service())),
  );
  await tester.pump();
  return harness;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
  await tester.pump();
}

void main() {
  group('SearchService', () {
    test('searchWeb 只发送已设置的筛选参数并解析降级/仅摘要/核实字段', () async {
      final harness = _Harness();
      final service = harness.service();
      final result = await service.searchWeb(
        query: '政策',
        limit: 5,
        timeRange: 'week',
        domainAllow: <String>['gov.cn,edu.cn'],
        domainDeny: <String>['spam.com'],
        extract: true,
      );
      final req = harness.requests.single;
      expect(req.url.path, '/api/search/web');
      expect(req.url.queryParameters['q'], '政策');
      expect(req.url.queryParameters['limit'], '5');
      expect(req.url.queryParameters['time_range'], 'week');
      expect(req.url.queryParameters['domain_allow'], 'gov.cn,edu.cn');
      expect(req.url.queryParameters['domain_deny'], 'spam.com');
      expect(req.url.queryParameters['extract'], '1');
      expect(req.headers['X-API-Key'] ?? req.headers['x-api-key'], 'test-api-key');

      expect(result.degraded, isTrue);
      expect(result.providers.length, 2);
      expect(result.providers.first.provider, 'searxng');
      expect(result.providers.first.ok, isFalse);
      expect(result.providers.first.degraded, isTrue);
      expect(result.providerErrors['searxng'], 'timeout');
      expect(result.extraction?.failed, 1);
      expect(result.extraction?.extractorsUsed, <String>['trafilatura']);
      expect(result.hasSummaryOnly, isTrue);
      expect(result.notes, contains('searxng 已降级回退现有搜索引擎'));
      expect(result.guidance?.missingReliableEvidence, isTrue);
      expect(result.guidance?.howToVerify, contains('查看政府官网原文'));

      expect(result.items.length, 2);
      final first = result.items.first;
      expect(first.index, 1);
      expect(first.isWebResult, isTrue);
      expect(first.url, 'https://www.gov.cn/a/1');
      expect(first.source, 'gov.cn');
      expect(first.domain, 'www.gov.cn');
      expect(first.category, 'policy');
      expect(first.publishedAt, '2026-12-20T00:00:00Z');
      expect(first.verificationStatus, 'verified');
      expect(first.verificationNote, contains('权威'));
      expect(first.crossVerified, isTrue);
      expect(first.corroboratingIndices, <int>[2]);
      expect(first.summaryOnly, isTrue);
      expect(first.provider, 'searxng');
      expect(first.date, '2026-12-20T00:00:00Z');
      expect(result.items[1].verificationStatus, 'unverified');
      expect(result.items[1].summaryOnly, isFalse);
    });

    test('searchWeb 未设置可选参数时省略 time_range/domain/extract', () async {
      final harness = _Harness();
      await harness.service().searchWeb(query: '新闻');
      final params = harness.requests.single.url.queryParameters;
      expect(params.keys, containsAll(<String>['q']));
      expect(params.containsKey('time_range'), isFalse);
      expect(params.containsKey('domain_allow'), isFalse);
      expect(params.containsKey('domain_deny'), isFalse);
      expect(params.containsKey('extract'), isFalse);
      expect(params.containsKey('limit'), isFalse);
    });

    test('本地 search 保持原契约，不发送新参数，旧响应解析不受影响', () async {
      final harness = _Harness();
      final result = await harness.service().search(
        query: '周末',
        types: <String>['todos'],
        limit: 3,
      );
      final req = harness.requests.single;
      expect(req.url.path, '/api/search');
      expect(req.url.queryParameters['q'], '周末');
      expect(req.url.queryParameters['types'], 'todos');
      expect(req.url.queryParameters['limit'], '3');
      expect(req.url.queryParameters.containsKey('time_range'), isFalse);
      expect(req.url.queryParameters.containsKey('extract'), isFalse);
      expect(result.items.single.title, '周末整理清单');
      expect(result.degraded, isFalse);
      expect(result.providers, isEmpty);
      expect(result.extraction, isNull);
      expect(result.hasSummaryOnly, isFalse);
    });

    test('searchWeb 响应字段全部缺失时容错为空集合', () async {
      final client = MockClient(
        (request) async => _json(200, <String, dynamic>{
          'query': 'x',
          'total': 0,
          'items': const <Map<String, dynamic>>[],
        }),
      );
      final service = SearchService(
        baseUrl: 'http://search.test',
        apiKey: '',
        httpClient: client,
      );
      final result = await service.searchWeb(query: 'x');
      expect(result.items, isEmpty);
      expect(result.degraded, isFalse);
      expect(result.providers, isEmpty);
      expect(result.notes, isEmpty);
      expect(result.guidance, isNull);
      expect(result.hasSummaryOnly, isFalse);
    });

    test('空关键词不发请求直接返回空结果', () async {
      final harness = _Harness();
      final service = harness.service();
      final local = await service.search(query: '   ');
      final web = await service.searchWeb(query: '   ');
      expect(local.items, isEmpty);
      expect(web.items, isEmpty);
      expect(harness.requests, isEmpty);
    });
  });

  group('GlobalSearchPage 联网来源卡', () {
    testWidgets('展示来源卡、核实徽标、仅摘要提示、降级说明与如何核实指引', (tester) async {
      final harness = await _pumpPage(tester);
      await tester.tap(find.byKey(const ValueKey('global-search-scope-web')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('global-search-input')),
        '政策',
      );
      await _settle(tester);

      final reqs = harness.webRequests;
      expect(reqs.length, 1);
      expect(reqs.single.url.queryParameters['q'], '政策');
      expect(reqs.single.url.queryParameters['extract'], '1');
      expect(reqs.single.url.queryParameters.containsKey('time_range'), isFalse);

      expect(find.byKey(const ValueKey('global-search-web-results')), findsOneWidget);
      expect(find.text('找到 2 条网页来源'), findsOneWidget);
      expect(find.text('政策原文'), findsOneWidget);
      expect(find.text('网友解读'), findsOneWidget);
      expect(find.text('来源 1'), findsOneWidget);
      expect(find.text('来源 2'), findsOneWidget);
      expect(find.text('已核实'), findsOneWidget);
      expect(find.text('未核实'), findsOneWidget);
      expect(find.text('交叉验证'), findsOneWidget);
      expect(find.text('政策法规'), findsWidgets);
      expect(find.text('新闻'), findsWidgets);
      expect(
        find.byKey(const ValueKey('global-search-web-summary-only-1')),
        findsOneWidget,
      );
      expect(find.text('正文抓取失败，仅有摘要'), findsWidgets);
      expect(
        find.byKey(const ValueKey('global-search-summary-only-notice')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-search-degraded-notice')),
        findsOneWidget,
      );
      expect(find.textContaining('已回退原搜索引擎'), findsOneWidget);
      expect(find.byKey(const ValueKey('global-search-providers')), findsOneWidget);
      expect(find.textContaining('searxng'), findsWidgets);
      expect(find.byKey(const ValueKey('global-search-guidance')), findsOneWidget);
      expect(find.textContaining('缺少可靠证据'), findsWidgets);
      expect(find.textContaining('查看政府官网原文'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('时间范围、域名限制与正文提取开关只在设置后发送', (tester) async {
      final harness = await _pumpPage(tester);
      await tester.tap(find.byKey(const ValueKey('global-search-scope-web')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('global-search-input')),
        '新闻',
      );
      await _settle(tester);
      expect(harness.webRequests.length, 1);
      var params = harness.webRequests.last.url.queryParameters;
      expect(params.containsKey('time_range'), isFalse);
      expect(params.containsKey('domain_allow'), isFalse);
      expect(params.containsKey('domain_deny'), isFalse);

      await tester.tap(find.byKey(const ValueKey('global-search-time-week')));
      await tester.pump();
      await tester.pump();
      expect(harness.webRequests.length, 2);
      params = harness.webRequests.last.url.queryParameters;
      expect(params['time_range'], 'week');

      await tester.enterText(
        find.byKey(const ValueKey('global-search-domain-allow')),
        'gov.cn',
      );
      await tester.enterText(
        find.byKey(const ValueKey('global-search-domain-deny')),
        'spam.com',
      );
      await tester.tap(find.byKey(const ValueKey('global-search-apply-filters')));
      await tester.pump();
      await tester.pump();
      expect(harness.webRequests.length, 3);
      params = harness.webRequests.last.url.queryParameters;
      expect(params['domain_allow'], 'gov.cn');
      expect(params['domain_deny'], 'spam.com');
      expect(params['time_range'], 'week');
      expect(params['extract'], '1');

      await tester.tap(find.byKey(const ValueKey('global-search-extract-toggle')));
      await tester.pump();
      await tester.pump();
      expect(harness.webRequests.length, 4);
      params = harness.webRequests.last.url.queryParameters;
      expect(params.containsKey('extract'), isFalse);
      expect(params['time_range'], 'week');
      expect(tester.takeException(), isNull);
    });

    testWidgets('联网搜索失败不影响本地记录搜索，可切回记录继续', (tester) async {
      final harness = await _pumpPage(tester);
      // 本地记录搜索保持原行为。
      await tester.enterText(
        find.byKey(const ValueKey('global-search-input')),
        '周末',
      );
      await _settle(tester);
      expect(harness.requests.last.url.path, '/api/search');
      expect(find.text('周末整理清单'), findsOneWidget);
      expect(find.text('找到 1 条记录'), findsOneWidget);

      // 切到联网且服务端失败：显示错误与本地可用提示。
      harness.webFails = true;
      await tester.tap(find.byKey(const ValueKey('global-search-scope-web')));
      await tester.pump();
      await tester.pump();
      expect(harness.requests.last.url.path, '/api/search/web');
      expect(find.byKey(const ValueKey('global-search-error')), findsOneWidget);
      expect(find.text('搜索失败'), findsOneWidget);
      expect(find.textContaining('联网搜索失败不影响本地记录搜索'), findsOneWidget);

      // 切回记录：立即恢复本地结果。
      await tester.tap(find.byKey(const ValueKey('global-search-scope-local')));
      await tester.pump();
      await tester.pump();
      expect(harness.requests.last.url.path, '/api/search');
      expect(find.text('周末整理清单'), findsOneWidget);
      expect(find.byKey(const ValueKey('global-search-error')), findsNothing);
      expect(find.byKey(const ValueKey('global-search-type')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('联网空结果展示专门空态，来源管理入口存在', (tester) async {
      final harness = await _pumpPage(tester);
      expect(
        find.byKey(const ValueKey('global-search-sources-action')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('global-search-scope-web')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('global-search-input')),
        '空',
      );
      await _settle(tester);
      expect(harness.webRequests.length, 1);
      expect(find.byKey(const ValueKey('global-search-web-empty')), findsOneWidget);
      expect(find.text('没有找到相关网页结果'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
