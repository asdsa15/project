// LifeOS · 资金日历入口整合测试。
//
// 覆盖：
// 1) 既有「资金日历」页内含「未来 30 天」切换，保留月历流水/预计续费，
//    切到未来 30 天后走真实回环 HTTP 的财务日历视图且不抛异常；
// 2) 月历里的单条已确认流水 → 账单详情 → 「跟踪售后」打开 AfterSalesCreatePage，
//    预选这条本人流水；非本人流水该入口禁用；
// 3) 320dp + 2.0 字号下切换仍可点击。
import 'dart:convert';
import 'dart:io';

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/after_sales/after_sales_create_page.dart';
import 'package:lifeos_app/features/finance_calendar/finance_calendar_page.dart';
import 'package:lifeos_app/pages/cash_calendar_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _calendarJson() => <String, dynamic>{
  'from': '2026-12-26',
  'to': '2027-01-25',
  'days': 30,
  'today': '2026-12-26',
  'filter': 'pending',
  'summary': <String, dynamic>{
    'total': 1,
    'pending': 1,
    'confirmed': 0,
    'skipped': 0,
    'pending_out_cents': 5000,
    'pending_in_cents': 0,
    'confirmed_out_cents': 0,
    'confirmed_in_cents': 0,
    'missing_fx_count': 0,
  },
  'items': <Map<String, dynamic>>[
    <String, dynamic>{
      'key': 'subscription:sub-1:2026-12-28',
      'kind': 'subscription',
      'source_id': 'sub-1',
      'title': '测试订阅',
      'occurrence_date': '2026-12-28',
      'amount_cents': 5000,
      'currency': 'CNY',
      'fx_status': 'not_needed',
      'amount_cny_cents': 5000,
      'direction': 'out',
      'amount_semantics': 'exact',
      'expense_candidate': true,
      'shared': false,
      'status': 'pending',
      'overdue': false,
      'version': 0,
      'has_link': false,
      'links_visible': true,
      'candidates': <Map<String, dynamic>>[],
    },
  ],
  'undated_receivables': <Map<String, dynamic>>[],
};

Map<String, dynamic> _summaryJson() => <String, dynamic>{
  'from': '2026-12-26',
  'to': '2027-01-25',
  'days': 30,
  'totals': <String, dynamic>{
    'expense_cents': 0,
    'refund_cents': 0,
    'net_expense_cents': 0,
    'income_cents': 0,
    'expense_count': 0,
    'refund_count': 0,
    'income_count': 0,
    'excluded_transfer_count': 0,
  },
  'transfers': <String, dynamic>{'count': 0, 'out_cents': 0, 'in_cents': 0},
  'pending': <String, dynamic>{'count': 0, 'transfer_count': 0},
  'planned': <String, dynamic>{
    'pending_count': 1,
    'pending_out_cents': 5000,
    'pending_in_cents': 0,
    'confirmed_count': 0,
    'confirmed_out_cents': 0,
    'confirmed_in_cents': 0,
    'skipped_count': 0,
    'missing_fx_count': 0,
  },
  'missing_fx': <Map<String, dynamic>>[],
  'pending_items_total': 1,
};

void _seed(AppState state) {
  state
    ..currentMember = <String, dynamic>{
      'id': 'u1',
      'name': '小明',
      'role': 'member',
    }
    ..transactions = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'txn-1',
        'type': 'expense',
        'amount': 128.5,
        'note': '降噪耳机',
        'category': '数码',
        'occurred_at': '2026-12-22',
        'owner_id': 'u1',
      },
      <String, dynamic>{
        'id': 'txn-2',
        'type': 'expense',
        'amount': 66,
        'note': '别人的账单',
        'category': '餐饮',
        'occurred_at': '2026-12-22',
        'owner_id': 'u2',
      },
      <String, dynamic>{
        'id': 'txn-3',
        'type': 'income',
        'kind': 'refund',
        'amount': 30,
        'note': '退款到账',
        'occurred_at': '2026-12-22',
        'owner_id': 'u1',
      },
      <String, dynamic>{
        'id': 'txn-4',
        'type': 'expense',
        'amount': 20,
        'note': '未定',
        'confirm_status': 'pending',
        'occurred_at': '2026-12-22',
        'owner_id': 'u1',
      },
    ]
    ..subscriptions = <Map<String, dynamic>>[
      <String, dynamic>{
        'name': '测试月费',
        'next_billing_date': '2026-12-22',
        'amount': 20,
      },
    ];
}

Future<HttpServer> _startCalendarServer(
  WidgetTester tester,
  List<String> requests,
) async {
  HttpOverrides.global = null;
  late HttpServer server;
  await tester.runAsync(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      requests.add('${req.method} $path');
      Object? body;
      if (path == '/api/finance-calendar/summary') {
        body = _summaryJson();
      } else if (path == '/api/finance-calendar') {
        body = _calendarJson();
      } else {
        req.response.statusCode = HttpStatus.notFound;
      }
      req.response.headers.contentType = ContentType.json;
      if (body != null) req.response.write(jsonEncode(body));
      await req.response.close();
    });
  });
  addTearDown(() async {
    await server.close(force: true);
  });
  return server;
}

