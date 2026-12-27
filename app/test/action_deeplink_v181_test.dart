// v1.8.1 深链直达：
// - 全局搜索 → ActionPage(initialTab / highlightId) 精准定位并高亮；
// - 桌面小组件「记一笔」→ initialTab=1 + addTransactionSignal 自动弹出记一笔弹窗；
// - 记账弹窗新增中文日期选择器与 AA 成员下拉框。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/common/app_picker_fields.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<AppState> _freshState({String? apiKey}) async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState();
  state.apiKey = apiKey ?? '';
  return state;
}

void main() {
  testWidgets('initialTab=1 直达私人记账 tab 并高亮指定账单', (tester) async {
    final state = await _freshState(apiKey: 'test-key');
    addTearDown(state.dispose);
    state.transactions = [
      {
        'id': 'tx-hl',
        'amount': 28.5,
        'type': 'expense',
        'category': '餐饮',
        'note': '搜索命中的账单',
        'confirm_status': 'confirmed',
        'occurred_at': DateTime.now().toUtc().toIso8601String(),
      },
    ];
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: ActionPage(state: state, initialTab: 1, highlightId: 'tx-hl'),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('搜索命中的账单'), findsOneWidget);
    expect(find.byKey(const ValueKey('action-highlight-tx-hl')), findsOneWidget);
  });

  testWidgets('待办 highlightId 精准高亮对应卡片', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    state.todos = [
      {
        'id': 'todo-hl',
        'title': '被搜索命中的待办',
        'is_completed': 0,
        'is_top_focus': 0,
        'due_date': '',
      },
      {
        'id': 'todo-other',
        'title': '另一条待办',
        'is_completed': 0,
        'is_top_focus': 0,
        'due_date': '',
      },
    ];
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: ActionPage(state: state, initialTab: 0, highlightId: 'todo-hl'),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('action-highlight-todo-hl')), findsOneWidget);
    expect(find.byKey(const ValueKey('action-highlight-todo-other')), findsNothing);
  });

  testWidgets('小组件「记一笔」signal：切到记账 tab 并自动弹出一笔记账弹窗，含日期选择与 AA 成员下拉', (tester) async {
    final state = await _freshState(apiKey: 'test-key');
    addTearDown(state.dispose);
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: ActionPage(state: state, initialTab: 1, addTransactionSignal: 1),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('记一笔（个人私密账本）'), findsOneWidget);
    expect(find.byKey(const ValueKey('ledger-date-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('ledger-date-field')), findsOneWidget);
    // 记账弹窗日期以 YYYY-MM-DD 展示，点击唤起中文日期选择器。
    final dateField = tester.widget<AppDatePickerField>(
      find.byKey(const ValueKey('ledger-date-field')),
    );
    expect(dateField.value, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));

    // 打开 AA 分摊：成员输入已替换为成员下拉框（可自定义外部成员）。
    await tester.tap(find.byKey(const ValueKey('ledger-aa-toggle')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('ledger-aa-add')));
    await tester.tap(find.byKey(const ValueKey('ledger-aa-add')));
    await tester.pump();
    expect(find.byType(AppMemberDropdown), findsWidgets);

    // 关闭 AA 分摊，填金额保存：自动记入今天日期。
    await tester.ensureVisible(find.byKey(const ValueKey('ledger-aa-toggle')));
    await tester.tap(find.byKey(const ValueKey('ledger-aa-toggle')));
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, '金额（元）'),
      '12.5',
    );
    await tester.tap(find.byKey(const ValueKey('ledger-save')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(state.transactions.length, 1);
  });

  testWidgets('分享入箱直达信号：重复触发仍切回收集箱并高亮新条目', (tester) async {
    final state = await _freshState(apiKey: 'test-key');
    addTearDown(state.dispose);
    state.inbox = [
      {'id': 'inbox-1', 'content': '第一次分享', 'source': 'share', 'kind': 'text'},
      {'id': 'inbox-2', 'content': '第二次分享', 'source': 'share', 'kind': 'text'},
    ];
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    Widget page(int signal) => MaterialApp(
      home: ActionPage(
        state: state,
        initialTab: 3,
        highlightId: signal == 0 ? 'inbox-1' : 'inbox-2',
        inboxOpenSignal: signal,
      ),
    );

    await tester.pumpWidget(page(0));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('action-highlight-inbox-1')),
      findsOneWidget,
    );
    await tester.tap(find.text('待办').last);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('action-highlight-inbox-1')),
      findsNothing,
    );

    await tester.pumpWidget(page(1));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('action-highlight-inbox-2')),
      findsOneWidget,
    );
    expect(find.text('第二次分享'), findsOneWidget);
  });
}
