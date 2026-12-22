// v2.0 全局一搜直达（App 端）自动化验收：
// 1) 顶部搜索框自动聚焦，空输入进入引导态；
// 2) 300ms 防抖：连续输入只发一次请求，最终关键词正确；
// 3) 结果渲染：类型徽标 / 标题 / snippet / 日期 / 总数；
// 4) 类型 chip 过滤：请求带 types，切回「全部」不带 types；
// 5) 空结果态文案；
// 6) 错误态 + 重试恢复；
// 7) 清空输入回到引导态且不再触发请求；
// 8) 点击结果：可定位类型跳转现有页面不崩溃；不可定位类型（私人账单）
//    SnackBar 展示记录类型与标题不崩溃。

import 'dart:convert';

// 与项目其余测试保持一致使用 flutter/material。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/global_search_page.dart';
import 'package:lifeos_app/pages/pantry_insights_page.dart';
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

http.Response _json(int status, Map<String, dynamic> body) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

const List<Map<String, String>> _kAvailableTypes = <Map<String, String>>[
  {'type': 'transactions', 'label': '账单'},
  {'type': 'todos', 'label': '待办'},
  {'type': 'trips', 'label': '行程'},
  {'type': 'pantry_items', 'label': '冰箱库存'},
];

Map<String, dynamic> _item({
  required String type,
  required String label,
  required String id,
  required String title,
  String snippet = '',
  String date = '2026-12-18',
  required String target,
}) => <String, dynamic>{
  'entityType': type,
  'entityTypeLabel': label,
  'entityId': id,
  'title': title,
  'snippet': snippet,
  'date': date,
  'target': target,
};

Map<String, dynamic> _ok(
  String q,
  List<Map<String, dynamic>> items,
) => <String, dynamic>{
  'query': q,
  'total': items.length,
  'items': items,
  'availableTypes': _kAvailableTypes,
};

final Map<String, dynamic> _txItem = _item(
  type: 'transactions',
  label: '账单',
  id: 'tx-1',
  title: '周末超市采购',
  snippet: '餐饮 · ¥128.50 · 备注：周末家庭聚餐食材',
  target: 'transactions',
);

final Map<String, dynamic> _todoItem = _item(
  type: 'todos',
  label: '待办',
  id: 'todo-1',
  title: '周末整理清单',
  snippet: '把周末出行要带的物品列成清单',
  target: 'todos',
);

final Map<String, dynamic> _tripItem = _item(
  type: 'trips',
  label: '行程',
  id: 'trip-1',
  title: '周末去杭州',
  snippet: '西湖边散步，周六早上出发',
  date: '2026-12-20',
  target: 'trips',
);

final Map<String, dynamic> _pantryItem = _item(
  type: 'pantry_items',
  label: '冰箱库存',
  id: 'pantry-1',
  title: '有机牛奶',
  snippet: '冷藏 · 保质期至 2026-12-25',
  date: '2026-12-20',
  target: 'pantry',
);

final Map<String, dynamic> _billDetailItem = _item(
  type: 'transactions',
  label: '账单',
  id: 'tx-2',
  title: '物业费缴纳',
  snippet: '住房 · ¥320.00',
  target: 'transactions',
);

class _SearchHarness {
  final List<Uri> requests = <Uri>[];
  final List<Map<String, String>> headers = <Map<String, String>>[];
  int failOnce = 0;
  late final MockClient client = MockClient((request) async {
    requests.add(request.url);
    headers.add(request.headers);
    final q = request.url.queryParameters['q'] ?? '';
    final types = request.url.queryParameters['types'];
    if (q == '报错' || failOnce > 0) {
      failOnce--;
      return _json(500, <String, dynamic>{
        'error': 'internal_error',
        'message': '服务暂时不可用',
      });
    }
    if (q == '不存在') return _json(200, _ok(q, <Map<String, dynamic>>[]));
    if (q == '食材') return _json(200, _ok(q, <Map<String, dynamic>>[_pantryItem]));
    if (q == '账单明细') {
      return _json(200, _ok(q, <Map<String, dynamic>>[_billDetailItem]));
    }
    // 默认按「周末」关键词返回三条不同实体的记录；带 types 时按类型过滤。
    final all = <Map<String, dynamic>>[_txItem, _todoItem, _tripItem];
    final filtered = types == null
        ? all
        : all.where((it) => types.split(',').contains(it['entityType'])).toList();
    return _json(200, _ok(q, filtered));
  });

