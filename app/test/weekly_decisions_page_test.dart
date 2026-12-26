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

  List<_RecordedCall> get weeklyGets =>
      calls.where((c) => c.method == 'GET').toList();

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
    throw StateError('unexpected request: $method $path');
  }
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
