// LifeOS DS 2.0 全局主题构建器。
//
// `main.dart` 的 `_buildTheme` 直接委托到这里；测试可脱离 `LifeOsApp`
// 单独验证浅色 / 深色主题的底色、卡片、圆角、去边框与阴影参数。

import 'package:flutter/material.dart';

import 'tokens.dart';
import 'template_style.dart';

/// 给整套 textTheme 加上等宽数字（金额 / 时间在任意页面都对齐）。
TextTheme _withTabularFigures(TextTheme t) {
  TextStyle? f(TextStyle? s) => s?.copyWith(fontFeatures: kTabularFigures);
  return t.copyWith(
    displayLarge: f(t.displayLarge),
    displayMedium: f(t.displayMedium),
    displaySmall: f(t.displaySmall),
    headlineLarge: f(t.headlineLarge),
    headlineMedium: f(t.headlineMedium),
    headlineSmall: f(t.headlineSmall),
    titleLarge: f(t.titleLarge),
    titleMedium: f(t.titleMedium),
    titleSmall: f(t.titleSmall),
    bodyLarge: f(t.bodyLarge),
    bodyMedium: f(t.bodyMedium),
    bodySmall: f(t.bodySmall),
    labelLarge: f(t.labelLarge),
    labelMedium: f(t.labelMedium),
    labelSmall: f(t.labelSmall),
  );
}

