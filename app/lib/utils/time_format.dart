// 服务端时间解析与留言时间展示（纯函数，不依赖 Flutter，便于单测）。
//
// 服务端 `created_at` / `updated_at` 等字段存的是 UTC（ISO-8601，带 Z），
// 旧代码直接 `substring(5, 16)` 展示，导致北京时间比真实时间少 8 小时。

/// 时区后缀：`Z` / `z` / `+08:00` / `-0500` 等。
final RegExp _zoneSuffix = RegExp(r'(?:[zZ]|[+-]\d{2}:?\d{2})$');

/// 纯日期 `yyyy-MM-dd`（不带时间，也不带时区）。
final RegExp _dateOnly = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// 解析服务端时间，返回**本地时区**的 [DateTime]；无法解析返回 null。
///
/// - 带 `Z` 或 `±hh:mm` 偏移：按标注的时区解析后转本地时间；
/// - 没有时区后缀：按 UTC 处理（服务端历史数据约定），再转本地时间；
/// - 纯日期 `yyyy-MM-dd`：按本地日历日期处理（不参与时刻比较）；
/// - `DateTime` 入参：原样转本地时间。
DateTime? parseServerTime(dynamic raw) {
  if (raw == null) return null;
  if (raw is DateTime) return raw.toLocal();
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  if (_dateOnly.hasMatch(text)) {
    final local = DateTime.tryParse(text);
    return local;
  }
  // 兼容 `2026-12-20 04:34:00` 与 `2026-12-20 04:34:00+08:00`：把日期与时间之间的空格换成 T。
  var normalized = text;
  if (!text.contains('T') && text.contains(' ')) {
    normalized = text.replaceFirst(' ', 'T');
  }
  final hasZone = _zoneSuffix.hasMatch(normalized);
  final parsed = DateTime.tryParse(hasZone ? normalized : '${normalized}Z');
  return parsed?.toLocal();
}

String _two(int v) => v.toString().padLeft(2, '0');

String _hourMinute(DateTime local) =>
    '${_two(local.hour)}:${_two(local.minute)}';

/// 把服务端时间格式化为留言时间（统一按本地时区展示）：
///
/// - 今天：`HH:mm`（如 `12:34`）
/// - 昨天：`昨天 HH:mm`
/// - 今年更早：`MM-dd HH:mm`（如 `12-20 04:34`）
/// - 跨年：`yyyy-MM-dd HH:mm`
///
/// [now] 仅供测试注入「当前时间」，默认 [DateTime.now]。无法解析时返回原始文本
/// （null / 空串返回空串），避免把一条坏数据整行吞掉。
String formatMessageTime(dynamic raw, {DateTime? now}) {
  final dt = parseServerTime(raw);
  if (dt == null) {
    return raw == null ? '' : raw.toString().trim();
  }
  final local = dt;
  final ref = (now ?? DateTime.now()).toLocal();
  // 用 UTC 日期做「相差几天」比较，避开夏令时导致的 23/25 小时误差。
  final today = DateTime.utc(ref.year, ref.month, ref.day);
  final day = DateTime.utc(local.year, local.month, local.day);
  final diffDays = today.difference(day).inDays;
  final hm = _hourMinute(local);
  if (diffDays == 0) return hm;
  if (diffDays == 1) return '昨天 $hm';
  if (local.year == ref.year) {
    return '${_two(local.month)}-${_two(local.day)} $hm';
  }
  return '${local.year}-${_two(local.month)}-${_two(local.day)} $hm';
}
