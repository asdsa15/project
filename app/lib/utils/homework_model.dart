// 作业纯逻辑（LifeOS v1.7 §7.1 / 契约 §4.7）。
//
// 包含：截止时间组合（due_date + due_time，空时刻按当天 23:59）、紧急度分组
// （已截止 / 今天 / 7天内 / 以后 / 无期限）、状态中文、排序、状态筛选、
// URL 校验与提交状态补丁。全部为纯函数 / 不可变模型，不依赖 Flutter。

const String kHomeworkStatusPending = 'pending';
const String kHomeworkStatusSubmitted = 'submitted';
const String kHomeworkStatusGraded = 'graded';
const String kHomeworkFilterAll = 'all';

/// 状态 → 中文标签。
const Map<String, String> kHomeworkStatusLabels = <String, String>{
  kHomeworkStatusPending: '待提交',
  kHomeworkStatusSubmitted: '已提交',
  kHomeworkStatusGraded: '已批改',
};

/// 状态筛选项（value, 中文标签），顺序：全部 / 待提交 / 已提交 / 已批改。
const List<Map<String, String>> kHomeworkStatusFilters = <Map<String, String>>[
  {'value': kHomeworkFilterAll, 'label': '全部'},
  {'value': kHomeworkStatusPending, 'label': '待提交'},
  {'value': kHomeworkStatusSubmitted, 'label': '已提交'},
  {'value': kHomeworkStatusGraded, 'label': '已批改'},
];

String normalizeHomeworkStatus(String? status) {
  final s = (status ?? '').trim().toLowerCase();
  if (s == kHomeworkStatusSubmitted || s == kHomeworkStatusGraded) return s;
  return kHomeworkStatusPending;
}

String homeworkStatusLabel(String? status) =>
    kHomeworkStatusLabels[normalizeHomeworkStatus(status)] ?? '待提交';

/// 紧急度分组（顺序即展示顺序：越靠前越紧急）。
enum HomeworkUrgency {
  overdue('已截止'),
  today('今天'),
  within7Days('7天内'),
  later('以后'),
  noDeadline('无期限');

  const HomeworkUrgency(this.label);

  final String label;
}

