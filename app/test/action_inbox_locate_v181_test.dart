// F2 分享入箱「查看」定位回归：
// - 默认筛选直接定位；
// - 用户停留在已处理/处理中筛选、或目标本身就在非默认桶时仍可定位；
// - 长列表尾部懒构建条目可被逐屏滚到并高亮；
// - 重复信号/新条目/同一条重复点击仍可再次定位；
// - 条目缺失、被删除后给出通用“该条已不存在”，清掉高亮且不显示旧原文。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<AppState> _freshState() async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState();
  state.apiKey = 'test-key';
  return state;
}

Map<String, dynamic> _item(
  String id,
  String content, {
  String status = 'pending',
}) => {
  'id': id,
  'content': content,
  'source': 'share',
  'kind': 'text',
  'organize_status': status,
  if (status == 'done') 'processed_at': '2026-12-20T08:00:00.000Z',
};

void _usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
}

Future<void> _pumpAction(
  WidgetTester tester,
  AppState state, {
  required int signal,
  String? highlightId,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: ActionPage(
        state: state,
        initialTab: 3,
        highlightId: highlightId,
        inboxOpenSignal: signal,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('默认筛选（待整理）直达并高亮目标；其它桶不混入', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    state.inbox = [
      _item('done-1', '已处理内容', status: 'done'),
      _item('proc-1', '处理中内容', status: 'processing'),
      _item('pending-1', '默认筛选定位条目'),
    ];
    _usePhoneViewport(tester);

    await _pumpAction(tester, state, signal: 1, highlightId: 'pending-1');
    expect(tester.takeException(), isNull);
    expect(find.text('默认筛选定位条目'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('action-highlight-pending-1')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inbox-item-done-1')), findsNothing);
    expect(find.byKey(const ValueKey('inbox-item-proc-1')), findsNothing);
  });

  testWidgets('筛选=已处理/处理中时新分享仍能定位，并清掉旧筛选', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    state.inbox = [
      _item('done-1', '已处理内容', status: 'done'),
      _item('proc-1', '处理中内容', status: 'processing'),
      _item('pending-old', '旧待整理'),
    ];
    _usePhoneViewport(tester);
    await _pumpAction(tester, state, signal: 0);
    expect(
      find.byKey(const ValueKey('inbox-item-pending-old')),
      findsOneWidget,
    );

    // 用户手动切到「已处理」。
    await tester.tap(find.byKey(const ValueKey('inbox-filter-done')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inbox-item-done-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-pending-old')), findsNothing);

    // 分享保存新条目 → 查看：必须清掉已处理筛选并定位新条目。
    state.inbox = [_item('share-new', '新分享的待整理内容'), ...state.inbox];
    await _pumpAction(tester, state, signal: 1, highlightId: 'share-new');
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('inbox-item-share-new')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('action-highlight-share-new')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inbox-item-done-1')), findsNothing);

    // 用户手动切到「处理中」。
    await tester.tap(find.byKey(const ValueKey('inbox-filter-processing')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inbox-item-proc-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-share-new')), findsNothing);

    state.inbox = [_item('share-new-2', '第二条新分享'), ...state.inbox];
    await _pumpAction(tester, state, signal: 2, highlightId: 'share-new-2');
    expect(
      find.byKey(const ValueKey('action-highlight-share-new-2')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inbox-item-proc-1')), findsNothing);

    // 目标本身在已处理桶：即使当前是待整理筛选，也自动回到目标桶。
    await tester.tap(find.byKey(const ValueKey('inbox-filter-pending')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('inbox-item-share-new-2')),
      findsOneWidget,
    );
    await _pumpAction(tester, state, signal: 3, highlightId: 'done-1');
    expect(
      find.byKey(const ValueKey('action-highlight-done-1')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inbox-item-done-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-share-new-2')), findsNothing);

    // 目标本身在处理中桶。
    await _pumpAction(tester, state, signal: 4, highlightId: 'proc-1');
    expect(
      find.byKey(const ValueKey('action-highlight-proc-1')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inbox-item-proc-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-item-done-1')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长列表尾部懒构建条目：逐屏滚动直到构建并确保在视口内', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    state.inbox = [
      for (var i = 0; i < 32; i++)
        _item('loc-$i', '长列表条目 $i ${'补充说明。' * (i % 5)}'),
    ];
    _usePhoneViewport(tester);
    await _pumpAction(tester, state, signal: 0);
    expect(find.byKey(const ValueKey('inbox-item-loc-31')), findsNothing);

    await _pumpAction(tester, state, signal: 1, highlightId: 'loc-31');
    expect(tester.takeException(), isNull);
    final itemFinder = find.byKey(const ValueKey('inbox-item-loc-31'));
    expect(itemFinder, findsOneWidget);
    expect(
      find.byKey(const ValueKey('action-highlight-loc-31')),
      findsOneWidget,
    );
    final list = tester.widget<ListView>(find.byKey(const Key('inbox-list')));
    expect(list.controller, isNotNull);
    expect(list.controller!.offset, greaterThan(0));
    final rect = tester.getRect(itemFinder);
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.bottom, lessThanOrEqualTo(800));
  });

  testWidgets('重复信号/新条目/同一条再次查看：每次都能重新定位并高亮', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    state.inbox = [for (var i = 0; i < 28; i++) _item('rep-$i', '重复信号条目 $i')];
    _usePhoneViewport(tester);
    await _pumpAction(tester, state, signal: 0);

    // 第一次定位尾部。
    await _pumpAction(tester, state, signal: 1, highlightId: 'rep-27');
    expect(
      find.byKey(const ValueKey('action-highlight-rep-27')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<ListView>(find.byKey(const Key('inbox-list')))
          .controller!
          .offset,
      greaterThan(0),
    );

    // 新条目落在列表顶部：必须从旧位置重新滚回顶部并高亮新条目。
    state.inbox = [_item('rep-new', '新保存的条目'), ...state.inbox];
    await _pumpAction(tester, state, signal: 2, highlightId: 'rep-new');
    expect(
      find.byKey(const ValueKey('action-highlight-rep-new')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('action-highlight-rep-27')), findsNothing);
    final newRect = tester.getRect(
      find.byKey(const ValueKey('action-highlight-rep-new')),
    );
    expect(newRect.top, greaterThanOrEqualTo(0));
    expect(newRect.bottom, lessThanOrEqualTo(800));

    // 切去待办再点同一「查看」（同一条目，仅 signal 递增）：仍能切回收件箱并再次高亮。
    await tester.tap(find.text('待办').last);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('action-highlight-rep-new')),
      findsNothing,
    );
    await _pumpAction(tester, state, signal: 3, highlightId: 'rep-new');
    expect(
      find.byKey(const ValueKey('action-highlight-rep-new')),
      findsOneWidget,
    );

    // 再保存一条放在尾部：从顶部开始的旧位置重新逐屏滚到新尾部。
    state.inbox = [...state.inbox, _item('rep-tail', '再次保存的尾部条目')];
    await _pumpAction(tester, state, signal: 4, highlightId: 'rep-tail');
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('action-highlight-rep-tail')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('action-highlight-rep-new')),
      findsNothing,
    );
    final tailRect = tester.getRect(
      find.byKey(const ValueKey('inbox-item-rep-tail')),
    );
    expect(tailRect.top, greaterThanOrEqualTo(0));
    expect(tailRect.bottom, lessThanOrEqualTo(800));
  });

  testWidgets('条目被删除后提示通用“该条已不存在”，清掉高亮/旧原文且不悬挂', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    state.inbox = [_item('gone', '已删除的旧原文，不应再显示'), _item('keep', '仍然存在的条目')];
    _usePhoneViewport(tester);

    await _pumpAction(tester, state, signal: 1, highlightId: 'gone');
    expect(find.byKey(const ValueKey('action-highlight-gone')), findsOneWidget);
    expect(find.text('已删除的旧原文，不应再显示'), findsOneWidget);

    // 数据刷新后条目已不存在（删除/换号失效）：清理高亮并给通用提示。
    state.inbox = [_item('keep', '仍然存在的条目'), _item('other', '换号后的新条目')];
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('该条已不存在'), findsOneWidget);
    expect(find.text('已删除的旧原文，不应再显示'), findsNothing);
    expect(find.byKey(const ValueKey('action-highlight-gone')), findsNothing);
    expect(find.byKey(const ValueKey('inbox-item-keep')), findsOneWidget);

    // 让提示条到点消失，确认不会因定时器/滚动调度挂起。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('该条已不存在'), findsNothing);

    // 信号直接指向从未存在的 id：同样只给通用提示，不显示任何“旧原文”。
    state.inbox = [_item('fresh', '新保存的条目'), ...state.inbox];
    await _pumpAction(tester, state, signal: 2, highlightId: 'missing-id');
    expect(tester.takeException(), isNull);
    expect(find.text('该条已不存在'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('action-highlight-missing-id')),
      findsNothing,
    );
    expect(find.text('已删除的旧原文，不应再显示'), findsNothing);
    expect(find.text('新保存的条目'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // 后续有效条目仍可继续定位高亮（缺失提示没有卡死后续信号）。
    state.inbox = [_item('after', '恢复后的新条目'), ...state.inbox];
    await _pumpAction(tester, state, signal: 3, highlightId: 'after');
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('action-highlight-after')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('inbox-item-after')), findsOneWidget);
    expect(find.text('该条已不存在'), findsNothing);
  });
}
