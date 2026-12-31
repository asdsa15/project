// LifeOS v2.0 记账页待核对交互 / 核对即学习弹窗 UI 测试。
//
// 运行（cwd = app）：flutter test --no-pub test/payment_v20_ui_test.dart

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/trends_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _UiFakeState extends AppState {
  final List<String> confirmCalls = <String>[];
  final List<String> rejectCalls = <String>[];
  final List<Map<String, dynamic>> learnCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> saveCalls = <Map<String, dynamic>>[];

  @override
  Future<void> confirmTransaction(Map<String, dynamic> tx) async {
    confirmCalls.add(tx['id'].toString());
    tx['confirm_status'] = 'confirmed';
    notifyListeners();
  }

  @override
  Future<void> rejectTransactionAsBill(Map<String, dynamic> tx) async {
    rejectCalls.add(tx['id'].toString());
    transactions.removeWhere((e) => e['id'] == tx['id']);
    notifyListeners();
  }

  @override
  Future<bool> learnTxnRule({
    String? txnId,
    String? counterparty,
    String? merchant,
    String? note,
    required String category,
  }) async {
    learnCalls.add({
      'txn_id': txnId,
      'counterparty': counterparty,
      'merchant': merchant,
      'note': note,
      'category': category,
    });
    return true;
  }

  @override
  Future<void> saveTransaction(Map<String, dynamic> tx) async {
    saveCalls.add(Map<String, dynamic>.from(tx));
    final idx = transactions.indexWhere((e) => e['id']?.toString() == tx['id']?.toString());
    if (idx >= 0) {
      transactions[idx] = {...transactions[idx], ...tx};
    }
    notifyListeners();
  }
}


/// 已通过服务端重复/冲突核查的假客户端（空核对列表 + 合法账本统计）。
class _VerifiedClient extends LifeOsApiClient {
  _VerifiedClient() : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');
  @override
  Future<Map<String, dynamic>> getReconcileToday() async =>
      <String, dynamic>{
        'date': '2026-12-21',
        'items': <dynamic>[],
        'needs_me_count': 0,
        'retrying_count': 0,
      };
  @override
  Future<Map<String, dynamic>> getLedgerTransactions({
    bool confirmed = false,
    String? from,
    String? to,
    String scope = 'all',
    String type = 'all',
    String? q,
    double? amount,
    double? minAmount,
    double? maxAmount,
    int limit = 30,
    String? cursor,
  }) async => <String, dynamic>{
    'items': <dynamic>[],
    'next_cursor': null,
    'has_more': false,
    'total_count': 0,
    'net_cents': 0,
    'refund_cents': 0,
    'income_cents': 0,
    'family_net_cents': 0,
    'personal_net_cents': 0,
    'days': <String, dynamic>{},
  };
}

/// 批量确认要求服务端已完成重复核查；该用例保留原批量确认/撤销断言，同时满足核查前置。
class _VerifiedUiFakeState extends _UiFakeState {
  @override
  LifeOsApiClient get client => _VerifiedClient();
}

Map<String, dynamic> _pendingTx({
  required String id,
  String category = '餐饮',
  String counterparty = '瑞幸咖啡',
  double amount = 25.5,
}) =>
    {
      'id': id,
      'owner_id': 'm1',
      'amount': amount,
      'type': 'expense',
      'kind': 'payment',
      'category': category,
      'category_source': 'parser',
      'category_confidence': 0.9,
      'counterparty': counterparty,
      'source': 'auto_notification',
      'confirm_status': 'pending',
      'note': '微信支付 自动识别（payment-rules-2026.12.21.2） · $counterparty',
      'occurred_at': '2026-12-21T02:00:00.000Z',
      'created_at': '2026-12-21T02:00:00.000Z',
    };

