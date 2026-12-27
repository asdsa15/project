// LifeOS v1.6 批次 0.8 · 记账轻量规则：服务解析 + 页面交互测试（不连网络、不读真实偏好设置）。
//
// 运行（cwd = app）：flutter test --no-pub test/txn_rules_test.dart

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/txn_rules_page.dart';
import 'package:lifeos_app/services/txn_rules_service.dart';

TxnRule _rule(
  String id, {
  String? name,
  String keyword = '星巴克',
  String category = '餐饮·咖啡',
  String matchField = 'merchant',
  int priority = 100,
  bool enabled = true,
  int hitCount = 0,
}) =>
    TxnRule(
      id: id,
      ownerId: 'owner-1',
      name: name,
      matchField: matchField,
      keyword: keyword,
      category: category,
      priority: priority,
      enabled: enabled,
      hitCount: hitCount,
      createdAt: '2026-12-01T00:00:00.000Z',
      updatedAt: '2026-12-01T00:00:00.000Z',
    );

TxnRule _copy(
  TxnRule r, {
  String? name,
  bool keepName = false,
  String? keyword,
  String? category,
  String? matchField,
  int? priority,
  bool? enabled,
  int? hitCount,
}) =>
    TxnRule(
      id: r.id,
      ownerId: r.ownerId,
      name: keepName ? r.name : (name ?? r.name),
      matchField: matchField ?? r.matchField,
      keyword: keyword ?? r.keyword,
      category: category ?? r.category,
      priority: priority ?? r.priority,
      enabled: enabled ?? r.enabled,
      hitCount: hitCount ?? r.hitCount,
      createdAt: r.createdAt,
      updatedAt: '2026-12-01T00:00:01.000Z',
    );

/// 假服务：记录调用、可注入错误、无网络。
class FakeTxnRulesApi implements TxnRulesApi {
  FakeTxnRulesApi({List<TxnRule>? rules, this.limit = 20}) : rules = List<TxnRule>.of(rules ?? const <TxnRule>[]);

  final List<TxnRule> rules;
  int limit;
  Object? listError;
  Object? createError;
  Object? updateError;
  Object? deleteError;
  Object? previewError;
  Object? applyError;
  Object? toggleError;
  bool previewZero = false;
  int previewMatched = 2;
  final List<String> calls = <String>[];
  final List<TxnRuleDraft> createdDrafts = <TxnRuleDraft>[];
  final List<TxnRuleDraft> updatedDrafts = <TxnRuleDraft>[];
  final List<String> deletedIds = <String>[];
  final List<MapEntry<String, bool>> toggles = <MapEntry<String, bool>>[];
  int _seq = 0;

  TxnRuleApplyResult _previewResult() {
    if (previewZero) {
      return const TxnRuleApplyResult(dryRun: true, scanned: 4, matched: 0, applied: 0);
    }
    return TxnRuleApplyResult(
      dryRun: true,
      scanned: 5,
      matched: previewMatched,
      applied: 0,
      samples: const <TxnRuleApplySample>[
        TxnRuleApplySample(
          transactionId: 't1',
          ruleId: 'r1',
          keyword: '星巴克',
          category: '餐饮·咖啡',
          counterparty: '星巴克咖啡',
          note: '拿铁',
          amount: 32,
        ),
        TxnRuleApplySample(
          transactionId: 't2',
          ruleId: 'r2',
          keyword: '滴滴',
          category: '交通·打车',
          counterparty: '滴滴出行',
          note: '快车',
          amount: 18.5,
        ),
      ],
    );
  }

  @override
  Future<TxnRuleListResult> list() async {
    calls.add('list');
    final err = listError;
    if (err != null) throw err;
    return TxnRuleListResult(rules: List<TxnRule>.unmodifiable(rules), count: rules.length, limit: limit);
  }

  @override
  Future<TxnRule> create(TxnRuleDraft draft) async {
    calls.add('create');
    createdDrafts.add(draft);
    final err = createError;
    if (err != null) throw err;
    final n = draft.name?.trim() ?? '';
    final rule = TxnRule(
      id: 'new-${++_seq}',
      ownerId: 'owner-1',
      name: n.isEmpty ? null : n,
      matchField: draft.matchField,
      keyword: draft.keyword.trim(),
      category: draft.category.trim(),
      priority: draft.priority,
      enabled: draft.enabled,
      hitCount: 0,
    );
    rules.add(rule);
    return rule;
  }

