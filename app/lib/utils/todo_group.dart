/// 待办截止时间解析与分组（纯函数，不依赖 Flutter，便于单测）。
///
/// 规则：
/// - 只有日期（`YYYY-MM-DD`）的待办：截止当天算「今天」，当天不逾期，次日才逾期。
/// - 带具体时刻（`YYYY-MM-DD HH:mm` / ISO `T` 分隔等）的待办：过了该时刻才逾期。
/// - 置顶（`is_top_focus == 1`）的未完成项单独进入「已置顶」组，但仍保留其逾期/今天状态标记。
/// - 已完成（`is_completed == 1`）的项只进入「已完成」，永远不计逾期。
library;

/// 解析后的截止信息。
class TodoDue {
  /// 本地截止时刻；仅日期时为当日 00:00。
  final DateTime at;

  /// 是否带具体时刻（false 表示仅日期）。
  final bool hasTime;

  const TodoDue({required this.at, required this.hasTime});

  @override
  String toString() => 'TodoDue($at, hasTime: $hasTime)';
}

/// 待办的时间状态（与是否置顶无关）。
enum TodoTiming {
  /// 没有截止时间（或无法解析）。
  none,

  /// 已过截止日期/时刻。
  overdue,

  /// 今天截止且尚未过点。
  today,

  /// 以后截止。
  later,

  /// 已完成，不参与逾期判断。
  completed,
}

/// 分组结果。四个进行中分组互斥，完成项单独在 [completed]。
class TodoGroups {
  final List<Map<String, dynamic>> pinned;
  final List<Map<String, dynamic>> overdue;
  final List<Map<String, dynamic>> today;
  final List<Map<String, dynamic>> later;
  final List<Map<String, dynamic>> completed;

  const TodoGroups({
    required this.pinned,
    required this.overdue,
    required this.today,
    required this.later,
    required this.completed,
  });

  int get activeCount =>
      pinned.length + overdue.length + today.length + later.length;

  bool get isEmpty => activeCount == 0 && completed.isEmpty;
}

final RegExp _duePattern = RegExp(
  r'^\s*(\d{4})-(\d{1,2})-(\d{1,2})'
  r'(?:[T ](\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?)?'
  r'\s*(Z|[+-]\d{2}:?\d{2})?\s*$',
);

/// 解析 `due_date`。空值、`'null'`、无法识别的格式返回 null。
///
/// 支持：`YYYY-MM-DD`、`YYYY-MM-DD HH:mm`、`YYYY-MM-DDTHH:mm:ss`、
/// 带毫秒/时区后缀的 ISO 字符串。无时区的按本地时间处理。
TodoDue? parseTodoDue(Object? raw) {
  if (raw == null) return null;
  final s = raw.toString().trim();
  if (s.isEmpty || s == 'null') return null;
  final m = _duePattern.firstMatch(s);
  if (m == null) return null;

  final year = int.parse(m.group(1)!);
  final month = int.parse(m.group(2)!);
  final day = int.parse(m.group(3)!);
  final hourStr = m.group(4);
  if (hourStr == null) {
    final d = DateTime(year, month, day);
    if (d.year != year || d.month != month || d.day != day) return null;
    return TodoDue(at: d, hasTime: false);
  }

  final tz = m.group(8);
  if (tz != null) {
    // 带时区：按绝对时刻解析并转本地，保证与 now 比较正确。
    final parsed = DateTime.tryParse(s);
    if (parsed == null) return null;
    return TodoDue(at: parsed.toLocal(), hasTime: true);
  }

  final hour = int.parse(hourStr);
  final minute = int.parse(m.group(5)!);
  final second = m.group(6) == null ? 0 : int.parse(m.group(6)!);
  if (hour > 23 || minute > 59 || second > 59) return null;
  final d = DateTime(year, month, day, hour, minute, second);
  if (d.year != year || d.month != month || d.day != day) return null;
  return TodoDue(at: d, hasTime: true);
}

int _dayNumber(DateTime d) => DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 86400000;

/// 纯时间维度的判定（不考虑置顶；已完成优先返回 [TodoTiming.completed]）。
TodoTiming todoTiming(Map<String, dynamic> todo, DateTime now) {
  if (todo['is_completed'] == 1) return TodoTiming.completed;
  final due = parseTodoDue(todo['due_date']);
  if (due == null) return TodoTiming.none;
  final diffDays = _dayNumber(due.at) - _dayNumber(now);
  if (!due.hasTime) {
    if (diffDays < 0) return TodoTiming.overdue;
    if (diffDays == 0) return TodoTiming.today;
    return TodoTiming.later;
  }
  // 有具体时刻：过点（严格晚于截止时刻）才算逾期；正好到点仍不算。
  if (due.at.isBefore(now)) return TodoTiming.overdue;
  if (diffDays <= 0) return TodoTiming.today;
  return TodoTiming.later;
}