Future<void> _pumpAction(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(1080, 1800 * 3);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: ListenableBuilder(
        listenable: state,
        builder: (_, _) => ActionPage(state: state),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.text('记账'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('待核对卡片展示来源/规则/置信度/候选，全部确认批量调用 confirmTransaction', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final state = _VerifiedUiFakeState();
    state.apiKey = 'test-key';
    state.currentMember = {'id': 'm1', 'name': '甲'};
    final tx1 = _pendingTx(id: 'p1');
    tx1['candidate_categories'] = ['餐饮', '购物'];
    final tx2 = _pendingTx(id: 'p2', category: '', counterparty: '新商户');
    state.transactions = [tx1, tx2];

    await _pumpAction(tester, state);
    expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('ledger-reconcile-entry')));
      await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ledger-pending-p1')), findsOneWidget);
    final meta = tester.widget<Text>(find.byKey(const ValueKey('ledger-pending-meta-p1'))).data ?? '';
    expect(meta, contains('来源 解析'));
    expect(meta, contains('payment-rules-2026.12.21.2'));
    expect(meta, contains('置信度 90%'));
    expect(meta, contains('候选 餐饮/购物'));
    expect(find.text('待分类 -¥25.50'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ledger-confirm-all-pending')));
    await tester.pumpAndSettle();
    expect(state.confirmCalls, unorderedEquals(['p1', 'p2']));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('「这不是账单」调用 rejectTransactionAsBill 并移除该条', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final state = _UiFakeState();
    state.apiKey = 'test-key';
    state.currentMember = {'id': 'm1', 'name': '甲'};
    final normalTx = {
      'id': 'normal-1',
      'owner_id': 'm1',
      'amount': 50.0,
      'type': 'expense',
      'category': '餐饮',
      'confirm_status': 'confirmed',
      'note': '正常午餐',
      'occurred_at': '2026-12-21T02:00:00.000Z',
      'created_at': '2026-12-21T02:00:00.000Z',
    };
    state.transactions = [_pendingTx(id: 'p1'), normalTx];

    await _pumpAction(tester, state);
    await tester.tap(find.byKey(const ValueKey('ledger-reconcile-entry')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ledger-not-bill-p1')));
    await tester.pumpAndSettle();
    // 验证二次确认提示包含关键词范围与正常账单不受影响说明
    expect(find.textContaining('屏蔽关键词'), findsOneWidget);
    expect(find.textContaining('正常账单不受影响'), findsOneWidget);
    // 先点取消：原记录不移除
    await tester.tap(find.byKey(const Key('reconcile_dialog_cancel')));
    await tester.pumpAndSettle();
    expect(state.rejectCalls, isEmpty);
    expect(find.byKey(const ValueKey('ledger-pending-p1')), findsOneWidget);
    // 再次点击并确认
    await tester.tap(find.byKey(const ValueKey('ledger-not-bill-p1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
    await tester.pumpAndSettle();
    expect(state.rejectCalls, ['p1']);
    expect(find.byKey(const ValueKey('ledger-pending-p1')), findsNothing);
    expect(state.transactions.any((e) => e['id'] == 'normal-1'), isTrue);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('趋势页预算卡标注「不含 N 笔待核对」（pending 交易 + 本机待核对通知）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final state = _UiFakeState();
    state.serverUrl = 'http://127.0.0.1:9';
    state.apiKey = 'test-key';
    state.currentMember = {'id': 'm1', 'name': '甲'};
    state.transactions = [_pendingTx(id: 'p1'), _pendingTx(id: 'p2')];
    state.paymentReviews = [
      {'review_id': 'rv-1'},
    ];

    tester.view.physicalSize = const Size(1080, 2000 * 3);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: TrendsPage(state: state)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('trends-pending-note')), findsOneWidget);
    expect(find.text('不含 3 笔待核对'), findsOneWidget);
  });

  testWidgets('编辑交易改分类默认只改本笔：「以后同类也这样分」默认不勾选，不调用 learnTxnRule', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final state = _UiFakeState();
    state.apiKey = 'test-key';
    state.currentMember = {'id': 'm1', 'name': '甲'};
    final now = DateTime.now().toUtc().toIso8601String();
    state.transactions = [
      {
        'id': 'tx1',
        'owner_id': 'm1',
        'amount': 30.0,
        'type': 'expense',
        'category': '餐饮',
        'category_source': 'rule',
        'counterparty': '海底捞',
        'note': '聚餐',
        'confirm_status': 'confirmed',
        'occurred_at': now,
        'created_at': now,
      },
    ];
    await _pumpAction(tester, state);

    await tester.tap(find.byKey(const ValueKey('ledger-tx-tx1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('txn_detail_edit')));
    await tester.pumpAndSettle();
    expect(find.text('编辑账单'), findsOneWidget);
    // 分类未改变时不显示学习勾选
    expect(find.byKey(const ValueKey('ledger-learn-rule')), findsNothing);

    await tester.tap(find.widgetWithText(ChoiceChip, '交通'));
    await tester.pumpAndSettle();
    final learnBox = find.byKey(const ValueKey('ledger-learn-rule'));
    expect(learnBox, findsOneWidget);
    expect(tester.widget<CheckboxListTile>(learnBox).value, isFalse);

    await tester.tap(find.byKey(const ValueKey('ledger-save')));
    await tester.pumpAndSettle();
    expect(state.saveCalls, isNotEmpty);
    expect(state.saveCalls.last['category'], '交通');
    expect(state.saveCalls.last['category_source'], 'user');
    expect(state.learnCalls, isEmpty);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('勾选「以后同类也这样分」先预览，取消不保存规则，确认后 learn 携带 txn_id', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final state = _UiFakeState();
    state.apiKey = 'test-key';
    state.currentMember = {'id': 'm1', 'name': '甲'};
    final now = DateTime.now().toUtc().toIso8601String();
    state.transactions = [
      {
        'id': 'tx1',
        'owner_id': 'm1',
        'amount': 30.0,
        'type': 'expense',
        'category': '餐饮',
        'category_source': 'user',
        'counterparty': '海底捞',
        'note': '聚餐',
        'confirm_status': 'confirmed',
        'occurred_at': now,
        'created_at': now,
      },
      {
        'id': 'tx2',
        'owner_id': 'm1',
        'amount': 60.0,
        'type': 'expense',
        'category': '',
        'category_source': 'parser',
        'counterparty': '海底捞',
        'note': '聚餐',
        'confirm_status': 'confirmed',
        'occurred_at': now,
        'created_at': now,
      },
      {
        'id': 'tx3',
        'owner_id': 'm1',
        'amount': 80.0,
        'type': 'expense',
        'category': '购物',
        'category_source': 'user',
        'counterparty': '海底捞',
        'note': '聚餐',
        'confirm_status': 'confirmed',
        'occurred_at': now,
        'created_at': now,
      },
    ];
    await _pumpAction(tester, state);

    await tester.tap(find.byKey(const ValueKey('ledger-tx-tx1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('txn_detail_edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '交通'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ledger-learn-rule')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<CheckboxListTile>(find.byKey(const ValueKey('ledger-learn-rule'))).value,
      isTrue,
    );

    await tester.tap(find.byKey(const ValueKey('ledger-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('txn-rule-preview-dialog')), findsOneWidget);
    final countText =
        tester.widget<Text>(find.byKey(const ValueKey('txn-rule-preview-count'))).data ?? '';
    expect(countText, contains('本机预计可补 1 笔空分类流水'));
    expect(countText, contains('另有 1 笔同类流水已有分类不会被覆盖'));
    expect(state.learnCalls, isEmpty);

    await tester.tap(find.byKey(const ValueKey('txn-rule-preview-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('txn-rule-preview-dialog')), findsNothing);
    expect(state.learnCalls, isEmpty);

    // 取消只放弃规则；本笔已保存并关闭编辑面板。重新打开改到另一分类再选择学习。
    await tester.tap(find.byKey(const ValueKey('txn_detail_edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '购物'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ledger-learn-rule')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ledger-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('txn-rule-preview-dialog')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('txn-rule-preview-save')));
    await tester.pumpAndSettle();
    expect(state.learnCalls, hasLength(1));
    expect(state.learnCalls.last['txn_id'], 'tx1');
    expect(state.learnCalls.last['category'], '购物');
    expect(state.learnCalls.last['counterparty'], '海底捞');
    await tester.pump(const Duration(seconds: 5));
  });
}
