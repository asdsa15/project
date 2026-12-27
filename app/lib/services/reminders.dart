import 'dart:convert';

const reminderLabels = {
  'medications': '家庭用药',
  'subscriptions': '订阅扣费',
  'certificates': '证件到期',
  'exams': '考试',
  'todos': '待办截止',
  'packages': '待取快递',
  'chores': '家务轮值',
};

Set<String> reminderTypes(Map<String, dynamic>? settings) {
  try {
    final prefs = jsonDecode(settings?['notify_prefs_json'] ?? '{}');
    return reminderLabels.keys.where((key) => prefs[key] == true).toSet();
  } catch (_) {
    return {};
  }
}

/// 家庭代取卡的普通提醒阶段（与 server pickup_cards 的 open/accepted/picked_up 一致）。
/// 同一张卡的同一阶段只允许一条普通提醒；手动催取（urge）单独标记、单独限额。
const _pickupStages = <String>{'open', 'accepted', 'picked_up'};

bool _truthy(Object? raw) {
  if (raw == true) return true;
  if (raw is num) return raw != 0;
  final text = (raw ?? '').toString().trim().toLowerCase();
  return text == '1' || text == 'true' || text == 'yes';
}

bool _isDeletedRow(Map<String, dynamic> row) {
  final raw = row['deleted_at'];
  if (raw == null) return false;
  final text = raw.toString().trim().toLowerCase();
  return text.isNotEmpty && text != 'false' && text != '0' && text != 'null';
}

bool _isUrgeReminder(Map<dynamic, dynamic> row) {
  final stage = (row['stage'] ?? '').toString().trim().toLowerCase();
  final reason = (row['reason'] ?? '').toString().trim().toLowerCase();
  final kind = (row['kind'] ?? '').toString().trim().toLowerCase();
  return stage == 'urge' ||
      reason == 'urge' ||
      kind == 'urge' ||
      _truthy(row['is_urge']);
}

bool _isActiveReminder(Map<dynamic, dynamic> row) {
  final cancelled = row['cancelled_at'];
  if (cancelled != null) {
    final text = cancelled.toString().trim().toLowerCase();
    if (text.isNotEmpty && text != 'null' && text != 'false') return false;
  }
  if (_truthy(row['cancelled'])) return false;
  return true;
}

/// 服务端给货主的卡带完整 `reminders`，给接手人的卡只带 `reminders_for_me`；
/// 两边都读并按提醒 id 去重，避免任一视角漏提醒或重复提醒。
List<Map<dynamic, dynamic>> _rowReminders(Map<String, dynamic> card) {
  final out = <Map<dynamic, dynamic>>[];
  final seen = <String>{};
  for (final field in const <String>['reminders', 'reminders_for_me']) {
    final raw = card[field];
    if (raw is! List) continue;
    for (final row in raw.whereType<Map>()) {
      final id = (row['id'] ?? '').toString().trim();
      if (id.isNotEmpty && !seen.add(id)) continue;
      out.add(row);
    }
  }
  return out;
}

String _stageOf(Map<String, dynamic> card) =>
    (card['status'] ?? '').toString().trim().toLowerCase();

/// 当前阶段是否应该给 [memberId] 排一条普通（非催取）提醒。每张卡每个阶段
/// 最多一条；同一成员的同一包裹待办在此时让位，保证一包只响一次。
/// - open：待接手 → 可接手的家人（非货主；已有接手人时只提醒接手人）；
/// - accepted：已接手待取件 → 只提醒接手人；
/// - picked_up：已取件待确认 → 只提醒货主。
bool _getsOrdinaryStageReminder(Map<String, dynamic> card, String memberId) {
  if (memberId.isEmpty) return false;
  final status = _stageOf(card);
  final owner = (card['owner_id'] ?? '').toString().trim();
  final assignee = (card['assignee_id'] ?? '').toString().trim();
  if (status == 'open') {
    if (memberId == owner) return false;
    if (card.containsKey('can_accept') && !_truthy(card['can_accept'])) {
      return false;
    }
    return assignee.isEmpty || assignee == memberId;
  }
  if (status == 'accepted') return assignee == memberId;
  if (status == 'picked_up') return owner == memberId;
  return false;
}