  SearchService serviceFor() => SearchService(
    baseUrl: 'http://search.test/',
    apiKey: 'test-api-key',
    httpClient: client,
  );
}

Widget _wrapPage(GlobalSearchPage page) =>
    MaterialApp(theme: ThemeData(useMaterial3: true), home: page);

Future<_SearchHarness> _pumpSearchPage(
  WidgetTester tester, {
  String? initialQuery,
}) async {
  final harness = _SearchHarness();
  final state = _FakeAppState();
  addTearDown(state.dispose);
  await tester.pumpWidget(
    _wrapPage(
      GlobalSearchPage(
        state: state,
        initialQuery: initialQuery,
        service: harness.serviceFor(),
      ),
    ),
  );
  await tester.pump();
  return harness;
}

Future<void> _settleSearch(WidgetTester tester) async {
  // 300ms 防抖计时器到期 + MockClient 响应微任务 + 重建。
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
  await tester.pump();
}

void main() {
  const inputKey = ValueKey('global-search-input');

  testWidgets('搜索框自动聚焦，空输入展示引导态与类型 chips', (tester) async {
    final harness = await _pumpSearchPage(tester);
    final field = tester.widget<TextField>(find.byKey(inputKey));
    expect(field.autofocus, isTrue);
    expect(field.controller?.text, isEmpty);
    expect(find.byKey(const ValueKey('global-search-guide')), findsOneWidget);
    expect(find.text('一搜直达'), findsOneWidget);
    expect(find.textContaining('家庭共享与个人记录'), findsOneWidget);
    expect(find.byKey(const ValueKey('global-search-chip-all')), findsOneWidget);
    expect(harness.requests, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('300ms 防抖：连续输入只发一次请求，渲染类型/标题/snippet/日期', (tester) async {
    final harness = await _pumpSearchPage(tester);
    await tester.enterText(find.byKey(inputKey), '周');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.enterText(find.byKey(inputKey), '周末');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.enterText(find.byKey(inputKey), '周末 ');
    await tester.pump(const Duration(milliseconds: 299));
    expect(harness.requests, isEmpty, reason: '防抖未到期不应发请求');

    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    await tester.pump();
    expect(harness.requests.length, 1, reason: '连续输入只应发一次请求');
    final uri = harness.requests.single;
    expect(uri.path, '/api/search');
    expect(uri.queryParameters['q'], '周末');
    expect(uri.queryParameters.containsKey('types'), isFalse);
    final sentHeaders = harness.headers.single;
    expect(
      sentHeaders['x-api-key'] ?? sentHeaders['X-API-Key'],
      'test-api-key',
      reason: '请求应携带与 state.client 一致的 X-API-Key',
    );

    expect(find.byKey(const ValueKey('global-search-results')), findsOneWidget);
    expect(find.text('找到 3 条记录'), findsOneWidget);
    expect(find.text('周末超市采购'), findsOneWidget);
    expect(find.text('周末整理清单'), findsOneWidget);
    expect(find.text('周末去杭州'), findsOneWidget);
    expect(find.text('账单'), findsWidgets);
    expect(find.text('待办'), findsWidgets);
    expect(find.text('行程'), findsWidgets);
    expect(find.textContaining('¥128.50'), findsOneWidget);
    expect(find.text('2026-12-20'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('类型 chip 过滤：请求带 types，切回「全部」不带 types', (tester) async {
    final harness = await _pumpSearchPage(tester);
    await tester.enterText(find.byKey(inputKey), '周末');
    await _settleSearch(tester);
    expect(harness.requests.length, 1);

    await tester.tap(find.byKey(const ValueKey('global-search-chip-todos')));
    await tester.pump();
    await tester.pump();
    expect(harness.requests.length, 2);
    expect(harness.requests.last.queryParameters['q'], '周末');
    expect(harness.requests.last.queryParameters['types'], 'todos');
    expect(find.text('周末整理清单'), findsOneWidget);
    expect(find.text('周末超市采购'), findsNothing);
    expect(find.text('周末去杭州'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('global-search-chip-all')));
    await tester.pump();
    await tester.pump();
    expect(harness.requests.length, 3);
    expect(harness.requests.last.queryParameters.containsKey('types'), isFalse);
    expect(find.text('周末超市采购'), findsOneWidget);
    expect(find.text('周末去杭州'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空结果态：没有找到相关记录 + 权限提示', (tester) async {
    final harness = await _pumpSearchPage(tester);
    await tester.enterText(find.byKey(inputKey), '不存在');
    await _settleSearch(tester);
    expect(harness.requests.length, 1);
    expect(find.byKey(const ValueKey('global-search-empty')), findsOneWidget);
    expect(find.text('没有找到相关记录'), findsOneWidget);
    expect(find.textContaining('仅搜索你有权查看的家庭共享与个人记录'), findsOneWidget);
    expect(find.byKey(const ValueKey('global-search-results')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('错误态展示服务端 message，点重试后恢复结果', (tester) async {
    final harness = await _pumpSearchPage(tester);
    harness.failOnce = 1;
    await tester.enterText(find.byKey(inputKey), '周末');
    await _settleSearch(tester);
    expect(harness.requests.length, 1);
    expect(find.byKey(const ValueKey('global-search-error')), findsOneWidget);
    expect(find.text('搜索失败'), findsOneWidget);
    expect(find.text('服务暂时不可用'), findsOneWidget);
    expect(find.byKey(const ValueKey('global-search-retry')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('global-search-retry')));
    await tester.pump();
    await tester.pump();
    expect(harness.requests.length, 2);
    expect(harness.requests.last.queryParameters['q'], '周末');
    expect(find.byKey(const ValueKey('global-search-error')), findsNothing);
    expect(find.text('周末超市采购'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点清除按钮：清空输入回到引导态，且不再触发请求', (tester) async {
    final harness = await _pumpSearchPage(tester);
    await tester.enterText(find.byKey(inputKey), '周末');
    await _settleSearch(tester);
    expect(find.text('周末超市采购'), findsOneWidget);
    expect(harness.requests.length, 1);

    await tester.tap(find.byKey(const ValueKey('global-search-clear')));
    await tester.pump();
    expect(tester.widget<TextField>(find.byKey(inputKey)).controller?.text, isEmpty);
    expect(find.byKey(const ValueKey('global-search-guide')), findsOneWidget);
    expect(find.text('一搜直达'), findsOneWidget);
    expect(find.byKey(const ValueKey('global-search-results')), findsNothing);
    expect(find.byKey(const ValueKey('global-search-clear')), findsNothing);

    await tester.pump(const Duration(milliseconds: 500));
    expect(harness.requests.length, 1, reason: '清空后不应再发请求');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击结果：可定位类型真正一跳直达（含账单直达记账 tab 并高亮）', (tester) async {
    final harness = await _pumpSearchPage(tester);

    // 1) pantry → PantryInsightsPage（真实 Navigator.push，不崩溃）。
    await tester.enterText(find.byKey(inputKey), '食材');
    await _settleSearch(tester);
    expect(find.text('有机牛奶'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('global-search-item-pantry_items-pantry-1')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(PantryInsightsPage), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 返回搜索页。
    Navigator.of(tester.element(find.byType(PantryInsightsPage))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(GlobalSearchPage), findsOneWidget);

    // 2) transactions → ActionPage 私人记账 tab（initialTab=1）并带 highlightId。
    await tester.enterText(find.byKey(inputKey), '账单明细');
    await _settleSearch(tester);
    expect(find.text('物业费缴纳'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('global-search-item-transactions-tx-2')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final actionPage = tester.widget<ActionPage>(find.byType(ActionPage));
    expect(actionPage.initialTab, 1);
    expect(actionPage.highlightId, 'tx-2');
    expect(find.text('行动与私人记账'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(harness.requests.length, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v1.8.1 点击待办结果：ActionPage 直达待办 tab 并带 highlightId 高亮', (tester) async {
    final harness = await _pumpSearchPage(tester);
    await tester.enterText(find.byKey(inputKey), '周末');
    await _settleSearch(tester);
    expect(find.text('周末整理清单'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('global-search-item-todos-todo-1')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final actionPage = tester.widget<ActionPage>(find.byType(ActionPage));
    expect(actionPage.initialTab, 0);
    expect(actionPage.highlightId, 'todo-1');
    expect(find.byKey(const ValueKey('todo-filter-all')), findsOneWidget);
    expect(harness.requests.length, 1);
    expect(tester.takeException(), isNull);
  });
}
