import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/recycle_bin_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/common/common.dart';

// -----------------------------------------------------------------------------
// 假 AppState：只记录调用并更新内存列表，不触发任何网络/SharedPreferences 请求。
// -----------------------------------------------------------------------------

class _FakeRecycleState extends AppState {
  _FakeRecycleState({List<Map<String, dynamic>>? rows})
    : rows = rows ?? <Map<String, dynamic>>[];

  /// “服务端”当前的回收站数据；loadRecycleBin 成功时复制进 recycleItems。
  final List<Map<String, dynamic>> rows;

  int loadCalls = 0;
  int restoreCalls = 0;

  /// 每次 restoreItem 的调用参数（`resource|id`）。
  final List<String> restoreLog = <String>[];

  /// 非空时 loadRecycleBin 抛出该异常。
  Object? loadError;

  /// false 时 loadRecycleBin 返回 false（不清空旧 recycleItems，模拟网络失败）。
  bool loadResult = true;

  /// 仅第 N 次（从 1 开始）loadRecycleBin 返回 false；其余调用正常。
  int? failLoadOnCall;

  /// 非空时 restoreItem 抛出该异常（不修改 rows，模拟恢复失败）。
  Object? restoreError;

  Duration loadDelay = Duration.zero;
  Duration restoreDelay = Duration.zero;

  @override
  Future<bool> loadRecycleBin() async {
    loadCalls++;
    if (loadDelay > Duration.zero) await Future<void>.delayed(loadDelay);
    final err = loadError;
    if (err != null) throw err;
    if (!loadResult || failLoadOnCall == loadCalls) return false;
    recycleItems = rows.map(Map<String, dynamic>.from).toList();
    notifyListeners();
    return true;
  }

  @override
  Future<void> restoreItem(String resource, String id) async {
    restoreCalls++;
    restoreLog.add('$resource|$id');
    if (restoreDelay > Duration.zero) {
      await Future<void>.delayed(restoreDelay);
    }
    final err = restoreError;
    if (err != null) throw err;
    rows.removeWhere(
      (e) => '${e['resource']}' == resource && '${e['id']}' == id,
    );
    notifyListeners();
  }

  /// 模拟其他入口 / sync 更新了回收站数据并 notify（页面靠 ListenableBuilder 重建）。
  void pushItems(List<Map<String, dynamic>> next) {
    rows
      ..clear()
      ..addAll(next);
    recycleItems = rows.map(Map<String, dynamic>.from).toList();
    notifyListeners();
  }
}

// -----------------------------------------------------------------------------
// 测试数据与辅助函数
// -----------------------------------------------------------------------------

/// 记账条目的 title 与资源中文名相同（都是「记账」）。
Map<String, dynamic> _txRow() => <String, dynamic>{
  'resource': 'transactions',
  'id': 't1',
  'title': '记账',
  'summary': '餐饮 ¥32 · 12-20',
  'deleted_at': '2026-12-18T02:30:00',
};

Map<String, dynamic> _todoRow() => <String, dynamic>{
  'resource': 'todos',
  'id': 'td-1',
  'title': '买牛奶',
  'summary': '日常 · 高优先级',
  'deleted_at': '2026-12-19T10:00:00',
};

Future<void> _pump(
  WidgetTester tester,
  _FakeRecycleState state, {
  bool settle = true,
}) async {
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(home: RecycleBinPage(state: state)));
  if (settle) await tester.pumpAndSettle();
}

/// 卸载页面并让 SnackBar 等计时器随 ScaffoldMessenger 一起释放，避免 pending timer。
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 6));
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

String _fmtLocal(DateTime d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} '
      '${two(d.hour)}:${two(d.minute)}';
}

