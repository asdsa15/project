import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/pages/ai_settings_page.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// 测试替身：真实 ApiClient 的 HTTP 方法不可注入，这里直接继承并覆写网络入口，
// 记录入参、回放事件流；SSE 行解析由 api_client 自身的既有实现保证。
// ---------------------------------------------------------------------------

Map<String, dynamic> _todoAction(String pid, String title) => {
  'proposal_id': pid,
  'type': 'todo',
  'title': title,
  'due_date': '2026-12-31',
};

Map<String, dynamic> _wishlistAction(String pid, String title) => {
  'proposal_id': pid,
  'type': 'wishlist',
  'title': title,
  'current_price': 199,
  'target_price': 150,
};

class _FakeApi extends LifeOsApiClient {
  _FakeApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final List<Map<String, dynamic>> chatCalls = [];
  final List<Map<String, dynamic>> planCalls = [];
  final List<Map<String, dynamic>> commitCalls = [];
  final List<List<Map<String, dynamic>>> batchCalls = [];
  final List<String> undoIds = [];
  final List<Map<String, dynamic>> saveCalls = [];
  final List<Map<String, dynamic>> testCalls = [];
  int getSettingsCalls = 0;
  int clearCalls = 0;

  List<Map<String, dynamic>> chatEvents = [];
  List<Map<String, dynamic>> planEvents = [];

  Map<String, dynamic> settingsView = {};

  @override
  Future<Map<String, dynamic>> listAiConversations() async => {
    'conversations': <Map<String, dynamic>>[],
    'quota': {
      'window_hours': 5,
      'window_used': 0,
      'window_limit': 5000000,
    },
    'llm_configured': true,
  };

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
    chatCalls.add({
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
    return Stream<Map<String, dynamic>>.fromIterable(chatEvents);
  }

  @override
  Stream<Map<String, dynamic>> streamAiPlan({
    required http.Client transport,
    required String goal,
    String scene = 'auto',
    String? conversationId,
  }) {
    planCalls.add({
      'goal': goal,
      'scene': scene,
      'conversation_id': conversationId,
    });
    return Stream<Map<String, dynamic>>.fromIterable(planEvents);
  }

  @override
  Future<Map<String, dynamic>> commitAction(Map<String, dynamic> body) async {
    commitCalls.add(Map<String, dynamic>.from(body));
    return {'ok': true, 'id': 'saved-${commitCalls.length}'};
  }

  @override
  Future<Map<String, dynamic>> commitActionsBatch(
    List<Map<String, dynamic>> items,
  ) async {
    batchCalls.add(items.map((e) => Map<String, dynamic>.from(e)).toList());
    final results = <Map<String, dynamic>>[];
    var succeeded = 0;
    var failed = 0;
    for (var i = 0; i < items.length; i++) {
      final pid = items[i]['proposal_id']?.toString() ?? '';
      if (pid == 'p-fail') {
        failed++;
        results.add({
          'index': i,
          'ok': false,
          'error': {'code': 'write_failed', 'message': '购物清单写入失败'},
        });
      } else {
        succeeded++;
        results.add({'index': i, 'ok': true, 'id': 'batch-$pid'});
      }
    }
    return {'results': results, 'succeeded': succeeded, 'failed': failed};
  }

  @override
  Future<Map<String, dynamic>> undoAction(String id) async {
    undoIds.add(id);
    return {'ok': true};
  }

  @override
  Future<Map<String, dynamic>> getAiSettings() async {
    getSettingsCalls++;
    return Map<String, dynamic>.from(settingsView);
  }

  @override
  Future<Map<String, dynamic>> saveAiSettings({
    String? apiKey,
    String? baseUrl,
    String? model,
    bool clearApiKey = false,
  }) async {
    saveCalls.add({
      'apiKey': apiKey,
      'baseUrl': baseUrl,
      'model': model,
      'clearApiKey': clearApiKey,
    });
    final next = Map<String, dynamic>.from(settingsView);
    if (clearApiKey) {
      next['has_own_key'] = false;
      next['key_masked'] = '';
    } else if (apiKey != null && apiKey.isNotEmpty) {
      next['has_own_key'] = true;
      next['key_masked'] =
          'sk-****${apiKey.substring(apiKey.length - 4)}';
    }
    if (baseUrl != null) next['base_url'] = baseUrl;
    if (model != null) next['model'] = model;
    if (next['has_own_key'] == true) next['source'] = 'member';
    next['configured'] = true;
    settingsView = next;
    return Map<String, dynamic>.from(next);
  }

  @override
  Future<Map<String, dynamic>> clearAiSettings() async {
    clearCalls++;
    final next = Map<String, dynamic>.from(settingsView);
    next['has_own_key'] = false;
    next['key_masked'] = '';
    next['base_url'] = '';
    next['model'] = '';
    next['source'] = 'server';
    next['configured'] = true;
    settingsView = next;
    return Map<String, dynamic>.from(next);
  }

  @override
  Future<Map<String, dynamic>> testAiSettings() async {
    testCalls.add({'afterSaveCalls': saveCalls.length});
    return {
      'ok': true,
      'model': 'my-model',
      'latency_ms': 123,
      'reply': '你好',
    };
  }
}

class _FakeAppState extends AppState {
  _FakeAppState(this._api) {
    serverUrl = 'http://fake.local';
    apiKey = 'test-key';
  }

