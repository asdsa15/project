// 「装饰按钮」改造涉及的纯逻辑单测：
// 1) 检查更新：版本解析 / 比较 / 结论；
// 2) 趋势与预算：本月预算总览（总预算、分类预算、已花、剩余、超支）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/pages/trends_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/app_version.dart';
import 'package:lifeos_app/utils/budget_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('app_version', () {
    test('kAppVersion 为可解析的 x.y.z 版本号', () {
      expect(isParsableVersion(kAppVersion), isTrue);
      expect(kAppVersion, '2.5.13');
    });

    test('parseVersion 取前三段并忽略前后缀', () {
      expect(parseVersion('1.4.6'), [1, 4, 6]);
      expect(parseVersion('v1.4.6+7'), [1, 4, 6]);
      expect(parseVersion('V2.0'), [2, 0, 0]);
      expect(parseVersion('1.4.6-beta.2'), [1, 4, 6]);
      expect(parseVersion(' 3 '), [3, 0, 0]);
    });

    test('normalizeVersion 统一成 x.y.z', () {
      expect(normalizeVersion('v1.4.5'), '1.4.5');
      expect(normalizeVersion('1.4.6+6'), '1.4.6');
      expect(normalizeVersion('1.4'), '1.4.0');
      expect(normalizeVersion(''), '');
    });

    test('compareVersions 按数字比较而不是字符串', () {
      expect(compareVersions('1.4.6', '1.4.5'), greaterThan(0));
      expect(compareVersions('1.10.0', '1.9.9'), greaterThan(0));
      expect(compareVersions('1.4.6', 'v1.4.6'), 0);
      expect(compareVersions('1.4.5', '1.4.6'), lessThan(0));
      expect(compareVersions('1.4.6', '2.0.0'), lessThan(0));
    });

    test('evaluateUpdate 给出四种结论', () {
      expect(
        evaluateUpdate(local: '1.4.6', remote: '1.4.7'),
        AppUpdateStatus.updateAvailable,
      );
      expect(
        evaluateUpdate(local: '1.4.6', remote: '1.4.6'),
        AppUpdateStatus.upToDate,
      );
      expect(
        evaluateUpdate(local: '1.4.6', remote: '1.4.5'),
        AppUpdateStatus.aheadOfServer,
      );
      expect(
        evaluateUpdate(local: '1.4.6', remote: ''),
        AppUpdateStatus.unknown,
      );
      expect(
        evaluateUpdate(local: '1.4.6', remote: '未知'),
        AppUpdateStatus.unknown,
      );
    });

    test('updateSummary 文案与结论一致', () {
      expect(
        updateSummary(local: '1.4.6', remote: 'v1.5.0'),
        contains('发现新版本 v1.5.0'),
      );
      expect(
        updateSummary(local: '1.4.6', remote: '1.4.6'),
        contains('已是最新版本'),
      );
      expect(updateSummary(local: '1.4.6', remote: '1.4.5'), contains('高于服务端'));
      expect(updateSummary(local: '1.4.6', remote: ''), contains('未返回版本号'));
    });
  });

  group('budget_view', () {
    const month = '2026-12';
    final budgets = <Map<String, dynamic>>[
      {'id': 'b0', 'month': month, 'category': '总预算', 'amount': 3000},
      {'id': 'b1', 'month': month, 'category': '餐饮', 'amount': 1200.0},
      {'id': 'b2', 'month': month, 'category': '交通', 'amount': 300.5},
      {'id': 'b3', 'month': month, 'category': '娱乐', 'amount': 200},
      {'id': 'bx', 'month': '2026-11', 'category': '餐饮', 'amount': 9999},
    ];

    test('只统计当月预算，总预算优先取「总预算」行', () {
      final o = buildBudgetOverview(
        budgets: budgets,
        month: month,
        spentByCategory: const {'总预算': 2000, '餐饮': 1500, '交通': 100, '娱乐': 50},
      );
      expect(o.hasTotalBudget, isTrue);
      expect(o.hasAnyBudget, isTrue);
      expect(o.totalBudget, 3000);
      expect(o.totalSpent, 2000);
      expect(o.remaining, 1000);
      expect(o.overBudget, isFalse);
      expect(o.totalProgress, closeTo(2000 / 3000, 1e-9));
      // 分类按建议顺序：餐饮 → 交通 → 娱乐（11 月的餐饮不混入）。
      expect(o.categories.map((e) => e.category).toList(), ['餐饮', '交通', '娱乐']);
      final food = o.categories.first;
      expect(food.budget, 1200);
      expect(food.spent, 1500);
      expect(food.overBudget, isTrue);
      expect(food.remaining, -300);
      expect(food.progress, 1.0);
      final transit = o.categories[1];
      expect(transit.remaining, closeTo(200.5, 1e-9));
      expect(transit.progress, closeTo(100 / 300.5, 1e-9));
    });

    test('总预算超支时标记 overBudget 并夹紧进度', () {
      final o = buildBudgetOverview(
        budgets: budgets,
        month: month,
        spentByCategory: const {'总预算': 3500, '餐饮': 1300},
      );
      expect(o.overBudget, isTrue);
      expect(o.remaining, -500);
      expect(o.totalProgress, 1.0);
    });

    test('没有「总预算」行时用分类预算合计作为总预算', () {
      final o = buildBudgetOverview(
        budgets: const [
          {'month': month, 'category': '餐饮', 'amount': 1000},
          {'month': month, 'category': '交通', 'amount': '200'},
        ],
        month: month,
        spentByCategory: const {'餐饮': 1000, '交通': 50},
      );
      expect(o.hasTotalBudget, isFalse);
      expect(o.totalBudget, 1200);
      // 没有「总预算」键时总支出按各分类预算对应支出合计，避免重复计算。
      expect(o.totalSpent, 1050);
      expect(o.remaining, 150);
      expect(o.overBudget, isFalse);
    });

    test('没有任何预算时为空总览且不崩', () {
      final o = buildBudgetOverview(
        budgets: budgets,
        month: '2027-01',
        spentByCategory: const {'总预算': 88, '餐饮': 88},
      );
      expect(o.hasAnyBudget, isFalse);
      expect(o.hasTotalBudget, isFalse);
      expect(o.totalBudget, 0);
      expect(o.categories, isEmpty);
      expect(o.totalSpent, 88);
      expect(o.totalProgress, 0);
      expect(o.overBudget, isFalse);
    });

    test('忽略非正数金额，重复分类累加，未知分类排在后面并包含用户自定义分类', () {
      final o = buildBudgetOverview(
        budgets: const [
          {'month': month, 'category': '总预算', 'amount': 0},
          {'month': month, 'category': '宠物', 'amount': 100},
          {'month': month, 'category': '餐饮', 'amount': 200},
          {'month': month, 'category': '餐饮', 'amount': 50},
          {'month': month, 'category': '交通', 'amount': -8},
        ],
        month: month,
        spentByCategory: const {'总预算': 0},
      );
      expect(o.hasTotalBudget, isFalse);
      expect(o.categories.map((e) => e.category).toList(), ['餐饮', '宠物']);
      expect(o.categories.first.budget, 250);
      expect(o.categories.first.spent, 0);
      expect(o.totalBudget, 350);
    });

    test('恰好花完预算不算超支', () {
      final o = buildBudgetOverview(
        budgets: const [
          {'month': month, 'category': '总预算', 'amount': 100},
        ],
        month: month,
        spentByCategory: const {'总预算': 100},
      );
      expect(o.overBudget, isFalse);
      expect(o.remaining, 0);
      expect(o.totalProgress, 1.0);
    });
  });

  group('趋势与预算页（widget）', () {
    testWidgets('没有作息记录时仍显示本月预算总览，并可打开预算设置弹窗', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      final month = state.currentMonthKey;
      state.metrics.clear();
      state.budgets
        ..clear()
        ..addAll([
          {'id': 'b0', 'month': month, 'category': '总预算', 'amount': 3000},
          {'id': 'b1', 'month': month, 'category': '餐饮', 'amount': 1200},
          {'id': 'b2', 'month': month, 'category': '交通', 'amount': 300},
        ]);
      state.transactions
        ..clear()
        ..add({
          'confirm_status': 'confirmed',
          'type': 'expense',
          'amount': 1300.0,
          'category': '餐饮',
          'occurred_at': DateTime.now().toUtc().toIso8601String(),
        });

      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: state)));
      await tester.pumpAndSettle();

      expect(find.text('趋势与预算'), findsOneWidget);
      expect(find.text('本月预算（$month）'), findsOneWidget);
      // 预算总览：总预算 3000 / 已花 1300 / 还可花 1700，餐饮分类超支 100。
      expect(find.text('¥3000'), findsOneWidget);
      expect(find.text('¥1300'), findsOneWidget);
      expect(find.text('¥1700'), findsOneWidget);
      expect(find.text('已超支 ¥100'), findsOneWidget);
      // v1.7 三视图：默认首屏是收支（预算+报表）；没有作息记录时，作息 tab 给出说明卡片而不是空白。
      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pumpAndSettle();
      expect(find.textContaining('暂无作息与屏幕记录'), findsOneWidget);

      await tester.tap(find.byKey(const Key('trends-tab-finance')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('设置预算'));
      await tester.pumpAndSettle();
      expect(find.text('设置月度预算'), findsOneWidget);
      expect(find.textContaining('预算月份：$month'), findsOneWidget);

      // 非法金额：留在弹窗内给出错误提示，不调用后端。
      await tester.enterText(find.byType(TextFormField), '0');
      await tester.tap(find.text('保存预算'));
      await tester.pumpAndSettle();
      expect(find.textContaining('请输入大于 0 的金额'), findsOneWidget);
      expect(find.text('设置月度预算'), findsOneWidget);

      // 切换分类会带出该分类已有预算金额。
      await tester.tap(find.widgetWithText(ChoiceChip, '餐饮'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextFormField, '1200'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('设置月度预算'), findsNothing);
    });

    testWidgets('没有预算时显示引导文案，不显示假数据', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      state.metrics.clear();
      state.budgets.clear();
      state.transactions.clear();

      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: state)));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('还没有设置 ${state.currentMonthKey} 的预算'),
        findsOneWidget,
      );
      expect(find.text('设置预算'), findsOneWidget);
    });
  });

  group('我的页（widget）', () {
    testWidgets('字号与场景模式即时生效并写入本地偏好', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      state.apiKey = '';
      await tester.pumpWidget(MaterialApp(home: ProfilePage(state: state)));
      await tester.pumpAndSettle();

      // v1.8：深浅模式 / 主题色 / 字号 / 场景模式移入「我的 › 外观与首页」二级页。
      final appearanceRow = find.byKey(const ValueKey('profile_v18_appearance_row'));
      await tester.ensureVisible(appearanceRow);
      await tester.pumpAndSettle();
      await tester.tap(appearanceRow);
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('恢复标准'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      // 四个字号档位都可点。
      for (final label in const ['小号', '标准', '大号', '特大']) {
        expect(find.widgetWithText(ChoiceChip, label), findsOneWidget);
      }
      final bigChip = find.widgetWithText(ChoiceChip, '大号');
      await tester.ensureVisible(bigChip);
      await tester.pumpAndSettle();
      await tester.tap(bigChip);
      await tester.pumpAndSettle();
      expect(state.fontScale, closeTo(1.15, 1e-9));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('font_scale'), closeTo(1.15, 1e-9));

      // v2.3：场景与字号独立——旧「长辈大字模式」迁移为「个人模式 + 长辈大字」单独开关。
      final personalChip = find.byKey(const ValueKey('profile_v18_scene_personal'));
      await tester.ensureVisible(personalChip);
      await tester.pumpAndSettle();
      await tester.tap(personalChip);
      await tester.pumpAndSettle();
      expect(state.sceneMode, 'personal');
      expect(prefs.getString('scene_mode'), 'personal');
      expect(state.fontScale, closeTo(1.15, 1e-9), reason: '切换场景不改独立字号配置');

      final bigFontSwitch = find.byKey(const ValueKey('elder_big_font_switch'));
      await tester.scrollUntilVisible(
        bigFontSwitch,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(bigFontSwitch);
      await tester.pumpAndSettle();
      expect(state.fontScale, closeTo(1.22, 1e-9));
      expect(prefs.getDouble('font_scale'), closeTo(1.22, 1e-9));
      expect(state.sceneMode, 'personal', reason: '长辈大字单独开关不改场景');

      final resetBtn = find.text('恢复标准');
      await tester.scrollUntilVisible(
        resetBtn,
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(resetBtn);
      await tester.pumpAndSettle();
      expect(state.fontScale, closeTo(1.0, 1e-9));
      expect(prefs.getDouble('font_scale'), closeTo(1.0, 1e-9));
      // 未连接账号时没有「切换账号」入口，避免误清空本机配置。
      expect(find.text('切换账号'), findsNothing);
    });

    testWidgets('已连接账号时显示「切换账号」入口', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState()
        ..serverUrl = 'http://127.0.0.1:9'
        ..apiKey = 'demo-key';
      await tester.pumpWidget(MaterialApp(home: ProfilePage(state: state)));
      await tester.pumpAndSettle();

      // v1.8：服务器连接与「切换账号」移入名片卡 / 「服务器连接与切换」二级页。
      final connectionRow = find.byKey(const ValueKey('profile_v18_connection_row'));
      await tester.ensureVisible(connectionRow);
      await tester.pumpAndSettle();
      await tester.tap(connectionRow);
      await tester.pumpAndSettle();
      expect(find.text('账号与家庭成员管理'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('切换账号'),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.widgetWithText(OutlinedButton, '切换账号'), findsOneWidget);
    });
  });
}
