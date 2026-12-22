import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/ai/proposal_edit_card.dart';
import 'package:lifeos_app/widgets/ai/voice_input_button.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// v1.8 ai-wire：AI 对话页接线验收测试
//   P2 输入区挂 VoiceInputButton
//   P3 transaction / todo 提案渲染为 ProposalEditCard（可编辑提交、回执、撤销）
//
// 真实 LifeOsApiClient 的 HTTP 方法不可注入，这里继承并覆写网络入口
// commitAction / undoAction：覆写收到的 body 就是 ApiClient 会对
//   POST /api/actions/commit   （JSON body）
//   POST /api/actions/undo     （{'id': resultId}）
// 实际序列化后发出的请求体，字段与真实接线完全一致。
// ---------------------------------------------------------------------------

class _WireApi extends LifeOsApiClient {
  _WireApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  /// 每次 /api/actions/commit 的请求体（深拷贝，避免被后续 mutation 影响）。
  final List<Map<String, dynamic>> commitBodies = [];

  /// 每次 /api/actions/undo 的 body（即 {'id': resultId}）。
  final List<Map<String, dynamic>> undoBodies = [];

  bool failCommit = false;
  bool failUndo = false;
  int _seq = 0;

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
  Future<Map<String, dynamic>> commitAction(Map<String, dynamic> body) async {
    commitBodies.add(
      (jsonDecode(jsonEncode(body)) as Map).cast<String, dynamic>(),
    );
    if (failCommit) {
      throw Exception('HTTP 500: server down');
    }
    _seq++;
    return {'ok': true, 'id': 'r-$_seq'};
  }

  @override
  Future<Map<String, dynamic>> undoAction(String id) async {
    undoBodies.add({'id': id});
    if (failUndo) {
      throw Exception('HTTP 503: undo unavailable');
    }
    return {'ok': true};
  }
}

class _WireState extends AppState {
  _WireState(this._api) {
    serverUrl = 'http://fake.local';
    apiKey = 'test-key';
  }

  final _WireApi _api;
  int syncAllCalls = 0;

  @override
  LifeOsApiClient get client => _api;

  @override
  Future<void> syncAll() async {
    syncAllCalls++;
  }
}

Map<String, dynamic> _txAction({
  required String pid,
  num amount = 12,
  String category = '餐饮',
  String occurredAt = '2026-12-20',
  String note = '午饭',
}) =>
    {
      'proposal_id': pid,
      'type': 'transaction',
      'amount': amount,
      'category': category,
      'occurred_at': occurredAt,
      'note': note,
      'tx_type': 'expense',
    };

Map<String, dynamic> _todoAction({
  required String pid,
  String title = '买牛奶',
  String dueDate = '2026-12-31',
}) =>
    {
      'proposal_id': pid,
      'type': 'todo',
      'title': title,
      'due_date': dueDate,
    };

/// 一条 assistant 消息：proposal（带 proposal_id）+ 对应回执。
Map<String, dynamic> _assistantMsg({
  required String id,
  required Map<String, dynamic> action,
  required String status,
  String? resultId,
}) =>
    {
      'role': 'assistant',
      'id': id,
      'content': '好的，我先帮你拟好这条提案，确认或修改后再提交。',
      'actions': [action],
      'action_receipts': [
        {
          'proposal_id': action['proposal_id'],
          'type': action['type'],
          'status': status,
          'result_id': ?resultId,
        },
      ],
    };

Future<void> _pumpChat(
  WidgetTester tester,
  _WireState state, {
  List<Map<String, dynamic>>? messages,
}) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final initial = <String, Object>{
    'ai_last_conv_id': 'conv-wire',
    if (messages != null) 'ai_last_messages': jsonEncode(messages),
  };
  SharedPreferences.setMockInitialValues(initial);

  await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
  await tester.pumpAndSettle();
}

/// 卸载整棵树，让 ScaffoldMessenger.dispose 取消 SnackBar 的计时器，
/// 否则 testWidgets 结束时会报 pending Timer。
Future<void> _disposeTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pump();
  await tester.pumpAndSettle();
}

