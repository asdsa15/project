// LifeOS 2.8.x E3 · 本周决策页（客户端）自动化测试
//
// 覆盖：
// 1) route_hint / source_type / source_id 解析（仅白名单、防跳错、防外部路由）；
// 2) 页面首屏：最多 3 张卡、种类与「为什么出现」、回原记录入口只在合法时出现；
// 3) 个人 / 家庭 scope 切换重新请求，并展示家庭共享计数；
// 4) 点「去原记录」：待办 → ActionPage(initialTab=0, highlightId)，返回后刷新；
// 5) 「知道了」只提交 done、不改原记录；提交中防双击，完成后刷新为空态。
//
// 全程使用假 LifeOsApiClient 重写 requestJson，不触网、不调用 AI。

// ignore_for_file: deprecated_member_use
// 根壳 main.dart 与 ActionPage 等既有页面都在 flutter/material 上；
// 这里使用同一套 Material 壳，页面与推入的 ActionPage 才能共用
// Theme / ScaffoldMessenger / MaterialLocalizations。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/weekly_decisions/weekly_decisions_links.dart';
import 'package:lifeos_app/features/weekly_decisions/weekly_decisions_models.dart';
import 'package:lifeos_app/features/weekly_decisions/weekly_decisions_page.dart';
import 'package:lifeos_app/features/after_sales/after_sales_detail_page.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';

DateTime _fixedNow() => DateTime(2026, 12, 26, 10, 30);

String _segmentFor(String sourceType) => switch (sourceType) {
  'todo' => 'todos',
  'task_handoff' => 'task-handoffs',
  'subscription' => 'subscriptions',
  'recurring_rule' => 'recurring-rules',
  'reimbursement' => 'reimbursements',
  'after_sales_item' => 'after-sales',
  _ => 'unknown',
};

Map<String, dynamic> _decisionItem({
  required String scope,
  required String kind,
  required String sourceType,
  required String sourceId,
  required String summary,
  String? id,
  String? routeHint,
  String? due,
  String? when,
  bool actionable = true,
  List<String>? actions,
  String? doneMeaning,
  int rank = 1,
}) {
  final hint =
      routeHint ??
      '/${_segmentFor(sourceType)}/${Uri.encodeComponent(sourceId)}';
  return <String, dynamic>{
    'id': id ?? '$scope:$sourceType:$sourceId',
    'scope': scope,
    'kind': kind,
    'source_type': sourceType,
    'source_id': sourceId,
    'due': due,
    'when': when ?? due,
    'summary': summary,
    'route': hint,
    'route_hint': hint,
    'api_path': '/api/${_segmentFor(sourceType)}/$sourceId',
    'actionable': actionable,
    'actions': actions ?? <String>['done', 'snooze', 'ignore'],
    'done_meaning': doneMeaning ?? 'acknowledge',
    'rank': rank,
  };
}

Map<String, dynamic> _queue(
  String scope,
  List<Map<String, dynamic>> items, {
  int? visible,
  Map<String, dynamic>? familyCounts,
}) {
  return <String, dynamic>{
    'scope': scope,
    'at': '2026-12-26T02:30:00.000Z',
    'week_start': '2026-12-21',
    'week_end': '2026-12-27',
    'generated_at': '2026-12-26T02:30:00.000Z',
    'items': items,
    'should_notify': items.isNotEmpty,
    'counts': <String, dynamic>{'visible': visible ?? items.length},
    'family_counts': ?familyCounts,
  };
}

class _RecordedCall {
  _RecordedCall(this.method, this.path, this.body);

  final String method;
  final String path;
  final Map<String, dynamic>? body;
}

class _FakeDecisionClient extends LifeOsApiClient {
  _FakeDecisionClient(this.queues)
    : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-api-key');

  final Map<String, Map<String, dynamic>> queues;
  final List<_RecordedCall> calls = <_RecordedCall>[];
  Completer<void>? postGate;
  Map<String, dynamic> postResponse = <String, dynamic>{'ok': true};