  final _FakeApi _api;

  @override
  LifeOsApiClient get client => _api;

  @override
  Future<void> syncAll() async {}
}

void _useTallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpChat(
  WidgetTester tester,
  _FakeAppState state, {
  List<Map<String, dynamic>>? messages,
  String? conversationId,
}) async {
  _useTallSurface(tester);
  final initial = <String, Object>{};
  if (messages != null) {
    initial['ai_last_messages'] = jsonEncode(messages);
  }
  if (conversationId != null) {
    initial['ai_last_conv_id'] = conversationId;
  }
  SharedPreferences.setMockInitialValues(initial);
  await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
  await tester.pumpAndSettle();
}

Future<Map<String, dynamic>> _savedMessage(WidgetTester tester, String id) async {
  final prefs = await SharedPreferences.getInstance();
  final raw = prefs.getString('ai_last_messages');
  expect(raw, isNotNull);
  final saved = (jsonDecode(raw!) as List).cast<Map<String, dynamic>>();
  return saved.firstWhere((m) => m['id'] == id);
}

Future<List<String>> _handledKeys() async {
  final prefs = await SharedPreferences.getInstance();
  return prefs.getStringList('ai_handled_actions') ?? const <String>[];
}

/// 卸载整棵树，让 ScaffoldMessenger.dispose 取消失效中的 SnackBar 4s 计时器，
/// 否则 testWidgets 结束时的无待处理 Timer 断言会失败。
Future<void> _disposeTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // -------------------------------------------------------------------------
  // 纯函数：提案解析与回执配对
  // -------------------------------------------------------------------------
  group('AI 提案解析', () {
    test('aiChatMessageProposals 按 proposal_id 配对回执，同类型多条不串', () {
      final msg = {
        'id': 'm1',
        'content': '好的',
        'actions': [_todoAction('p1', '买牛奶'), _todoAction('p2', '交实验报告')],
        'action_receipts': [
          {'proposal_id': 'p2', 'type': 'todo', 'status': 'committed', 'result_id': 'todo-2'},
          {'proposal_id': 'p1', 'type': 'todo', 'status': 'proposed'},
        ],
      };
      final list = aiChatMessageProposals(msg);
      expect(list.length, 2);
      expect(list[0].proposalId, 'p1');
      expect(list[0].type, 'todo');
      expect(list[0].status, 'proposed');
      expect(list[0].action['title'], '买牛奶');
      expect(list[0].action.containsKey('proposal_id'), isFalse);
      expect(list[1].proposalId, 'p2');
      expect(list[1].status, 'committed');
      expect(list[1].resultId, 'todo-2');
    });

    test('旧消息仅正文 action 块时按出现顺序解析，无 proposal_id', () {
      const raw = '前文\n'
          ':::action {"type":"transaction","amount":12,"category":"餐饮"}:::\n'
          '后文\n'
          ':::actions [{"type":"todo","title":"A","proposal_id":"x"},'
          '{"type":"todo","title":"B","proposal_id":"y"}]:::';
      final list = aiChatMessageProposals({'content': raw});
      expect(list.length, 3);
      expect(list[0].type, 'transaction');
      expect(list[0].proposalId, isNull);
      expect(list[0].action['amount'], 12);
      expect(list[1].type, 'todo');
      expect(list[1].proposalId, 'x');
      expect(list[1].action['title'], 'A');
      expect(list[2].proposalId, 'y');
      expect(list[2].action['title'], 'B');
      final stripped = aiChatStripActionBlocks(raw);
      expect(stripped, '前文\n\n后文');
      expect(stripped.contains(':::'), isFalse);
    });

    test('同一消息两条同类型旧提案可各自独立确认，回执不共享', () {
      final msg = {
        'id': 'legacy-1',
        'content': '两条待办',
        'actions': [
          {'type': 'todo', 'title': '旧待办 A'},
          {'type': 'todo', 'title': '旧待办 B'},
          {'type': 'todo', 'title': '旧待办 C'},
        ],
        'action_receipts': [
          {'type': 'todo', 'status': 'committed', 'result_id': 'old-1'},
        ],
      };
      final list = aiChatMessageProposals(msg);
      expect(list.length, 3);
      expect(list[0].status, 'committed');
      expect(list[0].resultId, 'old-1');
      expect(list[1].status, isNull);
      expect(list[2].status, isNull);
    });
  });