String _fieldText(WidgetTester tester, String key) {
  final editable = find.descendant(
    of: find.byKey(ValueKey(key)),
    matching: find.byType(EditableText),
  );
  expect(editable, findsOneWidget, reason: '字段 $key 应该可编辑');
  return tester.widget<EditableText>(editable).controller.text;
}

Map<String, dynamic> _receiptOf(Map<String, dynamic> message, String pid) {
  final receipts = (message['action_receipts'] as List)
      .map((e) => (e as Map).cast<String, dynamic>())
      .toList();
  return receipts.firstWhere((r) => r['proposal_id'] == pid);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // -------------------------------------------------------------------------
  // 1) 记账提案：可编辑卡 → 改金额提交 → /api/actions/commit 请求体正确 → 回执
  // -------------------------------------------------------------------------
  testWidgets('记账提案渲染为可编辑卡：改金额提交后 commit body 携带修改值并显示回执，可撤销',
      (tester) async {
    final api = _WireApi();
    final state = _WireState(api);
    final msg = _assistantMsg(
      id: 'm-tx-1',
      action: _txAction(pid: 'p-tx-1'),
      status: 'proposed',
    );
    await _pumpChat(tester, state, messages: [
      {'role': 'user', 'id': 'u-1', 'content': '午饭花了 12 元，记一下'},
      msg,
    ]);

    // 可编辑卡已取代旧确认卡
    expect(find.byType(ProposalEditCard), findsOneWidget);
    expect(find.byKey(const ValueKey('proposal_edit_card_p-tx-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('proposal_edit_amount')), findsOneWidget);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsOneWidget);
    expect(_fieldText(tester, 'proposal_edit_amount'), '12.00');
    expect(find.byKey(const ValueKey('proposal_edit_receipt')), findsNothing);

    // 改金额：12 → 25.50
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('proposal_edit_amount')),
        matching: find.byType(EditableText),
      ),
      '25.5',
    );
    await tester.pump();
    await _tapVisible(tester, find.byKey(const ValueKey('proposal_edit_submit')));

    // 1) 请求体：/api/actions/commit
    expect(api.commitBodies.length, 1);
    final body = api.commitBodies.single;
    expect(body['kind'], 'ai');
    expect(body['id'], 'm-tx-1');
    expect(body['conversation'], 'conv-wire');
    expect(body['proposal_id'], 'p-tx-1');
    final action = (body['action'] as Map).cast<String, dynamic>();
    expect(action['type'], 'transaction');
    expect(action['amount'], 25.5);
    expect(action['amount'], isNot(12));
    // 未改的字段原样保留
    expect(action['category'], '餐饮');
    expect(action['occurred_at'], '2026-12-20');
    expect(action['note'], '午饭');
    expect(action['tx_type'], 'expense');
    expect(action.containsKey('proposal_id'), isFalse);

    // 2) 后续动作：本地回执落盘 + 同步
    expect(state.syncAllCalls, 1);
    final saved = (jsonDecode(
      (await SharedPreferences.getInstance()).getString('ai_last_messages')!,
    ) as List)
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
    final savedMsg = saved.firstWhere((m) => m['id'] == 'm-tx-1');
    final savedReceipt = _receiptOf(savedMsg, 'p-tx-1');
    expect(savedReceipt['status'], 'committed');
    expect(savedReceipt['result_id'], 'r-1');

    // 3) 只读回执 + 修改后的金额摘要 + 撤销入口
    expect(find.byKey(const ValueKey('proposal_edit_amount')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已提交 · 回执 #r-1',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data,
      contains('¥25.50'),
    );
    expect(find.byType(SnackBar), findsOneWidget);

    // 4) 撤销 → /api/actions/undo {id: resultId}
    await _tapVisible(tester, find.byKey(const ValueKey('proposal_edit_undo')));
    expect(api.undoBodies, [
      {'id': 'r-1'}
    ]);
    expect(state.syncAllCalls, 2);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已撤销 · 回执已保留',
    );
    expect(find.byKey(const ValueKey('proposal_edit_undo')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);

    await _disposeTree(tester);
  });

  // -------------------------------------------------------------------------
  // 2) todo 提案：改标题 + 截止日期后提交
  // -------------------------------------------------------------------------
  testWidgets('todo 提案可改标题与截止日期并提交', (tester) async {
    final api = _WireApi();
    final state = _WireState(api);
    await _pumpChat(tester, state, messages: [
      {'role': 'user', 'id': 'u-2', 'content': '提醒我买牛奶'},
      _assistantMsg(
        id: 'm-todo-1',
        action: _todoAction(pid: 'p-todo-1'),
        status: 'proposed',
      ),
    ]);

    expect(find.byKey(const ValueKey('proposal_edit_title')), findsOneWidget);
    expect(find.byKey(const ValueKey('proposal_edit_due_date')), findsOneWidget);
    expect(_fieldText(tester, 'proposal_edit_title'), '买牛奶');
    expect(_fieldText(tester, 'proposal_edit_due_date'), '2026-12-31');
    // 记账字段不应出现在 todo 卡上
    expect(find.byKey(const ValueKey('proposal_edit_amount')), findsNothing);

    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('proposal_edit_title')),
        matching: find.byType(EditableText),
      ),
      '买牛奶和全麦面包',
    );
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('proposal_edit_due_date')),
        matching: find.byType(EditableText),
      ),
      '2027-01-15',
    );
    await tester.pump();
    await _tapVisible(tester, find.byKey(const ValueKey('proposal_edit_submit')));

    expect(api.commitBodies.length, 1);
    final body = api.commitBodies.single;
    expect(body['id'], 'm-todo-1');
    expect(body['proposal_id'], 'p-todo-1');
    final action = (body['action'] as Map).cast<String, dynamic>();
    expect(action['type'], 'todo');
    expect(action['title'], '买牛奶和全麦面包');
    expect(action['due_date'], '2027-01-15');

    expect(state.syncAllCalls, 1);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已提交 · 回执 #r-1',
    );
    final summary =
        tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data!;
    expect(summary, contains('买牛奶和全麦面包'));
    expect(summary, contains('2027-01-15'));
    expect(find.byKey(const ValueKey('proposal_edit_title')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_undo')), findsOneWidget);

    await _disposeTree(tester);
  });

  // -------------------------------------------------------------------------
  // 3) 已提交提案（committed + result_id）：只读回执 + 撤销
  // -------------------------------------------------------------------------
  testWidgets('已提交提案显示只读回执，点击撤销调 /api/actions/undo 并保留回执', (tester) async {
    final api = _WireApi();
    final state = _WireState(api);
    await _pumpChat(tester, state, messages: [
      {'role': 'user', 'id': 'u-3', 'content': '昨天的咖啡 18 元'},
      _assistantMsg(
        id: 'm-tx-2',
        action: _txAction(pid: 'p-tx-old', amount: 18, category: '咖啡', note: '拿铁'),
        status: 'committed',
        resultId: 'r-old-77',
      ),
    ]);

    // 只读：没有输入控件、没有提交按钮
    expect(find.byType(ProposalEditCard), findsOneWidget);
    expect(find.byKey(const ValueKey('proposal_edit_amount')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_category')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已提交 · 回执 #r-old-77',
    );
    final summary =
        tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data!;
    expect(summary, contains('¥18.00'));
    expect(summary, contains('咖啡'));
    expect(api.commitBodies, isEmpty);
    expect(api.undoBodies, isEmpty);

    // 撤销入口
    final undo = find.byKey(const ValueKey('proposal_edit_undo'));
    expect(undo, findsOneWidget);
    await _tapVisible(tester, undo);

    expect(api.undoBodies, [
      {'id': 'r-old-77'}
    ]);
    expect(api.commitBodies, isEmpty);
    expect(state.syncAllCalls, 1);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已撤销 · 回执已保留',
    );
    expect(find.byKey(const ValueKey('proposal_edit_undo')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);

    // 撤销状态落盘：保留 result_id 便于审计
    final saved = (jsonDecode(
      (await SharedPreferences.getInstance()).getString('ai_last_messages')!,
    ) as List)
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
    final savedReceipt =
        _receiptOf(saved.firstWhere((m) => m['id'] == 'm-tx-2'), 'p-tx-old');
    expect(savedReceipt['status'], 'undone');
    expect(savedReceipt['result_id'], 'r-old-77');

    await _disposeTree(tester);
  });

  testWidgets('已撤销提案初始即显示只读「已撤销 · 回执已保留」，无提交/撤销入口', (tester) async {
    final api = _WireApi();
    final state = _WireState(api);
    await _pumpChat(tester, state, messages: [
      _assistantMsg(
        id: 'm-todo-old',
        action: _todoAction(pid: 'p-todo-old', title: '交实验报告'),
        status: 'undone',
        resultId: 'todo-old-1',
      ),
    ]);

    expect(find.byType(ProposalEditCard), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已撤销 · 回执已保留',
    );
    expect(find.byKey(const ValueKey('proposal_edit_title')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_undo')), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data,
      contains('交实验报告'),
    );

    await _disposeTree(tester);
  });

  // -------------------------------------------------------------------------
  // 4) 提交失败：保留编辑值、显示错误与「重试提交」，重试成功后生成回执
  // -------------------------------------------------------------------------
  testWidgets('提交失败后保留编辑值并显示重试，重试成功走同一份修改', (tester) async {
    final api = _WireApi()..failCommit = true;
    final state = _WireState(api);
    await _pumpChat(tester, state, messages: [
      {'role': 'user', 'id': 'u-4', 'content': '打车 30 元'},
      _assistantMsg(
        id: 'm-tx-3',
        action: _txAction(pid: 'p-tx-3', amount: 30, note: '打车'),
        status: 'proposed',
      ),
    ]);

    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('proposal_edit_amount')),
        matching: find.byType(EditableText),
      ),
      '99.9',
    );
    await tester.pump();
    await _tapVisible(tester, find.byKey(const ValueKey('proposal_edit_submit')));

    // 失败：请求发出但异常上抛给卡片
    expect(api.commitBodies.length, 1);
    expect(api.commitBodies.single['action']['amount'], 99.9);
    expect(state.syncAllCalls, 0);

    // 仍可编辑，修改值保留（规范化两位小数 99.90）
    expect(find.byKey(const ValueKey('proposal_edit_amount')), findsOneWidget);
    expect(_fieldText(tester, 'proposal_edit_amount'), '99.90');
    // 错误提示与重试按钮
    final error = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_error'))).data!;
    expect(error, contains('提交失败'));
    expect(error, contains('HTTP 500'));
    expect(find.text('重试提交'), findsOneWidget);
    expect(find.byKey(const ValueKey('proposal_edit_receipt')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_undo')), findsNothing);

    // 落盘未被提前写成 committed
    final beforeRetry = (jsonDecode(
      (await SharedPreferences.getInstance()).getString('ai_last_messages')!,
    ) as List)
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
    expect(
      _receiptOf(beforeRetry.firstWhere((m) => m['id'] == 'm-tx-3'), 'p-tx-3')['status'],
      isNot('committed'),
    );

    // 恢复后重试：沿用保留的编辑值
    api.failCommit = false;
    await _tapVisible(tester, find.byKey(const ValueKey('proposal_edit_submit')));

    expect(api.commitBodies.length, 2);
    expect(api.commitBodies.last['action']['amount'], 99.9);
    expect(api.commitBodies.last['action']['note'], '打车');
    expect(api.commitBodies.last['proposal_id'], 'p-tx-3');
    expect(state.syncAllCalls, 1);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已提交 · 回执 #r-1',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data,
      contains('¥99.90'),
    );
    expect(find.byKey(const ValueKey('proposal_edit_error')), findsNothing);
    expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);

    await _disposeTree(tester);
  });

  testWidgets('撤销失败时保留已提交回执并显示撤销错误，可再次撤销', (tester) async {
    final api = _WireApi()..failUndo = true;
    final state = _WireState(api);
    await _pumpChat(tester, state, messages: [
      _assistantMsg(
        id: 'm-tx-4',
        action: _txAction(pid: 'p-tx-4'),
        status: 'committed',
        resultId: 'r-keep-1',
      ),
    ]);

    await _tapVisible(tester, find.byKey(const ValueKey('proposal_edit_undo')));
    expect(api.undoBodies, [
      {'id': 'r-keep-1'}
    ]);
    expect(state.syncAllCalls, 0);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已提交 · 回执 #r-keep-1',
    );
    final undoError =
        tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_undo_error'))).data!;
    expect(undoError, contains('撤销失败'));
    expect(undoError, contains('HTTP 503'));
    expect(find.byKey(const ValueKey('proposal_edit_undo')), findsOneWidget);

    api.failUndo = false;
    await _tapVisible(tester, find.byKey(const ValueKey('proposal_edit_undo')));
    expect(api.undoBodies.length, 2);
    expect(state.syncAllCalls, 1);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data,
      '已撤销 · 回执已保留',
    );

    await _disposeTree(tester);
  });

  // -------------------------------------------------------------------------
  // 5) 输入区：VoiceInputButton 已挂载；平台不支持时键盘输入仍可用、不崩溃
  // -------------------------------------------------------------------------
  testWidgets('输入区渲染 VoiceInputButton（同一 controller）；语音不可用时键盘输入仍可用且不崩溃',
      (tester) async {
    // 测试宿主没有原生 speech_to_text 插件：模拟插件通道未注册（抛 MissingPluginException）。
    // 不 mock 时 widget 测试里的未注册 MethodChannel 调用会永远 pending，
    // 不能代表真机/桌面端「插件缺失」的降级路径。
    const sttChannel = MethodChannel('plugin.csdcorp.com/speech_to_text');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(sttChannel, (call) async {
      throw MissingPluginException('No implementation found for method ${call.method}');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(sttChannel, null));

    final api = _WireApi();
    final state = _WireState(api);
    await _pumpChat(tester, state);

    final voiceFinder = find.byType(VoiceInputButton);
    expect(voiceFinder, findsOneWidget);
    // 默认 key：ChatComposer 的旧占位按钮不再出现（占位 key 也是 ai-chat-voice，
    // 所以再校验实际类型与 controller 绑定）。
    expect(find.byKey(const ValueKey('ai-chat-voice')), findsOneWidget);
    final voice = tester.widget<VoiceInputButton>(voiceFinder);
    final inputField = tester.widget<TextField>(
      find.byKey(const ValueKey('ai-chat-input')),
    );
    expect(voice.controller, same(inputField.controller));
    expect(voice.controller, isNotNull);

    // 未输入时发送禁用
    IconButton sendButton() =>
        tester.widget<IconButton>(find.byKey(const ValueKey('ai-chat-send')));
    expect(sendButton().onPressed, isNull);

    // 点语音按钮：测试环境没有 speech_to_text 插件 → 降级提示，不抛异常
    expect(find.byKey(const ValueKey('voice_input_button_icon')), findsOneWidget);
    expect(
      tester.widget<IconButton>(find.byKey(const ValueKey('voice_input_button_icon'))).onPressed,
      isNotNull,
    );
    await tester.tap(find.byKey(const ValueKey('voice_input_button_icon')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    // 未进入聆听态（无脉冲光圈），按钮回到空闲，并给出降级 SnackBar
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('当前平台暂不支持语音输入，请直接打字输入'), findsOneWidget);
    expect(
      tester.widget<IconButton>(find.byKey(const ValueKey('voice_input_button_icon'))).onPressed,
      isNotNull,
    );

    // 键盘输入仍可用：输入后发送按钮可用
    await tester.enterText(
      find.byKey(const ValueKey('ai-chat-input')),
      '直接打字也可以',
    );
    await tester.pump();
    expect(voice.controller!.text, '直接打字也可以');
    expect(sendButton().onPressed, isNotNull);
    expect(tester.takeException(), isNull);

    await _disposeTree(tester);
  });
}
