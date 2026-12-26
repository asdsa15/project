// 家庭协作与计划统一入口的轻量冒烟测试：
//  - 普通 MaterialApp 下完整渲染八个入口与修正后的采购文案；
//  - 360dp / 大字体下可滚动查看全部入口且不溢出；
//  - 家庭 Tab 的固定入口卡可打开该页。
// 测试用普通 MaterialApp，入口页的 Material 类型与生产根应用一致。
// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_page.dart';
import 'package:lifeos_app/pages/family_plan_hub_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FamilyFakeState extends AppState {
  _FamilyFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = <String, dynamic>{
      'id': 'mA',
      'name': '我',
      'role': 'member',
    };
  }

  @override
  Future<void> syncAll() async {}

  @override
  Future<String> loadChatDraft() async => '';
}

const List<String> _hubTitles = <String>[
  '本次买了什么',
  '取件码与驿站',
  '找共同空闲',
  '家庭任务',
  '每周待决定',
  '出行准备',
  '财务日历',
  '售后管理',
];

void _useSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('普通 MaterialApp 下渲染八个入口与修正后的采购文案', (tester) async {
    _useSurface(tester, const Size(400, 1500));
    await tester.pumpWidget(
      MaterialApp(home: FamilyPlanHubPage(state: AppState())),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    for (final title in _hubTitles) {
      expect(find.text(title), findsOneWidget, reason: '缺少入口：$title');
    }

    // 采购入口改为 B 批「本次买了什么」执行流，而不是购买建议。
    expect(find.byKey(const ValueKey('plan_hub_purchase')), findsOneWidget);
    expect(find.text('采购决策'), findsNothing);
    expect(find.textContaining('要不要买、买哪款'), findsNothing);
    expect(find.textContaining('核对小票'), findsOneWidget);
    expect(find.textContaining('仍缺、替代品和临时加购'), findsOneWidget);

    // 首段说明：私人数据不进入家庭视图，只有明确分享的结果才可见。
    expect(find.textContaining('私人账本、支付记录、小票照片和取件码不会出现在家庭视图里'), findsOneWidget);
    expect(find.textContaining('只有你明确选择分享的结果'), findsOneWidget);
  });

  testWidgets('360dp 与大字体下可滚动查看全部入口', (tester) async {
    _useSurface(tester, const Size(360, 640));
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 640),
            textScaler: TextScaler.linear(1.6),
          ),
          child: FamilyPlanHubPage(state: AppState()),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    for (final title in _hubTitles) {
      await tester.scrollUntilVisible(
        find.text(title),
        120,
        scrollable: find.byType(Scrollable),
      );
      expect(find.text(title), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '大字体下渲染异常：$title');
    }
  });

  testWidgets('家庭 Tab 的固定入口可打开家庭协作与计划页', (tester) async {
    _useSurface(tester, const Size(400, 1500));
    final state = _FamilyFakeState();
    await tester.pumpWidget(MaterialApp(home: FamilyPage(state: state)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final entry = find.byKey(const ValueKey('family_plan_entry'));
    expect(entry, findsOneWidget);
    expect(find.text('家庭协作与计划'), findsOneWidget);

    // 位于「家庭聊天」之后、「家庭入口」分组之前。
    expect(
      tester.getTopLeft(entry).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey('family-entry-chat'))).dy,
      ),
    );
    expect(
      tester.getTopLeft(entry).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey('family-entries-edit'))).dy,
      ),
    );

    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(FamilyPlanHubPage), findsOneWidget);
    expect(find.text('本次买了什么'), findsOneWidget);
  });
}
