// LifeOS 2.6.x · C 批「家庭任务与车辆交接」客户端模型与纯函数。
//
// 隐私边界（与服务端安全视图一一对应）：
//  - 家务冲突只解析载荷里的 `conflict` 字段；该字段仅当次轮值人本人可见，
//    且只含重叠时段的 start/end，没有任何班次名称、地点或原因；
//  - 换班视图只保留成员显示名与状态，界面不会展示任何排班细节；
//  - 车辆分享条目故意不解析来源备注 `note`（服务端只把来源备注发给车主本人），
//    共享任务只用用户明确填写的 shared_note，请求体由 buildCreateErrandBody 收口。
// 本文件不依赖 Flutter，仅使用 Dart 核心库。

const List<String> _weekdayLabels = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

/// 本地日期 → `YYYY-MM-DD`（服务端接受的日期格式）。
String ymd(DateTime date) {
  final m = date.month.toString().padLeft(2, '0');
  final d = date.day.toString().padLeft(2, '0');
  return '${date.year}-$m-$d';
}

/// 解析 `YYYY-MM-DD`；非法输入返回 null。只保留日期部分。
DateTime? tryParseYmd(String? raw) {
  final text = raw?.trim() ?? '';
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(text)) return null;
  final dt = DateTime.tryParse(text);
  return dt == null ? null : DateTime(dt.year, dt.month, dt.day);
}

/// 在本地日历上加减天数（跨月/跨年/夏令时安全）。
DateTime addDays(DateTime date, int days) => DateTime(date.year, date.month, date.day + days);

/// 所在周的周一（本地零点）。
DateTime mondayOf(DateTime date) => addDays(date, -(date.weekday - 1));

String monthDay(DateTime date) => '${date.month}月${date.day}日';

String weekdayShort(int weekday) => _weekdayLabels[(weekday - 1).clamp(0, 6)];

/// 两个日期之间相差的自然日数（按 UTC 日历计算，避免夏令时误差）。
int _calendarDayDiff(DateTime date, DateTime today) {
  final a = DateTime.utc(date.year, date.month, date.day);
  final b = DateTime.utc(today.year, today.month, today.day);
  return a.difference(b).inDays;
}

/// 例如「今天 · 12月26日 周六」「明天 · 12月27日 周日」；非法日期原样返回。
String relativeDayLabel(String? raw, {DateTime? now}) {
  final date = tryParseYmd(raw);
  final fallback = raw?.trim() ?? '';
  if (date == null) return fallback.isEmpty ? '日期待定' : fallback;
  final today = now ?? DateTime.now();
  final diff = _calendarDayDiff(date, today);
  final base = '${monthDay(date)} ${weekdayShort(date.weekday)}';
  if (diff == 0) return '今天 · $base';
  if (diff == 1) return '明天 · $base';
  if (diff == -1) return '昨天 · $base';
  return base;
}

/// ISO 时间戳 → 本地「M月d日 HH:mm」。
String formatLocalDateTime(String? iso) {
  final text = iso?.trim() ?? '';
  if (text.isEmpty) return '—';
  final dt = DateTime.tryParse(text)?.toLocal();
  if (dt == null) return text;
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '${dt.month}月${dt.day}日 $hh:$mm';
}

/// 排班重叠时段只按起止时间展示，跨零点时标注「次日」。
String maskShiftRange(String start, String end) {
  final s = start.trim();
  final e = end.trim();
  if (s.isEmpty) return e;
  if (e.isEmpty) return s;
  final crossesMidnight = e.compareTo(s) <= 0;
  return crossesMidnight ? '$s–次日$e' : '$s–$e';
}

String formatMoney(num? amount) {
  if (amount == null) return '—';
  return '¥${amount.toStringAsFixed(2)}';
}

Map<String, dynamic> _asMap(Object? raw) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) return Map<String, dynamic>.from(raw);
  return <String, dynamic>{};
}

String _str(Object? v) => v == null ? '' : v.toString();

String? _strOrNull(Object? v) {
  final s = _str(v).trim();
  return s.isEmpty ? null : s;
}

