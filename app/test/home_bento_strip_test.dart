import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/theme/template_style.dart';
import 'package:lifeos_app/utils/home_template_prefs.dart';
import 'package:lifeos_app/widgets/home/home_bento_strip.dart';

void main() {
  test('computeHomeBentoTrafficStatus distinguishes weekday vs weekend', () {
    // 2026-12-22 is Tuesday (weekday 2 -> 2/7 in Chengdu preset)
    final tue = computeHomeBentoTrafficStatus(DateTime(2026, 12, 22));
    expect(tue.highlight, isTrue);
    expect(tue.value, contains('2/7'));

    // 2026-12-26 is Saturday (weekend -> 不限行)
    final sat = computeHomeBentoTrafficStatus(DateTime(2026, 12, 26));
    expect(sat.highlight, isFalse);
    expect(sat.value, '不限行');
  });

  testWidgets('HomeBentoStrip renders 4 cells cleanly on 360dp and 320dp without overflow', (tester) async {
    for (final width in const <double>[360, 320]) {
      tester.view.physicalSize = Size(width, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var tapped = '';
      final style = HomeTemplateStyle.of(HomeTemplate.mountains, dark: false);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(12),
              child: HomeBentoStrip(
                style: style,
                inkColor: Colors.black87,
                secondaryInkColor: Colors.black54,
                cells: <HomeBentoCellData>[
                  HomeBentoCellData(
                    keyName: 'weather',
                    icon: Icons.wb_sunny_outlined,
                    label: '天气',
                    value: '18° 晴',
                    onTap: () => tapped = 'weather',
                  ),
                  HomeBentoCellData(
                    keyName: 'oil',
                    icon: Icons.local_gas_station_outlined,
                    label: '油价',
                    value: '92# 7.65',
                    onTap: () => tapped = 'oil',
                  ),
                  HomeBentoCellData(
                    keyName: 'traffic',
                    icon: Icons.directions_car_outlined,
                    label: '今日限行',
                    value: '尾号 2/7',
                    highlight: true,
                    onTap: () => tapped = 'traffic',
                  ),
                  HomeBentoCellData(
                    keyName: 'packages',
                    icon: Icons.inventory_2_outlined,
                    label: '快递',
                    value: '2 件在途',
                    highlight: true,
                    onTap: () => tapped = 'packages',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'width=$width should not overflow');
      expect(find.byKey(const ValueKey('home_bento_strip')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_bento_traffic')));
      expect(tapped, 'traffic');
    }
  });
}