/// 构建 DS 2.0 主题。
///
/// [brightness] 亮暗；[seed] 种子色（默认传 `kSeedColorOf(state.themeKey)`）。
ThemeData buildLifeOsTheme({
  required Brightness brightness,
  required Color seed,
  HomeTemplateStyle? template,
  bool followTemplateAccent = true,
}) {
  final isDark = brightness == Brightness.dark;
  final accent = template != null && followTemplateAccent ? template.accent : seed;
  final base = ColorScheme.fromSeed(seedColor: accent, brightness: brightness);
  final pageBg = template?.pageBg ?? (isDark ? kBgDark : kBgWarm);
  final cardBg = template?.cardBg ?? (isDark ? kCardDark : kCardLight);
  final customAccentSoft = Color.alphaBlend(
    accent.withValues(alpha: isDark ? 0.24 : 0.14),
    cardBg,
  );
  final mutedBg = template != null && followTemplateAccent
      ? template.accentSoft
      : (template != null ? customAccentSoft : (isDark ? kSurfaceMutedDark : kSurfaceMuted));
  final primary = template == null
      ? seed
      : followTemplateAccent
          ? accent
          : (isDark ? base.primary : seed);
  final onPrimary = primary.computeLuminance() > 0.179 ? Colors.black : Colors.white;
  final cs = base.copyWith(
    primary: primary,
    onPrimary: template == null ? Colors.white : onPrimary,
    primaryContainer: template == null ? base.primaryContainer : mutedBg,
    onPrimaryContainer: template != null && followTemplateAccent
        ? template.accent
        : (isDark ? base.onPrimaryContainer : primary),
    secondary: template != null ? base.secondary : isDark ? const Color(0xFFA9B8CC) : kMist,
    onSecondary: template != null ? base.onSecondary : isDark ? const Color(0xFF1A2430) : Colors.white,
    error: template == null ? kDanger : base.error,
    onError: template == null ? Colors.white : base.onError,
    surface: template?.pageBg ?? cardBg,
    onSurface: template?.ink ?? (isDark ? const Color(0xFFF1EEE8) : const Color(0xFF24211D)),
    onSurfaceVariant: template?.subInk ?? (isDark ? const Color(0xFFA9AEB8) : const Color(0xFF77726A)),
    outline: isDark ? const Color(0xFF5A606B) : const Color(0xFFA8A297),
    outlineVariant: template == null ? isDark ? const Color(0xFF2E333D) : const Color(0xFFE8E4DB) : Color.alphaBlend(template.hairline, cardBg),
    surfaceContainerLowest: template?.pageBg ?? (isDark ? kBgDark : kBgWarm),
    surfaceContainerLow: cardBg,
    surfaceContainer: cardBg,
    surfaceContainerHigh: mutedBg,
    surfaceContainerHighest: template?.heroTop ?? (isDark ? const Color(0xFF2B303B) : const Color(0xFFE9E5DC)),
  );

  final divider = template?.hairline ?? (isDark ? Colors.white.withValues(alpha: 0.06) : kDividerLight);
  // 浅色输入框完全去描边（BorderSide.none 宽度 0）；深色仅留 white 0.06 高光边。
  final inputBorderSide = isDark
      ? BorderSide(color: Colors.white.withValues(alpha: 0.06))
      : BorderSide.none;
  final controlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(kRadiusControl),
  );

  final baseText = ThemeData(
    brightness: brightness,
    useMaterial3: true,
    colorScheme: cs,
  ).textTheme;
  final textTheme = _withTabularFigures(
    baseText.apply(bodyColor: cs.onSurface, displayColor: cs.onSurface),
  ).copyWith(
    headlineLarge: TextStyle(
      fontSize: 30,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.7,
      height: 1.18,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    headlineMedium: TextStyle(
      fontSize: 26,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.6,
      height: 1.2,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    headlineSmall: TextStyle(
      fontSize: 23,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.45,
      height: 1.22,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    titleLarge: TextStyle(
      fontSize: 21,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.35,
      height: 1.25,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    titleMedium: TextStyle(
      fontSize: 16,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.1,
      height: 1.3,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    titleSmall: TextStyle(
      fontSize: 14,
      fontWeight: FontWeight.w600,
      height: 1.3,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    bodyLarge: TextStyle(
      fontSize: 15.5,
      fontWeight: FontWeight.w400,
      height: 1.5,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    bodyMedium: TextStyle(
      fontSize: 14,
      fontWeight: FontWeight.w400,
      height: 1.45,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    bodySmall: TextStyle(
      fontSize: 12.5,
      fontWeight: FontWeight.w400,
      height: 1.4,
      color: cs.onSurfaceVariant,
      fontFeatures: kTabularFigures,
    ),
    labelLarge: TextStyle(
      fontSize: 14,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.1,
      color: cs.onSurface,
      fontFeatures: kTabularFigures,
    ),
    labelMedium: TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      color: cs.onSurfaceVariant,
      fontFeatures: kTabularFigures,
    ),
    labelSmall: TextStyle(
      fontSize: 11,
      fontWeight: FontWeight.w500,
      letterSpacing: 0.2,
      color: cs.onSurfaceVariant,
      fontFeatures: kTabularFigures,
    ),
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: cs,
    scaffoldBackgroundColor: pageBg,
    canvasColor: pageBg,
    dividerColor: divider,
    cardColor: cardBg,
    popupMenuTheme: PopupMenuThemeData(
      color: cardBg, surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
    datePickerTheme: DatePickerThemeData(
      backgroundColor: cardBg, headerBackgroundColor: mutedBg, headerForegroundColor: cs.onSurface),
    searchBarTheme: SearchBarThemeData(
      backgroundColor: WidgetStatePropertyAll(cardBg), elevation: const WidgetStatePropertyAll(0)),
    timePickerTheme: TimePickerThemeData(backgroundColor: cardBg),
    tabBarTheme: TabBarThemeData(
      labelColor: primary, unselectedLabelColor: cs.onSurfaceVariant,
      indicatorColor: primary, dividerColor: divider,
      labelStyle: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700)),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: primary, foregroundColor: cs.onPrimary, elevation: 2),
    bottomAppBarTheme: BottomAppBarThemeData(color: cardBg, elevation: 0),
    menuTheme: MenuThemeData(style: MenuStyle(
      backgroundColor: WidgetStatePropertyAll(cardBg),
      surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent))),
    textSelectionTheme: TextSelectionThemeData(cursorColor: primary, selectionColor: primary.withValues(alpha:.22)),
    textTheme: textTheme,
    iconTheme: IconThemeData(color: cs.onSurfaceVariant, size: 22),
    dividerTheme: DividerThemeData(color: divider, thickness: 1),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: cs.primary,
      linearTrackColor: cs.primary.withValues(alpha: 0.12),
      circularTrackColor: cs.primary.withValues(alpha: 0.12),
    ),
    appBarTheme: AppBarTheme(
      toolbarHeight: template == null ? null : 50,
      backgroundColor: pageBg,
      foregroundColor: cs.onSurface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      iconTheme: IconThemeData(color: cs.onSurface, size: 22),
      actionsIconTheme: IconThemeData(color: cs.onSurface, size: 22),
      titleTextStyle: TextStyle(
        color: cs.onSurface,
        fontSize: 21,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.3,
        fontFeatures: kTabularFigures,
      ),
    ),
    cardTheme: CardThemeData(
      color: cardBg,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.black.withValues(alpha: 0.04),
      elevation: template != null ? 0 : isDark ? 0 : 4,
      margin: EdgeInsets.only(bottom: template == null ? kGapCard : 8),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusCard),
        side: isDark
            ? BorderSide(color: Colors.white.withValues(alpha: 0.06))
            : BorderSide.none,
      ),
    ),
    drawerTheme: DrawerThemeData(
      backgroundColor: cardBg,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrimColor: Colors.black.withValues(alpha: 0.28),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.horizontal(right: Radius.circular(kRadiusSheet)),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: template?.barBg ?? cardBg,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      height: template == null ? 66 : 62,
      indicatorColor: template != null && followTemplateAccent
          ? template.accentSoft
          : cs.primary.withValues(alpha: isDark ? 0.24 : 0.16),
      indicatorShape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontSize: 11.5,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: selected ? cs.primary : cs.onSurfaceVariant,
          fontFeatures: kTabularFigures,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(
          size: 22,
          color: selected ? cs.primary : cs.onSurfaceVariant,
        );
      }),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: mutedBg,
      hintStyle: TextStyle(
        color: cs.onSurfaceVariant.withValues(alpha: 0.72),
        fontSize: 14,
      ),
      labelStyle: TextStyle(color: cs.onSurfaceVariant),
      floatingLabelStyle: TextStyle(color: cs.primary),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
        borderSide: inputBorderSide,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
        borderSide: inputBorderSide,
      ),
      disabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
        borderSide: inputBorderSide,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
        borderSide: BorderSide(color: cs.primary, width: 1.4),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
        borderSide: const BorderSide(color: kDanger, width: 1.2),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
        borderSide: const BorderSide(color: kDanger, width: 1.4),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: cardBg,
      modalBackgroundColor: cardBg,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      modalElevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: cardBg,
      surfaceTintColor: Colors.transparent,
      elevation: isDark ? 6 : 10,
      shadowColor: Colors.black.withValues(alpha: isDark ? 0.40 : 0.10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusCard + 4),
      ),
      titleTextStyle: TextStyle(
        color: cs.onSurface,
        fontSize: 18,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.2,
      ),
      contentTextStyle: TextStyle(
        color: cs.onSurfaceVariant,
        fontSize: 14,
        height: 1.45,
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: mutedBg,
      selectedColor: cs.primary.withValues(alpha: isDark ? 0.28 : 0.16),
      disabledColor: mutedBg.withValues(alpha: 0.6),
      surfaceTintColor: Colors.transparent,
      side: BorderSide.none,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      labelStyle: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w500,
        color: cs.onSurface,
      ),
      secondaryLabelStyle: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        color: cs.primary,
      ),
      checkmarkColor: cs.primary,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: cs.primary,
        foregroundColor: cs.onPrimary,
        disabledBackgroundColor: cs.onSurface.withValues(alpha: 0.12),
        disabledForegroundColor: cs.onSurface.withValues(alpha: 0.38),
        elevation: 0,
        shape: controlShape,
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: cs.primary,
        foregroundColor: cs.onPrimary,
        elevation: 0,
        shadowColor: Colors.transparent,
        shape: controlShape,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: cs.onSurface,
        side: BorderSide(color: isDark ? Colors.white.withValues(alpha: 0.10) : const Color(0xFFE2DDD3)),
        shape: controlShape,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: cs.primary,
        shape: controlShape,
      ),
    ),
    listTileTheme: ListTileThemeData(
      minVerticalPadding: 5, horizontalTitleGap: 10, minLeadingWidth: 28,
      iconColor: cs.onSurfaceVariant,
      textColor: cs.onSurface,
      shape: controlShape,
      titleTextStyle: TextStyle(
        fontSize: 14.5,
        fontWeight: FontWeight.w500,
        color: cs.onSurface,
      ),
      subtitleTextStyle: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w400,
        color: cs.onSurfaceVariant,
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        shape: WidgetStatePropertyAll(controlShape),
        side: WidgetStatePropertyAll(BorderSide(color: isDark ? Colors.white.withValues(alpha: 0.08) : const Color(0xFFE7E2D8))),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return cs.primary.withValues(alpha: isDark ? 0.26 : 0.14);
          }
          return mutedBg;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return cs.primary;
          return cs.onSurfaceVariant;
        }),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: isDark ? const Color(0xFF2C323D) : const Color(0xFF2F2B26),
      contentTextStyle: const TextStyle(
        color: Colors.white,
        fontSize: 13.5,
        fontWeight: FontWeight.w500,
        height: 1.35,
      ),
      actionTextColor: isDark ? const Color(0xFFF0B79F) : const Color(0xFFF3C4AE),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return cs.onPrimary;
        }
        return isDark ? const Color(0xFFB7BCC6) : const Color(0xFFFFFFFF);
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return cs.primary;
        return isDark ? const Color(0xFF3A404C) : const Color(0xFFDDD8CF);
      }),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      side: BorderSide(color: cs.outline, width: 1.4),
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return cs.primary;
        return Colors.transparent;
      }),
    ),
    radioTheme: RadioThemeData(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return cs.primary;
        return cs.outline;
      }),
    ),
  );
}
