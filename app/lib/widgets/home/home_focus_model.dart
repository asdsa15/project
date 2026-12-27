/// 首页「现在做什么」聚焦卡的纯投影模型。
///
/// 不依赖 Flutter、网络或 AppState：只把已加载的待办（`todos`）、家庭交接
/// （`taskHandoffs`）与家庭代取卡（`pickupCards`）投影成“一条主事项 + 最多两条摘要”，便于单测，也避免首页
/// 出现第二套数据源或发额外网络请求。
///
/// 只纳入有“具体记录直达入口”的数据：
/// - [HomeFocusSource.todo] → `ActionPage(initialTab: 0, highlightId: recordId)`；
/// - [HomeFocusSource.handoff] → 首页内新增的交接记录页；
/// - [HomeFocusSource.pickup] → 代取卡详情弹层（按 recordId 直达对应卡片）。
///
/// 其它模块（作业、考试、自动记账待确认、新家庭任务等）暂不纳入：它们没有
/// AppState 内的逐条截止数据，或没有逐条记录直达入口；宁可不显示，也不伪造
/// “等我确认”的数量。
library;

import '../../utils/todo_group.dart';

/// 事项来源。
enum HomeFocusSource { todo, handoff, pickup }

/// 优先级层级；枚举顺序即排序顺序。
enum HomeFocusTier {
  /// 别人正在等我确认/接手（指派给我、仍为 offered 的家庭交接）。
  confirmation,

  /// 今天到期或已经逾期。
  today,

  /// 临近截止（默认未来 3 天内，含第 3 天）。
  approaching,
}

/// 投影前的一条候选事项快照。
class HomeFocusCandidate {
  const HomeFocusCandidate({
    required this.id,
    required this.title,
    required this.source,
    this.recordId = '',
    this.dueAt,
    this.requiresMyConfirmation = false,
    this.waitingOnOthers = false,
    this.isCompleted = false,
    this.isIgnored = false,
    this.subtitle,
    this.note,
  });

  /// 稳定且唯一（约定为 `source:recordId`），用于平局决胜与列表 key。
  final String id;

  /// 原始记录 id，用于跳转/高亮；为空时退回 [id]。
  final String recordId;

  final String title;
  final HomeFocusSource source;

  /// 本地时间；`null` 表示没有截止日期。
  final DateTime? dueAt;

  /// 别人正在等我确认/接手。
  final bool requiresMyConfirmation;

  /// 我在等别人（不算“我的待办”，不会进入主事项或摘要）。
  final bool waitingOnOthers;

  final bool isCompleted;
  final bool isIgnored;
  final String? subtitle;
  final String? note;

  String get resolvedRecordId => recordId.isEmpty ? id : recordId;
}

/// 投影后带层级与相对天数的事项。
class HomeFocusItem {
  const HomeFocusItem({
    required this.candidate,
    required this.tier,
    this.daysFromToday,
  });

  final HomeFocusCandidate candidate;
  final HomeFocusTier tier;

  /// 截止日期距今天（本地日历日）的天数：负数=已逾期，0=今天，1=明天。
  /// 没有截止日期时为 `null`（例如无截止的“等我确认”）。
  final int? daysFromToday;

  String get id => candidate.id;
  String get recordId => candidate.resolvedRecordId;
  String get title => candidate.title;
  String? get subtitle => candidate.subtitle;
  String? get note => candidate.note;
  HomeFocusSource get source => candidate.source;
  DateTime? get dueAt => candidate.dueAt;

  /// 卡片上的“为什么现在处理”标签。
  String get chipLabel {
    switch (tier) {
      case HomeFocusTier.confirmation:
        return '等我确认';
      case HomeFocusTier.today:
        final days = daysFromToday ?? 0;
        return days < 0 ? '已逾期 ${-days} 天' : '今天到期';
      case HomeFocusTier.approaching:
        return '临近截止';
    }
  }

  /// 截止时间的展示文案（如“今天 18:00 截止”“12月29日截止”）。
  /// 没有截止日期时返回 `null`。
  String? get dueLabel {
    final due = candidate.dueAt;
    final days = daysFromToday;
    if (due == null || days == null) return null;
    final local = due.toLocal();
    final hasTime = local.hour != 0 || local.minute != 0;
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final String day;
    if (days == 0) {
      day = '今天';
    } else if (days == -1) {
      day = '昨天';
    } else if (days == 1) {
      day = '明天';
    } else if (days == 2) {
      day = '后天';
    } else {
      day = '${local.month}月${local.day}日';
    }
    final prefix = tier == HomeFocusTier.confirmation && days < 0
        ? '已逾期 ${-days} 天 · '
        : '';
    return hasTime
        ? '$prefix$day $hh:$mm 截止'
        : '$prefix$day${tier == HomeFocusTier.confirmation ? ' ' : ''}截止';
  }
}