  /// 售后详情页按 caseId 拉取 GET /api/after-sales/<caseId> 时返回的假数据；
  /// 未配置则保持原行为（抛错，由详情页展示错误态）。
  final Map<String, Map<String, dynamic>> afterSalesDetails =
      <String, Map<String, dynamic>>{};

  List<_RecordedCall> get weeklyGets =>
      calls
          .where(
            (c) =>
                c.method == 'GET' &&
                c.path.startsWith('/api/weekly-decisions/weekly'),
          )
          .toList();

  List<_RecordedCall> get actions =>
      calls.where((c) => c.method == 'POST').toList();

  @override
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    calls.add(
      _RecordedCall(
        method,
        path,
        body == null ? null : Map<String, dynamic>.from(body),
      ),
    );
    final uri = Uri.parse(path);
    if (method == 'GET' && uri.path == '/api/weekly-decisions/weekly') {
      final scope = uri.queryParameters['scope'] ?? 'personal';
      final queue =
          queues[scope] ?? _queue(scope, const <Map<String, dynamic>>[]);
      final copy = jsonDecode(jsonEncode(queue)) as Map;
      return Map<String, dynamic>.from(copy);
    }
    if (method == 'POST' &&
        uri.path.startsWith('/api/weekly-decisions/') &&
        uri.path.endsWith('/action')) {
      final gate = postGate;
      if (gate != null) await gate.future;
      final copy = jsonDecode(jsonEncode(postResponse)) as Map;
      return Map<String, dynamic>.from(copy);
    }
    if (method == 'GET' && uri.path.startsWith('/api/after-sales/')) {
      final caseId = uri.path.substring('/api/after-sales/'.length);
      final detail = afterSalesDetails[caseId];
      if (detail != null) {
        final copy = jsonDecode(jsonEncode(detail)) as Map;
        return Map<String, dynamic>.from(copy);
      }
    }
    throw StateError('unexpected request: $method $path');
  }
}

/// 售后详情页 `GET /api/after-sales/<caseId>` 的最小合法 CaseView。
/// 用于验证周决策把 itemId 交给详情页后，真实详情页只给命中条目挂定位 key。
Map<String, dynamic> _afterSalesCaseJson({
  required String caseId,
  required List<String> itemIds,
}) {
  const String ts = '2026-12-27T09:00:00.000Z';
  final items = <Map<String, dynamic>>[
    for (var i = 0; i < itemIds.length; i++)
      <String, dynamic>{
        'id': itemIds[i],
        'case_id': caseId,
        'line_no': i + 1,
        'name': '商品 ${itemIds[i]}',
        'quantity': 1,
        'paid_cents': 12000,
        'refundable_cents': 12000,
        'refunded_cents': 0,
        'remaining_cents': 12000,
        'resolution': 'return',
        'status': 'awaiting_refund',
        'version': 1,
        'created_at': ts,
        'updated_at': ts,
      },
  ];
  return <String, dynamic>{
    'id': caseId,
    'owner_id': 'u1',
    'title': '机械键盘退货',
    'note': null,
    'status': 'open',
    'deadline': null,
    'source_txn_id': null,
    'receipt_id': null,
    'version': 1,
    'created_at': ts,
    'updated_at': ts,
    'items': items,
    'refunds': <Object>[],
    'events': <Object>[],
    'links': <Object>[],
    'impact_receipts': <Object>[],
    'totals': <String, dynamic>{
      'item_count': items.length,
      'settled_item_count': 0,
      'refundable_cents': 12000 * items.length,
      'refunded_cents': 0,
      'remaining_cents': 12000 * items.length,
    },
  };
}

class _TestAppState extends AppState {
  _TestAppState(this._fakeClient);

  final _FakeDecisionClient _fakeClient;

  @override
  LifeOsApiClient get client => _fakeClient;
}

Future<_FakeDecisionClient> _pumpPage(
  WidgetTester tester,
  _FakeDecisionClient client,
) async {
  tester.view.physicalSize = const Size(430, 2000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final state = _TestAppState(client);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: WeeklyDecisionsPage(state: state, now: _fixedNow),
    ),
  );
  await tester.pump();
  await tester.pump();
  return client;
}

