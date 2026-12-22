import 'package:flutter/material.dart';

import '../utils/home_template_prefs.dart';

/// 每套模板的独立底色、页头色与强调色（深浅色自适应）。
class HomeTemplateStyle {
  const HomeTemplateStyle({
    required this.pageBg,
    required this.heroTop,
    required this.cardBg,
    required this.accent,
    required this.accentSoft,
    required this.hairline,
    required this.barBg,
  });

  final Color pageBg;
  final Color heroTop;
  final Color cardBg;
  final Color accent;
  final Color accentSoft;
  final Color hairline;
  final Color barBg;

  static HomeTemplateStyle of(HomeTemplate template, {required bool dark}) {
    if (dark) {
      return switch (template) {
        HomeTemplate.mountains => const HomeTemplateStyle(
          pageBg: Color(0xFF101716),
          heroTop: Color(0xFF192B28),
          cardBg: Color(0xFF16201E),
          accent: Color(0xFF63B3A4),
          accentSoft: Color(0xFF1C302C),
          hairline: Color(0xFF263834),
          barBg: Color(0xFF151E1C),
        ),
        HomeTemplate.timeline => const HomeTemplateStyle(
          pageBg: Color(0xFF171310),
          heroTop: Color(0xFF241C16),
          cardBg: Color(0xFF1F1A16),
          accent: Color(0xFFD6896B),
          accentSoft: Color(0xFF2D211A),
          hairline: Color(0xFF3A2F26),
          barBg: Color(0xFF1E1914),
        ),
        HomeTemplate.leisure => const HomeTemplateStyle(
          pageBg: Color(0xFF12121A),
          heroTop: Color(0xFF1F1C33),
          cardBg: Color(0xFF1A1926),
          accent: Color(0xFF8F84E0),
          accentSoft: Color(0xFF25213B),
          hairline: Color(0xFF2E2A45),
          barBg: Color(0xFF181722),
        ),
      };
    }

    return switch (template) {
      HomeTemplate.mountains => const HomeTemplateStyle(
        pageBg: Color(0xFFFCFAF4),
        heroTop: Color(0xFFCFE5E0),
        cardBg: Color(0xFFFFFFFF),
        accent: Color(0xFF246857),
        accentSoft: Color(0xFFE5EFE8),
        hairline: Color(0x1924453C),
        barBg: Color(0xFFE5EFE8),
      ),
      HomeTemplate.timeline => const HomeTemplateStyle(
        pageBg: Color(0xFFFFF9EF),
        heroTop: Color(0xFFF2E0CC),
        cardBg: Color(0xFFFFFCF7),
        accent: Color(0xFFA34C31),
        accentSoft: Color(0xFFF9E6D7),
        hairline: Color(0x227E6A5E),
        barBg: Color(0xFFF9E6D7),
      ),
      HomeTemplate.leisure => const HomeTemplateStyle(
        pageBg: Color(0xFFF4F4FC),
        heroTop: Color(0xFFD7D6F4),
        cardBg: Color(0xFFFFFFFF),
        accent: Color(0xFF574FAF),
        accentSoft: Color(0xFFE4E3FA),
        hairline: Color(0x225D5C7C),
        barBg: Color(0xFFE4E3FA),
      ),
    };
  }
}
