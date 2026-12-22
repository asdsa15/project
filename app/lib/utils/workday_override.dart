// LifeOS v2.4 · M6 法定调休补班覆盖、个人排班优先级与高德导航安全 URI 构建。
//
// 优先级（从高到低）：
//  1. 个人排班覆盖（[personalShiftOverrides]，`YYYY-MM-DD -> true(上班)/false(休息)`）
//  2. 年度法定休假/补班表（如 2026-01-02 休、2026-01-04 补班）
//  3. 常规周一至周五上班、周六周日休息

/// 2026 年元旦调休核验样本（按方案 §4.3 M6 验收要求内置）。
const Map<String, bool> kBuiltinWorkdayOverrides2026 = <String, bool>{
  '2026-01-01': false, // 元旦休
  '2026-01-02': false, // 调休休
  '2026-01-03': false, // 周六休
  '2026-01-04': true, // 周日调休补班
};

enum WorkdayKind {
  work('上班'),
  rest('休息');

  const WorkdayKind(this.label);
  final String label;
}

class WorkdayDecision {
  const WorkdayDecision({
    required this.kind,
    required this.source,
    required this.reason,
  });

  final WorkdayKind kind;

  /// `'personal_shift'` | `'holiday_override'` | `'weekend'` | `'weekday'`
  final String source;
  final String reason;

  bool get isWorkday => kind == WorkdayKind.work;
}

String _dateKey(DateTime d) {
  final m = d.month.toString().padLeft(2, '0');
  final day = d.day.toString().padLeft(2, '0');
  return '${d.year}-$m-$day';
}

/// 计算指定日期是否为上班日，明确返回判定来源。
WorkdayDecision resolveWorkday(
  DateTime date, {
  Map<String, bool>? holidayWorkdayOverrides,
  Map<String, bool>? personalShiftOverrides,
}) {
  final key = _dateKey(date);

  // 1) 个人轮班/排班覆盖优先
  if (personalShiftOverrides != null && personalShiftOverrides.containsKey(key)) {
    final isWork = personalShiftOverrides[key]!;
    return WorkdayDecision(
      kind: isWork ? WorkdayKind.work : WorkdayKind.rest,
      source: 'personal_shift',
      reason: isWork ? '个人排班：上班' : '个人排班：休息',
    );
  }

  // 2) 年度调休补班覆盖
  final table = holidayWorkdayOverrides ??
      (date.year == 2026 ? kBuiltinWorkdayOverrides2026 : const <String, bool>{});
  if (table.containsKey(key)) {
    final isWork = table[key]!;
    return WorkdayDecision(
      kind: isWork ? WorkdayKind.work : WorkdayKind.rest,
      source: 'holiday_override',
      reason: isWork ? '调休补班' : '法定节假日/调休休息',
    );
  }

  // 3) 常规周末/工作日
  if (date.weekday == DateTime.saturday || date.weekday == DateTime.sunday) {
    return const WorkdayDecision(
      kind: WorkdayKind.rest,
      source: 'weekend',
      reason: '周末休息',
    );
  }
  return const WorkdayDecision(
    kind: WorkdayKind.work,
    source: 'weekday',
    reason: '常规工作日',
  );
}

/// 构建高德地图导航/搜索 URI（仅在用户明确点击后调起；失败应保留复制地址按钮）。
Uri buildAmapSearchUri(String address) {
  final clean = address.trim();
  return Uri.parse(
    'amapuri://poi?keywords=${Uri.encodeQueryComponent(clean)}&sourceApplication=LifeOS',
  );
}

/// 高德网页版回退 URI（未安装高德 App 时供用户选择）。
Uri buildAmapWebFallbackUri(String address) {
  final clean = address.trim();
  return Uri.parse(
    'https://uri.amap.com/search?keyword=${Uri.encodeQueryComponent(clean)}&src=LifeOS',
  );
}