int _compareDue(TodoDue? a, TodoDue? b) {
  if (a == null && b == null) return 0;
  if (a == null) return 1; // 无截止排最后
  if (b == null) return -1;
  return a.at.compareTo(b.at);
}

class _Entry {
  final Map<String, dynamic> todo;
  final TodoDue? due;
  final TodoTiming timing;
  final int index;
  final String createdAt;
  _Entry(this.todo, this.due, this.timing, this.index, this.createdAt);
}

int _compareEntry(_Entry a, _Entry b) {
  final c = _compareDue(a.due, b.due);
  if (c != 0) return c;
  final cc = b.createdAt.compareTo(a.createdAt); // 同截止时间：新建的在前
  if (cc != 0) return cc;
  return a.index.compareTo(b.index);
}

/// 按传入的 [now] 把 todos 分为 已置顶 / 逾期 / 今天 / 以后 / 已完成。
///
/// 不修改入参列表与其中的 Map。组内排序：截止时间升序（无截止排最后），
/// 同截止时间按 `created_at` 倒序，再按原始顺序。
TodoGroups groupTodos(List<Map<String, dynamic>> todos, DateTime now) {
  final pinned = <_Entry>[];
  final overdue = <_Entry>[];
  final today = <_Entry>[];
  final later = <_Entry>[];
  final completed = <Map<String, dynamic>>[];

  for (var i = 0; i < todos.length; i++) {
    final t = todos[i];
    if (t['is_completed'] == 1) {
      completed.add(t);
      continue;
    }
    final due = parseTodoDue(t['due_date']);
    final timing = todoTiming(t, now);
    final entry = _Entry(t, due, timing, i, (t['created_at'] ?? '').toString());
    if (t['is_top_focus'] == 1) {
      pinned.add(entry);
      continue;
    }
    switch (timing) {
      case TodoTiming.overdue:
        overdue.add(entry);
      case TodoTiming.today:
        today.add(entry);
      case TodoTiming.none:
      case TodoTiming.later:
      case TodoTiming.completed:
        later.add(entry);
    }
  }

  pinned.sort(_compareEntry);
  overdue.sort(_compareEntry);
  today.sort(_compareEntry);
  later.sort(_compareEntry);

  return TodoGroups(
    pinned: [for (final e in pinned) e.todo],
    overdue: [for (final e in overdue) e.todo],
    today: [for (final e in today) e.todo],
    later: [for (final e in later) e.todo],
    completed: completed,
  );
}

String _two(int v) => v.toString().padLeft(2, '0');

String _dateLabel(DateTime d, DateTime now) =>
    d.year == now.year ? '${d.month}月${d.day}日' : '${d.year}年${d.month}月${d.day}日';

/// 展示用截止文案（不区分颜色/徽标，仅文字）。
///
/// - 仅日期且今天到期：`今天截止`（无时刻，不虚构时间）。
/// - 仅日期其他日子：`明天截止` / `12月22日截止` / `已逾期 · 12月19日截止`。
/// - 带时刻：`今天 18:30 截止` / `明天 08:00 截止` / `已逾期 · 今天 09:00 截止`。
/// - [markOverdue] 为 false（如已完成项）时不加「已逾期 · 」前缀。
/// - 无截止或无法解析返回 null。
String? formatTodoDue(Object? raw, DateTime now, {bool markOverdue = true}) {
  final due = parseTodoDue(raw);
  if (due == null) return null;
  final diffDays = _dayNumber(due.at) - _dayNumber(now);
  final timing = _timingForDue(due, now);
  final prefix = (markOverdue && timing == TodoTiming.overdue) ? '已逾期 · ' : '';

  if (!due.hasTime) {
    if (diffDays == 0) return '今天截止';
    if (diffDays == 1) return '明天截止';
    if (diffDays == -1) return '$prefix昨天截止';
    return '$prefix${_dateLabel(due.at, now)}截止';
  }

  final hm = '${_two(due.at.hour)}:${_two(due.at.minute)}';
  if (diffDays == 0) return '$prefix今天 $hm 截止';
  if (diffDays == 1) return '明天 $hm 截止';
  if (diffDays == -1) return '$prefix昨天 $hm 截止';
  return '$prefix${_dateLabel(due.at, now)} $hm 截止';
}

TodoTiming _timingForDue(TodoDue due, DateTime now) {
  final diffDays = _dayNumber(due.at) - _dayNumber(now);
  if (!due.hasTime) {
    if (diffDays < 0) return TodoTiming.overdue;
    if (diffDays == 0) return TodoTiming.today;
    return TodoTiming.later;
  }
  if (due.at.isBefore(now)) return TodoTiming.overdue;
  if (diffDays <= 0) return TodoTiming.today;
  return TodoTiming.later;
}
