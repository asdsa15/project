/// LifeOS 2.8.x E3 · 本周决策队列（weekly decisions）数据模型与纯函数。
///
/// 只解析服务端 `GET /api/weekly-decisions/weekly` 返回的字段；不推断、不补造
/// 服务端没有下发的私密信息（备注、金额、他人私有事项等一律不在此出现）。
library;

/// 决策队列作用域：个人 / 家庭。两者在服务端分别收集、分别记录处理状态。
enum WeeklyScope {
  personal,
  family;

  /// 与接口 `scope` 参数一致。
  String get apiValue => name;

  String get label => switch (this) {
    WeeklyScope.personal => '个人',
    WeeklyScope.family => '家庭',
  };
}

/// 家庭周报可公开展示的聚合计数（只来自共享来源，无明细）。
class FamilyDecisionCounts {
  const FamilyDecisionCounts({
    required this.waitingHandoffs,
    required this.overdueSharedTodos,
    required this.upcomingSubscriptions,
    required this.total,
  });

  /// 尚未被接受、正在等接手的交接数。
  final int waitingHandoffs;

  /// 已逾期且未完成的共享待办数。
  final int overdueSharedTodos;

  /// 7 天内即将续费的共享订阅数。
  final int upcomingSubscriptions;

  /// 共享候选总数（服务端去重后的聚合）。
  final int total;

  factory FamilyDecisionCounts.fromJson(Map<String, dynamic> json) {
    return FamilyDecisionCounts(
      waitingHandoffs: _intValue(json['waiting_handoffs']),
      overdueSharedTodos: _intValue(json['overdue_shared_todos']),
      upcomingSubscriptions: _intValue(json['upcoming_subscriptions']),
      total: _intValue(json['total']),
    );
  }

  bool get isEmpty =>
      total == 0 &&
      waitingHandoffs == 0 &&
      overdueSharedTodos == 0 &&
      upcomingSubscriptions == 0;
}

/// 一条待决定事项（队列最多返回 3 条）。
class WeeklyDecisionItem {
  const WeeklyDecisionItem({
    required this.id,
    required this.scope,
    required this.kind,
    required this.sourceType,
    required this.sourceId,
    required this.due,
    required this.when,
    required this.summary,
    required this.route,
    required this.routeHint,
    required this.apiPath,
    required this.actionable,
    required this.actions,
    required this.doneMeaning,
    required this.rank,
  });

  /// 稳定 id：`<scope>:<source_type>:<source_id>[:occurrence]`，同时用于 POST action 路径。
  final String id;
  final String scope;

  /// handoff / todo / renewal / refund
  final String kind;

  /// task_handoff / todo / subscription / recurring_rule / reimbursement / after_sales_item
  /// （未知来源可能来自更新后的服务端：不映射原记录入口、不当作报销渲染）
  final String sourceType;
  final String sourceId;

  /// 到期日/触发日（YYYY-MM-DD），可能为空。
  final String? due;

  /// due 的别名；部分交接无到期日时是发起日期。
  final String? when;

  /// 服务端给出的短摘要（已脱敏，不含备注；部分到账的报销/售后退货可含剩余待收金额）。
  final String summary;

  /// 回到原记录的深链 / 路由提示。
  final String route;
  final String routeHint;
  final String apiPath;

  /// 当前成员在本 scope 内是否有权对该事项执行 done。
  final bool actionable;

  /// 服务端允许的动作子集：done / snooze / ignore。
  final List<String> actions;

  /// accept_handoff / complete_todo / acknowledge
  final String doneMeaning;

  /// 服务端排序名次（从 1 开始）。
  final int rank;

  factory WeeklyDecisionItem.fromJson(Map<String, dynamic> json) {
    final due = _nullableString(json['due']);
    final rawActions = _stringList(json['actions']);
    final summary = _stringValue(json['summary']);
    return WeeklyDecisionItem(
      id: _stringValue(json['id']),
      scope: _stringValue(json['scope']),
      kind: _stringValue(json['kind']),
      sourceType: _stringValue(json['source_type']),
      sourceId: _stringValue(json['source_id']),
      due: due,
      when: _nullableString(json['when']) ?? due,
      summary: summary.isEmpty ? '待决定事项' : summary,
      route: _stringValue(json['route']),
      routeHint: _stringValue(json['route_hint']),
      apiPath: _stringValue(json['api_path']),
      actionable: _boolValue(json['actionable']),
      actions: rawActions,
      doneMeaning: _stringValue(json['done_meaning']),
      rank: _intValue(json['rank']),
    );
  }

  bool get canDone => actionable && actions.contains('done');
  bool get canSnooze => actions.contains('snooze');
  bool get canIgnore => actions.contains('ignore');

  /// 仅「记录已知悉」而不改写原记录的事项：除待办、交接外都是。
  bool get isAcknowledgeOnly =>
      sourceType != 'todo' && sourceType != 'task_handoff';
}

/// `GET /api/weekly-decisions/weekly` 的响应模型。
class WeeklyDecisionQueue {
  const WeeklyDecisionQueue({
    required this.scope,
    required this.at,
    required this.weekStart,
    required this.weekEnd,
    required this.generatedAt,
    required this.items,
    required this.shouldNotify,
    required this.familyCounts,
    required this.visibleCount,
  });