/// 首页聚焦卡的最终投影：一条主事项 + 最多两条摘要。
///
/// 主事项为空时整体为空，首页不渲染聚焦卡（不出现“只有摘要没有主事项”）。
class HomeFocusProjection {
  const HomeFocusProjection._({required this.primary, required this.summaries});

  static const HomeFocusProjection empty = HomeFocusProjection._(
    primary: null,
    summaries: <HomeFocusItem>[],
  );

  final HomeFocusItem? primary;
  final List<HomeFocusItem> summaries;

  bool get isEmpty => primary == null;
  bool get isNotEmpty => primary != null;

  List<HomeFocusItem> get items => primary == null
      ? const <HomeFocusItem>[]
      : <HomeFocusItem>[primary!, ...summaries];
}

/// 把候选快照投影成首页聚焦卡内容。
///
/// 规则（全部为纯函数，可单测）：
/// 1. 排除已完成、已忽略、在等别人、标题为空的事项。
/// 2. 分层：`requiresMyConfirmation` → [HomeFocusTier.confirmation]（无截止也
///    算）；否则必须有截止日期，`<= 0` 天（含已逾期）→ [HomeFocusTier.today]，
///    `1..approachingDays` 天 → [HomeFocusTier.approaching]，更远的不显示。
///    **已逾期并入“今天”层**，并以“已逾期 N 天”标签置顶（按截止时间升序，
///    逾期越久越靠前）。
/// 3. 排序：层级升序 → 截止时间升序（无截止排有截止之后）→ 稳定 id 升序
///    → 来源 → 标题。完全不依赖输入顺序与时区本地化。
/// 4. 第一条为主事项，其后最多两条为摘要；没有候选时返回 [HomeFocusProjection.empty]。
HomeFocusProjection buildHomeFocusProjection(
  List<HomeFocusCandidate> candidates, {
  required DateTime now,
  int approachingDays = 3,
}) {
  final localNow = now.toLocal();
  final today = DateTime.utc(localNow.year, localNow.month, localNow.day);
  final horizon = approachingDays < 0 ? 0 : approachingDays;
  final items = <HomeFocusItem>[];

  for (final candidate in candidates) {
    if (candidate.isCompleted ||
        candidate.isIgnored ||
        candidate.waitingOnOthers) {
      continue;
    }
    if (candidate.title.trim().isEmpty) continue;

    final due = candidate.dueAt?.toLocal();
    int? daysFromToday;
    if (due != null) {
      daysFromToday = DateTime.utc(
        due.year,
        due.month,
        due.day,
      ).difference(today).inDays;
    }

    final HomeFocusTier tier;
    if (candidate.requiresMyConfirmation) {
      tier = HomeFocusTier.confirmation;
    } else if (daysFromToday == null) {
      continue;
    } else if (daysFromToday <= 0) {
      tier = HomeFocusTier.today;
    } else if (daysFromToday <= horizon) {
      tier = HomeFocusTier.approaching;
    } else {
      continue;
    }

    items.add(
      HomeFocusItem(
        candidate: candidate,
        tier: tier,
        daysFromToday: daysFromToday,
      ),
    );
  }

  items.sort(compareHomeFocusItems);
  if (items.isEmpty) return HomeFocusProjection.empty;
  return HomeFocusProjection._(
    primary: items.first,
    summaries: List<HomeFocusItem>.unmodifiable(items.skip(1).take(2)),
  );
}

/// 确定性排序：层级 → 截止时间升序（无截止在后）→ id → 来源 → 标题。
int compareHomeFocusItems(HomeFocusItem a, HomeFocusItem b) {
  final byTier = a.tier.index.compareTo(b.tier.index);
  if (byTier != 0) return byTier;
  final aDue = a.dueAt?.toLocal();
  final bDue = b.dueAt?.toLocal();
  if (aDue != null && bDue != null) {
    final byDue = aDue.compareTo(bDue);
    if (byDue != 0) return byDue;
  } else if (aDue != null) {
    return -1;
  } else if (bDue != null) {
    return 1;
  }
  final byId = a.candidate.id.compareTo(b.candidate.id);
  if (byId != 0) return byId;
  final bySource = a.candidate.source.index.compareTo(b.candidate.source.index);
  if (bySource != 0) return bySource;
  return a.candidate.title.compareTo(b.candidate.title);
}

