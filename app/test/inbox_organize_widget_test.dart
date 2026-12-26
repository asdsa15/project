// v2.4 §5.1：收集箱三态整理（待整理 / 处理中 / 已处理）的界面与持久化行为。
// 用真实 AppState + ActionPage（不 mock 状态方法），验证筛选计数、状态徽标、
// 显式状态流转、开始带入即进入处理中，以及乐观更新写入本地缓存与 outbox。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/outbox.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _inboxItem(
  String id,
  String content, {
  String? organizeStatus,
  String? processedAt,
}) => <String, dynamic>{
  'id': id,
  'content': content,
  'created_at': '2026-12-21T08:00:00.000Z',
  'organize_status': ?organizeStatus,
  'processed_at': processedAt,
};

Future<AppState> _stateWith(List<Map<String, dynamic>> items) async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState();
  // 让 FAB 显示（只影响展示，不发网络请求）。
  state.apiKey = 'test-key';
  state.inbox = items;
  return state;
}

Future<void> _pumpInbox(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: ActionPage(state: state)),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('收集箱'));
  await tester.pumpAndSettle();
}

Map<String, dynamic> _row(AppState s, String id) =>
    s.inbox.firstWhere((e) => e['id'] == id);

void _expectBadge(String id, String label) {
  expect(
    find.descendant(
      of: find.byKey(ValueKey('inbox-item-$id')),
      matching: find.text(label),
    ),
    findsOneWidget,
    reason: '条目 $id 应显示「$label」状态标签',
  );
}