  // -------------------------------------------------------------------------
  // 多提案 / 独立回执
  // -------------------------------------------------------------------------
  group('AI 对话页 · 多提案确认', () {
    testWidgets('同一消息两条同类型提案各有卡片，确认互不影响', (tester) async {
      final api = _FakeApi();
      final state = _FakeAppState(api);
      final messages = [
        {
          'id': 'm1',
          'role': 'assistant',
          'content': '已为你整理两项待办。',
          'actions': [_todoAction('p1', '买牛奶'), _todoAction('p2', '交实验报告')],
          'action_receipts': <Map<String, dynamic>>[],
        },
      ];
      await _pumpChat(tester, state, messages: messages, conversationId: 'conv-1');

      // v1.8 起 todo 提案由 ProposalEditCard 渲染（旧确认卡仅保留给其它类型）。
      expect(find.text('AI 提议新建待办'), findsNothing);
      expect(find.text('AI 提案 · 新建待办'), findsNWidgets(2));
      expect(find.byKey(const ValueKey('proposal_edit_card_p1')), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_card_p2')), findsOneWidget);
      expect(find.textContaining('买牛奶'), findsOneWidget);
      expect(find.textContaining('交实验报告'), findsOneWidget);
      expect(find.text('确认提交'), findsNWidgets(2));
      expect(find.text('全部确认（2）'), findsOneWidget);
      expect(await _handledKeys(), isEmpty);

      // 确认第一条（p1）
      await tester.tap(find.text('确认提交').first);
      await tester.pumpAndSettle();

      expect(api.commitCalls.length, 1);
      final first = api.commitCalls.first;
      expect(first['kind'], 'ai');
      expect(first['id'], 'm1');
      expect(first['conversation'], 'conv-1');
      expect(first['proposal_id'], 'p1');
      final firstAction = Map<String, dynamic>.from(first['action'] as Map);
      expect(firstAction['type'], 'todo');
      expect(firstAction['title'], '买牛奶');
      expect(firstAction['due_date'], '2026-12-31');
      expect(firstAction.containsKey('proposal_id'), isFalse);

      // 只有第一条变成已处理，第二条仍可确认
      expect(find.text('已处理'), findsNothing);
      expect(find.text('已提交 · 回执 #saved-1'), findsOneWidget);
      expect(find.text('确认提交'), findsOneWidget);
      expect(find.text('全部确认（2）'), findsNothing);
      expect(find.textContaining('全部确认'), findsNothing);
      var keys = await _handledKeys();
      expect(keys, contains('msg:m1|prop:p1'));
      expect(keys.length, 1);

      var saved = await _savedMessage(tester, 'm1');
      var receipts = (saved['action_receipts'] as List).cast<Map<String, dynamic>>();
      expect(receipts.length, 1);
      expect(receipts[0]['proposal_id'], 'p1');
      expect(receipts[0]['status'], 'committed');
      expect(receipts[0]['result_id'], 'saved-1');

      // 确认第二条（p2）
      await tester.tap(find.text('确认提交'));
      await tester.pumpAndSettle();

      expect(api.commitCalls.length, 2);
      expect(api.commitCalls[1]['proposal_id'], 'p2');
      final secondAction = Map<String, dynamic>.from(api.commitCalls[1]['action'] as Map);
      expect(secondAction['title'], '交实验报告');
      expect(find.text('已处理'), findsNothing);
      expect(find.text('已提交 · 回执 #saved-1'), findsOneWidget);
      expect(find.text('已提交 · 回执 #saved-2'), findsOneWidget);
      expect(find.text('确认提交'), findsNothing);

      keys = await _handledKeys();
      expect(keys, containsAll(<String>['msg:m1|prop:p1', 'msg:m1|prop:p2']));
      expect(keys.length, 2);

      saved = await _savedMessage(tester, 'm1');
      receipts = (saved['action_receipts'] as List).cast<Map<String, dynamic>>();
      expect(receipts.length, 2);
      final byPid = {for (final r in receipts) r['proposal_id']: r};
      expect(byPid['p1']!['status'], 'committed');
      expect(byPid['p2']!['status'], 'committed');
      expect(byPid['p1']!['result_id'], 'saved-1');
      expect(byPid['p2']!['result_id'], 'saved-2');
      await _disposeTree(tester);
    });

    testWidgets('全部确认（N）走 commitActionsBatch，更新回执并可撤销', (tester) async {
      final api = _FakeApi();
      final state = _FakeAppState(api);
      final messages = [
        {
          'id': 'm1',
          'role': 'assistant',
          'content': '已整理一项待办和一个心愿。',
          'actions': [
            _todoAction('p1', '买牛奶'),
            _wishlistAction('p2', '耳机'),
          ],
          'action_receipts': <Map<String, dynamic>>[],
        },
      ];
      await _pumpChat(tester, state, messages: messages, conversationId: 'conv-1');

      // v1.8：待办走 ProposalEditCard，心愿单仍走旧确认卡。
      expect(find.text('AI 提议新建待办'), findsNothing);
      expect(find.text('AI 提案 · 新建待办'), findsOneWidget);
      expect(find.text('AI 提议加入心愿单'), findsOneWidget);
      expect(find.text('全部确认（2）'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-batch-confirm-0')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ai-batch-confirm-0')));
      await tester.pumpAndSettle();

      expect(api.commitCalls, isEmpty, reason: '批量确认不应逐条调用 commitAction');
      expect(api.batchCalls.length, 1);
      final items = api.batchCalls.single;
      expect(items.length, 2);

      expect(items[0]['kind'], 'ai');
      expect(items[0]['id'], 'm1');
      expect(items[0]['conversation'], 'conv-1');
      expect(items[0]['proposal_id'], 'p1');
      expect(items[0]['action'], {
        'type': 'todo',
        'title': '买牛奶',
        'due_date': '2026-12-31',
      });
      expect(items[1]['proposal_id'], 'p2');
      expect(items[1]['action'], {
        'type': 'wishlist',
        'title': '耳机',
        'current_price': 199,
        'target_price': 150,
      });
      for (final item in items) {
        final action = item['action'] as Map;
        expect(action.containsKey('proposal_id'), isFalse);
        expect(action.containsKey('status'), isFalse);
      }

      // 界面与回执：全部变为已处理，批量按钮消失
      expect(find.text('已确认 2 项'), findsOneWidget);
      expect(find.text('已处理'), findsOneWidget); // 心愿单（旧确认卡）
      expect(find.text('已提交 · 回执 #batch-p1'), findsOneWidget); // 待办（可编辑提案卡只读回执）
      expect(find.text('已提交 · 回执 #batch-p2'), findsNothing);
      expect(find.text('确认保存'), findsNothing);
      expect(find.textContaining('全部确认'), findsNothing);

      var keys = await _handledKeys();
      expect(keys, containsAll(<String>['msg:m1|prop:p1', 'msg:m1|prop:p2']));

      var saved = await _savedMessage(tester, 'm1');
      var receipts = (saved['action_receipts'] as List).cast<Map<String, dynamic>>();
      expect(receipts.length, 2);
      var byPid = {for (final r in receipts) r['proposal_id']: r};
      expect(byPid['p1']!['status'], 'committed');
      expect(byPid['p1']!['result_id'], 'batch-p1');
      expect(byPid['p2']!['status'], 'committed');
      expect(byPid['p2']!['result_id'], 'batch-p2');

      // 撤销：调 undoAction 并按回执更新为 undone（仍保持已处理，不可重复确认）
      // 批量撤销入口在「已确认 2 项」SnackBar 上；待办卡片自身另有单条撤销按钮，
      // 因此这里按祖先 SnackBar 精确定位批量撤销。
      final batchUndoAction = find.descendant(
        of: find.byType(SnackBar),
        matching: find.text('撤销'),
      );
      expect(batchUndoAction, findsOneWidget);
      await tester.tap(batchUndoAction);
      await tester.pumpAndSettle();

      expect(api.undoIds, ['batch-p1', 'batch-p2']);
      expect(find.text('已撤销 2 项，回执已保留'), findsOneWidget);
      expect(find.text('已撤销 · 回执已保留'), findsNWidgets(2));
      expect(find.text('已处理'), findsNothing);
      expect(find.text('确认保存'), findsNothing);

      keys = await _handledKeys();
      expect(keys.length, 2);

      saved = await _savedMessage(tester, 'm1');
      receipts = (saved['action_receipts'] as List).cast<Map<String, dynamic>>();
      byPid = {for (final r in receipts) r['proposal_id']: r};
      expect(byPid['p1']!['status'], 'undone');
      expect(byPid['p2']!['status'], 'undone');
      expect(byPid['p1']!['result_id'], 'batch-p1');
      expect(find.text('全部确认（2）'), findsNothing);
      await _disposeTree(tester);
    });
  });