/// 解析 YYYY-MM-DD（也接受 M/D 不补零写法），非法返回 null。
DateTime? parseHomeworkYmd(String? raw) {
  final s = (raw ?? '').trim();
  final m = RegExp(r'^(\d{4})[-/](\d{1,2})[-/](\d{1,2})$').firstMatch(s);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (y < 1 || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  final dt = DateTime(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

String formatHomeworkYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 解析 HH:mm（也接受 H:mm），返回当天分钟数；非法返回 null。
int? parseHomeworkHm(String? raw) {
  final s = (raw ?? '').trim();
  final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(s);
  if (m == null) return null;
  final h = int.parse(m.group(1)!);
  final mi = int.parse(m.group(2)!);
  if (h < 0 || h > 23 || mi < 0 || mi > 59) return null;
  return h * 60 + mi;
}

String formatHomeworkHm(int minutes) {
  final m = ((minutes % 1440) + 1440) % 1440;
  return '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
}

/// 组合截止时间：`due_date` 缺失/非法 → null（无期限）；
/// `due_time` 为空/非法 → 当天 23:59。
DateTime? combineHomeworkDue(String? dueDate, String? dueTime) {
  final d = parseHomeworkYmd(dueDate);
  if (d == null) return null;
  final minutes = parseHomeworkHm(dueTime) ?? (23 * 60 + 59);
  return DateTime(d.year, d.month, d.day, minutes ~/ 60, minutes % 60);
}

/// 只保留日期部分。
DateTime homeworkDateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 计算 `dueAt` 相对 `now` 的紧急度。
///
/// 规则：
/// - 无截止时间 → 无期限；
/// - `dueAt` 早于 `now`（哪怕只早一分钟，含当天更早时刻）→ 已截止；
/// - 与 `now` 同一自然日 → 今天；
/// - 自然日差 1..7 天 → 7天内（第 7 天 23:59 仍属 7天内）；
/// - 自然日差 ≥ 8 天 → 以后。
HomeworkUrgency homeworkUrgencyFor(DateTime? dueAt, DateTime now) {
  if (dueAt == null) return HomeworkUrgency.noDeadline;
  if (dueAt.isBefore(now)) return HomeworkUrgency.overdue;
  final diff = DateTime.utc(dueAt.year, dueAt.month, dueAt.day)
      .difference(DateTime.utc(now.year, now.month, now.day))
      .inDays;
  if (diff <= 0) return HomeworkUrgency.today;
  if (diff <= 7) return HomeworkUrgency.within7Days;
  return HomeworkUrgency.later;
}

/// 作业不可变视图模型（由原始行派生）。
class HomeworkItem {
  const HomeworkItem({
    required this.raw,
    required this.id,
    required this.ownerId,
    required this.title,
    required this.courseId,
    required this.courseName,
    required this.status,
    required this.dueDate,
    required this.dueTime,
    required this.dueAt,
    required this.submittedAt,
    required this.resourceUrl,
    required this.description,
  });

  final Map<String, dynamic> raw;
  final String id;
  final String ownerId;
  final String title;
  final String courseId;
  final String courseName;

  /// 归一化状态：pending / submitted / graded。
  final String status;

  /// 归一化日期 YYYY-MM-DD；无截止日期时为 null。
  final String? dueDate;

  /// 归一化时刻 HH:mm；未填写时为 null（展示按 23:59）。
  final String? dueTime;

  /// 组合后的截止时间；无期限为 null。
  final DateTime? dueAt;
  final String? submittedAt;
  final String? resourceUrl;
  final String description;

  String get statusLabel => homeworkStatusLabel(status);

  bool get hasDeadline => dueAt != null;

  /// 有效截止时刻展示（空 due_time 按 23:59）。
  String get dueTimeLabel {
    if (dueAt == null) return '';
    final m = dueAt!.hour * 60 + dueAt!.minute;
    return formatHomeworkHm(m);
  }

  /// 例：`2026-12-25 18:00`；无期限时为 `无期限`。
  String get dueLabel => dueAt == null ? '无期限' : '$dueDate $dueTimeLabel';

  HomeworkUrgency urgencyAt(DateTime now) => homeworkUrgencyFor(dueAt, now);

  /// 仅「待提交」且已过截止时间才提示超期（已提交/已批改不再标红）。
  bool isOverdueAt(DateTime now) =>
      status == kHomeworkStatusPending && dueAt != null && dueAt!.isBefore(now);

  /// 距截止的自然日数；已过截止时间为负数，无期限为 null。
  int? daysUntil(DateTime now) {
    final due = dueAt;
    if (due == null) return null;
    return DateTime.utc(due.year, due.month, due.day)
        .difference(DateTime.utc(now.year, now.month, now.day))
        .inDays;
  }

  bool matchesStatusFilter(String filter) =>
      filter == kHomeworkFilterAll || filter.isEmpty || status == filter;

  factory HomeworkItem.fromRow(
    Map<String, dynamic> row, {
    Map<String, String> courseNames = const <String, String>{},
  }) {
    final id = (row['id'] ?? '').toString();
    final courseId = (row['course_id'] ?? row['course'] ?? '').toString().trim();
    final explicitName = (row['course_name'] ?? '').toString().trim();
    final legacyCourse =
        (row['course'] ?? '').toString().trim(); // 兼容旧字段/直接存课程名
    final mapped = courseNames[courseId]?.trim() ?? '';
    // 课程名优先级：课程表按 course_id 解析 → course_name → 旧字段 course（直接存名称）。
    final courseName = mapped.isNotEmpty
        ? mapped
        : (explicitName.isNotEmpty ? explicitName : legacyCourse);
    final rawDate = (row['due_date'] ?? '').toString().trim();
    final parsedDate = parseHomeworkYmd(rawDate);
    final rawTime = (row['due_time'] ?? '').toString().trim();
    final parsedTime = parseHomeworkHm(rawTime);
    final dueAt = combineHomeworkDue(
      parsedDate == null ? null : formatHomeworkYmd(parsedDate),
      parsedTime == null ? null : formatHomeworkHm(parsedTime),
    );
    final url = (row['resource_url'] ?? '').toString().trim();
    final submittedRaw = row['submitted_at'];
    final submitted = submittedRaw?.toString().trim() ?? '';
    return HomeworkItem(
      raw: Map<String, dynamic>.from(row),
      id: id,
      ownerId: (row['owner_id'] ?? '').toString(),
      title: (row['title'] ?? '').toString().trim(),
      courseId: courseId,
      courseName: courseName,
      status: normalizeHomeworkStatus(row['submit_status']?.toString()),
      dueDate: parsedDate == null ? null : formatHomeworkYmd(parsedDate),
      dueTime: parsedTime == null ? null : formatHomeworkHm(parsedTime),
      dueAt: dueAt,
      submittedAt: submitted.isEmpty ? null : submitted,
      resourceUrl: url.isEmpty ? null : url,
      description: (row['description'] ?? '').toString(),
    );
  }
}

/// 原始行列表 → 视图列表（保持原顺序）。
List<HomeworkItem> homeworkItems(
  Iterable<Map<String, dynamic>> rows, {
  Map<String, String> courseNames = const <String, String>{},
}) =>
    rows
        .map((r) => HomeworkItem.fromRow(r, courseNames: courseNames))
        .toList(growable: false);

/// 状态计数：`{'all': n, 'pending': .., 'submitted': .., 'graded': ..}`。
Map<String, int> homeworkStatusCounts(Iterable<HomeworkItem> items) {
  final counts = <String, int>{
    kHomeworkFilterAll: 0,
    kHomeworkStatusPending: 0,
    kHomeworkStatusSubmitted: 0,
    kHomeworkStatusGraded: 0,
  };
  for (final item in items) {
    counts[kHomeworkFilterAll] = counts[kHomeworkFilterAll]! + 1;
    counts[item.status] = (counts[item.status] ?? 0) + 1;
  }
  return counts;
}

/// 排序：截止时间升序（已截止中越早越靠前），无期限排最后；同截止按标题、id 稳定排序。
List<HomeworkItem> sortHomeworkItems(Iterable<HomeworkItem> items) {
  final list = items.toList();
  list.sort((a, b) {
    final ad = a.dueAt;
    final bd = b.dueAt;
    if (ad == null && bd == null) {
      final c = a.title.compareTo(b.title);
      return c != 0 ? c : a.id.compareTo(b.id);
    }
    if (ad == null) return 1;
    if (bd == null) return -1;
    final c = ad.compareTo(bd);
    if (c != 0) return c;
    final t = a.title.compareTo(b.title);
    return t != 0 ? t : a.id.compareTo(b.id);
  });
  return list;
}

/// 按紧急度分组后的分组模型。
class HomeworkGroup {
  const HomeworkGroup({required this.urgency, required this.items});

  final HomeworkUrgency urgency;
  final List<HomeworkItem> items;

  String get label => urgency.label;
  int get count => items.length;
}

/// 过滤 + 排序 + 分组。只返回非空分组，顺序为 已截止 / 今天 / 7天内 / 以后 / 无期限。
List<HomeworkGroup> groupHomeworkByUrgency(
  Iterable<HomeworkItem> items, {
  required DateTime now,
  String statusFilter = kHomeworkFilterAll,
}) {
  final filtered = items.where((i) => i.matchesStatusFilter(statusFilter));
  final sorted = sortHomeworkItems(filtered);
  final buckets = <HomeworkUrgency, List<HomeworkItem>>{
    for (final u in HomeworkUrgency.values) u: <HomeworkItem>[],
  };
  for (final item in sorted) {
    buckets[item.urgencyAt(now)]!.add(item);
  }
  return <HomeworkGroup>[
    for (final u in HomeworkUrgency.values)
      if (buckets[u]!.isNotEmpty)
        HomeworkGroup(urgency: u, items: List<HomeworkItem>.unmodifiable(buckets[u]!)),
  ];
}

/// 资源链接校验：仅接受带主机名的 http/https 绝对地址。
bool isValidHomeworkUrl(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return false;
  if (s.contains(' ')) return false;
  final uri = Uri.tryParse(s);
  if (uri == null) return false;
  final scheme = uri.scheme.toLowerCase();
  return (scheme == 'http' || scheme == 'https') && uri.host.isNotEmpty;
}

/// 空串 → null；合法 http/https → 返回 trim 后地址；否则 → null（表单另行提示错误）。
String? normalizeHomeworkUrl(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  return isValidHomeworkUrl(s) ? s : null;
}

/// 「标记已提交」补丁：status=submitted，submitted_at=当前 ISO 时间。
Map<String, dynamic> markHomeworkSubmitted(
  Map<String, dynamic> row,
  DateTime now,
) =>
    <String, dynamic>{
      ...row,
      'submit_status': kHomeworkStatusSubmitted,
      'submitted_at': now.toIso8601String(),
    };

/// 「撤销提交」补丁：回到 pending，submitted_at 清空。
Map<String, dynamic> undoHomeworkSubmission(Map<String, dynamic> row) =>
    <String, dynamic>{
      ...row,
      'submit_status': kHomeworkStatusPending,
      'submitted_at': null,
    };
