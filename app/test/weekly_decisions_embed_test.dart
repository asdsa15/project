// LifeOS 2.8.x E3 · 周报末尾内嵌「本周还要决定什么」自动化测试
//
// 覆盖：
// 1) 嵌入区块固定 scope：家庭只请求 family、个人只请求 personal，不渲染 scope 切换，
//    不引入嵌套 Scaffold / AppBar / ListView，位于宿主内容之后；
// 2) 原地动作：done/知道了、本周忽略、快捷稍后提醒（显式 UTC until）、自定义稍后提醒；
// 3) 空队列安静：只显示「本周没有需要决定的事」，没有动作按钮、没有多余 POST；
// 4) 真实 FamilyWeeklyPage 末尾挂载家庭区块（原周报内容与导航不受影响）；
// 5) 真实 WeeklyReportDetailPage（个人周报 / 本人回顾）末尾挂载个人区块。
//
// 全程使用假 LifeOsApiClient 重写 requestJson，不触网、不调用 AI。

// ignore_for_file: deprecated_member_use
// 根壳与既有页面都在 flutter/material 上；测试壳与页面必须使用同一套 Material。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/weekly_decisions/weekly_decisions_models.dart';
import 'package:lifeos_app/features/weekly_decisions/weekly_decisions_page.dart';
import 'package:lifeos_app/pages/family_weekly_page.dart';
import 'package:lifeos_app/pages/weekly_report_detail_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/v20_service.dart';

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

class _Call {
  _Call(this.method, this.path, this.body);

  final String method;
  final String path;
  final Map<String, dynamic>? body;
}

class _FakeDecisionClient extends LifeOsApiClient {
  _FakeDecisionClient(this.queues)
    : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-api-key');

  /// 服务端当前队列快照（按 scope）；POST 成功后由假服务端移除对应事项。
  final Map<String, Map<String, dynamic>> queues;
  final List<_Call> calls = <_Call>[];
  Completer<void>? postGate;

  List<_Call> get gets =>
      calls.where((c) => c.method == 'GET').toList(growable: false);

  List<_Call> get posts =>
      calls.where((c) => c.method == 'POST').toList(growable: false);

  @override
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    calls.add(
      _Call(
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
      final id = Uri.decodeComponent(
        uri.pathSegments[uri.pathSegments.length - 2],
      );
      for (final scope in queues.keys.toList(growable: false)) {
        final current = queues[scope]!;
        final items = (current['items'] as List<dynamic>)
            .where((entry) => (entry as Map)['id'] != id)
            .toList();
        final next = Map<String, dynamic>.from(current)..['items'] = items;
        next['counts'] = <String, dynamic>{'visible': items.length};
        queues[scope] = next;
      }
      return <String, dynamic>{'ok': true, 'until': body?['until']};
    }
    throw StateError('unexpected request: $method $path');
  }
}

class _TestAppState extends AppState {
  _TestAppState(this._fakeClient, {List<Map<String, dynamic>>? reports}) {
    if (reports != null) this.reports = reports;
  }

  final _FakeDecisionClient _fakeClient;

  @override
  LifeOsApiClient get client => _fakeClient;
}

class _FakeV20Service extends V20Service {
  _FakeV20Service(this.report)
    : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-api-key');

  final V20FamilyWeekly report;

  @override
  Future<V20FamilyWeekly> getFamilyWeeklyReport(String weekStart) async =>
      report;
}

const V20FamilyWeekly _familyReport = V20FamilyWeekly(
  weekStart: '2026-12-21',
  weekEnd: '2026-12-27',
  generatedAt: '2026-12-26T02:30:00.000Z',
  sharedTotal: 420.5,
  sharedCount: 2,
  byCategory: <Map<String, dynamic>>[
    <String, dynamic>{'category': '日用', 'amount': 300.0},
  ],
  splits: <Map<String, dynamic>>[
    <String, dynamic>{'name': '小明', 'amount': 210.25},
  ],
  handoffsTotal: 4,
  handoffsCompleted: 2,
  completionRate: 0.5,
  handoffByStatus: <String, int>{'completed': 2},
  newTrips: 3,
  highlights: <String>['周报正文标记：本周全家新增 3 段行程'],
);