  // -------------------------------------------------------------------------
  // 购物清单提案（确认后才写入家庭清单）
  // -------------------------------------------------------------------------
  group('AI 对话页 · 购物清单提案', () {
    testWidgets('购物卡片文案与 commitAction 载荷', (tester) async {
      final api = _FakeApi();
      final state = _FakeAppState(api);
      final messages = [
        {
          'id': 'm-shop',
          'role': 'assistant',
          'content': '已为你准备购物清单提案：',
          'actions': [
            {
              'proposal_id': 'sp1',
              'type': 'shopping',
              'title': '纯牛奶',
              'qty': 2,
            },
          ],
          'action_receipts': <Map<String, dynamic>>[],
        },
      ];
      await _pumpChat(tester, state, messages: messages, conversationId: 'conv-shop');

      expect(find.text('加入家庭购物清单'), findsOneWidget);
      expect(find.text('纯牛奶 × 2'), findsOneWidget);
      expect(find.text('确认后才会加入家庭共享的购物清单，可随时撤销'), findsOneWidget);
      expect(find.text('确认加入'), findsOneWidget);
      expect(find.textContaining('全部确认'), findsNothing);
      // 未确认前不写入任何动作
      expect(api.commitCalls, isEmpty);
      expect(api.batchCalls, isEmpty);

      await tester.tap(find.text('确认加入'));
      await tester.pumpAndSettle();

      expect(api.commitCalls.length, 1);
      final body = api.commitCalls.single;
      expect(body['kind'], 'ai');
      expect(body['id'], 'm-shop');
      expect(body['conversation'], 'conv-shop');
      expect(body['proposal_id'], 'sp1');
      expect(body['action'], {
        'type': 'shopping',
        'title': '纯牛奶',
        'qty': 2,
      });

      expect(find.text('已保存到 LifeOS'), findsOneWidget);
      expect(find.text('已加入购物清单（可随时撤销）'), findsOneWidget);
      expect(find.text('确认加入'), findsNothing);
      expect(await _handledKeys(), contains('msg:m-shop|prop:sp1'));

      final saved = await _savedMessage(tester, 'm-shop');
      final receipts = (saved['action_receipts'] as List).cast<Map<String, dynamic>>();
      expect(receipts.single['proposal_id'], 'sp1');
      expect(receipts.single['status'], 'committed');
      expect(receipts.single['result_id'], 'saved-1');
      await _disposeTree(tester);
    });
  });