int _int(Object? v, {int fallback = 0}) {
  if (v is int) return v;
  if (v is num) return v.round();
  return int.tryParse(_str(v)) ?? fallback;
}

bool _bool(Object? v) => v == true || v == 'true' || v == 1;

// ---------------------------------------------------------------------------
// 家务轮值与换班
// ---------------------------------------------------------------------------

/// 与本人排班重叠的一个时段（只有起止 HH:mm，没有名称/地点/原因）。
class FtShiftWindow {
  const FtShiftWindow({required this.start, required this.end});

  final String start;
  final String end;

  factory FtShiftWindow.fromJson(Map<String, dynamic> json) {
    return FtShiftWindow(start: _str(json['start']).trim(), end: _str(json['end']).trim());
  }

  String get maskedRange => maskShiftRange(start, end);
}

/// 仅轮值人本人可见的冲突标记。服务端不会把它放进其他成员的载荷。
class FtConflict {
  const FtConflict({required this.conflict, required this.shifts});

  final bool conflict;
  final List<FtShiftWindow> shifts;

  factory FtConflict.fromJson(Map<String, dynamic> json) {
    final raw = json['shifts'];
    final shifts = raw is List
        ? raw
            .whereType<Map>()
            .map((e) => FtShiftWindow.fromJson(Map<String, dynamic>.from(e)))
            .where((e) => e.start.isNotEmpty || e.end.isNotEmpty)
            .toList(growable: false)
        : const <FtShiftWindow>[];
    return FtConflict(conflict: _bool(json['conflict']) || shifts.isNotEmpty, shifts: shifts);
  }

  bool get hasOverlap => shifts.isNotEmpty;

  /// 重叠时段拼接，例如「20:00–次日06:00」。
  String get maskedTimes => shifts.map((e) => e.maskedRange).join('、');
}

/// 家庭成员（用于换班对象、指定接手人与显示名解析）。
class FtMember {
  const FtMember({required this.id, required this.name});

  final String id;
  final String name;

  /// 从 `/api/family/members` 行构建，排除自己并去重。
  static List<FtMember> fromRows(Iterable<Map<String, dynamic>> rows, {String excludeId = ''}) {
    final out = <FtMember>[];
    final seen = <String>{};
    for (final row in rows) {
      final id = _str(row['id']).trim();
      if (id.isEmpty || id == excludeId || !seen.add(id)) continue;
      final name = _str(row['name']).trim();
      out.add(FtMember(id: id, name: name.isEmpty ? '家人' : name));
    }
    return out;
  }
}

const String swapStatusProposed = 'proposed';
const String swapStatusAccepted = 'accepted';
const String swapStatusDeclined = 'declined';
const String swapStatusWithdrawn = 'withdrawn';
const String swapStatusExpired = 'expired';

String swapStatusLabel(String status) {
  switch (status) {
    case swapStatusProposed:
      return '待回应';
    case swapStatusAccepted:
      return '已接受';
    case swapStatusDeclined:
      return '已婉拒';
    case swapStatusWithdrawn:
      return '已撤回';
    case swapStatusExpired:
      return '已超时';
    default:
      return status.isEmpty ? '未知' : status;
  }
}

