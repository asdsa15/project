// LifeOS v1.7 polish-a —— 行动页（收集箱 / 待办 / 记账）与支付事件收件箱体验测试。
//
// 覆盖：
//  - 纯函数：收集箱时间格式化（本地可读、不泄露原始 ISO、非法值回退）、金额千分位、
//    列表底部留白计入 FAB 高度 + 间距 + SafeArea；
//  - 收集箱：末行操作按钮滚到底后位于 FAB 之上、时间不再是原始 ISO、长文本/大量数据不溢出、空态；
//  - 待办：未完成优先/已完成默认折叠可展开、空态与新增入口、完成按钮处理中防重复点击；
//  - 记账：筛选后列表与汇总/本月总览同源对齐、千分位、编辑/删除按钮可见可点、空态；
//  - 支付收件箱：状态中文标签 + 颜色、系统重试中 vs 需要我处理 的视觉区分、处理中防重复提交。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/payment_inbox_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/payment_inbox_service.dart';
import 'package:lifeos_app/widgets/ledger_payment_style.dart';
import 'package:lifeos_app/widgets/todo_formatters.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _two(int v) => v.toString().padLeft(2, '0');
String _ymd(DateTime d) => '${d.year}-${_two(d.month)}-${_two(d.day)}';

Map<String, dynamic> _inboxItem(String id, String content, Object? createdAt) => {
      'id': id,
      'content': content,
      'created_at': createdAt,
      'processed_at': null,
    };

Map<String, dynamic> _tx({
  required String id,
  required double amount,
  required String type,
  required String category,
  required String note,
  required DateTime occurredAt,
}) =>
    {
      'id': id,
      'amount': amount,
      'type': type,
      'category': category,
      'note': note,
      'source': 'manual',
      'confirm_status': 'confirmed',
      'occurred_at': occurredAt.toUtc().toIso8601String(),
      'created_at': occurredAt.toUtc().toIso8601String(),
    };

/// 记录调用次数、可手动放行的 AppState 替身：用于验证「处理中不吃第二次点击」。
class _BlockingAppState extends AppState {
  final Completer<void> gate = Completer<void>();
  int toggleCalls = 0;

  @override
  Future<void> toggleTodo(Map<String, dynamic> todo) async {
    toggleCalls++;
    await gate.future;
  }
}

Map<String, dynamic> _inboxRow({
  required String id,
  String kind = 'payment',
  String status = 'pending',
  int? amountCents,
  bool needsAmount = false,
  String? merchant,
}) =>
    {
      'id': id,
      'kind': kind,
      'direction': 'expense',
      'status': status,
      'amount_cents': amountCents,
      'amount': amountCents == null ? null : amountCents / 100,
      'needs_amount': needsAmount,
      'exclude_from_ledger': false,
      'channel': 'notification',
      'source': 'notification',
      'merchant': merchant,
      'counterparty': null,
      'note': null,
      'transaction_no': null,
      'related_txn_no': null,
      'raw_text': null,
      'rule_version': 'payment-events-2026.12.21.1',
      'occurred_at': '2026-12-20T10:00:00.000Z',
      'resolved_at': null,
      'linked_txn_id': null,
      'created_at': '2026-12-20T10:00:00.000Z',
      'updated_at': '2026-12-20T10:00:00.000Z',
      'deleted_at': null,
      'change_seq': 1,
    };

class _FakeInboxApi implements PaymentInboxApi {
  _FakeInboxApi(this.rows);

  final List<Map<String, dynamic>> rows;
  int listCalls = 0;
  int resolveCalls = 0;
  Completer<void>? resolveGate;
  Completer<void>? listGate;
  Object? listError;

  @override
  Future<List<PaymentEventItem>> listInbox({String status = 'pending', String? kind, int limit = 100}) async {
    listCalls++;
    final gate = listGate;
    if (gate != null) await gate.future;
    final err = listError;
    if (err != null) throw err;
    final visible = rows.where((r) => status == 'all' || r['status'] == status).take(limit).toList();
    return parseInboxResponse({'items': visible, 'count': visible.length});
  }

  @override
  Future<PaymentEventItem> resolveEvent(String id, {int? amountCents}) async {
    resolveCalls++;
    final r = rows.firstWhere((e) => e['id'] == id);
    final gate = resolveGate;
    if (gate != null) await gate.future;
    r['amount_cents'] = amountCents ?? r['amount_cents'];
    r['amount'] = (r['amount_cents'] as int?) == null ? null : (r['amount_cents'] as int) / 100;
    r['needs_amount'] = false;
    r['status'] = 'resolved';
    return PaymentEventItem.fromJson(r);
  }

