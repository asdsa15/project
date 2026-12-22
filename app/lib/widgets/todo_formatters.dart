// LifeOS v1.7 polish-a —— 收集箱 / 待办 / 记账的纯格式化与布局计算。
// 不依赖 BuildContext，便于单测；页面与 widget 测试共用同一套常量。

import 'dart:math' as math;

/// FloatingActionButton 标准高度（dp）。
const double kActionFabExtent = 56;

/// 列表末行与 FAB 之间保留的最小间距（dp）。
const double kActionFabGap = 20;

/// 列表末尾额外留白（与卡片阴影 / 圆角协调，dp）。
const double kActionListExtraTail = 12;

/// 带 FAB 的列表底部滚动留白：
/// `SafeArea 底部 + FAB 高度 + FAB 间距 + 额外留白`。
/// 保证滚动到最底时最后一行完整露出、不被 FAB 遮挡且可点击。
double actionListBottomPadding({
  required double safeAreaBottom,
  double fabExtent = kActionFabExtent,
  double gap = kActionFabGap,
  double extra = kActionListExtraTail,
}) {
  final safe = safeAreaBottom.isFinite ? math.max(0.0, safeAreaBottom) : 0.0;
  final fab = fabExtent.isFinite ? math.max(0.0, fabExtent) : 0.0;
  final spacing = gap.isFinite ? math.max(0.0, gap) : 0.0;
  final tail = extra.isFinite ? math.max(0.0, extra) : 0.0;
  return safe + fab + spacing + tail;
}

/// 把本地时间格式化为 `yyyy-MM-dd HH:mm`。
String formatLocalMinute(DateTime local) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// 收集箱时间展示：把任意 ISO / 本地时间字符串解析后转本地并格式化为
/// `yyyy-MM-dd HH:mm`。空值或无法解析时返回空串，绝不把原始 ISO 串直接展示。
String formatInboxTime(Object? raw) {
  if (raw == null) return '';
  final s = raw.toString().trim();
  if (s.isEmpty) return '';
  final parsed = DateTime.tryParse(s);
  if (parsed == null) return '';
  return formatLocalMinute(parsed.toLocal());
}

/// 金额千分位（两位小数，不带货币符号）：
/// `1234567.8` → `1,234,567.80`；负数保留负号；非法/非有限值回退 `0.00`。
String formatMoney(Object? value) {
  double? v;
  if (value is num) {
    v = value.toDouble();
  } else {
    v = double.tryParse((value ?? '').toString().replaceAll(',', '').trim());
  }
  if (v == null || !v.isFinite) return '0.00';
  final fixed = v.abs().toStringAsFixed(2);
  // 极小负数四舍五入后是 0.00：不显示 "-0.00"。
  final roundedZero = double.tryParse(fixed) == 0;
  final negative = v < 0 && !roundedZero;
  final dot = fixed.indexOf('.');
  final intPart = fixed.substring(0, dot);
  final decPart = fixed.substring(dot);
  final buf = StringBuffer();
  for (var i = 0; i < intPart.length; i++) {
    if (i > 0 && (intPart.length - i) % 3 == 0) buf.write(',');
    buf.write(intPart[i]);
  }
  return '${negative ? '-' : ''}$buf$decPart';
}