  // -------------------------------------------------------------------------
  // 规划入口：A1 合同下三枚胶囊只生成可编辑草稿，点发送才走 streamAiPlan
  // -------------------------------------------------------------------------
  group('AI 对话页 · 规划入口', () {
    const entries = <(String, String, String)>[
      ('ai-plan-week', '根据我的待办、课表和预算，帮我规划这一周', 'week'),
      ('ai-plan-budget', '分析我这个月的支出，找出超支原因并给出调整建议', 'budget'),
      ('ai-plan-meal', '根据冰箱库存和饮食偏好，推荐今晚吃什么', 'meal'),
    ];
    for (final entry in entries) {
      testWidgets('规划入口 ${entry.$3} 只填草稿，点发送才调用 streamAiPlan(goal, scene)', (tester) async {
        final api = _FakeApi()
          ..planEvents = [
            {
              'type': 'meta',
              'conversation_id': 'conv-plan',
              'feature': 'plan',
              'scene': entry.$3,
            },
            {'type': 'delta', 'content': '建议：'},
            {
              'type': 'done',
              'message_id': 'pm-1',
              'conversation_id': 'conv-plan',
              'feature': 'plan',
              'scene': entry.$3,
              'content': '建议：早点休息',
            },
          ];
        final state = _FakeAppState(api);
        await _pumpChat(tester, state);

        expect(find.text('AI 规划'), findsOneWidget);
        final chip = find.byKey(ValueKey(entry.$1));
        expect(chip, findsOneWidget);
        await tester.ensureVisible(chip);
        await tester.pumpAndSettle();
        await tester.tap(chip);
        await tester.pumpAndSettle();

        // A1：点模板只填入可编辑草稿并挂上规划场景，不自动发任何请求。
        final field = tester.widget<TextField>(
          find.byKey(const ValueKey('ai-chat-input')),
        );
        expect(field.controller!.text, entry.$2);
        expect(find.byKey(const ValueKey('ai-draft-plan-chip')), findsOneWidget);
        expect(api.planCalls, isEmpty);
        expect(api.chatCalls, isEmpty);

        // 用户确认发送后才走规划流。
        await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
        await tester.pumpAndSettle();

        expect(api.planCalls.length, 1);
        expect(api.planCalls.single['goal'], entry.$2);
        expect(api.planCalls.single['scene'], entry.$3);
        expect(api.planCalls.single['conversation_id'], isNull);
        expect(api.chatCalls, isEmpty);

        final prefs = await SharedPreferences.getInstance();
        final saved = (jsonDecode(prefs.getString('ai_last_messages')!) as List)
            .cast<Map<String, dynamic>>();
        expect(saved.length, 2);
        expect(saved.first['role'], 'user');
        expect(saved.first['content'], entry.$2);
        expect(saved.last['role'], 'assistant');
        expect(saved.last['id'], 'pm-1');
        expect(saved.last['content'], '建议：早点休息');
        expect(prefs.getString('ai_last_conv_id'), 'conv-plan');
        await _disposeTree(tester);
      });
    }
  });

