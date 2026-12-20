import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/aa_settlement_page.dart';
import 'package:lifeos_app/pages/recurring_page.dart';
import 'package:lifeos_app/services/app_state.dart';

// -----------------------------------------------------------------------------
// 假 AppState：只操作内存字段，记录调用，不触发网络 / SharedPreferences。
// -----------------------------------------------------------------------------

class _FakeLedgerState extends AppState {
  _FakeLedgerState({
    List<Map<String, dynamic>>? rules,
    List<Map<String, dynamic>>? txs,
    Map<String, dynamic>? member,
  }) {
    recurringRules = rules ?? <Map<String, dynamic>>[];
    transactions = txs ?? <Map<String, dynamic>>[];
    currentMember = member;
  }

  final List<Map<String, dynamic>> saveCalls = <Map<String, dynamic>>[];
  final List<String> deleteCalls = <String>[];
  int runCalls = 0;

  Object? saveError;
  Object? deleteError;
  Object? runError;
  Map<String, dynamic> runResult = <String, dynamic>{'created': 0, 'skipped': 0};
  Duration runDelay = Duration.zero;

  @override
  Future<void> saveRecurringRule(Map<String, dynamic> rule) async {
    saveCalls.add(Map<String, dynamic>.from(rule));
    final err = saveError;
    if (err != null) throw err;
    final copy = Map<String, dynamic>.from(rule);
    if ((copy['id'] ?? '').toString().isEmpty) {
      copy['id'] = 'rule-${recurringRules.length + 1}';
      recurringRules = <Map<String, dynamic>>[...recurringRules, copy];
    } else {
      final i = recurringRules.indexWhere((e) => e['id'] == copy['id']);
      final next = recurringRules.map(Map<String, dynamic>.from).toList();
      if (i >= 0) {
        next[i] = <String, dynamic>{...next[i], ...copy};
      } else {
        next.add(copy);
      }
      recurringRules = next;
    }
    notifyListeners();
  }

  @override
  Future<void> deleteRecurringRule(String id) async {
    deleteCalls.add(id);
    final err = deleteError;
    if (err != null) throw err;
    recurringRules = recurringRules
        .where((e) => e['id'].toString() != id)
        .map(Map<String, dynamic>.from)
        .toList();
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> runRecurringNow() async {
    runCalls++;
    if (runDelay > Duration.zero) await Future<void>.delayed(runDelay);
    final err = runError;
    if (err != null) throw err;
    return runResult;
  }

  /// 模拟其他入口刷新了数据（页面靠 ListenableBuilder 重建）。
  void pushTransactions(List<Map<String, dynamic>> next) {
    transactions = next;
    notifyListeners();
  }
}

Map<String, dynamic> _rule({
  String id = 'r1',
  String name = '房租',
  num amount = 3200,
  String type = 'expense',
  String category = '住房',
  int day = 5,
  String start = '2026-01-05',
  String? end,
  int active = 1,
  String note = '每月 5 号交租',
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'u1',
      'name': name,
      'amount': amount,
      'type': type,
      'category': category,
      'note': note,
      'day_of_month': day,
      'start_date': start,
      'end_date': end,
      'is_active': active,
    };

String _monthKeyNow() {
  final now = DateTime.now();
  return '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}';
}

/// 本月内的一天（本地时间正午，避免跨时区/边界问题）。
String _thisMonthAt(int day, {int hour = 12}) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, day, hour).toIso8601String();
}

Map<String, dynamic> _tx({
  required String id,
  String owner = 'u1',
  String type = 'expense',
  String? occurredAt,
  Object? split,
  String? deletedAt,
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': owner,
      'type': type,
      'amount': 100,
      'occurred_at': occurredAt ?? _thisMonthAt(15),
      'deleted_at': deletedAt,
      'split_json': split,
    };

/// 测试里的 split_json 直接写 JSON 字符串，贴近服务端返回的 TEXT。
String _split(String rawJson) => rawJson;

Future<void> _pumpPage(WidgetTester tester, Widget page) async {
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(home: page));
  await tester.pumpAndSettle();
}

