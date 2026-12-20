import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/main.dart';

void main() {
  testWidgets('LifeOS app renders 4 bottom tabs', (WidgetTester tester) async {
    await tester.pumpWidget(const LifeOsApp());
    // 首页分组/快捷区也可能出现「家庭」「今日」等文字，这里限定在底部导航栏内断言。
    final nav = find.byType(NavigationBar);
    expect(nav, findsOneWidget);
    for (final label in const ['今日', '行动记账', '家庭', '我的']) {
      expect(find.descendant(of: nav, matching: find.text(label)), findsOneWidget);
    }
    expect(find.byType(NavigationDestination), findsNWidgets(4));
  });
}
