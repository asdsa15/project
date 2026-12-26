// DS 2.0 设计系统测试：tokens 值 + 全局主题（暖底、去边框、漫射阴影、大圆角、
// 等宽数字、深色高光边、五色 seed 可换）。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/theme/app_theme.dart';
import 'package:lifeos_app/theme/tokens.dart';

void main() {
  group('DS 2.0 tokens', () {
    test('既有导出名全部保留且数值符合 DS 2.0', () {
      // 种子：5 个可换，首项默认暖陶土，其余低饱和；key 沿用 v1.7 持久化值。
      expect(kSeedColors, hasLength(5));
      expect(kSeedColors.toSet(), hasLength(5));
      expect(kSeedColors.first, kTerracotta);
      expect(kSeedColors.first, const Color(0xFFB8623F));
      expect(kSeedKeys, ['blue', 'indigo', 'amber', 'rose', 'slate']);
      expect(kThemeSeedColors.length, 5);
      for (var i = 0; i < kSeedKeys.length; i++) {
        expect(kThemeSeedColors[kSeedKeys[i]], kSeedColors[i]);
      }
      expect(kSeedColorOf('blue'), kTerracotta);
      expect(kSeedColorOf('rose'), kSeedColors[3]);
      expect(kSeedColorOf('unknown'), kSeedColors.first);
      expect(kSeedColorOf(null), kSeedColors.first);
      // 其余 seed 低饱和（HSL 饱和度明显低于旧版高饱和蓝/靛/橙/玫红）。
      for (final c in kSeedColors.skip(1)) {
        expect(HSLColor.fromColor(c).saturation, lessThanOrEqualTo(0.50));
      }

      // 表面色。
      expect(kBgWarm, const Color(0xFFF7F6F2));
      expect(kCardLight, const Color(0xFFFFFFFF));
      expect(kBgDark, const Color(0xFF111318));
      expect(kCardDark, const Color(0xFF1B1F27));
      expect(kSurfaceMuted, const Color(0xFFEFECE5));
      expect(kSurfaceMutedDark, const Color(0xFF232833));

      // 圆角 / 间距 / 内边距。
      expect(kRadiusHero, 28);
      expect(kRadiusCard, 20);
      expect(kRadiusControl, 14);
      expect(kGapCard, 12);
      expect(kGapCard, inInclusiveRange(12, 14));
      expect(kGapPage, 12);
      expect(kGapItem, 8);
      expect(kPadCard, 16);

      // 辅助语义色：鼠尾草绿 / 柔和珊瑚红 / 雾霾蓝；语义别名保持一致。
      expect(kSage, const Color(0xFF6B927A));
      expect(kCoral, const Color(0xFFD07A6E));
      expect(kMist, const Color(0xFF7A91AC));
      expect(kDanger, const Color(0xFFC25B52));
      expect(kWarning, kCoral);
      expect(kSuccess, kSage);

      // 漫射阴影：alpha≈0.04、blur 12、offset (0,4)。
      expect(kShadowCard, hasLength(1));
      final shadow = kShadowCard.single;
      expect(shadow.blurRadius, 12);
      expect(shadow.offset, const Offset(0, 4));
      expect(shadow.color.a, closeTo(0.04, 0.002));
      expect(shadow.color, const Color(0x0A000000));

      // 排版 token：标题 + 金额/时间 tabularFigures。
      expect(kTitleStyle.fontWeight, FontWeight.w700);
      expect(kAmountStyle.fontFeatures, contains(const FontFeature.tabularFigures()));
      expect(kTimeStyle.fontFeatures, contains(const FontFeature.tabularFigures()));
      expect(kTabularFigures, contains(const FontFeature.tabularFigures()));

      // 兼容辅助：浅色取消 1px 深灰描边；深色仅 white 0.06 高光边。
      final lightCs = ColorScheme.fromSeed(seedColor: kSeedColors.first);
      final darkCs = ColorScheme.fromSeed(
        seedColor: kSeedColors.first,
        brightness: Brightness.dark,
      );
      expect(kCardBorder(lightCs), Colors.transparent);
      expect(kCardBorder(darkCs), Colors.white.withValues(alpha: 0.06));
      expect(kCardBorder(darkCs).a, closeTo(0.06, 0.002));
      expect(kCardShadowOf(lightCs), kShadowCard);
      expect(kCardShadowOf(darkCs), isEmpty);
      expect(kPageBackgroundOf(lightCs), lightCs.surfaceContainerLowest);
      expect(kPageBackgroundOf(darkCs), darkCs.surfaceContainerLowest);
      expect(kCardColorOf(lightCs), lightCs.surfaceContainerLow);
      expect(kCardColorOf(darkCs), darkCs.surfaceContainerLow);
    });

    test('五个 seed 都能构建主题且 primary 跟随 seed', () {
      for (final seed in kSeedColors) {
        for (final brightness in Brightness.values) {
          final theme = buildLifeOsTheme(brightness: brightness, seed: seed);
          expect(theme.colorScheme.primary, seed);
          expect(theme.colorScheme.brightness, brightness);
        }
      }
    });
  });

  group('全局 Theme（buildLifeOsTheme）', () {
    test('浅色：暖米白底、纯白卡片、无描边、漫射阴影、大圆角、等宽数字', () {
      final theme = buildLifeOsTheme(
        brightness: Brightness.light,
        seed: kSeedColors.first,
      );
      final cs = theme.colorScheme;

      expect(theme.brightness, Brightness.light);
      expect(theme.useMaterial3, isTrue);
      expect(theme.scaffoldBackgroundColor, kBgWarm);
      expect(theme.canvasColor, kBgWarm);
      expect(cs.primary, kTerracotta);
      expect(cs.secondary, kMist);
      expect(cs.error, kDanger);
      expect(cs.surface, kCardLight);

      // AppBar：暖底、无阴影、无 tint。
      expect(theme.appBarTheme.backgroundColor, kBgWarm);
      expect(theme.appBarTheme.elevation, 0);
      expect(theme.appBarTheme.surfaceTintColor, Colors.transparent);

      // Card：纯白、无边框、elevation 4 + 0.04 阴影色、20dp 圆角、底边距 12。
      final card = theme.cardTheme;
      expect(card.color, kCardLight);
      expect(card.elevation, 4);
      expect(card.shadowColor, Colors.black.withValues(alpha: 0.04));
      expect(card.margin, const EdgeInsets.only(bottom: kGapCard));
      expect(card.surfaceTintColor, Colors.transparent);
      final cardShape = card.shape! as RoundedRectangleBorder;
      expect(cardShape.borderRadius, BorderRadius.circular(20));
      expect(cardShape.side, BorderSide.none);

      // NavigationBar：纯白底、陶土指示器、14dp 胶囊。
      final nav = theme.navigationBarTheme;
      expect(nav.backgroundColor, kCardLight);
      expect(nav.elevation, 0);
      expect(nav.surfaceTintColor, Colors.transparent);
      // v2.5.5 起浅色指示器不透明度由 0.14 调为 0.16（深色 0.24），提升可见度。
      expect(nav.indicatorColor, cs.primary.withValues(alpha: 0.16));
      expect(nav.indicatorShape, isA<RoundedRectangleBorder>());
      expect(
        (nav.indicatorShape! as RoundedRectangleBorder).borderRadius,
        BorderRadius.circular(kRadiusControl),
      );

      // Input：暖灰底、去描边（transparent）、14dp 圆角；聚焦用陶土强调。
      final input = theme.inputDecorationTheme;
      expect(input.filled, isTrue);
      expect(input.fillColor, kSurfaceMuted);
      final enabled = input.enabledBorder! as OutlineInputBorder;
      expect(enabled.borderRadius, BorderRadius.circular(kRadiusControl));
      expect(enabled.borderSide, BorderSide.none);
      expect(enabled.borderSide.width, 0);
      final border = input.border! as OutlineInputBorder;
      expect(border.borderSide, BorderSide.none);
      final focused = input.focusedBorder! as OutlineInputBorder;
      expect(focused.borderSide.color, kTerracotta);

      // BottomSheet：纯白、顶部 24dp 圆角。
      expect(theme.bottomSheetTheme.backgroundColor, kCardLight);
      expect(theme.bottomSheetTheme.modalBackgroundColor, kCardLight);
      final sheetShape = theme.bottomSheetTheme.shape! as RoundedRectangleBorder;
      expect(
        sheetShape.borderRadius,
        const BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      );

      // Dialog：纯白、大圆角。
      expect(theme.dialogTheme.backgroundColor, kCardLight);
      final dialogShape = theme.dialogTheme.shape! as RoundedRectangleBorder;
      expect(
        dialogShape.borderRadius,
        BorderRadius.circular(kRadiusCard + 4),
      );

      // Chip：胶囊、无边框。
      expect(theme.chipTheme.backgroundColor, kSurfaceMuted);
      expect(theme.chipTheme.side, BorderSide.none);
      expect(
        (theme.chipTheme.shape! as RoundedRectangleBorder).borderRadius,
        BorderRadius.circular(kRadiusControl),
      );

      // 按钮控件同样 14dp 胶囊。
      final actionShape = theme.outlinedButtonTheme.style?.shape?.resolve(<WidgetState>{});
      expect(actionShape, isA<RoundedRectangleBorder>());
      expect(
        (actionShape! as RoundedRectangleBorder).borderRadius,
        BorderRadius.circular(kRadiusControl),
      );

      // 排版：金额/时间 tabularFigures 贯穿整套 textTheme。
      expect(theme.textTheme.bodyMedium?.fontFeatures, contains(const FontFeature.tabularFigures()));
      expect(theme.textTheme.titleLarge?.fontFeatures, contains(const FontFeature.tabularFigures()));
      expect(theme.textTheme.labelSmall?.fontFeatures, contains(const FontFeature.tabularFigures()));
      expect(theme.textTheme.bodyMedium?.color, cs.onSurface);
    });

    test('深色：炭黑底、深灰卡片、仅 white 0.06 高光边、无投影', () {
      final theme = buildLifeOsTheme(
        brightness: Brightness.dark,
        seed: kSeedColors.first,
      );
      final cs = theme.colorScheme;

      expect(theme.brightness, Brightness.dark);
      expect(theme.scaffoldBackgroundColor, kBgDark);
      expect(cs.primary, kTerracotta);
      expect(cs.surface, kCardDark);

      expect(theme.appBarTheme.backgroundColor, kBgDark);
      expect(theme.appBarTheme.elevation, 0);

      final card = theme.cardTheme;
      expect(card.color, kCardDark);
      expect(card.elevation, 0);
      expect(card.surfaceTintColor, Colors.transparent);
      final shape = card.shape! as RoundedRectangleBorder;
      expect(shape.borderRadius, BorderRadius.circular(kRadiusCard));
      expect(shape.side.color, Colors.white.withValues(alpha: 0.06));
      expect(shape.side.color.a, closeTo(0.06, 0.002));
      expect(shape.side.width, 1);

      expect(theme.navigationBarTheme.backgroundColor, kCardDark);
      expect(theme.inputDecorationTheme.fillColor, kSurfaceMutedDark);
      expect(
        (theme.inputDecorationTheme.enabledBorder! as OutlineInputBorder).borderSide.color,
        Colors.white.withValues(alpha: 0.06),
      );
      expect(theme.bottomSheetTheme.backgroundColor, kCardDark);
      expect(theme.bottomSheetTheme.modalBackgroundColor, kCardDark);
      expect(theme.dialogTheme.backgroundColor, kCardDark);
      expect(theme.chipTheme.backgroundColor, kSurfaceMutedDark);
      expect(theme.dividerColor, Colors.white.withValues(alpha: 0.06));
      // 深色标题/正文为暖白灰，而非纯白刺眼。
      expect(theme.textTheme.bodyMedium?.color?.computeLuminance(), lessThan(0.95));
    });

    testWidgets('Material 组件实际吸收主题：Card / AppBar / NavigationBar / FilledButton', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLifeOsTheme(brightness: Brightness.light, seed: kSeedColors.first),
          home: Scaffold(
            appBar: AppBar(title: const Text('标题')),
            body: Center(
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(kPadCard),
                  child: FilledButton(onPressed: () {}, child: const Text('记一笔')),
                ),
              ),
            ),
            bottomNavigationBar: NavigationBar(
              selectedIndex: 0,
              destinations: const [
                NavigationDestination(icon: Icon(Icons.wb_sunny_outlined), label: '今日'),
                NavigationDestination(icon: Icon(Icons.home_outlined), label: '家庭'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
      expect(scaffold.backgroundColor ?? Theme.of(tester.element(find.byType(Scaffold))).scaffoldBackgroundColor, kBgWarm);
      final material = tester.widget<Material>(
        find.descendant(of: find.byType(Card), matching: find.byType(Material)).first,
      );
      expect(material.color, kCardLight);
      expect(material.elevation, 4);
      expect(material.shadowColor, Colors.black.withValues(alpha: 0.04));
      expect(
        (material.shape! as RoundedRectangleBorder).borderRadius,
        BorderRadius.circular(kRadiusCard),
      );
      final appBarMaterial = tester.widget<Material>(
        find.descendant(of: find.byType(AppBar), matching: find.byType(Material)).first,
      );
      expect(appBarMaterial.color, kBgWarm);
      expect(tester.takeException(), isNull);
    });
  });
}