  @override
  Future<TxnRule> update(String id, TxnRuleDraft draft) async {
    calls.add('update:$id');
    updatedDrafts.add(draft);
    final err = updateError;
    if (err != null) throw err;
    final i = rules.indexWhere((r) => r.id == id);
    if (i < 0) throw const TxnRuleApiException(404, '规则不存在或无权访问', code: 'rule_not_found');
    final n = draft.name?.trim() ?? '';
    final updated = _copy(
      rules[i],
      name: n.isEmpty ? null : n,
      keepName: false,
      keyword: draft.keyword.trim(),
      category: draft.category.trim(),
      matchField: draft.matchField,
      priority: draft.priority,
      enabled: draft.enabled,
    );
    rules[i] = updated;
    return updated;
  }

  @override
  Future<TxnRule> setEnabled(String id, bool enabled) async {
    calls.add('setEnabled:$id:$enabled');
    toggles.add(MapEntry<String, bool>(id, enabled));
    final err = toggleError;
    if (err != null) throw err;
    final i = rules.indexWhere((r) => r.id == id);
    if (i < 0) throw const TxnRuleApiException(404, '规则不存在或无权访问', code: 'rule_not_found');
    final updated = _copy(rules[i], enabled: enabled);
    rules[i] = updated;
    return updated;
  }

  @override
  Future<void> delete(String id) async {
    calls.add('delete:$id');
    deletedIds.add(id);
    final err = deleteError;
    if (err != null) throw err;
    final i = rules.indexWhere((r) => r.id == id);
    if (i < 0) throw const TxnRuleApiException(404, '规则不存在或无权访问', code: 'rule_not_found');
    rules.removeAt(i);
  }

  @override
  Future<TxnRuleApplyResult> previewApply() async {
    calls.add('previewApply');
    final err = previewError;
    if (err != null) throw err;
    return _previewResult();
  }

  @override
  Future<TxnRuleApplyResult> apply() async {
    calls.add('apply');
    final err = applyError;
    if (err != null) throw err;
    return TxnRuleApplyResult(dryRun: false, scanned: 5, matched: previewMatched, applied: previewMatched, samples: _previewResult().samples);
  }

  /// v2.0：核对即学习（POST /api/txn-rules/learn）测试替身。
  final List<Map<String, dynamic>> learnCalls = <Map<String, dynamic>>[];
  Object? learnError;

  @override
  Future<TxnRule> learn({
    String? txnId,
    String? counterparty,
    String? merchant,
    String? note,
    required String category,
  }) async {
    learnCalls.add(<String, dynamic>{
      'txn_id': txnId,
      'counterparty': counterparty,
      'merchant': merchant,
      'note': note,
      'category': category,
    });
    calls.add('learn');
    final err = learnError;
    if (err != null) throw err;
    return _rule(
      'learned-$_seq-${learnCalls.length}',
      keyword: counterparty ?? merchant ?? note ?? '',
      category: category,
      matchField: counterparty != null && counterparty.trim().isNotEmpty ? 'counterparty' : 'note',
    );
  }
}

Future<void> _pumpPage(
  WidgetTester tester,
  FakeTxnRulesApi api, {
  Size size = const Size(400, 800),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetViewInsets);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF2563EB)),
      home: TxnRulesPage(service: api),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _key(String k) => find.byKey(ValueKey<String>(k));