void main() {
  // ===========================================================================
  // 纯函数
  // ===========================================================================
  group('回收站纯函数', () {
    test('资源中文名：常用资源逐项映射，未知资源原样返回', () {
      expect(recycleResourceLabel('transactions'), '记账');
      expect(recycleResourceLabel('todos'), '待办');
      expect(recycleResourceLabel('shopping_items'), '购物清单');
      expect(recycleResourceLabel('shopping-items'), '购物清单');
      expect(recycleResourceLabel('pantry-items'), '库存');
      expect(recycleResourceLabel('recipes'), '菜谱');
      expect(recycleResourceLabel('meal-plans'), '餐单');
      expect(recycleResourceLabel('goals'), '目标');
      expect(recycleResourceLabel('subscriptions'), '订阅');
      expect(recycleResourceLabel('assets'), '资产');
      expect(recycleResourceLabel('trips'), '足迹');
      expect(recycleResourceLabel('family_messages'), '留言');
      expect(recycleResourceLabel('certificates'), '证件');
      expect(recycleResourceLabel('daily_metrics'), '健康指标');
      expect(recycleResourceLabel('courses'), '课表');
      expect(recycleResourceLabel('exams'), '考试');
      expect(recycleResourceLabel('budgets'), '预算');
      expect(recycleResourceLabel('inbox'), '收集箱');
      expect(recycleResourceLabel('chores'), '家务');
      expect(recycleResourceLabel('family_events'), '纪念日');
      expect(recycleResourceLabel('medications'), '用药');
      expect(recycleResourceLabel('packages'), '快递');
      expect(recycleResourceLabel('wishlist_items'), '心愿');
      expect(recycleResourceLabel('grades'), '成绩');
      expect(recycleResourceLabel('weekly_reports'), '周报');
      expect(recycleResourceLabel('ingredient-aliases'), '食材别名');
      // 容忍首尾空白
      expect(recycleResourceLabel('  transactions  '), '记账');
      // 未知资源原样返回；空串返回空串
      expect(recycleResourceLabel('weird_resource'), 'weird_resource');
      expect(recycleResourceLabel(''), '');
      expect(recycleResourceLabel('   '), '');
      // 所有内置映射值都非空
      for (final v in kRecycleResourceLabels.values) {
        expect(v.trim(), isNotEmpty);
      }
    });

    test('资源图标：已知资源与未知资源都有图标', () {
      expect(recycleResourceIcon('transactions'), Icons.receipt_long_outlined);
      expect(recycleResourceIcon('todos'), Icons.check_circle_outline);
      expect(
        recycleResourceIcon('shopping_items'),
        Icons.shopping_cart_outlined,
      );
      expect(recycleResourceIcon('recipes'), Icons.menu_book_outlined);
      expect(recycleResourceIcon('weird_resource'), Icons.delete_outline);
    });

    test('删除时间：格式化本地 yyyy-MM-dd HH:mm，容忍空值/非法值', () {
      expect(formatRecycleDeletedAt(null), '');
      expect(formatRecycleDeletedAt(''), '');
      expect(formatRecycleDeletedAt('   '), '');
      expect(formatRecycleDeletedAt('not-a-date'), 'not-a-date');
      // 无时区的 ISO 串按本地时间解析
      expect(formatRecycleDeletedAt('2026-12-18T02:30:00'), '2026-12-18 02:30');
      expect(formatRecycleDeletedAt('2026-01-05T09:07:00'), '2026-01-05 09:07');
      // 带 Z 的 UTC 串转本地时间显示
      final local = DateTime.parse('2026-12-18T02:30:00Z').toLocal();
      expect(formatRecycleDeletedAt('2026-12-18T02:30:00Z'), _fmtLocal(local));
    });

    test('错误文案：优先取 ApiException.message，Exception 去掉前缀', () {
      expect(recycleErrorText(ApiException(409, '该记录已被修改')), '该记录已被修改');
      expect(recycleErrorText(ApiException(409, '  冲突  ')), '冲突');
      expect(recycleErrorText(ApiException(500, '')), 'HTTP 500');
      expect(recycleErrorText(ApiException(502, '   ')), 'HTTP 502');
      expect(recycleErrorText(Exception('网络不可用')), '网络不可用');
      expect(recycleErrorText(Exception('')), '未知错误');
      expect(recycleErrorText('普通错误串'), '普通错误串');
    });
  });

  // ===========================================================================
  // 四态：loading / empty / error / list
  // ===========================================================================
  group('回收站页面四态', () {
    testWidgets('初始 loading → 空态（AppEmptyState 标题+说明），不出现重试按钮', (tester) async {
      final state = _FakeRecycleState();
      addTearDown(state.dispose);
      state.loadDelay = const Duration(milliseconds: 300);
      await _pump(tester, state, settle: false);

      // 首帧：loading
      expect(find.byKey(const ValueKey('recycle-loading')), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('正在加载回收站…'), findsOneWidget);
      expect(find.text('回收站').hitTestable(), findsOneWidget); // AppBar 标题
      expect(find.byKey(const ValueKey('recycle-refresh')), findsOneWidget);
      expect(state.loadCalls, 1);

      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      // 空态
      expect(find.byKey(const ValueKey('recycle-loading')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-empty')), findsOneWidget);
      expect(find.byType(AppEmptyState), findsOneWidget);
      expect(find.text('回收站是空的'), findsOneWidget);
      expect(find.text('删除的记账、待办等记录会先放在这里，可随时恢复到原处。'), findsOneWidget);
      expect(find.byKey(const ValueKey('recycle-list')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-error')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-retry')), findsNothing);
    });

    testWidgets('加载抛异常 → 错误态（显示原因）→ 点重试后恢复列表', (tester) async {
      final state = _FakeRecycleState(rows: [_todoRow()]);
      addTearDown(state.dispose);
      state.loadError = ApiException(500, '服务器开小差了');
      await _pump(tester, state);

      expect(find.byKey(const ValueKey('recycle-error')), findsOneWidget);
      expect(find.text('回收站加载失败'), findsOneWidget);
      expect(find.textContaining('服务器开小差了'), findsOneWidget);
      expect(find.byKey(const ValueKey('recycle-retry')), findsOneWidget);
      expect(find.byKey(const ValueKey('recycle-list')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-empty')), findsNothing);
      expect(state.loadCalls, 1);

      state.loadError = null;
      await tester.tap(find.byKey(const ValueKey('recycle-retry')));
      await tester.pumpAndSettle();

      expect(state.loadCalls, 2);
      expect(find.byKey(const ValueKey('recycle-error')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-list')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      expect(find.text('买牛奶'), findsOneWidget);
      expect(find.text('待办'), findsOneWidget);
    });

    testWidgets('loadRecycleBin 返回 false → 错误态显示通用文案，重试仍可点', (tester) async {
      final state = _FakeRecycleState()..loadResult = false;
      addTearDown(state.dispose);
      await _pump(tester, state);

      expect(state.loadCalls, 1);
      expect(find.byKey(const ValueKey('recycle-error')), findsOneWidget);
      expect(find.text('回收站加载失败'), findsOneWidget);
      expect(find.text('加载回收站失败，请检查网络后重试'), findsOneWidget);
      final retry = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recycle-retry')),
      );
      expect(retry.onPressed, isNotNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // 服务恢复后重试 → 列表
      state.loadResult = true;
      state.rows.add(_txRow());
      await tester.tap(find.byKey(const ValueKey('recycle-retry')));
      await tester.pumpAndSettle();
      expect(state.loadCalls, 2);
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsOneWidget,
      );
      expect(find.text('餐饮 ¥32 · 12-20'), findsOneWidget);
    });
  });

  // ===========================================================================
  // 列表态
  // ===========================================================================
  group('回收站列表', () {
    testWidgets('标题/资源中文名/摘要/删除时间/恢复按钮', (tester) async {
      final state = _FakeRecycleState(
        rows: [
          _txRow(),
          _todoRow(),
          <String, dynamic>{
            'resource': 'weird_resource',
            'id': 'w1',
            'title': '',
            'summary': '',
          },
        ],
      );
      addTearDown(state.dispose);
      await _pump(tester, state);

      expect(find.byKey(const ValueKey('recycle-list')), findsOneWidget);
      expect(find.byKey(const ValueKey('recycle-loading')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-empty')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-error')), findsNothing);
      expect(find.byType(AppCard), findsNWidgets(3));
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('recycle-item-weird_resource-w1')),
        findsOneWidget,
      );

      // 标题与资源名相同只显示一次（transactions 的 title 即「记账」）
      expect(find.text('记账'), findsOneWidget);
      expect(find.text('餐饮 ¥32 · 12-20'), findsOneWidget);
      // 标题与资源名不同 → 标题 + 资源中文标签
      expect(find.text('买牛奶'), findsOneWidget);
      expect(find.text('待办'), findsOneWidget);
      expect(find.text('日常 · 高优先级'), findsOneWidget);
      // 未知资源原样显示；title 为空时用资源标识兜底
      expect(find.text('weird_resource'), findsOneWidget);
      // 删除时间（本地时间格式 yyyy-MM-dd HH:mm）
      expect(find.text('删除于 2026-12-18 02:30'), findsOneWidget);
      expect(find.text('删除于 2026-12-19 10:00'), findsOneWidget);
      expect(find.textContaining('删除于 '), findsNWidgets(2));
      // 每条都有「恢复」按钮
      expect(find.text('恢复'), findsNWidgets(3));
      expect(
        find.byKey(const ValueKey('recycle-restore-transactions-t1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('recycle-restore-todos-td-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('recycle-restore-weird_resource-w1')),
        findsOneWidget,
      );
      final btn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recycle-restore-transactions-t1')),
      );
      expect(btn.onPressed, isNotNull);

      // 打开页面只拉取一次，不触发恢复
      expect(state.loadCalls, 1);
      expect(state.restoreCalls, 0);
    });

    testWidgets('其他入口更新 recycleItems 并 notify 后列表即时重建（不额外请求）', (tester) async {
      final state = _FakeRecycleState(rows: [_txRow()]);
      addTearDown(state.dispose);
      await _pump(tester, state);
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsOneWidget,
      );
      expect(find.text('买牛奶'), findsNothing);

      state.pushItems([_todoRow()]);
      await tester.pumpAndSettle();

      expect(state.loadCalls, 1);
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      expect(find.text('买牛奶'), findsOneWidget);
      expect(find.text('待办'), findsOneWidget);
    });
  });

  // ===========================================================================
  // 恢复
  // ===========================================================================
  group('恢复记录', () {
    testWidgets('恢复成功：restoreItem(resource,id) → 重新 loadRecycleBin → 列表移除并提示', (
      tester,
    ) async {
      final state = _FakeRecycleState(rows: [_txRow(), _todoRow()]);
      addTearDown(state.dispose);
      await _pump(tester, state);
      expect(state.loadCalls, 1);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('recycle-restore-transactions-t1')),
      );

      expect(state.restoreCalls, 1);
      expect(state.restoreLog, ['transactions|t1']);
      expect(state.loadCalls, 2); // 恢复成功后重新拉取
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      expect(find.text('记账'), findsNothing);
      expect(find.text('已恢复「记账」'), findsOneWidget);
      expect(find.byKey(const ValueKey('recycle-stale-banner')), findsNothing);
      await _unmount(tester);
    });

    testWidgets('恢复最后一条：重新加载为空列表 → 展示空态', (tester) async {
      final state = _FakeRecycleState(rows: [_todoRow()]);
      addTearDown(state.dispose);
      await _pump(tester, state);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('recycle-restore-todos-td-1')),
      );

      expect(state.restoreLog, ['todos|td-1']);
      expect(state.loadCalls, 2);
      expect(find.byKey(const ValueKey('recycle-empty')), findsOneWidget);
      expect(find.text('回收站是空的'), findsOneWidget);
      expect(find.text('已恢复「买牛奶」'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('恢复冲突（409）：提示冲突原因、保留条目、重新启用按钮且不再 load', (tester) async {
      final state = _FakeRecycleState(rows: [_txRow()]);
      addTearDown(state.dispose);
      state.restoreError = ApiException(409, '该记录已被修改，请刷新后重试');
      await _pump(tester, state);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('recycle-restore-transactions-t1')),
      );

      expect(state.restoreCalls, 1);
      expect(state.restoreLog, ['transactions|t1']);
      expect(state.loadCalls, 1); // 失败不重新加载
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsOneWidget,
      );
      expect(find.text('恢复冲突：该记录已被修改，请刷新后重试'), findsOneWidget);
      // 按钮恢复可点（未卡在「恢复中」）
      expect(find.text('恢复中'), findsNothing);
      expect(find.text('恢复'), findsOneWidget);
      final btn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recycle-restore-transactions-t1')),
      );
      expect(btn.onPressed, isNotNull);
      await _unmount(tester);
    });

    testWidgets('恢复失败（网络异常）：提示失败原因并保留条目', (tester) async {
      final state = _FakeRecycleState(rows: [_todoRow()]);
      addTearDown(state.dispose);
      state.restoreError = Exception('网络不可用');
      await _pump(tester, state);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('recycle-restore-todos-td-1')),
      );

      expect(state.restoreLog, ['todos|td-1']);
      expect(state.loadCalls, 1);
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      expect(find.text('恢复失败：网络不可用'), findsOneWidget);
      final btn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recycle-restore-todos-td-1')),
      );
      expect(btn.onPressed, isNotNull);
      await _unmount(tester);
    });

    testWidgets('恢复中禁用按钮并显示「恢复中」；成功后刷新失败 → 本地先隐藏条目、提示下拉重试', (tester) async {
      final state = _FakeRecycleState(rows: [_txRow(), _todoRow()]);
      addTearDown(state.dispose);
      state.restoreDelay = const Duration(milliseconds: 200);
      state.loadDelay = const Duration(milliseconds: 200);
      state.failLoadOnCall = 2; // 恢复后的第二次 loadRecycleBin 返回 false
      await _pump(tester, state);
      expect(state.loadCalls, 1);

      final btnFinder = find.byKey(
        const ValueKey('recycle-restore-transactions-t1'),
      );
      await tester.ensureVisible(btnFinder);
      await tester.pumpAndSettle();

      await tester.tap(btnFinder);
      await tester.pump();
      // 恢复中：按钮禁用 + 文案变为「恢复中」，另一条不受影响
      expect(find.text('恢复中'), findsOneWidget);
      expect(find.text('恢复'), findsOneWidget);
      expect(tester.widget<FilledButton>(btnFinder).onPressed, isNull);

      // 第二次点击不应重复调用 restoreItem
      await tester.tap(btnFinder, warnIfMissed: false);
      await tester.pump();
      expect(state.restoreCalls, 1);

      await tester.pump(
        const Duration(milliseconds: 200),
      ); // restoreItem 完成 → 发起第二次 load
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200)); // 第二次 load 返回 false
      await tester.pumpAndSettle();

      expect(state.restoreLog, ['transactions|t1']);
      expect(state.loadCalls, 2);
      // 条目本地隐藏，列表仍有旧数据
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      // 刷新失败横幅 + 明确提示
      expect(
        find.byKey(const ValueKey('recycle-stale-banner')),
        findsOneWidget,
      );
      expect(find.text('刷新失败，当前显示的是上次加载的内容'), findsOneWidget);
      expect(find.textContaining('已恢复「记账」，但列表刷新失败'), findsOneWidget);
      expect(find.textContaining('请下拉重试'), findsOneWidget);
      expect(find.text('恢复中'), findsNothing);
      await _unmount(tester);
    });
  });

  // ===========================================================================
  // 下拉刷新
  // ===========================================================================
  group('下拉刷新', () {
    testWidgets('列表下拉：重新调用 loadRecycleBin 并展示最新数据', (tester) async {
      final state = _FakeRecycleState(rows: [_txRow()]);
      addTearDown(state.dispose);
      await _pump(tester, state);
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsNothing,
      );

      state.rows.add(_todoRow());
      await tester.fling(
        find.byKey(const ValueKey('recycle-list')),
        const Offset(0, 500),
        1000,
      );
      await tester.pumpAndSettle();

      expect(state.loadCalls, 2);
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      expect(find.text('买牛奶'), findsOneWidget);
      expect(find.byKey(const ValueKey('recycle-stale-banner')), findsNothing);
    });

    testWidgets('空态也可下拉刷新：出现新数据后切换为列表', (tester) async {
      final state = _FakeRecycleState();
      addTearDown(state.dispose);
      await _pump(tester, state);
      expect(find.byKey(const ValueKey('recycle-empty')), findsOneWidget);
      expect(state.loadCalls, 1);

      state.rows.add(_todoRow());
      await tester.fling(
        find.byKey(const ValueKey('recycle-empty')),
        const Offset(0, 500),
        1000,
      );
      await tester.pumpAndSettle();

      expect(state.loadCalls, 2);
      expect(find.byKey(const ValueKey('recycle-empty')), findsNothing);
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      expect(find.text('买牛奶'), findsOneWidget);
    });

    testWidgets('下拉刷新失败但已有数据：保留列表、显示失败横幅与 SnackBar；再次刷新成功清除横幅', (tester) async {
      final state = _FakeRecycleState(rows: [_txRow(), _todoRow()]);
      addTearDown(state.dispose);
      await _pump(tester, state);

      state.failLoadOnCall = 2;
      await tester.fling(
        find.byKey(const ValueKey('recycle-list')),
        const Offset(0, 500),
        1000,
      );
      await tester.pumpAndSettle();

      expect(state.loadCalls, 2);
      // 旧数据仍在
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      // 横幅 + SnackBar 错误提示
      expect(
        find.byKey(const ValueKey('recycle-stale-banner')),
        findsOneWidget,
      );
      expect(find.text('刷新失败，当前显示的是上次加载的内容'), findsOneWidget);
      expect(find.text('刷新失败：请检查网络后重试'), findsOneWidget);
      // 没被错误态/空态替换
      expect(find.byKey(const ValueKey('recycle-error')), findsNothing);
      expect(find.byKey(const ValueKey('recycle-empty')), findsNothing);

      // 再次下拉（这次成功）：横幅消失，列表保留
      await tester.fling(
        find.byKey(const ValueKey('recycle-list')),
        const Offset(0, 500),
        1000,
      );
      await tester.pumpAndSettle();
      expect(state.loadCalls, 3);
      expect(find.byKey(const ValueKey('recycle-stale-banner')), findsNothing);
      expect(find.text('刷新失败，当前显示的是上次加载的内容'), findsNothing);
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('recycle-item-todos-td-1')),
        findsOneWidget,
      );
      await _unmount(tester);
    });

    testWidgets('错误态下拉刷新成功 → 恢复列表并清除错误态', (tester) async {
      final state = _FakeRecycleState(rows: [_txRow()]);
      addTearDown(state.dispose);
      state.loadResult = false;
      await _pump(tester, state);
      expect(find.byKey(const ValueKey('recycle-error')), findsOneWidget);

      state.loadResult = true;
      // 从滚动容器本身起势（错误态内容居中，Column 中心不一定命中手势区域）。
      await tester.fling(
        find.byType(SingleChildScrollView),
        const Offset(0, 500),
        1000,
      );
      await tester.pumpAndSettle();

      expect(state.loadCalls, 2);
      expect(find.byKey(const ValueKey('recycle-error')), findsNothing);
      expect(
        find.byKey(const ValueKey('recycle-item-transactions-t1')),
        findsOneWidget,
      );
    });
  });
}
