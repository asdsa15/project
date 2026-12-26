// LifeOS 2.7.x · D 财务日历页面冒烟测试：真实回环 HTTP 假服务端 + AppState()。
// 覆盖页面首屏加载（日历 + 收支援总）、待处理列表渲染与操作弹层；不触碰真实数据。
import 'dart:convert';
import 'dart:io';

// 与页面一致：宿主 MaterialApp 来自 flutter/material。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/finance_calendar/finance_calendar_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _calendarJson({required String filter}) => <String, dynamic>{
      'from': '2026-12-26',
      'to': '2027-01-25',
      'days': 30,
      'today': '2026-12-26',
      'filter': filter,
      'summary': <String, dynamic>{
        'total': 2,
        'pending': 2,
        'confirmed': 0,
        'skipped': 0,
        'pending_out_cents': 15000,
        'pending_in_cents': 23000,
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
        <String, dynamic>{
          'key': 'reimbursement:rb-1:2027-01-05',
          'kind': 'reimbursement',
          'source_id': 'rb-1',
          'title': '测试报销待收',
          'occurrence_date': '2027-01-05',
          'amount_cents': 23000,
          'currency': 'CNY',
          'fx_status': 'not_needed',
          'amount_cny_cents': 23000,
          'direction': 'in',
          'amount_semantics': 'exact',
          'expense_candidate': false,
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
        'pending_count': 2,
        'pending_out_cents': 15000,
        'pending_in_cents': 23000,
        'confirmed_count': 0,
        'confirmed_out_cents': 0,
        'confirmed_in_cents': 0,
        'skipped_count': 0,
        'missing_fx_count': 0,
      },
      'missing_fx': <Map<String, dynamic>>[],
      'pending_items_total': 2,
    };

void main() {
  testWidgets('财务日历页加载待处理项、汇总与操作弹层', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tester.view.physicalSize = const Size(430, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);

    final requests = <String>[];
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
          body = _calendarJson(filter: req.uri.queryParameters['filter'] ?? 'pending');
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

    final state = AppState()
      ..serverUrl = 'http://127.0.0.1:${server.port}'
      ..apiKey = 'test-key'
      ..currentMember = <String, dynamic>{'id': 'u1', 'name': '小明', 'role': 'member'};
    addTearDown(state.dispose);

    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: FinanceCalendarPage(state: state)));
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (requests.where((r) => r.startsWith('GET ')).length < 2 &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      // 服务端已收到请求后，再等客户端读完响应并完成 setState。
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(requests, contains('GET /api/finance-calendar'));
    expect(requests, contains('GET /api/finance-calendar/summary'));
    expect(find.textContaining('未来 30 天'), findsOneWidget);
    expect(find.text('测试订阅'), findsOneWidget);
    expect(find.text('测试报销待收'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('测试订阅'));
    await tester.pumpAndSettle();
    expect(find.text('确认已处理'), findsOneWidget);
    expect(find.text('确认并关联流水'), findsOneWidget);
    expect(find.text('跳过本期'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
