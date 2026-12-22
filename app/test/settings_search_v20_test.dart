// v2.0 设置扁平化搜索：不改「我的」一级页 3 区块结构，通过二级搜索页拉平所有设置入口。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/pages/settings/settings_search_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('我的页入口进入全部设置搜索页，输入即筛并可按关键词命中多个设置', (tester) async {
    tester.view.physicalSize = const Size(500, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final state = AppState();
    state.apiKey = '';
    state.currentMember = {'id': 'm1', 'name': '小明', 'role': 'member'};
    await tester.pumpWidget(MaterialApp(home: ProfilePage(state: state)));
    await tester.pumpAndSettle();

    // 一级页仍然没有内联输入框（保持 profile-slim 约定）。
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byKey(const ValueKey('profile_v20_settings_search')));
    await tester.pumpAndSettle();
    expect(find.text('全部设置'), findsOneWidget);
    expect(find.byKey(const ValueKey('settings_search_input')), findsOneWidget);
    // 未搜索时扁平列出全部设置。
    for (final title in const ['外观与首页', '数据备份与导出', '服务器连接与切换']) {
      expect(find.byKey(ValueKey('settings_search_item_$title')), findsOneWidget, reason: '缺少设置项 $title');
    }

    await tester.enterText(find.byKey(const ValueKey('settings_search_input')), '备份');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('settings_search_item_数据备份与导出')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings_search_item_外观与首页')), findsNothing);

    await tester.enterText(find.byKey(const ValueKey('settings_search_input')), '主题');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('settings_search_item_外观与首页')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings_search_item_数据备份与导出')), findsNothing);

    await tester.enterText(find.byKey(const ValueKey('settings_search_input')), '不存在的设置xyz');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('settings_search_empty')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('settings_search_clear')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('settings_search_item_数据备份与导出')), findsOneWidget);
  });

  test('buildSettingsSearchEntries 覆盖核心设置并按关键词可搜', () {
    final state = AppState();
    final entries = buildSettingsSearchEntries(state);
    expect(entries.length, greaterThanOrEqualTo(10));
    expect(entries.where((e) => e.matches('分类规则')).map((e) => e.title), contains('记账分类规则'));
    expect(entries.where((e) => e.matches('农历')).map((e) => e.title), contains('纪念日与提醒'));
    expect(entries.where((e) => e.matches('gpa')).map((e) => e.title), contains('成绩 / 快递 / 服药 / 心愿'));
    expect(entries.where((e) => e.matches('  ')).length, entries.length);
  });
}
