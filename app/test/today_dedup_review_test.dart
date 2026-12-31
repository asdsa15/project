// 今日去重回归测试：
//  - 预算卡（S/M/L/未设预算）不再展示重复待核对徽标与待核金额副文案；
//  - 「需要留意」不再展示待核对账单行，仅含待核对时不单独出现，但有快递等其他提醒或用户设常显时保留；
//  - 下栏 AttentionStrip 承载唯一待核对入口，展开更多卡片后沿用同一条，0/1/30/100(99+含完整读屏)/切成员/本机通知均正确。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/today_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DedupFakeState extends AppState {
  _DedupFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'm1', 'name': '小明', 'role': 'member'};
  }

  @override
  Future<void> syncAll() async {}
}

Map<String, dynamic> _pendingTx(String id, {String ownerId = 'm1', double amount = 18.0}) {
  final now = DateTime.now().toUtc().toIso8601String();
  return <String, dynamic>{
    'id': id,
    'owner_id': ownerId,
    'amount': amount,
    'type': 'expense',
    'category': '餐饮',
    'confirm_status': 'pending',
    'note': '测试待核对 $id',
    'occurred_at': now,
    'created_at': now,
  };
}

Future<void> _pumpToday(
  WidgetTester tester,
  AppState state, {
  Size size = const Size(390, 844),
  double textScale = 1.0,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          body: TodayPage(
            state: state,
            onOpenSettings: () {},
            onOpenFamily: () {},
            onOpenDrawer: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('置顶预算和提醒 + 3 条待核对：去重后只保留下栏一次，无重复徽标与账单行', (tester) async {
    final state = _DedupFakeState();
    final now = DateTime.now();
    final monthKey =
        '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}';
    state.budgets = [
      {'month': monthKey, 'category': '总预算', 'amount': 3000.0},
    ];
    state.memberSettings = {
      'home_json': jsonEncode({
        'order': ['date', 'metrics', 'reminders', 'quick', 'today'],
        'pinned': ['metrics', 'reminders'],
        'sizes': {'metrics': 'L'},
      }),
    };
    state.transactions = [
      _pendingTx('p1', amount: 15),
      _pendingTx('p2', amount: 20),
      _pendingTx('p3', amount: 30),
    ];

    await _pumpToday(tester, state);
    expect(tester.takeException(), isNull);

    // 预算本体保留，但无重复徽标与待核金额副文案
    expect(find.byKey(const ValueKey('home_hero_card')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_pending_badge')), findsNothing);
    expect(find.byKey(const ValueKey('home_pending_amount')), findsNothing);
    // 仅含待核对时，「需要留意」不出现
    expect(find.byKey(const ValueKey('home_attention_card')), findsNothing);
    expect(find.byKey(const ValueKey('home_attention_pending')), findsNothing);
    // 下栏唯一保留一次（若置顶大卡把下栏推到屏下，滚动后可见）
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_attention_strip')),
      200,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('home_scroll')),
        matching: find.byType(Scrollable),
      ).first,
    );
    expect(find.byKey(const ValueKey('home_attention_strip')), findsOneWidget);
    expect(find.text('待核对 3'), findsOneWidget);

    // 展开更多卡片后沿用同一条下栏提醒
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_more_cards')),
      200,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('home_scroll')),
        matching: find.byType(Scrollable),
      ).first,
    );
    await tester.tap(find.byKey(const ValueKey('home_more_cards')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_attention_strip')),
      300,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('home_scroll')),
        matching: find.byType(Scrollable),
      ).first,
    );
    expect(find.byKey(const ValueKey('home_attention_strip')), findsOneWidget);
    expect(find.text('待核对 3'), findsOneWidget);
    expect(find.byKey(const ValueKey('home_pending_badge')), findsNothing);
    expect(find.byKey(const ValueKey('home_attention_pending')), findsNothing);
  });

  testWidgets('0 / 1 / 30 / 100 条（99+ 读屏说明与单行）及切成员刷新', (tester) async {
    final state = _DedupFakeState();
    await _pumpToday(tester, state);

    // 0 条：提醒与间距不渲染
    expect(find.byKey(const ValueKey('home_attention_strip')), findsNothing);

    // 1 条
    state.transactions = [_pendingTx('p1')];
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('待核对 1'), findsOneWidget);

    // 30 条
    state.transactions = List.generate(30, (i) => _pendingTx('p$i'));
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('待核对 30'), findsOneWidget);

    // 100 条：展示 99+，完整读屏说明含 100，且仅占一行
    state.transactions = List.generate(100, (i) => _pendingTx('p$i'));
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('待核对 99+'), findsOneWidget);
    expect(
      find.bySemanticsLabel('待核对 100 条，点击前往统一核对页'),
      findsOneWidget,
    );
    final rect = tester.getRect(find.byKey(const ValueKey('home_attention_strip')));
    expect(rect.height, lessThanOrEqualTo(56));

    // 切成员：归零后下栏消失
    state.currentMember = {'id': 'm2', 'name': '小红', 'role': 'member'};
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_attention_strip')), findsNothing);
  });

  testWidgets('只有本机通知、仅快递、快递加核对及常显偏好', (tester) async {
    final state = _DedupFakeState();
    state.memberSettings = {
      'home_json': jsonEncode({
        'order': ['date', 'reminders', 'quick', 'today'],
        'pinned': ['reminders'],
        'display': {'reminders': 'always'},
      }),
    };
    state.paymentReviews = [
      {'review_id': 'rv-1', 'title': '瑞幸咖啡', 'amount': 18.0},
    ];
    await _pumpToday(tester, state);
    // 只有本机通知：下栏展示待核对 1；常显的「需要留意」显示空态而非待核对行
    expect(find.text('待核对 1'), findsOneWidget);
    expect(find.byKey(const ValueKey('home_attention_card')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_attention_empty')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_attention_pending')), findsNothing);

    // 加上待取件快递：需要留意显示快递，下栏同时展示待核对和待取件
    state.packages = [
      {'id': 'pkg1', 'status': 'pickup', 'title': '顺丰快递', 'carrier': '顺丰'},
    ];
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_reminder_0')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_attention_pending')), findsNothing);
    expect(find.text('待核对 1'), findsOneWidget);
    expect(find.text('待取件 1'), findsOneWidget);

    // 清掉待核对，仅保留快递：下栏消失，需要留意继续显示快递
    state.paymentReviews = [];
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_attention_strip')), findsNothing);
    expect(find.byKey(const ValueKey('home_reminder_0')), findsOneWidget);
  });
}