/// 点「未来 30 天」并在真实异步区重建：FinanceCalendarPage 在 initState 里发起
/// 回环 HTTP，必须像 finance_calendar_page_test 那样让请求在 runAsync 内启动。
Future<void> _tapFutureAndWait(
  WidgetTester tester,
  List<String> requests,
) async {
  await tester.tap(find.text('未来 30 天'));
  await tester.runAsync(() async {
    await tester.pump();
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (requests.where((r) => r.startsWith('GET ')).length < 2 &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await Future<void>.delayed(const Duration(milliseconds: 400));
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets('资金日历含「未来 30 天」切换，保留月历流水并可切回', (tester) async {
    final previousOverrides = HttpOverrides.current;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final requests = <String>[];
    final server = await _startCalendarServer(tester, requests);
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState()
      ..serverUrl = 'http://127.0.0.1:${server.port}'
      ..apiKey = 'test-key';
    _seed(state);
    addTearDown(state.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: CashCalendarPage(state: state, date: DateTime(2026, 12, 22)),
      ),
    );
    await tester.pump();

    // 默认仍是既有月历：流水、续费、日净额都在。
    expect(find.text('未来 30 天'), findsOneWidget);
    expect(find.text('月历流水'), findsOneWidget);
    expect(find.textContaining('净额 ¥'), findsOneWidget);
    expect(find.text('降噪耳机'), findsOneWidget);
    expect(find.text('退款到账'), findsOneWidget);
    expect(find.text('未定'), findsNothing);
    expect(find.text('测试月费'), findsOneWidget);

    await _tapFutureAndWait(tester, requests);

    expect(requests, contains('GET /api/finance-calendar'));
    expect(requests, contains('GET /api/finance-calendar/summary'));
    expect(find.text('测试订阅'), findsOneWidget);
    expect(find.textContaining('净额 ¥'), findsNothing);
    expect(find.text('降噪耳机'), findsNothing);
    expect(tester.takeException(), isNull);

    // 未来视图里仍可切回月历，原有数据与净额口径不变。
    await tester.tap(find.text('月历流水'));
    await tester.pumpAndSettle();
    expect(find.textContaining('净额 ¥'), findsOneWidget);
    expect(find.text('降噪耳机'), findsOneWidget);
    expect(find.text('测试月费'), findsOneWidget);
    expect(find.text('未来 30 天'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('流水详情「跟踪售后」只对本人流水开放并预选来源流水', (tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState();
    _seed(state);
    addTearDown(state.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: CashCalendarPage(state: state, date: DateTime(2026, 12, 22)),
      ),
    );
    await tester.pumpAndSettle();

    // 本人已确认支出：详情 → 按钮可用 → AfterSalesCreatePage 预选该流水。
    await tester.tap(find.text('降噪耳机'));
    await tester.pumpAndSettle();
    expect(find.text('账单详情'), findsOneWidget);
    expect(find.text('流水 ID'), findsOneWidget);
    final ownerButton = tester.widget<FilledButton>(
      find.byKey(const ValueKey('cash_calendar_track_after_sales')),
    );
    expect(ownerButton.onPressed, isNotNull);

    await tester.tap(
      find.byKey(const ValueKey('cash_calendar_track_after_sales')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AfterSalesCreatePage), findsOneWidget);
    final source = tester.widget<DropdownButton<String>>(
      find.byKey(const ValueKey('after_sales_create_source')),
    );
    expect(source.value, 'txn-1');
    expect(tester.takeException(), isNull);

    // 关闭售后页回到资金日历。
    Navigator.of(tester.element(find.byType(AfterSalesCreatePage))).pop();
    await tester.pumpAndSettle();

    // 其他成员的流水：保持原来的纯展示行（名称 + 金额），没有详情/跟踪入口，
    // 也就不会向非本人暴露分类、对方、流水 ID 或打开售后页。
    await tester.tap(find.text('别人的账单'));
    await tester.pumpAndSettle();
    expect(find.text('账单详情'), findsNothing);
    expect(find.text('流水 ID'), findsNothing);
    expect(
      find.byKey(const ValueKey('cash_calendar_track_after_sales')),
      findsNothing,
    );
    expect(find.byType(AfterSalesCreatePage), findsNothing);
    expect(tester.takeException(), isNull);

    // 报销收入（kind=refund 的 income）本人也可作为售后来源。
    await tester.tap(find.text('退款到账'));
    await tester.pumpAndSettle();
    expect(find.text('账单详情'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('cash_calendar_track_after_sales')),
    );
    await tester.pumpAndSettle();
    final incomeSource = tester.widget<DropdownButton<String>>(
      find.byKey(const ValueKey('after_sales_create_source')),
    );
    expect(incomeSource.value, 'txn-3');
    expect(tester.takeException(), isNull);
  });

  testWidgets('320dp / 2.0 字号下「未来 30 天」切换可点击且不抛异常', (tester) async {
    final previousOverrides = HttpOverrides.current;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final requests = <String>[];
    final server = await _startCalendarServer(tester, requests);
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState()
      ..serverUrl = 'http://127.0.0.1:${server.port}'
      ..apiKey = 'test-key';
    _seed(state);
    addTearDown(state.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(ctx)
              .copyWith(textScaler: const TextScaler.linear(2.0)),
          child: child!,
        ),
        home: CashCalendarPage(state: state, date: DateTime(2026, 12, 22)),
      ),
    );
    await tester.pump();
    expect(find.text('未来 30 天'), findsOneWidget);
    expect(find.text('月历流水'), findsOneWidget);

    await _tapFutureAndWait(tester, requests);
    expect(requests, contains('GET /api/finance-calendar'));
    expect(requests, contains('GET /api/finance-calendar/summary'));
    // 大字号下汇总卡片先占满首屏，待处理项在列表下方：滚动后应能到达。
    expect(find.text('未来 30 天'), findsNWidgets(2)); // 切换标签 + 视图标题
    await tester.scrollUntilVisible(
      find.text('测试订阅'),
      200,
      scrollable: find.descendant(
        of: find.byType(FinanceCalendarPage),
        matching: find.byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
        ),
      ),
    );
    expect(find.text('测试订阅'), findsOneWidget);
    // 只断言没有 FlutterError（布局溢出会进 takeException）。
    expect(tester.takeException(), isNull);
  });
}