  // -------------------------------------------------------------------------
  // AI 助手设置页
  // -------------------------------------------------------------------------
  group('AI 助手设置页', () {
    _FakeApi newApi() {
      return _FakeApi()
        ..settingsView = {
          'configured': true,
          'source': 'member',
          'has_own_key': true,
          'key_masked': 'sk-****abcd',
          'base_url': 'https://my.example.com/v1',
          'model': 'my-model',
          'server_configured': true,
          'defaults': {
            'base_url': 'https://default.example.com/v1',
            'model': 'default-model',
          },
        };
    }

    SelectableText info(WidgetTester tester, String key) =>
        tester.widget<SelectableText>(find.byKey(ValueKey(key)));

    TextField field(WidgetTester tester, String key) =>
        tester.widget<TextField>(find.byKey(ValueKey(key)));

    testWidgets('渲染当前生效配置且不回显明文 Key', (tester) async {
      _useTallSurface(tester);
      final api = newApi();
      await tester.pumpWidget(MaterialApp(home: AiSettingsPage(client: api)));
      await tester.pumpAndSettle();

      expect(api.getSettingsCalls, 1);
      expect(find.text('AI 助手设置'), findsOneWidget);
      expect(find.text('当前生效配置'), findsOneWidget);
      expect(info(tester, 'ai-settings-source').data, '个人 Key');
      expect(info(tester, 'ai-settings-effective-model').data, 'my-model');
      expect(
        info(tester, 'ai-settings-effective-base-url').data,
        'https://my.example.com/v1',
      );
      expect(info(tester, 'ai-settings-key-masked').data, 'sk-****abcd');

      // Key 输入框默认留空且为密码态；已保存 Key 只给掩码，不回显明文。
      final keyField = field(tester, 'ai-settings-api-key');
      expect(keyField.obscureText, isTrue);
      expect(keyField.enableSuggestions, isFalse);
      expect(keyField.autocorrect, isFalse);
      expect(keyField.controller!.text, isEmpty);
      expect(
        field(tester, 'ai-settings-base-url').controller!.text,
        'https://my.example.com/v1',
      );
      expect(
        field(tester, 'ai-settings-model').controller!.text,
        'my-model',
      );
      // 页面只持有掩码（服务端从不返回明文 Key），输入框里没有任何已保存内容。
      expect(keyField.controller!.text, isEmpty);

      // 有个人 Key 时才出现「清除个人配置」
      expect(find.byKey(const ValueKey('ai-settings-clear')), findsOneWidget);
      expect(find.text('已保存 sk-****abcd · 留空则保持不变'), findsOneWidget);
      await _disposeTree(tester);
    });

    testWidgets('空白 Key 保存不下发 Key；填写新 Key 下发后清空输入框只留掩码', (tester) async {
      _useTallSurface(tester);
      final api = newApi();
      await tester.pumpWidget(MaterialApp(home: AiSettingsPage(client: api)));
      await tester.pumpAndSettle();

      // 1) 留空 Key 保存：不带 apiKey，仍下发地址与模型
      await tester.tap(find.byKey(const ValueKey('ai-settings-save')));
      await tester.pumpAndSettle();
      expect(api.saveCalls.length, 1);
      expect(api.saveCalls[0]['apiKey'], isNull);
      expect(api.saveCalls[0]['baseUrl'], 'https://my.example.com/v1');
      expect(api.saveCalls[0]['model'], 'my-model');
      expect(api.saveCalls[0]['clearApiKey'], isFalse);
      expect(find.text('已保存'), findsOneWidget);
      expect(
        field(tester, 'ai-settings-api-key').controller!.text,
        isEmpty,
      );

      // 2) 填写新 Key / 地址 / 模型后保存
      await tester.enterText(
        find.byKey(const ValueKey('ai-settings-api-key')),
        'sk-new-secret-9876',
      );
      await tester.enterText(
        find.byKey(const ValueKey('ai-settings-base-url')),
        'https://new.example.com/v1',
      );
      await tester.enterText(
        find.byKey(const ValueKey('ai-settings-model')),
        'new-model',
      );
      await tester.tap(find.byKey(const ValueKey('ai-settings-save')));
      await tester.pumpAndSettle();

      expect(api.saveCalls.length, 2);
      expect(api.saveCalls[1]['apiKey'], 'sk-new-secret-9876');
      expect(api.saveCalls[1]['baseUrl'], 'https://new.example.com/v1');
      expect(api.saveCalls[1]['model'], 'new-model');
      expect(api.saveCalls[1]['clearApiKey'], isFalse);

      // 保存后输入框清空，界面只更新为掩码
      expect(field(tester, 'ai-settings-api-key').controller!.text, isEmpty);
      expect(find.text('sk-new-secret-9876'), findsNothing);
      expect(info(tester, 'ai-settings-key-masked').data, 'sk-****9876');
      expect(
        info(tester, 'ai-settings-effective-model').data,
        'new-model',
      );
      expect(
        info(tester, 'ai-settings-effective-base-url').data,
        'https://new.example.com/v1',
      );
      await _disposeTree(tester);
    });

    testWidgets('测试连接：先保存当前表单再调 testAiSettings，并展示结果', (tester) async {
      _useTallSurface(tester);
      final api = newApi();
      await tester.pumpWidget(MaterialApp(home: AiSettingsPage(client: api)));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('ai-settings-model')),
        'test-model',
      );
      await tester.tap(find.byKey(const ValueKey('ai-settings-test')));
      await tester.pumpAndSettle();

      // 先保存当前表单（Key 留空不下发），再发起测试
      expect(api.saveCalls.length, 1);
      expect(api.saveCalls[0]['apiKey'], isNull);
      expect(api.saveCalls[0]['model'], 'test-model');
      expect(api.testCalls.length, 1);
      expect(api.testCalls.single['afterSaveCalls'], 1);

      expect(find.byKey(const ValueKey('ai-settings-test-result')), findsOneWidget);
      expect(find.text('连接成功'), findsOneWidget);
      expect(find.text('耗时 123ms'), findsOneWidget);
      expect(find.text('模型回复：你好'), findsOneWidget);
      expect(find.text('连接成功（123ms）'), findsOneWidget);
      await _disposeTree(tester);
    });