void main() {
  group('TxnRulesService（HTTP 解析与可读异常）', () {
    TxnRulesService svc(MockClient client) => TxnRulesService(
          client: client,
          configLoader: () async => (baseUrl: 'http://lifeos.test/', apiKey: 'test-key'),
        );

    test('list：解析 enabled=1/0、hit_count、name 为空串→null，并带 X-API-Key', () async {
      late http.Request captured;
      final api = svc(MockClient((req) async {
        captured = req;
        return http.Response(
          jsonEncode(<String, dynamic>{
            'rules': <dynamic>[
              <String, dynamic>{
                'id': 'r1',
                'owner_id': 'o1',
                'name': '',
                'match_field': 'note',
                'keyword': '滴滴',
                'category': '交通·打车',
                'priority': 120,
                'enabled': 1,
                'hit_count': 3,
                'created_at': 't0',
                'updated_at': 't1',
              },
              <String, dynamic>{
                'id': 'r2',
                'owner_id': 'o1',
                'name': '停用的',
                'match_field': 'merchant',
                'keyword': '星巴克',
                'category': '餐饮·咖啡',
                'priority': 100,
                'enabled': 0,
                'hit_count': 0,
                'created_at': 't0',
                'updated_at': 't1',
              },
            ],
            'count': 2,
            'limit': 20,
          }),
          200,
          headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
        );
      }));
      final res = await api.list();
      expect(captured.method, 'GET');
      expect(captured.url.toString(), 'http://lifeos.test/api/txn-rules');
      expect(captured.headers['X-API-Key'], 'test-key');
      expect(res.count, 2);
      expect(res.limit, 20);
      expect(res.rules[0].name, isNull);
      expect(res.rules[0].enabled, isTrue);
      expect(res.rules[0].matchField, 'note');
      expect(res.rules[0].priority, 120);
      expect(res.rules[0].hitCount, 3);
      expect(res.rules[1].name, '停用的');
      expect(res.rules[1].enabled, isFalse);
    });

    test('409 rule_limit_reached：抛出带中文 message 与 code 的 TxnRuleApiException', () async {
      final api = svc(MockClient((req) async => http.Response.bytes(
            utf8.encode(jsonEncode(<String, dynamic>{'error': 'rule_limit_reached', 'message': '最多只能保存 20 条分类规则（已保存 20 条，含停用规则），请先删除不用的规则后再添加'})),
            409,
            headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
          )));
      await expectLater(
        api.create(const TxnRuleDraft(keyword: ' 星巴克 ', category: ' 餐饮 ', priority: 120)),
        throwsA(isA<TxnRuleApiException>()
            .having((e) => e.statusCode, 'statusCode', 409)
            .having((e) => e.code, 'code', 'rule_limit_reached')
            .having((e) => e.message, 'message', contains('最多只能保存 20 条分类规则'))),
      );
    });

    test('previewApply 走 dry_run=true 且 applied=0；apply 走 dry_run=false；setEnabled PATCH {enabled}', () async {
      final seen = <String>[];
      final api = svc(MockClient((req) async {
        seen.add('${req.method} ${req.url.path}${req.url.hasQuery ? '?${req.url.query}' : ''} ${req.body}');
        if (req.url.path == '/api/txn-rules/apply') {
          final dry = req.url.queryParameters['dry_run'] == 'true';
          return http.Response(
            jsonEncode(<String, dynamic>{
              'dry_run': dry,
              'scanned': 3,
              'matched': 1,
              'applied': dry ? 0 : 1,
              'samples': <dynamic>[
                <String, dynamic>{
                  'transaction_id': 't1',
                  'rule_id': 'r1',
                  'keyword': '星巴克',
                  'category': '餐饮·咖啡',
                  'counterparty': '星巴克',
                  'note': '拿铁',
                  'amount': 32.5,
                },
              ],
            }),
            200,
            headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode(<String, dynamic>{
            'rule': <String, dynamic>{
              'id': 'r1',
              'owner_id': 'o1',
              'match_field': 'merchant',
              'keyword': '星巴克',
              'category': '餐饮·咖啡',
              'priority': 100,
              'enabled': 0,
              'hit_count': 0,
            },
          }),
          200,
          headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
        );
      }));

      final preview = await api.previewApply();
      expect(preview.dryRun, isTrue);
      expect(preview.matched, 1);
      expect(preview.applied, 0);
      expect(preview.samples.single.counterparty, '星巴克');
      expect(preview.samples.single.amount, 32.5);

      final applied = await api.apply();
      expect(applied.dryRun, isFalse);
      expect(applied.applied, 1);

      final off = await api.setEnabled('r1', false);
      expect(off.enabled, isFalse);

      expect(seen[0], startsWith('POST /api/txn-rules/apply?dry_run=true '));
      expect(seen[1], startsWith('POST /api/txn-rules/apply?dry_run=false '));
      expect(seen[2], 'PATCH /api/txn-rules/r1 {"enabled":false}');
    });

    test('未配置服务器地址 → 可读中文异常，不发请求', () async {
      var hit = 0;
      final api = TxnRulesService(
        client: MockClient((req) async {
          hit++;
          return http.Response('{}', 200);
        }),
        configLoader: () async => null,
      );
      await expectLater(api.list(), throwsA(isA<TxnRuleApiException>().having((e) => e.message, 'message', contains('尚未连接服务器'))));
      expect(hit, 0);
    });
  });

  group('TxnRulesPage', () {
    testWidgets('列表：显示 keyword → category、启用状态、命中次数、优先级与已用数量', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[
        _rule('r1', name: '咖啡', keyword: '星巴克', category: '餐饮·咖啡', hitCount: 3, priority: 130),
        _rule('r2', keyword: '滴滴', category: '交通·打车', matchField: 'note', priority: 120, enabled: false, hitCount: 1),
      ]);
      await _pumpPage(tester, api);

      expect(find.text('已用 2 / 20 条'), findsOneWidget);
      expect(find.text('「星巴克」'), findsOneWidget);
      expect(find.text('→ 餐饮·咖啡'), findsOneWidget);
      expect(find.text('「滴滴」'), findsOneWidget);
      expect(find.text('→ 交通·打车'), findsOneWidget);
      expect(find.text('命中 3 次'), findsOneWidget);
      expect(find.text('命中 1 次'), findsOneWidget);
      expect(find.text('优先级 130'), findsOneWidget);
      expect(find.text('已启用：新交易与该按钮都会套用'), findsOneWidget);
      expect(find.text('已停用：不参与任何自动分类'), findsOneWidget);
      expect(tester.widget<Switch>(_key('txn-rule-switch-r1')).value, isTrue);
      expect(tester.widget<Switch>(_key('txn-rule-switch-r2')).value, isFalse);
      final add = tester.widget<FilledButton>(_key('txn-rules-add'));
      expect(add.onPressed, isNotNull);
    });

    testWidgets('空态：显示说明与可用的新增按钮', (tester) async {
      final api = FakeTxnRulesApi();
      await _pumpPage(tester, api);
      expect(find.text('还没有分类规则'), findsOneWidget);
      expect(find.text('已用 0 / 20 条'), findsOneWidget);
      expect(find.text('新增规则'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('加载失败 → 显示可读错误与重试；点重试成功后显示列表', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1')])
        ..listError = const TxnRuleApiException(500, '服务器开小差了，请稍后再试');
      await _pumpPage(tester, api);
      expect(find.text('规则加载失败'), findsOneWidget);
      expect(find.text('服务器开小差了，请稍后再试'), findsOneWidget);
      expect(find.text('还没有分类规则'), findsNothing);

      api.listError = null;
      await tester.tap(_key('txn-rules-retry'));
      await tester.pumpAndSettle();
      expect(find.text('规则加载失败'), findsNothing);
      expect(find.text('「星巴克」'), findsOneWidget);
      expect(api.calls.where((c) => c == 'list').length, 2);
    });

    testWidgets('新增：空关键词/空分类被拦截并提示；填写后提交去除首尾空白、带默认字段与优先级；刷新列表', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1')]);
      await _pumpPage(tester, api);

      await tester.tap(_key('txn-rules-add'));
      await tester.pumpAndSettle();
      expect(find.text('新增规则'), findsWidgets); // 页面按钮 + 表单标题
      expect(find.text('单条件：文本包含关键词即命中（忽略大小写、全角半角与多余空白）；不支持正则或布尔组合。'), findsOneWidget);

      await tester.enterText(_key('txn-rule-form-keyword'), '   ');
      await tester.enterText(_key('txn-rule-form-category'), '   ');
      await tester.ensureVisible(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();

      expect(find.textContaining('请填写关键词'), findsOneWidget);
      expect(find.textContaining('请填写分类名称'), findsOneWidget);
      expect(api.createdDrafts, isEmpty, reason: '校验不通过不应调用服务');
      expect(find.text('编辑规则'), findsNothing);

      await tester.enterText(_key('txn-rule-form-keyword'), '  瑞幸咖啡  ');
      await tester.enterText(_key('txn-rule-form-category'), '  餐饮·瑞幸  ');
      await tester.enterText(_key('txn-rule-form-name'), '  瑞幸  ');
      await tester.ensureVisible(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();

      expect(api.createdDrafts, hasLength(1));
      expect(api.createdDrafts.single.keyword, '瑞幸咖啡');
      expect(api.createdDrafts.single.category, '餐饮·瑞幸');
      expect(api.createdDrafts.single.name, '瑞幸');
      expect(api.createdDrafts.single.matchField, 'merchant');
      expect(api.createdDrafts.single.priority, 100);
      expect(api.createdDrafts.single.enabled, isTrue);
      expect(find.text('编辑规则'), findsNothing, reason: '保存成功后关闭表单');
      expect(find.text('「瑞幸咖啡」'), findsOneWidget);
      expect(find.text('已用 2 / 20 条'), findsOneWidget);
    });

    testWidgets('编辑：表单回填，保存调用 update 并更新列表；停用开关在表单里可关闭', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1', name: '咖啡', keyword: '星巴克', category: '餐饮·咖啡', priority: 130)]);
      await _pumpPage(tester, api);

      await tester.tap(_key('txn-rule-edit-r1'));
      await tester.pumpAndSettle();
      expect(find.text('编辑规则'), findsOneWidget);

      await tester.enterText(_key('txn-rule-form-keyword'), '瑞幸');
      await tester.enterText(_key('txn-rule-form-category'), '餐饮·瑞幸');
      await tester.enterText(_key('txn-rule-form-priority'), '150');
      await tester.ensureVisible(_key('txn-rule-form-enabled'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rule-form-enabled'));
      await tester.pump();
      await tester.ensureVisible(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();

      expect(api.updatedDrafts, hasLength(1));
      expect(api.calls, contains('update:r1'));
      final d = api.updatedDrafts.single;
      expect(d.keyword, '瑞幸');
      expect(d.category, '餐饮·瑞幸');
      expect(d.priority, 150);
      expect(d.enabled, isFalse);
      expect(d.name, '咖啡', reason: '未改动的名称保持');
      expect(find.text('「瑞幸」'), findsOneWidget);
      expect(find.text('优先级 150'), findsOneWidget);
      expect(find.text('已停用：不参与任何自动分类'), findsOneWidget);
    });

    testWidgets('服务端 409 rule_limit_reached：表单内显示中文错误且不关闭、不重复提交', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1')])
        ..createError = const TxnRuleApiException(
          409,
          '最多只能保存 20 条分类规则（已保存 20 条，含停用规则），请先删除不用的规则后再添加',
          code: 'rule_limit_reached',
        );
      await _pumpPage(tester, api);
      await tester.tap(_key('txn-rules-add'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('txn-rule-form-keyword'), '星巴克');
      await tester.enterText(_key('txn-rule-form-category'), '餐饮');
      await tester.ensureVisible(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rule-form-save'));
      await tester.pumpAndSettle();

      expect(find.text('编辑规则'), findsNothing);
      expect(find.byKey(const ValueKey<String>('txn-rule-form-error')), findsOneWidget);
      expect(find.textContaining('最多只能保存 20 条分类规则'), findsOneWidget);
      expect(api.createdDrafts, hasLength(1));
      expect(find.text('已用 1 / 20 条'), findsOneWidget, reason: '失败不改变列表');
    });

    testWidgets('20 条上限：新增按钮禁用并解释上限、点击不弹表单；删除一条后释放名额恢复可新增', (tester) async {
      final full = <TxnRule>[for (var i = 0; i < 20; i++) _rule('r$i', keyword: '词$i', category: '分类$i', priority: 100 - i)];
      final api = FakeTxnRulesApi(rules: full);
      await _pumpPage(tester, api);

      expect(find.text('已用 20 / 20 条'), findsOneWidget);
      expect(find.text('已达上限'), findsOneWidget);
      expect(find.textContaining('已达到 20 条上限（含停用规则）'), findsOneWidget);
      final add = tester.widget<FilledButton>(_key('txn-rules-add'));
      expect(add.onPressed, isNull);
      expect(find.text('已达上限 20 条，无法新增'), findsOneWidget);

      await tester.tap(_key('txn-rules-add'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('编辑规则'), findsNothing);
      expect(find.text('保存'), findsNothing);
      expect(api.createdDrafts, isEmpty);

      await tester.ensureVisible(_key('txn-rule-delete-r0'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rule-delete-r0'));
      await tester.pumpAndSettle();
      expect(find.text('删除规则'), findsOneWidget);
      expect(find.textContaining('删除会释放一个名额'), findsOneWidget);
      await tester.tap(_key('txn-rule-delete-confirm'));
      await tester.pumpAndSettle();

      expect(api.deletedIds, <String>['r0']);
      // 删除前滚到了第一张卡片；重新载入后先回到列表顶部再核对上限计数。
      await tester.drag(
        find.byKey(const ValueKey<String>('txn-rules-list')),
        const Offset(0, 900),
      );
      await tester.pumpAndSettle();
      expect(find.text('已用 19 / 20 条'), findsOneWidget);
      expect(find.text('新增规则'), findsOneWidget);
      final add2 = tester.widget<FilledButton>(_key('txn-rules-add'));
      expect(add2.onPressed, isNotNull);
      expect(find.text('「词0」'), findsNothing);
    });

    testWidgets('启用开关：调用 setEnabled 并更新状态与文案；失败时回滚并提示', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1', hitCount: 2)]);
      await _pumpPage(tester, api);

      await tester.tap(_key('txn-rule-switch-r1'));
      await tester.pumpAndSettle();
      expect(api.toggles, hasLength(1));
      expect(api.toggles.single.key, 'r1');
      expect(api.toggles.single.value, isFalse);
      expect(tester.widget<Switch>(_key('txn-rule-switch-r1')).value, isFalse);
      expect(find.text('已停用：不参与任何自动分类'), findsOneWidget);
      expect(find.text('命中 2 次'), findsOneWidget, reason: '切换不改变命中次数');

      api.toggleError = const TxnRuleApiException(503, '服务暂时不可用');
      await tester.tap(_key('txn-rule-switch-r1'));
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(_key('txn-rule-switch-r1')).value, isFalse, reason: '失败后保持原状态');
      expect(find.textContaining('切换失败：服务暂时不可用'), findsOneWidget);
    });

    testWidgets('立即应用：先 dry-run 预览命中数与样例；取消不写入；确认后调用 apply 并刷新', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1', hitCount: 0)]);
      await _pumpPage(tester, api);

      await tester.tap(_key('txn-rules-apply'));
      await tester.pumpAndSettle();
      expect(api.calls, <String>['list', 'previewApply'], reason: '第一步只做 dry-run 预览，不得直接写');
      expect(api.calls, isNot(contains('apply')));
      expect(find.text('预览结果（dry-run）：尚未写入任何数据。'), findsOneWidget);
      expect(find.text('预计命中'), findsOneWidget);
      expect(find.text('确认后将补分类'), findsOneWidget);
      expect(find.text('「星巴克」→ 餐饮·咖啡'), findsOneWidget);
      expect(find.text('「滴滴」→ 交通·打车'), findsOneWidget);
      expect(find.text('确认应用（2 条）'), findsOneWidget);
      expect(find.textContaining('¥32.00 · 星巴克咖啡 · 拿铁'), findsOneWidget);

      await tester.tap(_key('txn-rules-apply-cancel'));
      await tester.pumpAndSettle();
      expect(api.calls, isNot(contains('apply')), reason: '取消后不得写入');
      expect(find.text('确认应用（2 条）'), findsNothing);

      await tester.tap(_key('txn-rules-apply'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rules-apply-confirm'));
      await tester.pumpAndSettle();
      expect(api.calls, <String>['list', 'previewApply', 'previewApply', 'apply', 'list']);
      expect(find.text('已为 2 条未分类交易补充分类'), findsOneWidget);
    });

    testWidgets('立即应用：dry-run 命中 0 条时只提示无需执行，没有确认写入按钮', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1')])..previewZero = true;
      await _pumpPage(tester, api);
      await tester.tap(_key('txn-rules-apply'));
      await tester.pumpAndSettle();
      expect(find.text('没有命中的未分类交易，无需执行。'), findsOneWidget);
      expect(_key('txn-rules-apply-confirm'), findsNothing);
      expect(_key('txn-rules-apply-close'), findsOneWidget);
      await tester.tap(_key('txn-rules-apply-close'));
      await tester.pumpAndSettle();
      expect(api.calls, ['list', 'previewApply']);
    });

    testWidgets('立即应用：预览失败提示可读错误且不弹确认；写入失败提示失败原因', (tester) async {
      final api = FakeTxnRulesApi(rules: <TxnRule>[_rule('r1')])
        ..previewError = const TxnRuleApiException(0, '请求超时，请检查网络后重试');
      await _pumpPage(tester, api);
      await tester.tap(_key('txn-rules-apply'));
      await tester.pumpAndSettle();
      expect(find.text('预览失败：请求超时，请检查网络后重试'), findsOneWidget);
      expect(_key('txn-rules-apply-confirm'), findsNothing);

      api.previewError = null;
      api.applyError = const TxnRuleApiException(500, '数据库忙，请稍后重试');
      await tester.tap(_key('txn-rules-apply'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rules-apply-confirm'));
      await tester.pumpAndSettle();
      expect(find.text('应用失败：数据库忙，请稍后重试'), findsOneWidget);
      expect(api.calls.where((c) => c == 'apply').length, 1);
    });

    testWidgets('320dp 窄屏：长关键词/长分类/长名称可滚动、不溢出；表单弹出键盘时仍可滚动到保存按钮并完成新增', (tester) async {
      final longKeyword = '超' * 50;
      final longCategory = '类' * 30;
      final longName = '名' * 40;
      final api = FakeTxnRulesApi(rules: <TxnRule>[
        _rule('r1', name: longName, keyword: longKeyword, category: longCategory, hitCount: 99, priority: 100000),
        _rule('r2', name: '滴滴', keyword: '滴滴', category: '交通·打车', matchField: 'note', enabled: false),
      ]);
      await _pumpPage(tester, api, size: const Size(320, 640));
      expect(tester.takeException(), isNull);
      expect(find.text('已用 2 / 20 条'), findsOneWidget);

      // 窄屏下能滚动到第二张规则卡片与底部
      await tester.drag(find.byKey(const ValueKey<String>('txn-rules-list')), const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('「滴滴」'), findsOneWidget);
      await tester.drag(find.byKey(const ValueKey<String>('txn-rules-list')), const Offset(0, 400));
      await tester.pumpAndSettle();

      // 预览面板在 320dp 下可滚动、不溢出
      await tester.tap(_key('txn-rules-apply'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('预计命中'), findsOneWidget);
      await tester.ensureVisible(_key('txn-rules-apply-cancel'));
      await tester.pumpAndSettle();
      await tester.tap(_key('txn-rules-apply-cancel'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 模拟键盘弹出约 280dp：表单应可滚动到最底部的保存按钮
      tester.view.viewInsets = const FakeViewPadding(bottom: 280);
      await tester.tap(_key('txn-rules-add'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('单条件：文本包含关键词即命中（忽略大小写、全角半角与多余空白）；不支持正则或布尔组合。'), findsOneWidget);

      await tester.enterText(_key('txn-rule-form-keyword'), '瑞幸');
      await tester.enterText(_key('txn-rule-form-category'), '餐饮·瑞幸');
      // 键盘占位后表单视口只有约 309dp：手动向上拖动表单内部滚动区，直到保存按钮处于可点击区域
      final saveFinder = _key('txn-rule-form-save');
      for (var i = 0; i < 8; i++) {
        final c = tester.getCenter(saveFinder);
        if (c.dy > 100 && c.dy < 330) break;
        await tester.drag(find.byType(SingleChildScrollView), Offset(0, c.dy > 330 ? -100 : 100));
        await tester.pumpAndSettle();
      }
      expect(tester.getCenter(saveFinder).dy, lessThan(340), reason: '保存按钮应滚入键盘上方的可见区域');
      expect(tester.takeException(), isNull);
      await tester.tap(saveFinder);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(api.createdDrafts.single.keyword, '瑞幸');
      // 新规则由 fake 追加到列表末尾，滚动列表后应出现对应关键词卡片。
      final rulesList = find.byKey(const ValueKey<String>('txn-rules-list'));
      for (var i = 0; i < 6 && find.text('「瑞幸」').evaluate().isEmpty; i++) {
        await tester.drag(rulesList, const Offset(0, -220));
        await tester.pumpAndSettle();
      }
      expect(find.text('「瑞幸」'), findsOneWidget);
    });
  });
}