/// 卸载页面并让 SnackBar 计时器释放，避免 pending timer。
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

Future<void> _enter(WidgetTester tester, String key, String text) async {
  await tester.enterText(find.byKey(ValueKey(key)), text);
  await tester.pump();
}

void main() {
  group('RecurringPage 周期账', () {
    testWidgets('空态：显示空态文案与「新增周期账」入口，点击可打开新增弹窗', (tester) async {
      final state = _FakeLedgerState();
      await _pumpPage(tester, RecurringPage(state: state));

      expect(find.text('周期账'), findsOneWidget);
      expect(find.text('还没有周期账'), findsOneWidget);
      expect(find.text('新增周期账'), findsOneWidget);
      expect(find.byKey(const ValueKey('recurring-add')), findsNothing);
      expect(find.byKey(const ValueKey('recurring-run-now')), findsOneWidget);

      await _tapVisible(tester, find.text('新增周期账'));
      expect(find.byKey(const ValueKey('recurring-save')), findsOneWidget);
      expect(find.textContaining('每月几号'), findsOneWidget);
      // 默认开始日期为今天、默认启用、默认支出。
      final startField = tester.widget<TextField>(
        find.byKey(const ValueKey('recurring-start')),
      );
      expect(startField.controller?.text, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
      final activeSwitch = tester.widget<SwitchListTile>(
        find.byKey(const ValueKey('recurring-active')),
      );
      expect(activeSwitch.value, isTrue);

      await _tapVisible(tester, find.text('取消'));
      expect(find.byKey(const ValueKey('recurring-save')), findsNothing);
      await _unmount(tester);
    });

    testWidgets('有规则：显示名称、金额·每月 X 日、类型分类、启停状态与截止日期', (tester) async {
      final state = _FakeLedgerState(rules: [
        _rule(),
        _rule(
          id: 'r2',
          name: '工资',
          amount: 12000,
          type: 'income',
          category: '工资',
          day: 10,
          start: '2026-01-10',
          end: '2026-12-10',
          active: 0,
          note: '',
        ),
      ]);
      await _pumpPage(tester, RecurringPage(state: state));

      expect(find.text('还没有周期账'), findsNothing);
      expect(find.text('周期账'), findsOneWidget);
      expect(find.text('立即生成'), findsOneWidget);
      expect(find.byKey(const ValueKey('recurring-add')), findsOneWidget);

      expect(find.text('房租'), findsOneWidget);
      expect(find.text('¥3200.00 · 每月 5 日'), findsOneWidget);
      expect(find.text('支出 · 住房'), findsOneWidget);
      expect(find.text('每月 5 号交租'), findsOneWidget);
      expect(find.text('启用'), findsOneWidget);

      expect(find.text('工资'), findsOneWidget);
      expect(find.text('¥12000.00 · 每月 10 日'), findsOneWidget);
      expect(find.text('收入 · 工资'), findsOneWidget);
      expect(find.text('停用'), findsOneWidget);
      expect(find.text('截止 2026-12-10'), findsOneWidget);

      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('recurring-switch-r1'))).value,
        isTrue,
      );
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('recurring-switch-r2'))).value,
        isFalse,
      );
      expect(find.byKey(const ValueKey('recurring-edit-r1')), findsOneWidget);
      expect(find.byKey(const ValueKey('recurring-delete-r2')), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('启停 Switch：保存完整规则并带 is_active 1/0，成功后状态与假数据同步', (tester) async {
      final state = _FakeLedgerState(rules: [_rule()]);
      await _pumpPage(tester, RecurringPage(state: state));

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-switch-r1')));
      expect(state.saveCalls, hasLength(1));
      final saved = state.saveCalls.single;
      // 停用：1 -> 0，其余字段（含 id/owner_id）原样带回。
      expect(saved['is_active'], 0);
      expect(saved['id'], 'r1');
      expect(saved['owner_id'], 'u1');
      expect(saved['name'], '房租');
      expect(saved['amount'], 3200);
      expect(saved['day_of_month'], 5);
      expect(saved['start_date'], '2026-01-05');
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('recurring-switch-r1'))).value,
        isFalse,
      );

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-switch-r1')));
      expect(state.saveCalls, hasLength(2));
      expect(state.saveCalls.last['is_active'], 1);
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('recurring-switch-r1'))).value,
        isTrue,
      );
      await _unmount(tester);
    });

    testWidgets('新增校验：名称/金额/几号/日期逐项拦截，修正后才保存并提示', (tester) async {
      final state = _FakeLedgerState();
      await _pumpPage(tester, RecurringPage(state: state));

      await _tapVisible(tester, find.text('新增周期账'));
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-save')));
      expect(find.text('请填写名称'), findsOneWidget);
      expect(find.text('recurring-error-placeholder'), findsNothing);
      expect(state.saveCalls, isEmpty);
      expect(find.byKey(const ValueKey('recurring-save')), findsOneWidget);

      await _enter(tester, 'recurring-name', '水电费');
      await _enter(tester, 'recurring-amount', '0');
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-save')));
      expect(find.text('金额需大于 0'), findsOneWidget);
      expect(state.saveCalls, isEmpty);

      await _enter(tester, 'recurring-amount', '88.8');
      await _enter(tester, 'recurring-day', '32');
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-save')));
      expect(find.text('每月几号需为 1-31 的整数'), findsOneWidget);
      expect(state.saveCalls, isEmpty);

      await _enter(tester, 'recurring-day', '15');
      await _enter(tester, 'recurring-start', '2026/12/20');
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-save')));
      expect(find.text('开始日期格式应为 YYYY-MM-DD'), findsOneWidget);
      expect(state.saveCalls, isEmpty);

      await _enter(tester, 'recurring-start', '2026-12-20');
      await _enter(tester, 'recurring-end', '2026-12-19');
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-save')));
      expect(find.text('结束日期不能早于开始日期'), findsOneWidget);
      expect(state.saveCalls, isEmpty);

      await _enter(tester, 'recurring-end', '2027-01-20');
      await _enter(tester, 'recurring-category', '日用');
      await _enter(tester, 'recurring-note', '每月水电');
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-save')));

      expect(state.saveCalls, hasLength(1));
      final saved = state.saveCalls.single;
      expect(saved['name'], '水电费');
      expect(saved['amount'], 88.8);
      expect(saved['type'], 'expense');
      expect(saved['category'], '日用');
      expect(saved['note'], '每月水电');
      expect(saved['day_of_month'], 15);
      expect(saved['start_date'], '2026-12-20');
      expect(saved['end_date'], '2027-01-20');
      expect(saved['is_active'], 1);
      expect(saved.containsKey('id'), isFalse);

      // 弹窗关闭 → 假数据写入并 notify → 列表出现新规则 + SnackBar 提示。
      expect(find.byKey(const ValueKey('recurring-save')), findsNothing);
      expect(find.text('水电费'), findsOneWidget);
      expect(find.text('¥88.80 · 每月 15 日'), findsOneWidget);
      expect(find.text('周期账已添加'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('编辑：回填原值，保存完整字段并保留原 id；可停用', (tester) async {
      final state = _FakeLedgerState(rules: [_rule(), _rule(id: 'r2', name: '会员')]);
      await _pumpPage(tester, RecurringPage(state: state));

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-edit-r1')));
      expect(find.text('编辑周期账'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('recurring-name'))).controller?.text,
        '房租',
      );
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('recurring-amount'))).controller?.text,
        '3200',
      );
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('recurring-day'))).controller?.text,
        '5',
      );
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('recurring-start'))).controller?.text,
        '2026-01-05',
      );

      await _enter(tester, 'recurring-name', '房租（新）');
      await _enter(tester, 'recurring-amount', '3500.5');
      await _enter(tester, 'recurring-day', '8');
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-active')));
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-save')));

      expect(state.saveCalls, hasLength(1));
      final saved = state.saveCalls.single;
      expect(saved['id'], 'r1');
      expect(saved['owner_id'], 'u1');
      expect(saved['name'], '房租（新）');
      expect(saved['amount'], 3500.5);
      expect(saved['day_of_month'], 8);
      expect(saved['start_date'], '2026-01-05');
      expect(saved['end_date'], isNull);
      expect(saved['is_active'], 0);
      // 只更新 r1，另一条规则不受影响。
      expect(find.text('会员'), findsOneWidget);
      expect(find.text('¥3500.50 · 每月 8 日'), findsOneWidget);
      expect(find.text('周期账已更新'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('删除：确认弹窗取消不调用，确认后调用 deleteRecurringRule 并移除规则', (tester) async {
      final state = _FakeLedgerState(rules: [_rule(), _rule(id: 'r2', name: '会员')]);
      await _pumpPage(tester, RecurringPage(state: state));

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-delete-r1')));
      expect(find.text('删除周期账'), findsOneWidget);
      expect(find.text('确定删除「房租」吗？已生成的历史账单不会被删除。'), findsOneWidget);

      await _tapVisible(tester, find.text('取消'));
      expect(state.deleteCalls, isEmpty);
      expect(find.text('房租'), findsOneWidget);

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-delete-r1')));
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-delete-confirm')));
      expect(state.deleteCalls, ['r1']);
      expect(find.text('房租'), findsNothing);
      expect(find.text('会员'), findsOneWidget);
      expect(find.text('已删除周期账'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('立即生成：成功提示「已生成 X 条，跳过 Y 条」，失败提示错误', (tester) async {
      final state = _FakeLedgerState(rules: [_rule()]);
      state.runResult = <String, dynamic>{'created': 3, 'skipped': 1};
      await _pumpPage(tester, RecurringPage(state: state));

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-run-now')));
      expect(state.runCalls, 1);
      expect(find.text('已生成 3 条，跳过 1 条'), findsOneWidget);

      state.runError = '网络断了';
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-run-now')));
      expect(state.runCalls, 2);
      expect(find.text('生成失败：网络断了'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('保存失败（切换启停抛错）时提示 SnackBar 且开关回到原状态', (tester) async {
      final state = _FakeLedgerState(rules: [_rule()]);
      state.saveError = '服务器开小差';
      await _pumpPage(tester, RecurringPage(state: state));

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-switch-r1')));
      expect(state.saveCalls, hasLength(1));
      expect(find.text('保存失败：服务器开小差'), findsOneWidget);
      // 假数据没有改变，页面重建后仍为启用。
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('recurring-switch-r1'))).value,
        isTrue,
      );
      await _unmount(tester);
    });

    testWidgets('删除失败时提示 SnackBar 且规则保留', (tester) async {
      final state = _FakeLedgerState(rules: [_rule()]);
      state.deleteError = '删不掉';
      await _pumpPage(tester, RecurringPage(state: state));

      await _tapVisible(tester, find.byKey(const ValueKey('recurring-delete-r1')));
      await _tapVisible(tester, find.byKey(const ValueKey('recurring-delete-confirm')));
      expect(state.deleteCalls, ['r1']);
      expect(find.text('删除失败：删不掉'), findsOneWidget);
      expect(find.text('房租'), findsOneWidget);
      await _unmount(tester);
    });
  });

  group('AaSettlementPage AA 结算', () {
    testWidgets('空态：显示「本月还没有 AA 分摊」，不显示结算说明', (tester) async {
      final state = _FakeLedgerState(member: {'id': 'u1', 'name': '张三'});
      await _pumpPage(tester, AaSettlementPage(state: state));

      expect(find.text('AA 结算'), findsOneWidget);
      expect(find.text('本月还没有 AA 分摊'), findsOneWidget);
      expect(find.byKey(const ValueKey('aa-note')), findsNothing);
      await _unmount(tester);
    });

    testWidgets('有数据：只统计本人当月支出分摊，排除我/本人姓名，按金额降序展示', (tester) async {
      final state = _FakeLedgerState(
        member: {'id': 'u1', 'name': '张三'},
        txs: [
          _tx(
            id: 't1',
            split: _split('[{"name":"我","amount":40},{"name":"小明","amount":60}]'),
          ),
          _tx(
            id: 't2',
            split: _split('[{"name":"小红","amount":25},{"name":"小明","amount":10},{"name":"张三","amount":5}]'),
          ),
          // 非本人记的
          _tx(
            id: 't3',
            owner: 'u2',
            split: _split('[{"name":"小王","amount":99}]'),
          ),
          // 收入不算
          _tx(
            id: 't4',
            type: 'income',
            split: _split('[{"name":"小刚","amount":99}]'),
          ),
          // 已删除不算
          _tx(
            id: 't5',
            deletedAt: '2026-12-16T10:00:00',
            split: _split('[{"name":"小赵","amount":99}]'),
          ),
          // 上月不算
          _tx(
            id: 't6',
            occurredAt: DateTime.now().subtract(const Duration(days: 40)).toIso8601String(),
            split: _split('[{"name":"小钱","amount":99}]'),
          ),
          // 坏 JSON 不算
          _tx(id: 't7', split: _split('not-json')),
          // 没有分摊不算
          _tx(id: 't8'),
        ],
      );
      await _pumpPage(tester, AaSettlementPage(state: state));

      expect(find.text('本月还没有 AA 分摊'), findsNothing);
      expect(find.text('${_monthKeyNow()} · 本月 AA 结算'), findsOneWidget);
      expect(find.text('小明 应付我 ¥70.00'), findsOneWidget);
      expect(find.text('小红 应付我 ¥25.00'), findsOneWidget);
      expect(find.byKey(const ValueKey('aa-row-小王')), findsNothing);
      expect(find.byKey(const ValueKey('aa-row-小刚')), findsNothing);
      expect(find.byKey(const ValueKey('aa-row-小赵')), findsNothing);
      expect(find.byKey(const ValueKey('aa-row-小钱')), findsNothing);
      // 按金额降序：小明（70）在小红（25）之前。
      final ming = tester.getTopLeft(find.byKey(const ValueKey('aa-row-小明')));
      final hong = tester.getTopLeft(find.byKey(const ValueKey('aa-row-小红')));
      expect(ming.dy, lessThan(hong.dy));
      expect(find.text('仅作建议，不自动转账；金额来自你记账时填写的 AA 分摊'), findsOneWidget);
      // 只读：不出现任何输入/按钮控件。
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(FilledButton), findsNothing);
      await _unmount(tester);
    });

    testWidgets('数据变化后经 ListenableBuilder 自动刷新：空态 → 有数据 → 清空回空态', (tester) async {
      final state = _FakeLedgerState(member: {'id': 'u1', 'name': '张三'});
      await _pumpPage(tester, AaSettlementPage(state: state));
      expect(find.text('本月还没有 AA 分摊'), findsOneWidget);

      state.pushTransactions([
        _tx(id: 't1', split: _split('[{"name":"小明","amount":12.5}]')),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('本月还没有 AA 分摊'), findsNothing);
      expect(find.text('小明 应付我 ¥12.50'), findsOneWidget);

      state.pushTransactions(const []);
      await tester.pumpAndSettle();
      expect(find.text('本月还没有 AA 分摊'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('只有本人姓名/「我」的分摊或非当月账单时仍显示空态', (tester) async {
      final state = _FakeLedgerState(
        member: {'id': 'u1', 'name': '张三'},
        txs: [
          _tx(id: 't1', split: _split('[{"name":"我","amount":50},{"name":"张三","amount":50}]')),
          _tx(
            id: 't2',
            occurredAt: DateTime.now().subtract(const Duration(days: 40)).toIso8601String(),
            split: _split('[{"name":"小明","amount":50}]'),
          ),
        ],
      );
      await _pumpPage(tester, AaSettlementPage(state: state));
      expect(find.text('本月还没有 AA 分摊'), findsOneWidget);
      await _unmount(tester);
    });
  });
}