    testWidgets('清除个人配置需二次确认，之后回退服务端共享 Key 视图', (tester) async {
      _useTallSurface(tester);
      final api = newApi();
      await tester.pumpWidget(MaterialApp(home: AiSettingsPage(client: api)));
      await tester.pumpAndSettle();

      // 先取消：不调用 API
      await tester.tap(find.byKey(const ValueKey('ai-settings-clear')));
      await tester.pumpAndSettle();
      expect(find.text('清除个人配置'), findsWidgets);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(api.clearCalls, 0);

      // 再确认
      await tester.tap(find.byKey(const ValueKey('ai-settings-clear')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-settings-clear-confirm')));
      await tester.pumpAndSettle();

      expect(api.clearCalls, 1);
      expect(find.text('已清除个人配置'), findsOneWidget);
      expect(info(tester, 'ai-settings-source').data, '服务端共享 Key');
      expect(info(tester, 'ai-settings-key-masked').data, '—');
      expect(find.byKey(const ValueKey('ai-settings-clear')), findsNothing);
      // 地址/模型输入框回退到服务端默认值
      expect(
        field(tester, 'ai-settings-base-url').controller!.text,
        'https://default.example.com/v1',
      );
      expect(
        field(tester, 'ai-settings-model').controller!.text,
        'default-model',
      );
      expect(find.byKey(const ValueKey('ai-settings-test-result')), findsNothing);
      await _disposeTree(tester);
    });

    testWidgets('加载失败给出错误与重试，重试成功后展示配置', (tester) async {
      _useTallSurface(tester);
      final api = _FailingOnceApi()
        ..settingsView = {
          'configured': true,
          'source': 'server',
          'has_own_key': false,
          'key_masked': '',
          'base_url': 'https://default.example.com/v1',
          'model': 'default-model',
          'server_configured': true,
          'defaults': {
            'base_url': 'https://default.example.com/v1',
            'model': 'default-model',
          },
        };
      await tester.pumpWidget(MaterialApp(home: AiSettingsPage(client: api)));
      await tester.pumpAndSettle();

      expect(find.textContaining('加载 AI 设置失败'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-settings-retry')), findsOneWidget);
      expect(api.getSettingsCalls, 1);

      await tester.tap(find.byKey(const ValueKey('ai-settings-retry')));
      await tester.pumpAndSettle();

      expect(api.getSettingsCalls, 2);
      expect(find.textContaining('加载 AI 设置失败'), findsNothing);
      expect(find.text('当前生效配置'), findsOneWidget);
      expect(info(tester, 'ai-settings-source').data, '服务端共享 Key');
      expect(info(tester, 'ai-settings-key-masked').data, '—');
      expect(find.byKey(const ValueKey('ai-settings-clear')), findsNothing);
      await _disposeTree(tester);
    });
  });

  // -------------------------------------------------------------------------
  // 我的页入口
  // -------------------------------------------------------------------------
  testWidgets('我的页「AI 助手设置」入口打开设置页', (tester) async {
    _useTallSurface(tester);
    SharedPreferences.setMockInitialValues({});
    final api = _FakeApi()
      ..settingsView = {
        'configured': true,
        'source': 'server',
        'has_own_key': false,
        'key_masked': '',
        'base_url': 'https://default.example.com/v1',
        'model': 'default-model',
        'server_configured': true,
        'defaults': {
          'base_url': 'https://default.example.com/v1',
          'model': 'default-model',
        },
      };
    final state = _FakeAppState(api);
    await tester.pumpWidget(MaterialApp(home: ProfilePage(state: state)));
    await tester.pumpAndSettle();

    // v1.8：「AI 助手设置」移入「我的 › AI 助手与记忆」二级页，先点入口行走入。
    final aiRow = find.byKey(const ValueKey('profile_v18_ai_row'));
    await tester.ensureVisible(aiRow);
    await tester.pumpAndSettle();
    await tester.tap(aiRow);
    await tester.pumpAndSettle();

    final entry = find.text('AI 助手设置');
    await tester.scrollUntilVisible(
      entry,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.text('当前生效配置'), findsOneWidget);
    expect(api.getSettingsCalls, 1);
    expect(find.text('AI 助手设置'), findsOneWidget); // 设置页 AppBar
    await _disposeTree(tester);
  });
}

/// 第一次 getAiSettings 抛错、之后正常返回，用于验证错误态与重试。
class _FailingOnceApi extends _FakeApi {
  @override
  Future<Map<String, dynamic>> getAiSettings() async {
    getSettingsCalls++;
    if (getSettingsCalls == 1) {
      throw ApiException(502, 'upstream unavailable');
    }
    return Map<String, dynamic>.from(settingsView);
  }
}