/// 把 AppState 已加载的原始行（`todos`、`taskHandoffs`）转成候选快照。
///
/// 这是纯函数：不发网络请求、不读全局状态、不修改入参。
///
/// 家庭交接的归属规则（字段来自 server 的 task_handoffs）：
/// - `status == 'offered'` 且 `assignee_id == 我`：`requiresMyConfirmation`；
///   若它来源于我的一条待办（`source_type == 'todo'`），同一条待办不再重复
///   计入（避免同一件事出现两次）。
/// - `status == 'accepted'` 且 `assignee_id == 我`：我正在做的交接，按截止
///   日期参与“今天/临近截止”；同样抑制来源待办的重复项。
/// - 指派给别人、或我发起但别人还没接的：属于“等别人”，不进入候选。
/// - `completed/declined/withdrawn/cancelled/canceled/done` 或带 `deleted_at`
///   的：不进入候选。
/// - 不知道“我”是谁（[myMemberId] 为空）时，无法确认归属：不纳入任何交接，
///   也不臆测“等我确认”。
///
/// 待办的归属/完成沿用现有看板口径：`is_completed` 为真（1/true 等）或
/// `status` 为 done/completed/submitted/finished/cancelled/canceled；忽略看
/// `is_ignored`/`ignored` 或 `status == 'ignored'`；带 `deleted_at` 的跳过；
/// 没有真实 `id` 的行无法定位到具体记录，直接跳过。
List<HomeFocusCandidate> buildHomeFocusCandidates({
  required List<Map<String, dynamic>> todos,
  required List<Map<String, dynamic>> handoffs,
  String? myMemberId,
  List<Map<String, dynamic>> members = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> pickupCards = const <Map<String, dynamic>>[],
}) {
  final candidates = <HomeFocusCandidate>[];
  final me = (myMemberId ?? '').trim();

  final memberNames = <String, String>{};
  for (final member in members) {
    final id = _text(member['id']);
    final name = _text(
      member['name'] ?? member['display_name'] ?? member['nickname'],
    );
    if (id.isNotEmpty && name.isNotEmpty) memberNames[id] = name;
  }

  // 已由“我的交接”代表的来源待办 id，避免同一件事出现两次。
  final representedTodoIds = <String>{};

  // 家庭代取卡：与家庭责任区同一套归属口径——只纳入与“我”有关的活动卡：
  // - open 且我是货主：等家人接手，不计入我的聚焦事项；
  // - open 且我可接手（can_accept 未下发时按“非货主且尚无接手人”推断）：需要我确认/接手；
  // - accepted 且我是接手人：按 pickup_by 截止进入今天/临近截止；
  // - picked_up 且我是货主：需要我确认完成；
  // - 其余（已关闭/撤回/过期/删除、或与我无关）：不纳入。
  final seenPickupIds = <String>{};
  for (final card in pickupCards) {
    if (me.isEmpty) break;
    if (_isDeleted(card)) continue;
    final id = _text(card['id']);
    if (id.isEmpty || !seenPickupIds.add(id)) continue;
    final status = _text(card['status']).toLowerCase();
    if (status != 'open' && status != 'accepted' && status != 'picked_up') {
      continue;
    }
    final ownerId = _text(card['owner_id']);
    final assigneeId = _text(card['assignee_id']);
    final isOwner = ownerId == me;
    final isAssignee = assigneeId == me;
    final canAccept = card.containsKey('can_accept')
        ? _flag(card['can_accept'])
        : (assigneeId.isEmpty && !isOwner);
    final title = _safePickupTitle(_text(card['title']));
    final dueAt = parseTodoDue(card['pickup_by'])?.at;
    String? subtitle;
    var needsConfirmation = false;
    if (status == 'open') {
      if (isOwner) continue;
      if (isAssignee || (assigneeId.isEmpty && canAccept)) {
        needsConfirmation = true;
        subtitle = '家庭代取 · 待我接手';
      } else {
        continue;
      }
    } else if (status == 'accepted') {
      if (isAssignee) {
        subtitle = '家庭代取 · 我已接手，待取件';
      } else {
        continue;
      }
    } else {
      if (isOwner) {
        needsConfirmation = true;
        subtitle = '家庭代取 · 家人已取件，待我确认';
      } else {
        continue;
      }
    }
    candidates.add(
      HomeFocusCandidate(
        id: 'pickup:$id',
        recordId: id,
        title: title,
        source: HomeFocusSource.pickup,
        dueAt: dueAt,
        requiresMyConfirmation: needsConfirmation,
        subtitle: subtitle,
      ),
    );
  }

  for (final handoff in handoffs) {
    if (_isDeleted(handoff)) continue;
    final id = _text(handoff['id']);
    final title = _text(
      handoff['title'] ?? handoff['task_title'] ?? handoff['content'],
    );
    if (id.isEmpty || title.isEmpty) continue;

    final rawStatus = _text(handoff['status']).toLowerCase();
    final status = rawStatus.isEmpty ? 'offered' : rawStatus;
    if (const <String>{
      'completed',
      'declined',
      'withdrawn',
      'cancelled',
      'canceled',
      'done',
    }.contains(status)) {
      continue;
    }
    if (status != 'offered' && status != 'accepted') continue;

    // 无法确认“我”是谁时不纳入交接。
    if (me.isEmpty) continue;

    final ownerId = _text(
      handoff['owner_id'] ??
          handoff['assigner_id'] ??
          handoff['from_member_id'],
    );
    final assigneeId = _text(handoff['assignee_id'] ?? handoff['to_member_id']);
    // 指派给别人（含我发起、别人还没接）：我在等别人，不是我的待办。
    if (assigneeId != me) continue;

    final dueAt = parseTodoDue(handoff['due_date'])?.at;
    final sourceType = _text(handoff['source_type']).toLowerCase();
    final sourceId = _text(handoff['source_id']);
    final note = _text(handoff['note']);
    final rowName = _text(
      handoff['from_name'] ?? handoff['assigner_name'] ?? handoff['owner_name'],
    );
    final fromName = rowName.isNotEmpty
        ? rowName
        : (memberNames[ownerId] ?? '');

    if (status == 'offered') {
      final needsMyConfirmation = ownerId != me;
      if (sourceType == 'todo' && sourceId.isNotEmpty) {
        representedTodoIds.add(sourceId);
      }
      final subtitle = needsMyConfirmation
          ? (fromName.isEmpty ? '家庭交接 · 待我接手' : '来自 $fromName · 待我接手')
          : (fromName.isEmpty ? '家庭交接 · 我发给自己' : '来自 $fromName · 我发给自己');
      candidates.add(
        HomeFocusCandidate(
          id: 'handoff:$id',
          recordId: id,
          title: title,
          source: HomeFocusSource.handoff,
          dueAt: dueAt,
          requiresMyConfirmation: needsMyConfirmation,
          subtitle: subtitle,
          note: note.isEmpty ? null : note,
        ),
      );
    } else {
      // accepted 且已由我接手：按截止日期参与投影。
      if (sourceType == 'todo' && sourceId.isNotEmpty) {
        representedTodoIds.add(sourceId);
      }
      candidates.add(
        HomeFocusCandidate(
          id: 'handoff:$id',
          recordId: id,
          title: title,
          source: HomeFocusSource.handoff,
          dueAt: dueAt,
          subtitle: fromName.isEmpty
              ? '家庭交接 · 已接手，进行中'
              : '来自 $fromName · 已接手，进行中',
          note: note.isEmpty ? null : note,
        ),
      );
    }
  }

  for (final todo in todos) {
    if (_isDeleted(todo)) continue;
    final id = _text(todo['id']);
    final title = _text(todo['title'] ?? todo['content']);
    if (id.isEmpty || title.isEmpty) continue;
    if (representedTodoIds.contains(id)) continue;

    final status = _text(todo['status']).toLowerCase();
    final completed =
        _flag(todo['is_completed']) ||
        const <String>{
          'done',
          'completed',
          'submitted',
          'finished',
          'cancelled',
          'canceled',
        }.contains(status);
    final ignored =
        _flag(todo['is_ignored']) ||
        _flag(todo['ignored']) ||
        status == 'ignored';
    final category = _text(todo['category']);
    final note = _text(todo['note']);
    candidates.add(
      HomeFocusCandidate(
        id: 'todo:$id',
        recordId: id,
        title: title,
        source: HomeFocusSource.todo,
        dueAt: parseTodoDue(todo['due_date'])?.at,
        isCompleted: completed,
        isIgnored: ignored,
        subtitle: category.isEmpty ? '待办' : '待办 · $category',
        note: note.isEmpty ? null : note,
      ),
    );
  }

  return candidates;
}

String _text(Object? raw) => raw == null ? '' : raw.toString().trim();

final RegExp _pickupCredential = RegExp(
  r'(取件码|取货码|取件口令|签名码|验证码|手机号|电话|密码)|[0-9]{4,}',
);

/// 代取卡标题兜底：空或疑似含取件凭证时使用通用标题，避免凭证进入首页/
/// 通知等共享区域（与 pickup_cards_models.safeSharedTitle 同口径的轻量版本）。
String _safePickupTitle(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '代取包裹';
  if (_pickupCredential.hasMatch(value.replaceAll(RegExp(r'\s+'), ''))) {
    return '代取包裹';
  }
  return value;
}

bool _flag(Object? raw) {
  if (raw == true) return true;
  if (raw is num) return raw != 0;
  final text = _text(raw).toLowerCase();
  return text == '1' || text == 'true' || text == 'yes';
}

bool _isDeleted(Map<String, dynamic> row) {
  final raw = row['deleted_at'];
  if (raw == null) return false;
  if (raw is bool) return raw;
  final text = _text(raw).toLowerCase();
  return text.isNotEmpty && text != 'false' && text != '0' && text != 'null';
}