/// 一次性的换班请求（仅影响 occurrence 对应的轮值周，不改动 rotation）。
class FtSwap {
  const FtSwap({
    required this.id,
    required this.choreId,
    required this.choreTitle,
    required this.occurrenceDate,
    required this.weekStart,
    required this.proposerId,
    required this.proposerName,
    required this.fromAssigneeId,
    required this.fromAssigneeName,
    required this.targetId,
    required this.targetName,
    required this.status,
    required this.version,
    required this.occurrenceVersion,
    required this.expiresAt,
    required this.respondedAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String choreId;
  final String? choreTitle;
  final String occurrenceDate;
  final String weekStart;
  final String proposerId;
  final String? proposerName;
  final String fromAssigneeId;
  final String? fromAssigneeName;
  final String targetId;
  final String? targetName;
  final String status;
  final int version;
  final int occurrenceVersion;
  final String? expiresAt;
  final String? respondedAt;
  final String createdAt;
  final String updatedAt;

  bool get isProposed => status == swapStatusProposed;

  factory FtSwap.fromJson(Map<String, dynamic> json) {
    return FtSwap(
      id: _str(json['id']),
      choreId: _str(json['chore_id']),
      choreTitle: _strOrNull(json['chore_title']),
      occurrenceDate: _str(json['occurrence_date']),
      weekStart: _str(json['week_start']),
      proposerId: _str(json['proposer_id']),
      proposerName: _strOrNull(json['proposer_name']),
      fromAssigneeId: _str(json['from_assignee_id']),
      fromAssigneeName: _strOrNull(json['from_assignee_name']),
      targetId: _str(json['target_id']),
      targetName: _strOrNull(json['target_name']),
      status: _str(json['status']),
      version: _int(json['version']),
      occurrenceVersion: _int(json['occurrence_version']),
      expiresAt: _strOrNull(json['expires_at']),
      respondedAt: _strOrNull(json['responded_at']),
      createdAt: _str(json['created_at']),
      updatedAt: _str(json['updated_at']),
    );
  }
}

/// 本周（正确说是选定周）内某个家务的一次轮值。
class FtOccurrence {
  const FtOccurrence({
    required this.choreId,
    required this.title,
    required this.date,
    required this.weekStart,
    required this.assigneeId,
    required this.assigneeName,
    required this.assigneeRef,
    required this.source,
    required this.version,
    required this.swapped,
    required this.conflict,
    required this.pendingSwap,
  });

  final String choreId;
  final String title;

  /// 查询周内的代表日期（服务端按轮值周解析）。
  final String date;
  final String weekStart;
  final String assigneeId;
  final String? assigneeName;
  final String? assigneeRef;
  final String source; // rotation | swap
  final int version;

  /// 该轮值周是否已被某次已接受的换班覆盖。
  final bool swapped;

  /// 仅当本人是当次轮值人时非空；其他成员为 null。
  final FtConflict? conflict;
  final FtSwap? pendingSwap;

  bool get hasConflict => conflict?.conflict == true;

  factory FtOccurrence.fromJson(Map<String, dynamic> json) {
    final rawConflict = json['conflict'];
    final rawSwap = json['pending_swap'];
    return FtOccurrence(
      choreId: _str(json['chore_id']),
      title: _str(json['title']).trim().isEmpty ? '家务' : _str(json['title']).trim(),
      date: _str(json['date']),
      weekStart: _str(json['week_start']),
      assigneeId: _str(json['assignee_id']),
      assigneeName: _strOrNull(json['assignee_name']),
      assigneeRef: _strOrNull(json['assignee_ref']),
      source: _str(json['source']),
      version: _int(json['version']),
      swapped: _bool(json['swapped']),
      conflict: rawConflict is Map ? FtConflict.fromJson(_asMap(rawConflict)) : null,
      pendingSwap: rawSwap is Map ? FtSwap.fromJson(_asMap(rawSwap)) : null,
    );
  }
}

/// 发起换班：只提交当次轮值日期、目标成员与期望版本；可选回应期限（省略则服务端默认 48 小时）。
Map<String, dynamic> buildProposeSwapBody({
  required String date,
  required String targetId,
  required int expectedVersion,
  DateTime? expiresAt,
}) {
  final body = <String, dynamic>{
    'date': date,
    'target_id': targetId,
    'expected_version': expectedVersion,
  };
  if (expiresAt != null) body['expires_at'] = expiresAt.toUtc().toIso8601String();
  return body;
}

// ---------------------------------------------------------------------------
// 车辆共享任务
// ---------------------------------------------------------------------------

/// 车主可分享的维护条目。故意不含来源 `note`（私有备注），只保留选择所需字段。
class FtErrandItem {
  const FtErrandItem({
    required this.sourceType,
    required this.sourceRef,
    required this.name,
    required this.dueDate,
    required this.lastDoneAt,
  });

  final String sourceType; // vehicle_field | maintenance_plan
  final String sourceRef;
  final String name;
  final String dueDate;
  final String? lastDoneAt;

  String get key => '$sourceType::$sourceRef';

  String get sourceLabel => sourceType == 'maintenance_plan' ? '保养计划' : '车辆日期';

  factory FtErrandItem.fromJson(Map<String, dynamic> json) {
    return FtErrandItem(
      sourceType: _str(json['source_type']),
      sourceRef: _str(json['source_ref']),
      name: _str(json['name']).trim().isEmpty ? '车辆维护' : _str(json['name']).trim(),
      dueDate: _str(json['due_date']),
      lastDoneAt: _strOrNull(json['last_done_at']),
    );
  }
}

/// 车主自己的车辆（仅用于「发起车辆任务」时选择，不会上传到家庭任务）。
class FtVehicle {
  const FtVehicle({required this.id, required this.name});

  final String id;
  final String name;

  factory FtVehicle.fromJson(Map<String, dynamic> json) {
    final name = _str(json['name']).trim();
    return FtVehicle(id: _str(json['id']).trim(), name: name.isEmpty ? '我的车辆' : name);
  }

  /// 从 `/api/vehicles` 行构建：过滤已删除与非本人（私有资源本应只有本人数据，双保险）。
  static List<FtVehicle> listFromRows(List<Map<String, dynamic>> rows, {String myId = ''}) {
    final out = <FtVehicle>[];
    final seen = <String>{};
    for (final row in rows) {
      final id = _str(row['id']).trim();
      if (id.isEmpty || !seen.add(id)) continue;
      if (_strOrNull(row['deleted_at']) != null) continue;
      final owner = _str(row['owner_id']).trim();
      if (myId.isNotEmpty && owner.isNotEmpty && owner != myId) continue;
      out.add(FtVehicle.fromJson(row));
    }
    return out;
  }
}

const String errandStatusOpen = 'open';
const String errandStatusAccepted = 'accepted';
const String errandStatusCompleted = 'completed';
const String errandStatusCancelled = 'cancelled';

String errandStatusLabel(String status) {
  switch (status) {
    case errandStatusOpen:
      return '待接受';
    case errandStatusAccepted:
      return '进行中';
    case errandStatusCompleted:
      return '已完成';
    case errandStatusCancelled:
      return '已取消';
    default:
      return status.isEmpty ? '未知' : status;
  }
}

/// 家庭侧视图的车辆共享任务：只有任务名、日期、显式分享的备注与流程字段。
class FtErrand {
  const FtErrand({
    required this.id,
    required this.title,
    required this.dueDate,
    required this.originalDueDate,
    required this.note,
    required this.ownerId,
    required this.assigneeId,
    required this.isOpenPool,
    required this.status,
    required this.version,
    required this.nextDueDate,
    required this.hasLinkedExpense,
    required this.linkedTransactionId,
    required this.acceptedAt,
    required this.completedBy,
    required this.completedAt,
    required this.cancelledBy,
    required this.cancelledAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final String dueDate;
  final String originalDueDate;

  /// 车主明确填写的共享备注；没有则为 null。绝不包含来源私有备注。
  final String? note;
  final String ownerId;
  final String? assigneeId;
  final bool isOpenPool;
  final String status;
  final int version;
  final String? nextDueDate;
  final bool hasLinkedExpense;

  /// 只有车主响应里会出现。
  final String? linkedTransactionId;
  final String? acceptedAt;
  final String? completedBy;
  final String? completedAt;
  final String? cancelledBy;
  final String? cancelledAt;
  final String createdAt;
  final String updatedAt;

  bool get isOpen => status == errandStatusOpen;
  bool get isAccepted => status == errandStatusAccepted;
  bool get isCompleted => status == errandStatusCompleted;
  bool get isCancelled => status == errandStatusCancelled;

  /// 源到期日与当前到期日是否不同（取消时服务端保证两者不变）。
  bool get dueDateChanged => originalDueDate.isNotEmpty && originalDueDate != dueDate;

  factory FtErrand.fromJson(Map<String, dynamic> json) {
    return FtErrand(
      id: _str(json['id']),
      title: _str(json['title']).trim().isEmpty ? '车辆任务' : _str(json['title']).trim(),
      dueDate: _str(json['due_date']),
      originalDueDate: _str(json['original_due_date']),
      note: _strOrNull(json['note']),
      ownerId: _str(json['owner_id']),
      assigneeId: _strOrNull(json['assignee_id']),
      isOpenPool: _bool(json['is_open_pool']),
      status: _str(json['status']),
      version: _int(json['version']),
      nextDueDate: _strOrNull(json['next_due_date']),
      hasLinkedExpense: _bool(json['has_linked_expense']),
      linkedTransactionId: _strOrNull(json['linked_transaction_id']),
      acceptedAt: _strOrNull(json['accepted_at']),
      completedBy: _strOrNull(json['completed_by']),
      completedAt: _strOrNull(json['completed_at']),
      cancelledBy: _strOrNull(json['cancelled_by']),
      cancelledAt: _strOrNull(json['cancelled_at']),
      createdAt: _str(json['created_at']),
      updatedAt: _str(json['updated_at']),
    );
  }
}

/// 记账支出（从 AppState.transactions 的缓存行里筛出「本人可关联的支出」）。
class FtExpense {
  const FtExpense({
    required this.id,
    required this.amount,
    required this.category,
    required this.note,
    required this.occurredAt,
  });

  final String id;
  final double amount;
  final String category;
  final String? note;
  final String occurredAt;

  String get displayTitle {
    final cat = category.trim();
    final n = note?.trim() ?? '';
    if (n.isNotEmpty) return cat.isEmpty ? n : '$cat · $n';
    return cat.isEmpty ? '未分类支出' : cat;
  }

  String get dateShort => occurredAt.length >= 10 ? occurredAt.substring(0, 10) : occurredAt;

  /// 只保留 `type == expense`、未删除、且属于本人（或无 owner 的旧行）的支出。
  static List<FtExpense> listFromTransactions(List<Map<String, dynamic>> rows, String myId) {
    final out = <FtExpense>[];
    for (final row in rows) {
      if (_str(row['type']) != 'expense') continue;
      if (_strOrNull(row['deleted_at']) != null) continue;
      final owner = _str(row['owner_id']).trim();
      if (myId.isNotEmpty && owner.isNotEmpty && owner != myId) continue;
      final id = _str(row['id']).trim();
      if (id.isEmpty) continue;
      final rawAmount = row['amount'];
      final amount = rawAmount is num ? rawAmount.toDouble() : double.tryParse(_str(rawAmount)) ?? 0;
      out.add(FtExpense(
        id: id,
        amount: amount,
        category: _str(row['category']),
        note: _strOrNull(row['note']),
        occurredAt: _str(row['occurred_at']),
      ));
    }
    out.sort((a, b) => b.occurredAt.compareTo(a.occurredAt));
    return out;
  }
}

/// 车辆任务草稿的唯一出口：只有来源标识、车主明确填写的共享备注与可选接手人。
/// 模型里没有来源 note 字段，这里也不会出现 share_source_note / 车牌 / 车辆备注。
Map<String, dynamic> buildCreateErrandBody({
  required String vehicleId,
  required FtErrandItem item,
  String? sharedNote,
  String? assigneeId,
}) {
  final note = sharedNote?.trim() ?? '';
  final assignee = assigneeId?.trim() ?? '';
  return <String, dynamic>{
    'vehicle_id': vehicleId.trim(),
    'source_type': item.sourceType,
    'source_ref': item.sourceRef,
    if (note.isNotEmpty) 'shared_note': note,
    if (assignee.isNotEmpty) 'assignee_id': assignee,
  };
}

/// 完成任务：版本必填；可选关联本人已有支出 + 下次维护日期（空串/null 表示不设置）。
Map<String, dynamic> buildCompleteErrandBody({
  required int expectedVersion,
  String? transactionId,
  String? nextDueDate,
}) {
  final txn = transactionId?.trim() ?? '';
  final next = nextDueDate?.trim() ?? '';
  return <String, dynamic>{
    'expected_version': expectedVersion,
    if (txn.isNotEmpty) 'transaction_id': txn,
    if (next.isNotEmpty) 'next_due_date': next,
  };
}

/// 车辆状态筛选（null 表示全部）。
const List<String> vehicleErrandFilters = <String>[
  errandStatusOpen,
  errandStatusAccepted,
  errandStatusCompleted,
  errandStatusCancelled,
];