Future<void> _chooseInboxAction(
  WidgetTester tester,
  String id,
  String label,
) async {
  await tester.tap(find.byKey(ValueKey('inbox-more-$id')));
  await tester.pumpAndSettle();
  expect(find.text(label), findsOneWidget);
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('三个筛选桶互斥且计数完整；旧数据按 processed_at 推导；默认展示待整理', (tester) async {
    final state = await _stateWith([
      _inboxItem('p1', '旧数据未处理'), // 无 organize_status、无 processed_at
      _inboxItem('p2', '显式待整理', organizeStatus: 'pending'),
      _inboxItem('r1', '已经开始整理', organizeStatus: 'processing'),
      _inboxItem(
        'd1',
        '显式已处理',
        organizeStatus: 'done',
        processedAt: '2026-12-20T10:00:00.000Z',
      ),
      _inboxItem('d2', '旧数据已处理', processedAt: '2026-12-21T10:00:00.000Z'),
    ]);
    await _pumpInbox(tester, state);
    expect(tester.takeException(), isNull);

    // 计数覆盖全部 5 条：2 + 1 + 2，每条只落在一个桶里。
    expect(find.text('待整理 2'), findsOneWidget);
    expect(find.text('处理中 1'), findsOneWidget);
    expect(find.text('已处理 2'), findsOneWidget);

    // 默认筛选：有待整理 → 先看待整理，处理中与已处理都不混进来。
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-p2')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-r1')), findsNothing);
    expect(find.byKey(const ValueKey('inbox-item-d1')), findsNothing);
    expect(find.byKey(const ValueKey('inbox-item-d2')), findsNothing);
    _expectBadge('p1', '待整理');
    _expectBadge('p2', '待整理');

    await tester.tap(find.byKey(const ValueKey('inbox-filter-processing')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inbox-item-r1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsNothing);
    expect(find.byKey(const ValueKey('inbox-item-d1')), findsNothing);
    _expectBadge('r1', '处理中');

    await tester.tap(find.byKey(const ValueKey('inbox-filter-done')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inbox-item-d1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-d2')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsNothing);
    expect(find.byKey(const ValueKey('inbox-item-r1')), findsNothing);
    _expectBadge('d1', '已处理');
    _expectBadge('d2', '已处理');

    // 计数不因切换筛选而变。
    expect(find.text('待整理 2'), findsOneWidget);
    expect(find.text('处理中 1'), findsOneWidget);
    expect(find.text('已处理 2'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('显式流转：开始整理 → 完成整理 → 重新整理，状态写入缓存与 outbox，且随时可到达全部三态', (
    tester,
  ) async {
    final state = await _stateWith([
      _inboxItem('p1', '买牛奶'),
      _inboxItem('d1', '旧数据已处理', processedAt: '2026-12-21T10:00:00.000Z'),
    ]);
    await _pumpInbox(tester, state);
    final prefs = await SharedPreferences.getInstance();

    expect(find.text('待整理 1'), findsOneWidget);
    expect(find.text('处理中 0'), findsOneWidget);
    expect(find.text('已处理 1'), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-d1')), findsNothing);

    // 待整理 → 处理中（未设置 processed_at，不算已处理）
    await _chooseInboxAction(tester, 'p1', '开始整理');
    expect(_row(state, 'p1')['organize_status'], 'processing');
    expect(_row(state, 'p1')['processed_at'], isNull);
    expect(find.text('待整理 0'), findsOneWidget);
    expect(find.text('处理中 1'), findsOneWidget);
    expect(find.text('已处理 1'), findsOneWidget);
    // 待整理清空后默认落到处理中，刚才那条仍可见。
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    _expectBadge('p1', '处理中');
    expect(
      prefs.getString('cache_inbox') ?? '',
      contains('"organize_status":"processing"'),
    );
    expect(
      prefs.getString(kOutboxPrefsKey) ?? '',
      contains('"organize_status":"processing"'),
    );

    // 处理中 → 已处理（写入 processed_at 作为兼容旧版的完成标记）
    await _chooseInboxAction(tester, 'p1', '完成整理');
    expect(_row(state, 'p1')['organize_status'], 'done');
    expect(_row(state, 'p1')['processed_at'], isNotNull);
    expect(find.text('待整理 0'), findsOneWidget);
    expect(find.text('处理中 0'), findsOneWidget);
    expect(find.text('已处理 2'), findsOneWidget);
    // 前两桶都空后默认落到已处理
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-d1')), findsOneWidget);
    _expectBadge('p1', '已处理');
    expect(
      prefs.getString('cache_inbox') ?? '',
      contains('"organize_status":"done"'),
    );
    expect(
      prefs.getString(kOutboxPrefsKey) ?? '',
      contains('"organize_status":"done"'),
    );

    // 已处理 → 重新整理（回到待整理，清掉 processed_at，避免旧数据推导成 done）
    await _chooseInboxAction(tester, 'p1', '重新整理');
    expect(_row(state, 'p1')['organize_status'], 'pending');
    expect(_row(state, 'p1')['processed_at'], isNull);
    expect(find.text('待整理 1'), findsOneWidget);
    expect(find.text('处理中 0'), findsOneWidget);
    expect(find.text('已处理 1'), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-d1')), findsNothing);
    _expectBadge('p1', '待整理');
    expect(
      prefs.getString('cache_inbox') ?? '',
      contains('"organize_status":"pending"'),
    );
    expect(
      prefs.getString(kOutboxPrefsKey) ?? '',
      contains('"organize_status":"pending"'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('待整理可直接标记已处理；已处理没有带入入口（不会降级）', (tester) async {
    final state = await _stateWith([
      _inboxItem('p1', '预约体检'),
      _inboxItem('d1', '旧数据已处理', processedAt: '2026-12-21T10:00:00.000Z'),
    ]);
    await _pumpInbox(tester, state);

    // 待整理条目同时提供带入入口（开始带入即处理中）与显式「标记已处理」。
    expect(find.byTooltip('带入记账或解析行程'), findsOneWidget);
    await _chooseInboxAction(tester, 'p1', '标记已处理');
    expect(_row(state, 'p1')['organize_status'], 'done');
    expect(_row(state, 'p1')['processed_at'], isNotNull);
    expect(find.text('已处理 2'), findsOneWidget);
    expect(find.text('待整理 0'), findsOneWidget);

    // 已处理条目只保留「重新整理」，不再出现开始带入的入口。
    expect(find.byTooltip('带入记账或解析行程'), findsNothing);
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    expect(find.byTooltip('整理状态'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开「带入记账」前先标记处理中；取消对话框不会自动变成已处理', (tester) async {
    final state = await _stateWith([_inboxItem('i1', '午饭 25 元')]);
    await _pumpInbox(tester, state);
    expect(find.text('待整理 1'), findsOneWidget);

    await tester.tap(find.byTooltip('带入记账或解析行程'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('带入记账'));
    await tester.pumpAndSettle();

    // 一进入带入流程就持久化为处理中；此时还没有完成任何转换。
    expect(_row(state, 'i1')['organize_status'], 'processing');
    expect(_row(state, 'i1')['processed_at'], isNull);
    expect(find.text('处理中 1'), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-i1')), findsOneWidget);
    _expectBadge('i1', '处理中');

    // 预填记账对话框确实已打开；取消后仍停留在处理中，不能自动完成。
    expect(find.text('取消'), findsWidgets);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(_row(state, 'i1')['organize_status'], 'processing');
    expect(_row(state, 'i1')['processed_at'], isNull);
    expect(find.byKey(const ValueKey('inbox-item-i1')), findsOneWidget);
    _expectBadge('i1', '处理中');

    // 用户明确完成后才进入已处理。
    await _chooseInboxAction(tester, 'i1', '完成整理');
    expect(_row(state, 'i1')['organize_status'], 'done');
    expect(_row(state, 'i1')['processed_at'], isNotNull);
    expect(find.text('已处理 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('待整理为空：上下文空态说明处理中含义，可看处理中，也可继续记入收集箱', (tester) async {
    final state = await _stateWith([
      _inboxItem('r1', '正在整理', organizeStatus: 'processing'),
    ]);
    await _pumpInbox(tester, state);

    // 没有待整理、只有处理中 → 默认展示处理中。
    expect(find.byKey(const ValueKey('inbox-item-r1')), findsOneWidget);
    expect(find.text('待整理 0'), findsOneWidget);
    expect(find.text('处理中 1'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('inbox-filter-pending')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('inbox-filter-empty-pending')),
      findsOneWidget,
    );
    expect(find.text('待整理已清空'), findsOneWidget);
    expect(find.textContaining('处理中'), findsWidgets);
    expect(find.text('记入收集箱'), findsWidgets);
    expect(
      find.byKey(const ValueKey('inbox-filter-empty-action')),
      findsOneWidget,
    );
    expect(find.text('看看处理中 1'), findsOneWidget);

    // 主操作「记入收集箱」真的能打开记入对话框。
    await tester.tap(find.byKey(const ValueKey('inbox-filter-empty-action')));
    await tester.pumpAndSettle();
    expect(find.text('记入收集箱（支持文字 / 链接 / 图片）'), findsOneWidget);
    // 记入收集箱是底部弹层（按钮为「存入」），点遮罩关闭即可。
    await tester.tapAt(const Offset(12, 12));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('inbox-filter-empty-pending')),
      findsOneWidget,
    );

    // 次级入口跳到「处理中」继续整理。
    await tester.tap(
      find.byKey(const ValueKey('inbox-filter-empty-secondary')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inbox-item-r1')), findsOneWidget);
    expect(find.text('处理中 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('处理中为空：主操作回到待整理', (tester) async {
    final state = await _stateWith([_inboxItem('p1', '还没开始')]);
    await _pumpInbox(tester, state);

    await tester.tap(find.byKey(const ValueKey('inbox-filter-processing')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('inbox-filter-empty-processing')),
      findsOneWidget,
    );
    expect(find.text('没有处理中的条目'), findsOneWidget);
    expect(find.textContaining('开始整理'), findsWidgets);
    expect(
      find.byKey(const ValueKey('inbox-filter-empty-secondary')),
      findsNothing,
    );

    await tester.tap(find.byKey(const ValueKey('inbox-filter-empty-action')));
    await tester.pumpAndSettle();
    expect(find.text('待整理 1'), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已处理为空：只有处理中时，主操作指向处理中', (tester) async {
    final state = await _stateWith([
      _inboxItem('r1', '正在整理', organizeStatus: 'processing'),
    ]);
    await _pumpInbox(tester, state);

    await tester.tap(find.byKey(const ValueKey('inbox-filter-done')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('inbox-filter-empty-done')),
      findsOneWidget,
    );
    expect(find.text('还没有已处理的条目'), findsOneWidget);
    expect(find.textContaining('转待办、转目标或标记已处理'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('inbox-filter-empty-action')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inbox-item-r1')), findsOneWidget);
    expect(find.text('处理中 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已处理为空：有待整理时，主操作回到待整理', (tester) async {
    final state = await _stateWith([_inboxItem('p1', '还没开始')]);
    await _pumpInbox(tester, state);

    await tester.tap(find.byKey(const ValueKey('inbox-filter-done')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('inbox-filter-empty-done')),
      findsOneWidget,
    );
    expect(find.text('还没有已处理的条目'), findsOneWidget);
    expect(find.text('待整理 1'), findsOneWidget);
    expect(find.text('处理中 0'), findsOneWidget);
    expect(find.text('已处理 0'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('inbox-filter-empty-action')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inbox-item-p1')), findsOneWidget);
    expect(find.text('待整理 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