void _useView(WidgetTester tester, [Size size = const Size(430, 1400)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpHost(WidgetTester tester, Widget child) async {
  _useView(tester);
  await tester.pumpWidget(
    MaterialApp(theme: ThemeData(useMaterial3: true), home: child),
  );
  await tester.pump();
  await tester.pump();
}

Widget _sectionHost(Widget section) {
  return Scaffold(
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        const Text('周报正文结束标记'),
        const SizedBox(height: 16),
        section,
      ],
    ),
  );
}

Future<void> _drainSnackBar(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 4));
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('WeeklyDecisionsSection（嵌入区块）', () {
    testWidgets('家庭 scope：只请求 family、位于宿主末尾、无嵌套滚动；done 就地移除', (tester) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'family': _queue(
          'family',
          <Map<String, dynamic>>[
            _decisionItem(
              scope: 'family',
              kind: 'handoff',
              sourceType: 'task_handoff',
              sourceId: 'h-1',
              summary: '家人交接：周五取快递',
              when: '2026-12-25',
              doneMeaning: 'accept_handoff',
            ),
          ],
          familyCounts: <String, dynamic>{
            'waiting_handoffs': 1,
            'overdue_shared_todos': 0,
            'upcoming_subscriptions': 0,
            'total': 1,
          },
        ),
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'todo',
            sourceType: 'todo',
            sourceId: 'p-1',
            summary: '个人私事：体检预约',
            due: '2026-12-20',
          ),
        ]),
      });
      final state = _TestAppState(client);
      await _pumpHost(
        tester,
        _sectionHost(
          WeeklyDecisionsSection(
            state: state,
            scope: WeeklyScope.family,
            now: _fixedNow,
          ),
        ),
      );

      // 只请求 family，未请求 personal。
      expect(client.gets, hasLength(1));
      final getUri = Uri.parse(client.gets.single.path);
      expect(getUri.path, '/api/weekly-decisions/weekly');
      expect(getUri.queryParameters['scope'], 'family');
      expect(find.text('家人交接：周五取快递'), findsOneWidget);
      expect(find.text('个人私事：体检预约'), findsNothing);
      expect(find.text('本周还要决定什么'), findsOneWidget);
      expect(find.text('家庭 · 周报'), findsOneWidget);
      expect(find.text('家庭共享概况'), findsOneWidget);

      // 位于宿主正文内容之后。
      expect(
        tester.getTopLeft(find.text('本周还要决定什么')).dy,
        greaterThan(tester.getTopLeft(find.text('周报正文结束标记')).dy),
      );

      // 不引入嵌套 Scaffold / AppBar / ListView / Scrollable。
      expect(find.byType(Scaffold), findsOneWidget);
      expect(find.byType(AppBar), findsNothing);
      expect(find.byType(ListView), findsOneWidget);
      expect(find.byType(Scrollable), findsOneWidget);

      // 固定 scope：没有个人/家庭切换入口。
      expect(find.byKey(const ValueKey('wd-scope-personal')), findsNothing);
      expect(find.byKey(const ValueKey('wd-scope-family')), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey('wd-done-family:task_handoff:h-1')),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      const itemId = 'family:task_handoff:h-1';
      expect(client.posts, hasLength(1));
      expect(
        client.posts.single.path,
        '/api/weekly-decisions/${Uri.encodeComponent(itemId)}/action',
      );
      expect(client.posts.single.body, <String, dynamic>{'action': 'done'});
      expect(client.gets, hasLength(2), reason: '动作后应按服务端重算结果刷新');
      expect(find.byKey(const ValueKey('wd-card-$itemId')), findsNothing);
      expect(find.text('本周没有需要决定的事'), findsOneWidget);
      expect(find.text('周报正文结束标记'), findsOneWidget);
      expect(find.text('已接受交接，原交接记录已更新'), findsOneWidget);
      expect(
        find.byType(WeeklyDecisionsPage),
        findsNothing,
        reason: '原地处理，不跳整页',
      );
      expect(tester.takeException(), isNull);

      await _drainSnackBar(tester);
    });

    testWidgets('个人 scope：只请求 personal、不展示家庭计数；快捷稍后提醒发送 UTC until 并消失', (
      tester,
    ) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'refund',
            sourceType: 'reimbursement',
            sourceId: 'r-1',
            summary: '个人报销：差旅费待到账',
            due: '2026-12-27',
          ),
        ]),
        'family': _queue(
          'family',
          <Map<String, dynamic>>[
            _decisionItem(
              scope: 'family',
              kind: 'todo',
              sourceType: 'todo',
              sourceId: 'f-1',
              summary: '家庭待办：交物业费',
              due: '2026-12-20',
            ),
          ],
          familyCounts: <String, dynamic>{
            'waiting_handoffs': 2,
            'overdue_shared_todos': 1,
            'upcoming_subscriptions': 3,
            'total': 6,
          },
        ),
      });
      final state = _TestAppState(client);
      await _pumpHost(
        tester,
        _sectionHost(
          WeeklyDecisionsSection(
            state: state,
            scope: WeeklyScope.personal,
            now: _fixedNow,
          ),
        ),
      );

      expect(client.gets, hasLength(1));
      expect(
        Uri.parse(client.gets.single.path).queryParameters['scope'],
        'personal',
      );
      expect(find.text('个人报销：差旅费待到账'), findsOneWidget);
      expect(find.text('家庭待办：交物业费'), findsNothing);
      expect(find.text('家庭共享概况'), findsNothing);
      expect(find.text('个人 · 周报'), findsOneWidget);

      const itemId = 'personal:reimbursement:r-1';
      await tester.tap(find.byKey(const ValueKey('wd-snooze-$itemId')));
      await tester.pumpAndSettle();

      // 底部弹层含快捷选项与自定义入口（共用 _SnoozeSheet）。
      expect(find.text('什么时候再提醒你？'), findsOneWidget);
      expect(find.byKey(const ValueKey('wd-snooze-tomorrow')), findsOneWidget);
      expect(find.byKey(const ValueKey('wd-snooze-threeDays')), findsOneWidget);
      expect(find.byKey(const ValueKey('wd-snooze-nextWeek')), findsOneWidget);
      expect(find.byKey(const ValueKey('wd-snooze-custom')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('wd-snooze-tomorrow')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();

      expect(client.posts, hasLength(1));
      expect(client.posts.single.body, <String, dynamic>{
        'action': 'snooze',
        'until': quickSnoozeUntil(
          QuickSnooze.tomorrow,
          now: _fixedNow(),
        ).toUtc().toIso8601String(),
      });
      expect(client.gets, hasLength(2));
      expect(find.byKey(const ValueKey('wd-card-$itemId')), findsNothing);
      expect(find.text('本周没有需要决定的事'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _drainSnackBar(tester);
    });

    testWidgets('本周忽略只提交 ignore；空队列安静且没有可点的决定动作', (tester) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'family': _queue('family', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'family',
            kind: 'todo',
            sourceType: 'todo',
            sourceId: 'f-1',
            summary: '家庭待办：交物业费',
            due: '2026-12-20',
          ),
        ]),
      });
      final state = _TestAppState(client);
      await _pumpHost(
        tester,
        _sectionHost(
          WeeklyDecisionsSection(
            state: state,
            scope: WeeklyScope.family,
            now: _fixedNow,
          ),
        ),
      );

      const itemId = 'family:todo:f-1';
      await tester.tap(find.byKey(const ValueKey('wd-ignore-$itemId')));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(client.posts, hasLength(1));
      expect(client.posts.single.body, <String, dynamic>{'action': 'ignore'});
      expect(find.byKey(const ValueKey('wd-card-$itemId')), findsNothing);
      expect(find.text('本周没有需要决定的事'), findsOneWidget);
      // 空态安静：标题仍在，但没有决定按钮 / 卡片 / 重新加载错误态。
      expect(find.text('本周还要决定什么'), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
      expect(find.byType(OutlinedButton), findsNothing);
      expect(find.byType(TextButton), findsNothing);
      expect(find.byKey(const ValueKey('wd-retry')), findsNothing);
      expect(client.posts, hasLength(1), reason: '空队列不得再触发 POST / 推送');
      expect(tester.takeException(), isNull);

      await _drainSnackBar(tester);
    });

    testWidgets('自定义稍后提醒：选日期与时间后提交明确的本地时间转 UTC ISO', (tester) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'renewal',
            sourceType: 'subscription',
            sourceId: 'sub-1',
            summary: '云盘会员续费',
            due: '2026-12-28',
          ),
        ]),
      });
      final state = _TestAppState(client);
      await _pumpHost(
        tester,
        _sectionHost(
          WeeklyDecisionsSection(
            state: state,
            scope: WeeklyScope.personal,
            now: _fixedNow,
          ),
        ),
      );

      const itemId = 'personal:subscription:sub-1';
      await tester.tap(find.byKey(const ValueKey('wd-snooze-$itemId')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('wd-snooze-custom')));
      await tester.pumpAndSettle();

      // 日期选择器：默认已选明天（2026-12-27）→ 下一步。
      expect(find.text('下一步'), findsOneWidget);
      await tester.tap(find.text('下一步'));
      await tester.pumpAndSettle();

      // 时间选择器：默认 09:00 → 确定。
      expect(find.text('确定'), findsOneWidget);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();

      expect(client.posts, hasLength(1));
      expect(client.posts.single.body, <String, dynamic>{
        'action': 'snooze',
        'until': DateTime(2026, 12, 27, 9).toUtc().toIso8601String(),
      });
      expect(find.byKey(const ValueKey('wd-card-$itemId')), findsNothing);
      expect(find.text('本周没有需要决定的事'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _drainSnackBar(tester);
    });
  });

  group('周报末尾接入（真实页面）', () {
    testWidgets('家庭周报 FamilyWeeklyPage：保留原内容，ListView 末尾是 family 区块，原地处理', (
      tester,
    ) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'family': _queue(
          'family',
          <Map<String, dynamic>>[
            _decisionItem(
              scope: 'family',
              kind: 'handoff',
              sourceType: 'task_handoff',
              sourceId: 'h-9',
              summary: '家人交接：周末取快递',
              when: '2026-12-25',
              doneMeaning: 'accept_handoff',
            ),
          ],
          familyCounts: <String, dynamic>{
            'waiting_handoffs': 1,
            'overdue_shared_todos': 0,
            'upcoming_subscriptions': 0,
            'total': 1,
          },
        ),
        'personal': _queue('personal', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'personal',
            kind: 'todo',
            sourceType: 'todo',
            sourceId: 'p-9',
            summary: '个人待办：体检预约',
            due: '2026-12-20',
          ),
        ]),
      });
      final state = _TestAppState(client);
      _useView(tester, const Size(430, 2000));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: FamilyWeeklyPage(
            state: state,
            service: _FakeV20Service(_familyReport),
            now: _fixedNow,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 原有周报内容与导航保留。
      expect(find.text('家庭周报'), findsOneWidget);
      expect(find.text('公共支出与分摊'), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-shared-card')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('weekly-week-switcher')),
        findsOneWidget,
      );
      expect(find.text('周报正文标记：本周全家新增 3 段行程'), findsOneWidget);

      // 结构断言：列表最后一个 child 就是家庭作用域的嵌入区块。
      final listView = tester.widget<ListView>(
        find.byKey(const ValueKey('family-weekly-list')),
      );
      final delegate = listView.childrenDelegate as SliverChildListDelegate;
      final last = delegate.children.last;
      expect(last, isA<WeeklyDecisionsSection>());
      final section = last as WeeklyDecisionsSection;
      expect(section.scope, WeeklyScope.family);
      expect(section.embedded, isTrue);
      expect(section.state, same(state));

      // 滚到末尾让区块进入视口并完成加载。
      await tester.scrollUntilVisible(
        find.text('本周还要决定什么'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(client.gets, hasLength(1), reason: '只应加载一次家庭队列');
      expect(
        Uri.parse(client.gets.single.path).queryParameters['scope'],
        'family',
      );
      expect(find.text('家人交接：周末取快递'), findsOneWidget);
      expect(find.text('个人待办：体检预约'), findsNothing);
      expect(find.text('家庭共享概况'), findsOneWidget);
      expect(find.byKey(const ValueKey('wd-scope-personal')), findsNothing);
      expect(
        tester.getTopLeft(find.text('本周还要决定什么')).dy,
        greaterThan(tester.getTopLeft(find.textContaining('统计区间')).dy),
        reason: '区块在周报正文（统计区间说明）之后',
      );

      const itemId = 'family:task_handoff:h-9';
      await tester.ensureVisible(find.byKey(const ValueKey('wd-done-$itemId')));
      await tester.tap(find.byKey(const ValueKey('wd-done-$itemId')));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(client.posts, hasLength(1));
      expect(client.posts.single.body, <String, dynamic>{'action': 'done'});
      expect(find.byKey(const ValueKey('wd-card-$itemId')), findsNothing);
      expect(find.text('本周没有需要决定的事'), findsOneWidget);
      expect(find.byType(FamilyWeeklyPage), findsOneWidget, reason: '不跳转新页面');
      expect(find.text('家庭周报'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _drainSnackBar(tester);
    });

    testWidgets(
      '个人周报 WeeklyReportDetailPage：ListView 末尾是 personal 区块，只请求 personal，动作就地移除',
      (tester) async {
        final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
          'personal': _queue('personal', <Map<String, dynamic>>[
            _decisionItem(
              scope: 'personal',
              kind: 'refund',
              sourceType: 'reimbursement',
              sourceId: 'r-9',
              summary: '个人待决定：报销差旅费',
              due: '2026-12-27',
            ),
          ]),
          'family': _queue(
            'family',
            <Map<String, dynamic>>[
              _decisionItem(
                scope: 'family',
                kind: 'todo',
                sourceType: 'todo',
                sourceId: 'f-9',
                summary: '家庭待决定：交物业费',
                due: '2026-12-20',
              ),
            ],
            familyCounts: <String, dynamic>{
              'waiting_handoffs': 2,
              'overdue_shared_todos': 1,
              'upcoming_subscriptions': 3,
              'total': 6,
            },
          ),
        });
        final state = _TestAppState(
          client,
          reports: <Map<String, dynamic>>[
            <String, dynamic>{
              'week_start_date': '2026-12-21',
              'summary_markdown': '个人周报正文',
            },
          ],
        );
        _useView(tester, const Size(430, 2000));
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(useMaterial3: true),
            home: WeeklyReportDetailPage(state: state),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // 个人周报页面既有内容保留。
        expect(find.text('AI 个人周报'), findsOneWidget);
        expect(find.text('个人周报'), findsOneWidget);
        expect(find.text('周起始日：2026-12-21'), findsOneWidget);
        expect(
          find.byKey(const Key('weekly-report-open-center')),
          findsOneWidget,
        );

        // 结构断言：周报 ListView 最后一个 child 就是个人作用域的嵌入区块。
        final listView = tester.widget<ListView>(find.byType(ListView).first);
        final delegate = listView.childrenDelegate as SliverChildListDelegate;
        final last = delegate.children.last;
        expect(last, isA<WeeklyDecisionsSection>());
        final section = last as WeeklyDecisionsSection;
        expect(section.scope, WeeklyScope.personal);
        expect(section.embedded, isTrue);
        expect(section.state, same(state));

        await tester.scrollUntilVisible(
          find.text('本周还要决定什么'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(client.gets, hasLength(1), reason: '只应请求一次个人队列');
        expect(
          Uri.parse(client.gets.single.path).queryParameters['scope'],
          'personal',
        );
        expect(find.text('个人待决定：报销差旅费'), findsOneWidget);
        expect(find.text('家庭待决定：交物业费'), findsNothing);
        expect(find.text('家庭共享概况'), findsNothing);
        expect(find.byKey(const ValueKey('wd-scope-family')), findsNothing);
        expect(find.byKey(const ValueKey('wd-scope-personal')), findsNothing);

        const itemId = 'personal:reimbursement:r-9';
        await tester.ensureVisible(
          find.byKey(const ValueKey('wd-done-$itemId')),
        );
        await tester.tap(find.byKey(const ValueKey('wd-done-$itemId')));
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(client.posts, hasLength(1));
        expect(client.posts.single.body, <String, dynamic>{'action': 'done'});
        expect(find.byKey(const ValueKey('wd-card-$itemId')), findsNothing);
        expect(find.text('本周没有需要决定的事'), findsOneWidget);
        expect(find.text('已标记为知道了，不会修改账单或退款原记录'), findsOneWidget);
        expect(
          find.byType(WeeklyReportDetailPage),
          findsOneWidget,
          reason: '原地处理，不跳转新页面',
        );
        expect(tester.takeException(), isNull);

        await _drainSnackBar(tester);
      },
    );

    testWidgets('个人周报为空时仍显示个人区块，空队列保持安静', (tester) async {
      final client = _FakeDecisionClient(<String, Map<String, dynamic>>{
        'personal': _queue('personal', const <Map<String, dynamic>>[]),
        'family': _queue('family', <Map<String, dynamic>>[
          _decisionItem(
            scope: 'family',
            kind: 'todo',
            sourceType: 'todo',
            sourceId: 'f-10',
            summary: '家庭待决定：交物业费',
            due: '2026-12-20',
          ),
        ]),
      });
      final state = _TestAppState(client);
      _useView(tester, const Size(430, 2000));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: WeeklyReportDetailPage(state: state),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('还没有个人周报，点右上角「生成本周」即可生成'), findsOneWidget);
      final listView = tester.widget<ListView>(find.byType(ListView).first);
      final delegate = listView.childrenDelegate as SliverChildListDelegate;
      expect(delegate.children.last, isA<WeeklyDecisionsSection>());
      expect(
        (delegate.children.last as WeeklyDecisionsSection).scope,
        WeeklyScope.personal,
      );

      await tester.pump();
      await tester.pump();
      expect(client.gets, hasLength(1));
      expect(
        Uri.parse(client.gets.single.path).queryParameters['scope'],
        'personal',
      );
      expect(find.text('家庭待决定：交物业费'), findsNothing);
      expect(find.text('本周没有需要决定的事'), findsOneWidget);
      // 空态只是提示：区块内没有决定动作按钮，也不会再发 POST。
      final sectionRoot = find.byKey(const ValueKey('wd-section-root'));
      expect(
        find.descendant(of: sectionRoot, matching: find.byType(FilledButton)),
        findsNothing,
      );
      expect(
        find.descendant(of: sectionRoot, matching: find.byType(OutlinedButton)),
        findsNothing,
      );
      expect(
        find.descendant(of: sectionRoot, matching: find.byType(TextButton)),
        findsNothing,
      );
      expect(client.posts, isEmpty);
      expect(tester.takeException(), isNull);

      await _drainSnackBar(tester);
    });
  });
}