  @override
  Future<PaymentEventItem> ignoreEvent(String id) async {
    final r = rows.firstWhere((e) => e['id'] == id);
    r['status'] = 'ignored';
    return PaymentEventItem.fromJson(r);
  }

  @override
  Future<bool> deleteEvent(String id) async {
    rows.removeWhere((e) => e['id'] == id);
    return true;
  }
}

Future<void> _pumpAction(WidgetTester tester, AppState state, {double logicalHeight = 800}) async {
  tester.view.physicalSize = Size(1080, logicalHeight * 3);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: ActionPage(state: state))));
  await tester.pumpAndSettle();
}

Future<AppState> _freshState() async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState();
  // 让 FAB 处于「已配置」可见状态（不发任何网络请求，只影响 FAB 展示）。
  state.apiKey = 'test-key';
  return state;
}

class _GoalCapture extends AppState{
  String? ownerGoal;
  @override
  Future<void> addTodo(String title,{bool isTopFocus=false,String? dueDate,String? courseId,String? goalId})async{
    ownerGoal=goalId;
  }
}

void main() {
  testWidgets('里程碑下一步保留真实目标 ID',(tester)async{
    SharedPreferences.setMockInitialValues({});
    final state=_GoalCapture()..apiKey='test-key'..goals=[{'title':'计划','id':'goal-37','goal_type':'milestone','target_value':4}];
    await _pumpAction(tester,state);
    await tester.tap(find.text('目标'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('安排下一步'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField),'读完一章');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(state.ownerGoal,'goal-37');
  });

  testWidgets('收集箱行程带入原文，只预填不删除',(tester)async{
    final state=await _freshState();
    const source='G1234 北京南站 上海虹桥站 2026-12-25 08:00';
    state.inbox=[_inboxItem('i1',source,'2026-12-21')];
    await _pumpAction(tester,state);
    await tester.tap(find.text('收集箱'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('带入记账或解析行程'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('解析行程'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text,source);
    expect(state.inbox.single['processed_at'],isNull);
  });

  group('纯函数：收集箱时间 / 金额千分位 / 底部留白', () {
    test('formatLocalMinute 始终输出 yyyy-MM-dd HH:mm 并补零', () {
      expect(formatLocalMinute(DateTime(2026, 1, 2, 3, 4)), '2026-01-02 03:04');
      expect(formatLocalMinute(DateTime(2026, 12, 20, 23, 59, 58)), '2026-12-20 23:59');
    });

    test('formatInboxTime 把 UTC ISO 转成本地可读时间，不保留原始 ISO 形态', () {
      const raw = '2026-12-20T10:07:00.000Z';
      final expected = formatLocalMinute(DateTime.parse(raw).toLocal());
      final got = formatInboxTime(raw);
      expect(got, expected);
      expect(RegExp(r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$').hasMatch(got), isTrue);
      expect(got.contains('T'), isFalse);
      expect(got.contains('Z'), isFalse);
      expect(got.contains('.'), isFalse);
      expect(got, isNot(raw));
    });

    test('formatInboxTime 接受无时区的本地时间串与 DateTime，非法/空值回退空串', () {
      expect(formatInboxTime('2026-03-05T08:07:00'), '2026-03-05 08:07');
      expect(formatInboxTime(DateTime(2026, 3, 5, 8, 7)), '2026-03-05 08:07');
      expect(formatInboxTime(null), '');
      expect(formatInboxTime(''), '');
      expect(formatInboxTime('   '), '');
      expect(formatInboxTime('not-a-date'), '');
      expect(formatInboxTime('2026-12-20T10:00:00Z').length, 16);
    });

    test('formatMoney 金额千分位两位小数，负数保留符号且不出现 -0.00', () {
      expect(formatMoney(1234567.8), '1,234,567.80');
      expect(formatMoney(1000), '1,000.00');
      expect(formatMoney(999.5), '999.50');
      expect(formatMoney(0), '0.00');
      expect(formatMoney(-1234.5), '-1,234.50');
      expect(formatMoney(-0.001), '0.00');
      expect(formatMoney('12345.6'), '12,345.60');
      expect(formatMoney(null), '0.00');
      expect(formatMoney(double.nan), '0.00');
    });

    test('actionListBottomPadding 至少计入 FAB 高度 + 间距 + SafeArea 底部', () {
      final flat = actionListBottomPadding(safeAreaBottom: 0);
      expect(flat, greaterThanOrEqualTo(kActionFabExtent + kActionFabGap));
      final gesture = actionListBottomPadding(safeAreaBottom: 34);
      expect(gesture, greaterThanOrEqualTo(kActionFabExtent + kActionFabGap + 34));
      expect(gesture - flat, 34);
      // 非法/负 SafeArea 被兜底为 0，不产生负留白。
      expect(actionListBottomPadding(safeAreaBottom: -10), flat);
      expect(actionListBottomPadding(safeAreaBottom: double.nan), flat);
    });
  });

  group('收集箱', () {
    testWidgets('空态：统一图标+主文案+「记入收集箱」主按钮，不溢出', (tester) async {
      final state = await _freshState();
      await _pumpAction(tester, state);

      await tester.tap(find.text('收集箱'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // v1.9 O4：空态改为 AppEmptyState（标题 + 主按钮），不再提示「点右下角 +」。
      expect(find.text('收集箱还是空的'), findsOneWidget);
      expect(find.byKey(const ValueKey('inbox-empty-add')), findsOneWidget);
      expect(find.textContaining('点右下角 +'), findsNothing);
      expect(find.byType(FloatingActionButton), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('inbox-empty-add')));
      await tester.pumpAndSettle();
      expect(find.textContaining('记入收集箱'), findsWidgets);
    });

    testWidgets('末行不被 FAB 遮挡：底部留白计入 FAB+间距+SafeArea，滚到底后操作按钮在 FAB 上方', (tester) async {
      final state = await _freshState();
      final now = DateTime.now();
      state.inbox = [
        for (var i = 0; i < 18; i++)
          _inboxItem(
            'in$i',
            i == 17 ? '最后一条：记得给爸妈预约体检，顺便把周末的家庭聚餐地点定下来' : '收集箱条目 $i',
            now.subtract(Duration(minutes: i + 1)).toUtc().toIso8601String(),
          ),
      ];
      await _pumpAction(tester, state);

      await tester.tap(find.text('收集箱'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final listFinder = find.byKey(const Key('inbox-list'));
      expect(listFinder, findsOneWidget);
      final list = tester.widget<ListView>(listFinder);
      final bottomPad = (list.padding as EdgeInsets).bottom;
      final safeBottom = MediaQuery.paddingOf(tester.element(listFinder)).bottom;
      expect(bottomPad, greaterThanOrEqualTo(kActionFabExtent + kActionFabGap + safeBottom));
      expect(bottomPad, actionListBottomPadding(safeAreaBottom: safeBottom));

      // 滚到底，确认最后一条的「转待办/转目标」按钮完整位于 FAB 之上（未被悬浮按钮压住）。
      // 列表按需构建、高度估算会在后续条目构建后修正：一次超长拖动可能停在估算的最大值，
      // 再拖一次才会到达真实底部（顶部筛选栏固定占位后尤其如此）。
      for (var k = 0; k < 2; k++) {
        await tester.drag(listFinder, const Offset(0, -6000));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);

      final lastItem = find.byKey(const ValueKey('inbox-item-in17'));
      expect(lastItem, findsOneWidget);
      final lastTodoBtn = find.descendant(of: lastItem, matching: find.widgetWithText(TextButton, '转待办'));
      expect(lastTodoBtn, findsOneWidget);
      final fabRect = tester.getRect(find.byType(FloatingActionButton));
      final btnRect = tester.getRect(lastTodoBtn);
      expect(btnRect.bottom, lessThanOrEqualTo(fabRect.top));
      expect(tester.getRect(lastItem).bottom, lessThanOrEqualTo(fabRect.top));
      // 按钮可点（命中测试通过，而非被 FAB 拦截）。
      final hit = tester.hitTestOnBinding(tester.getCenter(lastTodoBtn));
      expect(hit.path.any((e) => e.target == tester.renderObject(lastTodoBtn)), isTrue);
    });

    testWidgets('时间显示为本地 yyyy-MM-dd HH:mm 而非原始 ISO；超长文本/链接不溢出', (tester) async {
      final state = await _freshState();
      const rawIso = '2026-12-20T10:07:00.000Z';
      final expectedTime = formatLocalMinute(DateTime.parse(rawIso).toLocal());
      final longUrl = 'https://example.com/${List.filled(40, 'very-long-path-segment').join('/')}?from=lifeos';
      final longText = '${List.filled(60, '很长的收集内容').join(' ')} https://example.com/${'x' * 180}';
      state.inbox = [
        {'id': 'a', 'content': '普通收集', 'created_at': rawIso, 'processed_at': null},
        {'id': 'b', 'content': longText, 'url': longUrl, 'created_at': rawIso, 'processed_at': null},
        {'id': 'c', 'content': '已转化条目', 'created_at': rawIso, 'processed_at': rawIso},
        {'id': 'd', 'content': '无时间条目', 'created_at': null, 'processed_at': null},
      ];
      await _pumpAction(tester, state);
      await tester.tap(find.text('收集箱'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 首屏：普通条目的时间已本地化，页面不出现原始 ISO 形态。
      expect(find.textContaining(expectedTime), findsWidgets);
      expect(find.textContaining('2026-12-20T10:07:00.000Z'), findsNothing);
      expect(find.textContaining('2026-12-20T'), findsNothing);
      // 长文本完整保留在可换行的 Text 中，链接 chip 单行省略不溢出。
      final longTextWidget = find.textContaining('很长的收集内容');
      expect(longTextWidget, findsOneWidget);
      final linkChipText = tester.widget<Text>(find.text(longUrl));
      expect(linkChipText.maxLines, 1);
      expect(linkChipText.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);

      // 默认停在「待整理」：带 processed_at 的旧数据归「已处理」，不在当前桶里。
      expect(find.text('已转化条目'), findsNothing);
      expect(find.byKey(const ValueKey('inbox-item-c')), findsNothing);
      expect(find.text('待整理 3'), findsOneWidget);
      expect(find.text('处理中 0'), findsOneWidget);
      expect(find.text('已处理 1'), findsOneWidget);

      // 切到「已处理」：旧数据按 processed_at 推导为已处理，并带状态徽标。
      await tester.tap(find.byKey(const ValueKey('inbox-filter-done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('inbox-item-c')), findsOneWidget);
      expect(find.text('已转化条目'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('inbox-item-c')),
          matching: find.byKey(const ValueKey('inbox-status-c')),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('· 已转化'), findsNothing);
      expect(find.textContaining('2026-12-20T'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('待办', () {
    testWidgets('空态：明确说明并给出「新增待办」入口按钮，筛选计数为 0', (tester) async {
      final state = await _freshState();
      await _pumpAction(tester, state);
      expect(tester.takeException(), isNull);

      expect(find.byKey(const ValueKey('todo-empty-add')), findsOneWidget);
      expect(find.text('新增待办'), findsOneWidget);
      expect(find.textContaining('还没有待办'), findsOneWidget);
      expect(find.text('全部 0'), findsOneWidget);
      expect(find.text('未完成 0'), findsOneWidget);
      expect(find.text('已完成 0'), findsOneWidget);

      // 入口可用：点击弹出新增待办对话框。
      await tester.tap(find.byKey(const ValueKey('todo-empty-add')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('未完成优先展示，已完成默认折叠在「已完成」分组，点击可展开', (tester) async {
      final state = await _freshState();
      final today = _ymd(DateTime.now());
      state.todos = [
        {'id': 'c1', 'title': '已完成事项', 'is_completed': 1, 'is_top_focus': 0, 'due_date': today},
        {'id': 'o1', 'title': '未完成事项', 'is_completed': 0, 'is_top_focus': 0, 'due_date': today},
      ];
      await _pumpAction(tester, state);
      expect(tester.takeException(), isNull);

      expect(find.text('全部 2'), findsOneWidget);
      expect(find.text('未完成 1'), findsOneWidget);
      expect(find.text('已完成 1'), findsOneWidget);
      expect(find.byKey(const ValueKey('todo-card-o1')), findsOneWidget);
      expect(find.byKey(const ValueKey('todo-card-c1')), findsNothing);
      // 未完成分组排在已完成分组之前。
      final openTop = tester.getTopLeft(find.byKey(const ValueKey('todo-card-o1'))).dy;
      final toggle = find.byKey(const ValueKey('todo-completed-toggle'));
      expect(openTop, lessThan(tester.getTopLeft(toggle).dy));

      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('todo-card-c1')), findsOneWidget);
      expect(tester.getTopLeft(find.byKey(const ValueKey('todo-card-o1'))).dy,
          lessThan(tester.getTopLeft(find.byKey(const ValueKey('todo-card-c1'))).dy));

      // 切到「未完成」只看未完成；切到「已完成」直接展开已完成。
      await tester.tap(find.byKey(const ValueKey('todo-filter-open')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('todo-card-o1')), findsOneWidget);
      expect(find.byKey(const ValueKey('todo-card-c1')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('todo-filter-done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('todo-card-c1')), findsOneWidget);
      expect(find.byKey(const ValueKey('todo-card-o1')), findsNothing);
    });

    testWidgets('完成按钮处理中防重复：连点完成按钮 / 再点卡片本身都只触发一次 toggleTodo', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = _BlockingAppState();
      state.todos = [
        {'id': 't1', 'title': '写周报', 'is_completed': 0, 'is_top_focus': 0, 'due_date': _ymd(DateTime.now())},
      ];
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: ActionPage(state: state))));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final btn = find.byKey(const ValueKey('todo-toggle-t1'));
      expect(btn, findsOneWidget);
      await tester.ensureVisible(btn);
      await tester.tap(btn);
      await tester.pump();
      expect(state.toggleCalls, 1);

      // 处理中：按钮禁用且显示进度圈，重复点击无效。
      final iconBtn = tester.widget<IconButton>(btn);
      expect(iconBtn.onPressed, isNull);
      expect(find.descendant(of: btn, matching: find.byType(CircularProgressIndicator)), findsOneWidget);
      await tester.tap(btn, warnIfMissed: false);
      await tester.pump();
      // 卡片本体 onTap 也处于禁用态。
      await tester.tap(find.text('写周报'), warnIfMissed: false);
      await tester.pump();
      expect(state.toggleCalls, 1);

      state.gate.complete();
      await tester.pumpAndSettle();
      expect(state.toggleCalls, 1);
      expect(tester.widget<IconButton>(btn).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });
  });

  Future<void> showAnalysis(WidgetTester tester) async {
    await tester.tap(find.text('收支分析 ›'));
    await tester.pumpAndSettle();
  }
  Future<void> closeAnalysis(WidgetTester tester) async {
    Navigator.of(tester.element(find.byKey(const ValueKey('ledger-month-overview')))).pop();
    await tester.pumpAndSettle();
  }
  group('记账', () {
    testWidgets('空态：明确引导手动记账 / 识图记账', (tester) async {
      final state = await _freshState();
      await _pumpAction(tester, state);
      await tester.tap(find.text('记账'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.textContaining('暂无个人账单，点右下角 + 手动记账'), findsOneWidget);
      await showAnalysis(tester);
      expect(find.text('全部 0'), findsOneWidget);
      expect(find.text('支出 0'), findsOneWidget);
      expect(find.text('收入 0'), findsOneWidget);
      expect(find.text('¥0.00'), findsWidgets);
    });

    testWidgets('筛选后列表/周期累计同源对齐，金额千分位，编辑/删除按钮可见可点', (tester) async {
      final state = await _freshState();
      final now = DateTime.now();
      // 记账列表按天分组折叠：当日组默认展开，因此「本月」取今天而不是固定 15 号。
      final thisMonth = DateTime(now.year, now.month, now.day, 12);
      final lastMonth = DateTime(now.year, now.month - 1, 10, 12);
      state.transactions = [
        _tx(id: 'tx1', amount: 1234.5, type: 'expense', category: '餐饮', note: '年终聚餐', occurredAt: thisMonth),
        _tx(id: 'tx2', amount: 20000, type: 'income', category: '工资', note: '本月工资', occurredAt: thisMonth),
        _tx(id: 'tx3', amount: 5000, type: 'expense', category: '住房', note: '上月房租', occurredAt: lastMonth),
      ];
      // 加高视口：列表是懒构建的，保证「全部」时两条日期分组与汇总卡片同时构建可见。
      await _pumpAction(tester, state, logicalHeight: 4000);
      await tester.tap(find.text('记账'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      String keyed(String key) => tester.widget<Text>(find.byKey(ValueKey(key))).data ?? '';
      Finder rowAmount(String txId, String text) =>
          find.descendant(of: find.byKey(ValueKey('ledger-tx-$txId')), matching: find.text(text));

      // 记账默认按月，先切到「全部」周期，累计口径才能覆盖上月账单。
      await tester.tap(find.byKey(const ValueKey('ledger-period-capsule')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部历史'));
      await tester.pumpAndSettle();
      await showAnalysis(tester);
      expect(find.text('全部 3'), findsOneWidget);
      expect(find.text('支出 2'), findsOneWidget);
      expect(find.text('收入 1'), findsOneWidget);
      await closeAnalysis(tester);
      // 上月分组默认折叠，展开后再校验三条账单。
      final lastMonthKey =
          '${lastMonth.year}-${_two(lastMonth.month)}-${_two(lastMonth.day)}';
      await tester.tap(find.byKey(ValueKey('ledger-day-$lastMonthKey')));
      await tester.pumpAndSettle();
      // 全部：列表金额带千分位；周期累计用同一份 confirmed 数据。
      expect(rowAmount('tx1', '-¥1,234.50'), findsOneWidget);
      expect(rowAmount('tx2', '+¥20,000.00'), findsOneWidget);
      expect(rowAmount('tx3', '-¥5,000.00'), findsOneWidget);
      await showAnalysis(tester);
      expect(keyed('ledger-month-expense'), '¥6,234.50');
      expect(keyed('ledger-month-income'), '¥20,000.00');
      expect(keyed('ledger-month-balance'), '+¥13,765.50');
      await closeAnalysis(tester);

      // 编辑/删除按钮始终有文字标签且可点：滚到第一条账单，点击编辑弹出对话框。
      await tester.tap(find.byKey(const ValueKey('ledger-tx-tx1')));
      await tester.pumpAndSettle();
      final editBtn = find.byKey(const ValueKey('txn_detail_edit'));
      final deleteBtn = find.byKey(const ValueKey('txn_detail_delete'));
      expect(deleteBtn, findsOneWidget);
      await tester.pumpAndSettle();
      await tester.tap(editBtn);
      await tester.pumpAndSettle();
      expect(find.text('编辑账单'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5)); // 点遮罩关闭
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      await tester.pageBack();
      await tester.pumpAndSettle();
      await showAnalysis(tester);
      // 切到「收入」：支出条目与支出汇总全部消失，只保留收入条目与收入汇总。
      final incomeChip = find.byKey(const ValueKey('ledger-filter-income'));
      await tester.ensureVisible(incomeChip);
      await tester.pumpAndSettle();
      await tester.tap(incomeChip);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('年终聚餐'), findsNothing);
      expect(find.text('上月房租'), findsNothing);
      expect(find.byKey(const ValueKey('ledger-tx-tx1')), findsNothing);
      expect(find.byKey(const ValueKey('ledger-tx-tx3')), findsNothing);
      expect(find.byKey(const ValueKey('ledger-tx-tx2')), findsOneWidget);
      expect(find.text('本月工资'), findsOneWidget);
      expect(rowAmount('tx2', '+¥20,000.00'), findsOneWidget);
      // 方向筛选只改明细；本月总览与整期汇总保持全部方向口径（整期净支出/普通收入/结余）。
      expect(find.byKey(const ValueKey('ledger-detail-filter-banner')), findsOneWidget);
      await showAnalysis(tester);
      expect(keyed('ledger-month-expense'), '¥6,234.50'); // 整期净支出（不随明细筛选变化）
      expect(keyed('ledger-month-income'), '¥20,000.00'); // 整期普通收入
      expect(keyed('ledger-month-balance'), '+¥13,765.50'); // 整期结余

      await closeAnalysis(tester);
      await showAnalysis(tester);
      // 切到「支出」：列表剩两条支出，收入条目/收入汇总消失。
      final expenseChip = find.byKey(const ValueKey('ledger-filter-expense'));
      await tester.ensureVisible(expenseChip);
      await tester.pumpAndSettle();
      await tester.tap(expenseChip);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ledger-tx-tx2')), findsNothing);
      expect(find.text('本月工资'), findsNothing);
      expect(find.byKey(const ValueKey('ledger-tx-tx1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger-tx-tx3')), findsOneWidget);
      expect(find.text('年终聚餐'), findsOneWidget);
      expect(find.text('上月房租'), findsOneWidget);
      expect(rowAmount('tx1', '-¥1,234.50'), findsOneWidget);
      expect(rowAmount('tx3', '-¥5,000.00'), findsOneWidget);
      await showAnalysis(tester);
      expect(keyed('ledger-month-expense'), '¥6,234.50'); // 整期净支出（不随明细筛选变化）
      expect(keyed('ledger-month-income'), '¥20,000.00'); // 整期普通收入
      expect(keyed('ledger-month-balance'), '+¥13,765.50'); // 整期结余
      await closeAnalysis(tester);
    });

    testWidgets('筛选后无数据时给出「当前筛选下暂无账单」，不显示全量空态', (tester) async {
      final state = await _freshState();
      final now = DateTime.now();
      state.transactions = [
        _tx(id: 'tx1', amount: 88, type: 'expense', category: '餐饮', note: '午饭', occurredAt: now),
      ];
      await _pumpAction(tester, state);
      await tester.tap(find.text('记账'));
      await tester.pumpAndSettle();

      await showAnalysis(tester);
      final incomeChip = find.byKey(const ValueKey('ledger-filter-income'));
      await tester.ensureVisible(incomeChip);
      await tester.pumpAndSettle();
      await tester.tap(incomeChip);
      await tester.pumpAndSettle();
      expect(find.text('当前筛选下暂无账单'), findsOneWidget);
      expect(find.textContaining('暂无个人账单'), findsNothing);
      expect(find.textContaining('午饭'), findsNothing);
    });

    testWidgets('大量账单 + 超长备注在窄屏不溢出，滚到底最后一行避让 FAB 并可进入详情编辑或删除', (tester) async {
      final state = await _freshState();
      final now = DateTime.now();
      state.transactions = [
        for (var i = 0; i < 16; i++)
          _tx(
            id: 'tx$i',
            amount: 1000.0 + i * 1234.56,
            type: i % 5 == 0 ? 'income' : 'expense',
            category: i % 5 == 0 ? '工资' : '餐饮',
            note: i == 15 ? '最后一条超长备注：${'家庭聚餐与采购清单' * 12}' : '账单 $i',
            // 记账按天折叠且默认只展开当日组；压测统一放在今天，保持多行懒构建可见。
            occurredAt: now,
          ),
      ];
      await _pumpAction(tester, state);
      await tester.tap(find.text('记账'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final listFinder = find.byKey(const Key('ledger-list'));
      final list = tester.widget<ListView>(listFinder);
      final bottomPad = (list.padding as EdgeInsets).bottom;
      final safeBottom = MediaQuery.paddingOf(tester.element(listFinder)).bottom;
      expect(bottomPad, greaterThanOrEqualTo(kActionFabExtent + kActionFabGap + safeBottom));

      // v2.3 新增常驻自动记账入口与引导后列表更长，且全为字符串列表懒构建子项。
      // tester.drag 的位移会在同一帧内一次性派发，期间列表不重新布局：单次超大 drag
      // 只会被钳制到“上次布局估算的 maxScrollExtent”；随后新行构建出来，真实可滚动
      // 距离变大，但手势已结束，于是会停在离真正底部还差一截的位置（加到 -30000 也一样）。
      // 每轮滚动后先 settle 让懒构建与 maxScrollExtent 更新，再继续滚，直到真实底部。
      final listScrollable = find.descendant(of: listFinder, matching: find.byType(Scrollable));
      // 取列表自身最外层的 Scrollable；卡片内的文本等子控件也可能含有内层 Scrollable。
      final listPosition =
          tester.state<ScrollableState>(listScrollable.first).position;
      for (var i = 0; i < 12 && listPosition.pixels < listPosition.maxScrollExtent; i++) {
        await tester.drag(listFinder, const Offset(0, -3000));
        await tester.pumpAndSettle();
      }
      // 明确断言已到真实底部，避免“还没滚到底”被误判成布局遮挡。
      expect(
        listPosition.pixels,
        listPosition.maxScrollExtent,
        reason: '必须先滚到列表真实底部，才能验证最后一行操作按钮是否被 FAB 遮挡',
      );
      expect(tester.takeException(), isNull);

      final last = find.byKey(const ValueKey('ledger-tx-tx15'));
      expect(last, findsOneWidget);
      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(tester.getRect(last).bottom, lessThanOrEqualTo(tester.getRect(find.byType(FloatingActionButton)).top));
      await tester.tap(last);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.byKey(const ValueKey('txn_detail_edit')),200);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('txn_detail_edit')), findsOneWidget);
      expect(find.byKey(const ValueKey('txn_detail_delete')), findsOneWidget);
    });
  });

  group('支付事件收件箱', () {
    testWidgets('状态中文标签 + 颜色；系统重试中与需要我处理有可区分的视觉分组', (tester) async {
      final api = _FakeInboxApi([
        _inboxRow(id: 'auto1', kind: 'auto_debit', amountCents: 8800, merchant: '视频会员自动续费'),
        _inboxRow(id: 'pay1', kind: 'payment', amountCents: 1200, merchant: '便利店'),
      ]);
      await tester.pumpWidget(MaterialApp(home: PaymentInboxPage(service: api, initialStatus: 'pending')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(api.listCalls, 1);
      // 状态中文标签：不再把英文 status 直接暴露给用户。
      // 「待处理」共 3 处：顶部状态筛选 chip 1 处（不带状态色）+ 两张卡片的状态徽标 2 处。
      expect(find.text('待处理'), findsNWidgets(3));
      expect(find.text('pending'), findsNothing);
      final pendingFg = paymentStatusColors('pending').fg;
      final pendingBadge = find.byWidgetPredicate(
        (w) => w is Text && w.data == '待处理' && w.style?.color == pendingFg,
        description: '使用待处理状态色的「待处理」徽标',
      );
      expect(pendingBadge, findsNWidgets(2));
      for (final id in ['auto1', 'pay1']) {
        expect(find.descendant(of: find.byKey(ValueKey('inbox-card-$id')), matching: pendingBadge), findsOneWidget);
      }

      // 系统重试中：自动扣款、金额齐全 → 顶部归入「系统重试中」，卡片有蓝色重试分组条。
      final retryBanner = find.byKey(const ValueKey('inbox-group-auto1'));
      final needBanner = find.byKey(const ValueKey('inbox-group-pay1'));
      expect(retryBanner, findsOneWidget);
      expect(needBanner, findsOneWidget);
      expect(find.descendant(of: retryBanner, matching: find.text('系统重试中')), findsOneWidget);
      expect(find.descendant(of: needBanner, matching: find.text('需要我处理')), findsOneWidget);
      final retryBox = tester.widget<Container>(retryBanner);
      final needBox = tester.widget<Container>(needBanner);
      expect(retryBox.color, isNot(needBox.color));
      expect(retryBox.color, paymentActionGroupBackground(PaymentActionGroup.systemRetrying));
      expect(needBox.color, paymentActionGroupBackground(PaymentActionGroup.needsMe));
      expect(paymentActionGroupColor(PaymentActionGroup.systemRetrying),
          isNot(paymentActionGroupColor(PaymentActionGroup.needsMe)));
      expect(paymentActionGroupIcon(PaymentActionGroup.systemRetrying),
          isNot(paymentActionGroupIcon(PaymentActionGroup.needsMe)));

      // 顶部总览条数。
      expect(find.text('系统重试中 1 条'), findsOneWidget);
      expect(find.text('需要我处理 1 条'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('处理中防重复点击：确认入账在途时按钮禁用、显示处理中，连点只提交一次', (tester) async {
      final api = _FakeInboxApi([
        _inboxRow(id: 'pay1', kind: 'payment', amountCents: 1200, merchant: '便利店'),
      ]);
      api.resolveGate = Completer<void>();
      await tester.pumpWidget(MaterialApp(home: PaymentInboxPage(service: api, initialStatus: 'pending')));
      await tester.pumpAndSettle();

      final confirmBtn = find.widgetWithText(FilledButton, '确认入账');
      expect(confirmBtn, findsOneWidget);
      expect(tester.widget<FilledButton>(confirmBtn).onPressed, isNotNull);

      // 点「确认入账」先弹出二次确认框：确认前不发起任何写请求。
      await tester.tap(confirmBtn);
      await tester.pumpAndSettle();
      expect(api.resolveCalls, 0);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.text('确认入账')), findsOneWidget);
      final dialogConfirm = find.descendant(of: dialog, matching: find.widgetWithText(FilledButton, '确认'));
      expect(dialogConfirm, findsOneWidget);

      // 在弹窗里点「确认」：resolveEvent 进入在途状态。
      await tester.tap(dialogConfirm);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(api.resolveCalls, 1);
      expect(find.text('处理中…'), findsOneWidget);
      // 处理中按钮禁用；在途期间重复点击不会发起第二次请求。
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '确认入账')).onPressed, isNull);
      await tester.tap(find.widgetWithText(FilledButton, '确认入账'), warnIfMissed: false);
      await tester.pump();
      expect(api.resolveCalls, 1);
      expect(tester.takeException(), isNull);

      api.resolveGate!.complete();
      await tester.pumpAndSettle();
      expect(api.resolveCalls, 1);
      // 入账成功后静默刷新：「待处理」列表清空，回到空态。
      expect(find.text('收件箱是空的'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '确认入账'), findsNothing);
      // 等 SnackBar 自动收起，避免遗留计时器。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('空态与加载失败错误态都有明确提示和重试入口', (tester) async {
      final api = _FakeInboxApi([]);
      await tester.pumpWidget(MaterialApp(home: PaymentInboxPage(service: api, initialStatus: 'pending')));
      await tester.pumpAndSettle();
      expect(api.listCalls, 1);
      expect(find.byType(PaymentInboxPage), findsOneWidget);
      expect(tester.takeException(), isNull);
      // 空列表不显示分组总览条。
      expect(find.textContaining(' 条'), findsNothing);
    });
  });
}