void main() {
  group('route_hint 解析（纯函数）', () {
    WeeklyDecisionItem parse({
      required String sourceType,
      required String sourceId,
      String? routeHint,
    }) {
      return WeeklyDecisionItem.fromJson(
        _decisionItem(
          scope: 'personal',
          kind: 'todo',
          sourceType: sourceType,
          sourceId: sourceId,
          summary: 's',
          routeHint: routeHint,
        ),
      );
    }

    test('五种来源按 source_type 白名单解析到对应页面', () {
      const expected = <String, WeeklyDecisionTarget>{
        'todo': WeeklyDecisionTarget.todos,
        'task_handoff': WeeklyDecisionTarget.handoffs,
        'subscription': WeeklyDecisionTarget.subscriptions,
        'recurring_rule': WeeklyDecisionTarget.recurringRules,
        'reimbursement': WeeklyDecisionTarget.reimbursementDetail,
      };
      expected.forEach((sourceType, target) {
        final link = resolveWeeklyDecisionLink(
          parse(sourceType: sourceType, sourceId: 'id-1'),
        );
        expect(link, isNotNull, reason: sourceType);
        expect(link!.target, target, reason: sourceType);
        expect(link.sourceType, sourceType);
        expect(link.sourceId, 'id-1');
      });
    });

    test('百分号编码的 id 能解码回 source_id；尾斜杠与 query 被容忍', () {
      const sourceId = '报销 1/2026?';
      final encoded = parse(sourceType: 'reimbursement', sourceId: sourceId);
      expect(encoded.routeHint, isNot(contains(' ')));
      final link = resolveWeeklyDecisionLink(encoded);
      expect(link, isNotNull);
      expect(link!.target, WeeklyDecisionTarget.reimbursementDetail);
      expect(link.sourceId, sourceId);

      final withTail = resolveWeeklyDecisionLink(
        parse(
          sourceType: 'todo',
          sourceId: 'todo-1',
          routeHint: '/todos/todo-1/?from=weekly#top',
        ),
      );
      expect(withTail, isNotNull);
      expect(withTail!.target, WeeklyDecisionTarget.todos);
      expect(withTail.routeHint, '/todos/todo-1/');
    });

    test('未知类型、id 不一致、前缀不符、外部地址、多余子路径一律不提供入口', () {
      final cases = <WeeklyDecisionItem>[
        parse(sourceType: 'invoice', sourceId: 'inv-1'),
        parse(
          sourceType: 'todo',
          sourceId: 'todo-1',
          routeHint: '/todos/todo-2',
        ),
        parse(
          sourceType: 'todo',
          sourceId: 'todo-1',
          routeHint: '/subscriptions/todo-1',
        ),
        parse(
          sourceType: 'todo',
          sourceId: 'todo-1',
          routeHint: 'https://evil.example/todos/todo-1',
        ),
        parse(
          sourceType: 'todo',
          sourceId: 'todo-1',
          routeHint: '//evil.example/todos/todo-1',
        ),
        parse(
          sourceType: 'todo',
          sourceId: 'todo-1',
          routeHint: '/todos/todo-1/extra',
        ),
        parse(sourceType: 'todo', sourceId: 'todo-1', routeHint: '/todos/'),
        parse(sourceType: 'todo', sourceId: 'todo-1', routeHint: ''),
      ];
      for (final item in cases) {
        expect(
          resolveWeeklyDecisionLink(item),
          isNull,
          reason: '${item.sourceType} ${item.sourceId} ${item.routeHint}',
        );
      }
    });

    test('after_sales_item：复合 id <caseId>:<itemId> 映射到售后单详情，sourceParts 拆出原单与条目编号', () {
      final link = resolveWeeklyDecisionLink(
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales/case-1/item-1',
        ),
      );
      expect(link, isNotNull);
      expect(link!.target, WeeklyDecisionTarget.afterSalesDetail);
      expect(link.sourceType, 'after_sales_item');
      expect(link.sourceId, 'case-1:item-1');
      expect(link.sourceParts, <String>['case-1', 'item-1']);
      expect(link.afterSalesCaseId, 'case-1');
      expect(link.afterSalesItemId, 'item-1');
      expect(link.routeHint, '/after-sales/case-1/item-1');
      expect(link.destination, '对应售后单条目');
      expect(weeklyDecisionOpenTooltip(link), '去原记录（对应售后单条目）');

      // 尾斜杠、query、fragment 被容忍；百分号编码的 id 段解码后与 sourceParts 一致。
      final tail = resolveWeeklyDecisionLink(
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case 1:item/2?',
          routeHint: '/after-sales/case%201/item%2F2%3F/?from=weekly#item',
        ),
      );
      expect(tail, isNotNull);
      expect(tail!.target, WeeklyDecisionTarget.afterSalesDetail);
      expect(tail.sourceParts, <String>['case 1', 'item/2?']);
      expect(tail.afterSalesCaseId, 'case 1');
      expect(tail.afterSalesItemId, 'item/2?');
      expect(tail.routeHint, '/after-sales/case%201/item%2F2%3F/');
    });

    test('after_sales_item：itemId 只从合法两段来源取第 2 段；其他来源/畸形结构返回 null', () {
      final ordinary = resolveWeeklyDecisionLink(
        parse(
          sourceType: 'todo',
          sourceId: 'todo-1',
          routeHint: '/todos/todo-1',
        ),
      );
      expect(ordinary, isNotNull);
      expect(ordinary!.sourceParts, <String>['todo-1']);
      expect(ordinary.afterSalesItemId, isNull);
      expect(ordinary.afterSalesCaseId, isNull);

      // 手工构造的畸形链接（脱离解析器）：段数不对、来源不符时不得读出 itemId。
      const onePart = WeeklyDecisionRecordLink(
        target: WeeklyDecisionTarget.afterSalesDetail,
        sourceType: 'after_sales_item',
        sourceId: 'case-1',
        routeHint: '/after-sales/case-1',
        destination: '对应售后单条目',
        sourceParts: <String>['case-1'],
      );
      expect(onePart.afterSalesItemId, isNull);
      expect(onePart.afterSalesCaseId, 'case-1');

      const threeParts = WeeklyDecisionRecordLink(
        target: WeeklyDecisionTarget.afterSalesDetail,
        sourceType: 'after_sales_item',
        sourceId: 'case-1:item-1:x',
        routeHint: '/after-sales/case-1/item-1/x',
        destination: '对应售后单条目',
        sourceParts: <String>['case-1', 'item-1', 'x'],
      );
      expect(threeParts.afterSalesItemId, isNull);
      expect(threeParts.afterSalesCaseId, 'case-1');

      const wrongTarget = WeeklyDecisionRecordLink(
        target: WeeklyDecisionTarget.reimbursementDetail,
        sourceType: 'reimbursement',
        sourceId: 'case-1:item-1',
        routeHint: '/reimbursements/case-1:item-1',
        destination: '对应报销单详情',
        sourceParts: <String>['case-1', 'item-1'],
      );
      expect(wrongTarget.afterSalesItemId, isNull);
      expect(wrongTarget.afterSalesCaseId, isNull);
    });

    test('after_sales_item：跨单拼错、缺段/多段、空段、挂到报销路径、外部地址或单段 id 一律不提供入口', () {
      final cases = <WeeklyDecisionItem>[
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales/case-1/item-2',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales/case-2/item-1',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1',
          routeHint: '/after-sales/case-1',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales/case-1',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales/case-1/item-1/extra',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales/case-1//',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales//item-1',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/reimbursements/case-1%3Aitem-1',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: 'https://evil.example/after-sales/case-1/item-1',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '//evil.example/after-sales/case-1/item-1',
        ),
        parse(
          sourceType: 'after_sales_item',
          sourceId: 'case-1:item-1',
          routeHint: '/after-sales/case-1%3Aitem-1',
        ),
      ];
      for (final item in cases) {
        expect(
          resolveWeeklyDecisionLink(item),
          isNull,
          reason: '${item.sourceType} ${item.sourceId} ${item.routeHint}',
        );
      }
    });

    test('未知/未来来源：不映射原记录入口，也不因 kind=refund 被当成报销', () {
      final unknown = WeeklyDecisionItem.fromJson(
        _decisionItem(
          scope: 'personal',
          kind: 'refund',
          sourceType: 'auction_deposit',
          sourceId: 'lot-1',
          summary: '未来来源的待收',
          routeHint: '/reimbursements/lot-1',
          doneMeaning: 'acknowledge',
        ),
      );
      expect(resolveWeeklyDecisionLink(unknown), isNull);
      final invoice = WeeklyDecisionItem.fromJson(
        _decisionItem(
          scope: 'personal',
          kind: 'refund',
          sourceType: 'invoice',
          sourceId: 'inv-1',
          summary: '未知来源',
          routeHint: '/reimbursements/inv-1',
          doneMeaning: 'acknowledge',
        ),
      );
      expect(resolveWeeklyDecisionLink(invoice), isNull);
    });
  });

  group('WeeklyDecisionsPage（widget）', () {
    testWidgets('首屏最多 3 张卡：种类、原因说明、只在 hint 合法时显示「去原记录」', (tester) async {
      final items = <Map<String, dynamic>>[
        _decisionItem(
          scope: 'personal',
          kind: 'handoff',
          sourceType: 'task_handoff',
          sourceId: 'h-1',
          summary: '小王把接孩子交接给你',
          when: '2026-12-25',
          doneMeaning: 'accept_handoff',
          rank: 1,
        ),
        _decisionItem(
          scope: 'personal',
          kind: 'todo',
          sourceType: 'todo',
          sourceId: 'todo-1',
          summary: '交物业费',
          due: '2026-12-20',
          doneMeaning: 'complete_todo',
          rank: 2,
        ),
        _decisionItem(
          scope: 'personal',
          kind: 'renewal',
          sourceType: 'subscription',
          sourceId: 'sub-1',
          summary: '云盘会员续费',
          due: '2026-12-28',
          // 与 source_id 不一致的 hint：不得出现入口。
          routeHint: '/subscriptions/sub-other',
          rank: 3,
        ),
        _decisionItem(
          scope: 'personal',
          kind: 'refund',
          sourceType: 'reimbursement',
          sourceId: 'reimb-4',
          summary: '第四条不应展示',
          due: '2026-12-27',
          rank: 4,
        ),
      ];
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', items, visible: 4),
      });
      await _pumpPage(tester, client);

      expect(client.weeklyGets, hasLength(1));
      final getUri = Uri.parse(client.weeklyGets.single.path);
      expect(getUri.path, '/api/weekly-decisions/weekly');
      expect(getUri.queryParameters['scope'], 'personal');

      expect(
        find.byKey(const ValueKey('wd-card-personal:task_handoff:h-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wd-card-personal:todo:todo-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wd-card-personal:subscription:sub-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wd-card-personal:reimbursement:reimb-4')),
        findsNothing,
      );
      expect(find.text('第四条不应展示'), findsNothing);
      expect(find.text('共 4 件 · 先看 3 件'), findsOneWidget);

      // 种类标签与「为什么出现」规则说明。
      expect(find.text('交接'), findsOneWidget);
      expect(find.text('逾期待办'), findsOneWidget);
      expect(find.text('续费'), findsOneWidget);
      expect(find.text('为什么出现：有人把这件事交接给你，还在等你接受。'), findsOneWidget);
      expect(find.text('为什么出现：这件事已超过截止日期，仍未完成。'), findsOneWidget);
      expect(find.text('为什么出现：这个订阅将在 7 天内到期续费。'), findsOneWidget);

      // 前两条 hint 合法 → 入口出现；第三条 hint 被篡改 → 不渲染入口。
      expect(
        find.byKey(const ValueKey('wd-open-personal:task_handoff:h-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wd-open-personal:todo:todo-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wd-open-personal:subscription:sub-1')),
        findsNothing,
      );

      // 续费只提供「知道了」，并明确不会改动订阅/扣款原记录。
      expect(
        find.byKey(const ValueKey('wd-done-personal:subscription:sub-1')),
        findsOneWidget,
      );
      expect(find.text('知道了'), findsOneWidget);
      expect(find.text('「知道了」只会把这条提醒标记为已处理，不会修改订阅、账单或扣款状态。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('新来源标签与说明：报销待到账/部分到账、售后退款（剩余/期限未知）；未知来源不冒充报销且不给入口', (
      tester,
    ) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'refund',
            sourceType: 'after_sales_item',
            sourceId: 'case-1:item-1',
            summary: '售后退货部分到账（剩余 18.00 元）：机械键盘',
            routeHint: '/after-sales/case-1/item-1',
            doneMeaning: 'acknowledge',
            rank: 1,
          ),
          _decisionItem(
            scope: 'personal',
            kind: 'refund',
            sourceType: 'reimbursement',
            sourceId: 'r-1',
            summary: '报销待到账（部分到账，剩余 30.00 元）：差旅报销',
            due: '2026-12-27',
            rank: 2,
          ),
          _decisionItem(
            scope: 'personal',
            kind: 'refund',
            sourceType: 'auction_deposit',
            sourceId: 'lot-1',
            summary: '未来来源的待收',
            routeHint: '/reimbursements/lot-1',
            doneMeaning: 'acknowledge',
            rank: 3,
          ),
        ]),
      });
      client.afterSalesDetails['case-1'] = _afterSalesCaseJson(
        caseId: 'case-1',
        itemIds: <String>['other-item', 'item-1'],
      );
      await _pumpPage(tester, client);

      for (final id in <String>[
        'personal:after_sales_item:case-1:item-1',
        'personal:reimbursement:r-1',
        'personal:auction_deposit:lot-1',
      ]) {
        expect(find.byKey(ValueKey('wd-card-$id')), findsOneWidget, reason: id);
      }

      // 标签：只有 reimbursement 叫「报销」，after_sales_item 叫「售后退款」，未知来源落到「待决定」。
      expect(find.text('售后退款'), findsOneWidget);
      expect(find.text('报销'), findsOneWidget);
      expect(find.text('待决定'), findsOneWidget);

      // 期限：售后条目期限未知时留空，不编造日期；报销部分到账显示预计到账。
      expect(find.text('退款期限未知'), findsOneWidget);
      expect(find.text('预计到账 2026-12-27'), findsOneWidget);

      // 原因说明：报销与售后分开；未知来源不借用「报销/退款」的结清说明。
      expect(find.text('为什么出现：这笔售后退货退款还没有全部到账。'), findsOneWidget);
      expect(find.text('为什么出现：这笔报销还没有结清到账。'), findsOneWidget);
      expect(find.text('为什么出现：本周需要你确认的事项。'), findsOneWidget);

      // 「知道了」不结款的说明：售后写明不改售后单/退款记录/金额；报销沿用原说明。
      expect(
        find.text('「知道了」只会把这条提醒标记为已处理，不会修改售后单、退款记录或金额。'),
        findsOneWidget,
      );
      expect(
        find.text('「知道了」只会把这条提醒标记为已处理，不会修改退款/报销原记录或金额。'),
        findsOneWidget,
      );
      expect(find.text('完成待办'), findsNothing);

      // 入口：售后与报销合法 hint 有入口；未知来源即使 hint 看起来像报销入口也不映射。
      const afterSalesOpenKey = ValueKey(
        'wd-open-personal:after_sales_item:case-1:item-1',
      );
      expect(find.byKey(afterSalesOpenKey), findsOneWidget);
      expect(
        find.byKey(const ValueKey('wd-open-personal:reimbursement:r-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wd-open-personal:auction_deposit:lot-1')),
        findsNothing,
      );

      // 点售后入口：打开原售后单详情（整单），由详情页按条目 id 定位；不打开报销页或编辑页。
      await tester.tap(find.byKey(afterSalesOpenKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(AfterSalesDetailPage), findsOneWidget);
      final detail = tester.widget<AfterSalesDetailPage>(
        find.byType(AfterSalesDetailPage),
      );
      expect(detail.caseId, 'case-1');
      expect(detail.initial, isNull);
      expect(
        detail.focusItemId,
        'item-1',
        reason: '周决策来源是 <caseId>:<itemId>，必须把第 2 段作为条目 id 传给详情页定位',
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('机械键盘退货'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('after-sales-focus-item-1')),
        findsOneWidget,
        reason: '详情页应只给命中的条目挂定位 key',
      );
      expect(
        find.byKey(const ValueKey('after-sales-focus-other-item')),
        findsNothing,
      );
      final detailGets = client.calls
          .where(
            (c) =>
                c.method == 'GET' &&
                c.path.startsWith('/api/after-sales/case-1'),
          )
          .toList();
      expect(
        detailGets.map((c) => c.path).toList(),
        everyElement('/api/after-sales/case-1'),
        reason: '应按原单 id 拉取售后详情，而不是把「case-1:item-1」整段当单号',
      );
      expect(detailGets, hasLength(1));
      expect(client.weeklyGets, hasLength(1));
      expect(client.actions, isEmpty, reason: '查看见详情不是「知道了」或「结款」');

      Navigator.of(tester.element(find.byType(AfterSalesDetailPage))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();

      expect(find.byType(WeeklyDecisionsPage), findsOneWidget);
      expect(client.weeklyGets, hasLength(2), reason: '返回后应按服务端重算结果刷新');
      expect(client.actions, isEmpty);
      expect(tester.takeException(), isNull);
      // 让可能出现的 SnackBar 计时器结束。
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('售后条目 hint 被篡改：仍按来源显示「售后退款」，但不渲染「去原记录」入口', (tester) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'refund',
            sourceType: 'after_sales_item',
            sourceId: 'case-1:item-1',
            summary: '售后退货待到账：电饭煲',
            routeHint: '/after-sales/case-1/item-2',
            due: '2027-01-05',
            rank: 1,
          ),
          _decisionItem(
            scope: 'personal',
            kind: 'refund',
            sourceType: 'after_sales_item',
            sourceId: 'case-2:item-9',
            summary: '售后退货待到账：台灯',
            routeHint: '/reimbursements/case-2%3Aitem-9',
            rank: 2,
          ),
        ]),
      });
      await _pumpPage(tester, client);

      expect(find.text('售后退货待到账：电饭煲'), findsOneWidget);
      expect(find.text('售后退货待到账：台灯'), findsOneWidget);
      expect(find.text('售后退款'), findsNWidgets(2));
      expect(find.text('退款期限 2027-01-05'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('wd-open-personal:after_sales_item:case-1:item-1'),
        ),
        findsNothing,
      );
      expect(
        find.byKey(
          const ValueKey('wd-open-personal:after_sales_item:case-2:item-9'),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('切换个人 / 家庭：重新请求 scope=family，展示家庭共享计数', (tester) async {
      final personal = _queue('personal', <Map<String, dynamic>>[
        _decisionItem(
          scope: 'personal',
          kind: 'todo',
          sourceType: 'todo',
          sourceId: 'p-todo',
          summary: '个人待办：整理书架',
          due: '2026-12-20',
        ),
      ]);
      final family = _queue(
        'family',
        <Map<String, dynamic>>[
          _decisionItem(
            scope: 'family',
            kind: 'handoff',
            sourceType: 'task_handoff',
            sourceId: 'h-9',
            summary: '家人交接：取快递',
            when: '2026-12-25',
          ),
        ],
        familyCounts: <String, dynamic>{
          'waiting_handoffs': 2,
          'overdue_shared_todos': 1,
          'upcoming_subscriptions': 3,
          'total': 6,
        },
      );
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': personal,
        'family': family,
      });
      await _pumpPage(tester, client);

      expect(find.text('个人待办：整理书架'), findsOneWidget);
      expect(find.text('家庭共享概况'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('wd-scope-family')));
      await tester.pump();
      await tester.pump();

      expect(client.weeklyGets, hasLength(2));
      expect(
        Uri.parse(client.weeklyGets.last.path).queryParameters['scope'],
        'family',
      );
      expect(find.text('个人待办：整理书架'), findsNothing);
      expect(find.text('家人交接：取快递'), findsOneWidget);
      expect(find.text('家庭共享概况'), findsOneWidget);
      expect(find.text('共 6 件'), findsOneWidget);
      expect(find.text('待接手交接'), findsOneWidget);
      expect(find.text('逾期共享待办'), findsOneWidget);
      expect(find.text('7 天内续费'), findsOneWidget);
      expect(find.text('仅统计共享内容，不含任何人的私密待办、报销或周期账。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点「去原记录」：待办 → ActionPage(initialTab=0, highlightId)，返回后刷新', (
      tester,
    ) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'todo',
            sourceType: 'todo',
            sourceId: 'todo-1',
            summary: '交物业费',
            due: '2026-12-20',
            doneMeaning: 'complete_todo',
          ),
        ]),
      });
      await _pumpPage(tester, client);

      await tester.tap(
        find.byKey(const ValueKey('wd-open-personal:todo:todo-1')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final actionPage = tester.widget<ActionPage>(find.byType(ActionPage));
      expect(actionPage.initialTab, 0);
      expect(actionPage.highlightId, 'todo-1');
      expect(client.weeklyGets, hasLength(1));

      Navigator.of(tester.element(find.byType(ActionPage))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();

      expect(find.byType(WeeklyDecisionsPage), findsOneWidget);
      expect(client.weeklyGets, hasLength(2), reason: '返回后应按服务端重算结果刷新');
      expect(tester.takeException(), isNull);
    });

    testWidgets('「知道了」：只提交 done、不改原记录；提交中防双击，完成后刷新为空态', (tester) async {
      const itemId = 'personal:reimbursement:reimb-1';
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'refund',
            sourceType: 'reimbursement',
            sourceId: 'reimb-1',
            summary: '报销：差旅费',
            due: '2026-12-27',
          ),
        ]),
      });
      await _pumpPage(tester, client);

      expect(find.byKey(const ValueKey('wd-card-$itemId')), findsOneWidget);
      expect(find.text('「知道了」只会把这条提醒标记为已处理，不会修改退款/报销原记录或金额。'), findsOneWidget);
      expect(find.text('完成待办'), findsNothing);

      final gate = Completer<void>();
      client.postGate = gate;
      await tester.tap(find.byKey(const ValueKey('wd-done-$itemId')));
      await tester.pump();

      expect(client.actions, hasLength(1));
      final actionCall = client.actions.single;
      expect(
        actionCall.path,
        '/api/weekly-decisions/${Uri.encodeComponent(itemId)}/action',
      );
      expect(actionCall.body, <String, dynamic>{'action': 'done'});

      // 在途期间按钮禁用：再次点击不应发出第二个请求。
      final doneButton = tester.widget<FilledButton>(
        find.byKey(const ValueKey('wd-done-$itemId')),
      );
      expect(doneButton.onPressed, isNull);
      await tester.tap(
        find.byKey(const ValueKey('wd-done-$itemId')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(client.actions, hasLength(1));

      // 服务端重算后该事项消失；客户端在 POST 返回后重新 GET。
      client.queues['personal'] = _queue(
        'personal',
        const <Map<String, dynamic>>[],
      );
      gate.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const ValueKey('wd-card-$itemId')), findsNothing);
      expect(find.text('本周没有需要决定的事'), findsOneWidget);
      expect(find.text('已标记为知道了，不会修改账单或退款原记录'), findsOneWidget);
      expect(client.weeklyGets, hasLength(2));
      expect(client.actions, hasLength(1));
      expect(client.calls.where((c) => c.method == 'PUT').isEmpty, isTrue);
      expect(tester.takeException(), isNull);

      // 让 SnackBar 计时器与退场动画结束，避免遗留 Timer。
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 300));
    });
  });
}