List<Map<String, dynamic>> planReminders(
  DateTime now,
  Set<String> enabled,
  String quiet,
  Map<String, List<Map<String, dynamic>>> data,
  String memberId,
  String name,
) {
  final plan = <Map<String, dynamic>>[];
  final hours = RegExp(r'^(\d\d):00-(\d\d):00$').firstMatch(quiet);
  final start = int.tryParse(hours?[1] ?? '') ?? 22;
  final end = int.tryParse(hours?[2] ?? '') ?? 8;
  final today = DateTime(now.year, now.month, now.day);
  String day(DateTime d) => d.toIso8601String().substring(0, 10);

  bool inQuiet(int h) => start == end
      ? false
      : (start < end ? h >= start && h < end : h >= start || h < end);

  // 把候选时间做安静时段顺延；已经过去的时间不再补发。
  // 返回 null 表示这条候选不应进入计划。
  Map<String, dynamic>? buildEntry(
    DateTime at,
    String title,
    String body, {
    Map<String, dynamic> extra = const <String, dynamic>{},
  }) {
    final h = at.hour;
    var shifted = false;
    if (inQuiet(h)) {
      shifted = true;
      at = DateTime(
        at.year,
        at.month,
        at.day + (start > end && h >= start ? 1 : 0),
        end,
      );
    }
    if (!at.isAfter(now)) return null;
    return <String, dynamic>{
      'at': at.millisecondsSinceEpoch,
      'title': title,
      'body': body,
      ...extra,
      // 提醒中心只读展示「因安静时段顺延」；原生排程忽略额外字段。
      if (shifted) 'shifted_by_quiet_hours': true,
    };
  }

  // 活动且与本人有关的代取卡（同一 id 去重，后出现的覆盖靠前，保持 server 顺序语义）。
  final pickupCards = data['pickup_cards'] ?? const <Map<String, dynamic>>[];
  final activeCards = <String, Map<String, dynamic>>{};
  for (final card in pickupCards) {
    if (_isDeletedRow(card)) continue;
    final id = (card['id'] ?? '').toString().trim();
    if (id.isEmpty) continue;
    if (!_pickupStages.contains(_stageOf(card))) continue;
    activeCards[id] = card;
  }

  // 同一包裹的旧「包裹待取」提醒与代取卡提醒合并为一条：
  // 只要该包裹存在一张会给本人排当前阶段提醒的活动代取卡，就抑制旧包裹提醒。
  // 货主视角下 open（等家人接手）/accepted（家人已接手）阶段不排普通代取提醒，
  // 因此旧包裹待取提醒会保留下来，作为这个包裹唯一的一条提醒。
  final coveredPackageIds = <String>{};
  for (final card in activeCards.values) {
    if (!_getsOrdinaryStageReminder(card, memberId)) continue;
    final ctx = card['owner_context'];
    if (ctx is! Map) continue;
    final pkgId = (ctx['package_id'] ?? '').toString().trim();
    if (pkgId.isNotEmpty) coveredPackageIds.add(pkgId);
  }

  for (final kind in enabled) {
    for (final row in data[kind] ?? const <Map<String, dynamic>>[]) {
      if (row['is_active'] == 0 || row['is_completed'] == 1) continue;
      if (kind == 'todos' && _truthy(row['is_ignored'])) continue;
      void add(DateTime at, String body, {String? key}) {
        final entry = buildEntry(at, reminderLabels[kind]!, body);
        if (entry != null) {
          // 旧分类保持原有按（顺延后）日期归档的 key 口径，避免影响提醒中心既有分组；
          // packages 与家庭代取卡改成稳定身份 key（见下方）。
          entry['key'] =
              key ??
              "$kind-${row['id']}-${day(DateTime.fromMillisecondsSinceEpoch(entry['at'] as int))}";
          plan.add(entry);
        }
      }

      DateTime? date(String field) =>
          DateTime.tryParse(row[field]?.toString() ?? '');
      if (kind == 'medications') {
        final t = RegExp(r'^([01]?\d|2[0-3]):([0-5]\d)$')
            .firstMatch(row['schedule_time'].toString());
        if (t == null) continue;
        for (int i = 0; i < 30; i++) {
          final at = DateTime(
            now.year,
            now.month,
            now.day + i,
            int.parse(t[1]!),
            int.parse(t[2]!),
          );
          if (day(at) != row['last_taken_date'])
            add(at, "${row['person_name']} · 请查看 ${t[0]} 的提醒");
        }
      } else if (kind == 'packages') {
        final id = (row['id'] ?? '').toString().trim();
        if (row['status'] == 'pickup' && !coveredPackageIds.contains(id)) {
          // 稳定 key：不含日期，安静时段顺延或跨天重排都覆盖同一条，不会叠加。
          add(
            DateTime(now.year, now.month, now.day, 18),
            '有包裹待取，请查看快递列表',
            key: 'packages-$id-pickup',
          );
        }
      } else if (kind == 'chores') {
        final anchor = date('week_anchor');
        if (anchor == null) continue;
        try {
          final list = jsonDecode(row['rotation_json']) as List;
          if (list.isEmpty) continue;
          for (int i = 0; i < 30; i++) {
            final d = DateTime(now.year, now.month, now.day + i, 9);
            final days = d.difference(anchor).inDays;
            if (days < 0 || days % 7 != 0) continue;
            final who = list[(days ~/ 7) % list.length];
            if (who == name || who == 'id:$memberId')
              add(d, "本周轮到你 · ${row['title']}");
          }
        } catch (_) {
          continue;
        }
      } else {
        final field = const {
          'exams': 'exam_date',
          'todos': 'due_date',
          'subscriptions': 'next_billing_date',
          'certificates': 'expiry_date',
        }[kind];
        if (field == null) continue;
        final d = date(field)?.toLocal();
        if (d == null || d.isBefore(today)) continue;
        final ahead =
            (row['remind_days_before'] as num?)?.toInt() ??
            (kind == 'exams' ? 1 : 0);
        final body = "${day(d)} · ${row['name'] ?? row['title']}";
        if (ahead > 0) {
          add(DateTime(d.year, d.month, d.day - ahead, 9), body);
        }
        add(DateTime(d.year, d.month, d.day, kind == 'exams' ? 8 : 9), body);
      }
    }
  }

  // 家庭代取卡：普通提醒按 (卡, 阶段) 唯一，目标成员隔离；手动催取单独一条。
  // 关闭/撤回/过期/已完成不再产出提醒（旧提醒随整体替换被取消）。
  if (enabled.contains('packages')) {
    for (final entry in activeCards.entries) {
      final cardId = entry.key;
      final card = entry.value;
      final status = _stageOf(card);
      final ownerId = (card['owner_id'] ?? '').toString().trim();

      // 1) 普通提醒：按卡片当前阶段给对应的责任成员各排一条（同一卡同一阶段
      //    稳定 key，安静时段顺延或跨天重排都覆盖同一条，不会叠加）。
      if (_getsOrdinaryStageReminder(card, memberId)) {
        DateTime at;
        String body;
        if (status == 'open') {
          // 开场提醒沿用现有 18:00 节奏；已经过了 18:00 则顺延到次日 18:00。
          final created = DateTime.tryParse(
            card['created_at']?.toString() ?? '',
          )?.toLocal();
          at = created == null
              ? DateTime(now.year, now.month, now.day, 18)
              : DateTime(created.year, created.month, created.day, 18);
          if (!at.isAfter(now)) {
            at = DateTime(now.year, now.month, now.day, 18);
          }
          if (!at.isAfter(now)) {
            at = DateTime(now.year, now.month, now.day + 1, 18);
          }
          body = '有待接手的家庭代取，请打开代取卡查看';
        } else if (status == 'accepted') {
          final accepted =
              DateTime.tryParse(
                (card['accepted_at'] ?? card['updated_at'])?.toString() ?? '',
              )?.toLocal() ??
              now;
          at = DateTime(accepted.year, accepted.month, accepted.day + 1, 10);
          while (!at.isAfter(now)) {
            at = DateTime(at.year, at.month, at.day + 1, 10);
          }
          body = '你已接手家庭代取，请记得取件';
        } else {
          final picked =
              DateTime.tryParse(
                (card['picked_up_at'] ?? card['updated_at'])?.toString() ?? '',
              )?.toLocal() ??
              now;
          at = DateTime(picked.year, picked.month, picked.day + 1, 10);
          while (!at.isAfter(now)) {
            at = DateTime(at.year, at.month, at.day + 1, 10);
          }
          body = '家庭代取已取件，请确认完成';
        }
        final built = buildEntry(at, '家庭代取', body);
        if (built != null) {
          plan.add({
            ...built,
            'key': 'packages-card-$cardId-$status',
            'pickup_stage': status,
            'pickup_card_id': cardId,
          });
        }
      }

      // 2) 手动催取：只提醒被催成员（open 阶段未指定接手人时提醒所有非货主家人），
      //    单独一条、不占用普通阶段名额；每张卡对本人最多一条。
      final seenUrge = <String>{};
      for (final r in _rowReminders(card)) {
        if (!_isUrgeReminder(r)) continue;
        if (!_isActiveReminder(r)) continue;
        // 已读的催取（pending=false）不再在本地重复排程。
        if (r.containsKey('pending') && !_truthy(r['pending'])) continue;
        final stage = (r['stage'] ?? '').toString().trim().toLowerCase();
        // 卡片已进入其它阶段：上一阶段的旧提醒立即失效（不展示旧正文）。
        if (stage != status) continue;
        final target = (r['target_member_id'] ?? '').toString().trim();
        final forMe =
            (target.isNotEmpty && target == memberId) ||
            (target.isEmpty && memberId.isNotEmpty && memberId != ownerId);
        if (!forMe) continue;
        if (!seenUrge.add(memberId)) continue;
        final createdAt = DateTime.tryParse(r['created_at']?.toString() ?? '')
            ?.toLocal();
        // 刚发出的催取立即排程；更早的催取若仍未被查看，也在下一次计划中补上。
        final at = createdAt != null && createdAt.isAfter(now)
            ? createdAt
            : now.add(const Duration(minutes: 1));
        final urge = buildEntry(
          at,
          '家庭代取',
          '家人提醒你尽快处理代取事项，请打开代取卡查看',
          extra: const <String, dynamic>{'manual_urge': true},
        );
        if (urge != null) {
          urge['key'] = 'packages-urge-$cardId-$memberId';
          plan.add(urge);
        }
      }
    }
  }

  plan.sort((a, b) => (a['at'] as int).compareTo(b['at'] as int));
  // v2.0：存在 pending 交易 → 每日 20:30 汇总提醒「核对账单」（key 稳定 pending-review-<yyyy-MM-dd>）；
  // 逾期 2 天以上在 body 标注「已逾期」并排在同时间提醒之前。独立于 enabled 分类集合（不破坏旧配置）。
  final pendingReviews =
      data['pending_reviews'] ?? const <Map<String, dynamic>>[];
  if (pendingReviews.isNotEmpty) {
    var overdue = 0;
    for (final row in pendingReviews) {
      final occurred = DateTime.tryParse(row['occurred_at']?.toString() ?? '')
          ?.toLocal();
      if (occurred != null && now.difference(occurred).inDays >= 2) overdue++;
    }
    final body = overdue > 0
        ? '有 ${pendingReviews.length} 笔账单待核对（含 $overdue 笔已逾期）'
        : '有 ${pendingReviews.length} 笔账单待核对';
    for (int i = 0; i < 7; i++) {
      final at = DateTime(now.year, now.month, now.day + i, 20, 30);
      final built = buildEntry(
        at,
        '核对账单',
        body,
        extra: <String, dynamic>{'overdue': overdue > 0},
      );
      if (built != null) {
        final shifted = DateTime.fromMillisecondsSinceEpoch(built['at'] as int);
        built['key'] = 'pending-review-${day(shifted)}';
        plan.add(built);
      }
    }
  }
  // 同 key 去重（后写覆盖先写），再按时间、逾期优先、key 稳定排序。
  final deduped = <String, Map<String, dynamic>>{};
  for (final entry in plan) {
    final key = entry['key']?.toString() ?? '';
    if (key.isEmpty) {
      deduped['__nokey_${deduped.length}'] = entry;
    } else if (!deduped.containsKey(key)) {
      deduped[key] = entry;
    }
  }
  final result = deduped.values.toList();
  result.sort((a, b) {
    final byTime = (a['at'] as int).compareTo(b['at'] as int);
    if (byTime != 0) return byTime;
    final ao = a['overdue'] == true ? 0 : 1;
    final bo = b['overdue'] == true ? 0 : 1;
    final byOverdue = ao.compareTo(bo);
    if (byOverdue != 0) return byOverdue;
    return (a['key']?.toString() ?? '').compareTo(b['key']?.toString() ?? '');
  });
  return result;
}