  final String scope;

  /// 服务端评估时钟（ISO UTC）。
  final String at;

  /// 周报周期（北京时间周一 ~ 周日）。
  final String weekStart;
  final String weekEnd;

  /// 响应生成时间（ISO）。
  final String generatedAt;

  /// 最多 3 条，已按服务端规则排序。
  final List<WeeklyDecisionItem> items;

  /// 空队列为 false（调用方据此不推送）。
  final bool shouldNotify;

  /// 家庭聚合计数；接口未下发时为 null（此时不显示该区块）。
  final FamilyDecisionCounts? familyCounts;

  /// 服务端去重且未被隐藏的候选总数（可能大于 items.length）。
  final int visibleCount;

  factory WeeklyDecisionQueue.fromJson(Map<String, dynamic> json) {
    final rawList = json['items'] is List
        ? json['items'] as List<dynamic>
        : (json['queue'] is List
              ? json['queue'] as List<dynamic>
              : const <dynamic>[]);
    final parsed = <WeeklyDecisionItem>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      try {
        final item = WeeklyDecisionItem.fromJson(
          Map<String, dynamic>.from(raw),
        );
        if (item.id.isNotEmpty) parsed.add(item);
      } catch (_) {
        // 单条格式异常不应让整页失败：跳过该条，其余照常展示。
      }
    }
    // 即使服务端多给了，也最多展示 3 条。
    final items = List<WeeklyDecisionItem>.unmodifiable(parsed.take(3));
    final countsRaw = json['counts'];
    final visibleFromServer = countsRaw is Map
        ? _intValue(countsRaw['visible'], items.length)
        : items.length;
    final familyRaw = json['family_counts'];
    FamilyDecisionCounts? familyCounts;
    if (familyRaw is Map) {
      try {
        familyCounts = FamilyDecisionCounts.fromJson(
          Map<String, dynamic>.from(familyRaw),
        );
      } catch (_) {
        familyCounts = null;
      }
    }
    return WeeklyDecisionQueue(
      scope: _stringValue(json['scope']),
      at: _stringValue(json['at']),
      weekStart: _stringValue(json['week_start']),
      weekEnd: _stringValue(json['week_end']),
      generatedAt: _stringValue(json['generated_at']),
      items: items,
      shouldNotify: items.isNotEmpty,
      familyCounts: familyCounts,
      visibleCount: visibleFromServer < items.length
          ? items.length
          : visibleFromServer,
    );
  }

  /// 本地乐观移除一条已处理事项；之后仍会以服务端重算结果覆盖。
  WeeklyDecisionQueue withoutItem(String itemId) {
    final next = List<WeeklyDecisionItem>.unmodifiable(
      items.where((item) => item.id != itemId),
    );
    if (next.length == items.length) return this;
    final removed = items.length - next.length;
    final remaining = visibleCount - removed;
    return WeeklyDecisionQueue(
      scope: scope,
      at: at,
      weekStart: weekStart,
      weekEnd: weekEnd,
      generatedAt: generatedAt,
      items: next,
      shouldNotify: next.isNotEmpty,
      familyCounts: familyCounts,
      visibleCount: remaining < 0 ? 0 : remaining,
    );
  }
}

/// 稍后提醒的快捷选项。
enum QuickSnooze {
  tomorrow,
  threeDays,
  nextWeek;

  String get label => switch (this) {
    QuickSnooze.tomorrow => '明天',
    QuickSnooze.threeDays => '3天后',
    QuickSnooze.nextWeek => '下周',
  };
}

/// 快捷提醒时间（设备本地时区）：明天 / 3 天后 / 下周一 的 09:00。
/// 三者都一定晚于 [now]，可直接作为 snooze 的 `until`。
DateTime quickSnoozeUntil(QuickSnooze option, {required DateTime now}) {
  final local = now.toLocal();
  final today = DateTime(local.year, local.month, local.day);
  return switch (option) {
    QuickSnooze.tomorrow => DateTime(today.year, today.month, today.day + 1, 9),
    QuickSnooze.threeDays => DateTime(
      today.year,
      today.month,
      today.day + 3,
      9,
    ),
    // 下周一 09:00：周一 → +7 天；周日 → +1 天。
    QuickSnooze.nextWeek => DateTime(
      today.year,
      today.month,
      today.day + (8 - today.weekday),
      9,
    ),
  };
}

// ---------------------------------------------------------------------------
// 容错解析工具
// ---------------------------------------------------------------------------

String _stringValue(Object? value) => value == null
    ? ''
    : (value is String ? value.trim() : value.toString().trim());

String? _nullableString(Object? value) {
  final s = _stringValue(value);
  return s.isEmpty ? null : s;
}

int _intValue(Object? value, [int fallback = 0]) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(_stringValue(value)) ?? fallback;
}

bool _boolValue(Object? value) =>
    value == true || value == 1 || _stringValue(value).toLowerCase() == 'true';

List<String> _stringList(Object? value) {
  if (value is! List) return const <String>[];
  final out = <String>[];
  for (final entry in value) {
    if (entry is! String) continue;
    final s = entry.trim();
    if (s.isNotEmpty) out.add(s);
  }
  return List<String>.unmodifiable(out);
}
