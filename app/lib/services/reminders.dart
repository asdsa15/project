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
  for (final kind in enabled) {
    for (final row in data[kind] ?? const <Map<String, dynamic>>[]) {
      if (row['is_active'] == 0 || row['is_completed'] == 1) continue;
      void add(DateTime at, String body) {
        final h = at.hour;
        var shifted = false;
        if (start < end
            ? h >= start && h < end
            : start > end && (h >= start || h < end)) {
          shifted = true;
          at = DateTime(
            at.year,
            at.month,
            at.day + (start > end && h >= start ? 1 : 0),
            end,
          );
        }
        if (!at.isAfter(now)) return;
        plan.add({
          'at': at.millisecondsSinceEpoch,
          'title': reminderLabels[kind],
          'body': body,
          'key': "$kind-${row['id']}-${day(at)}",
          // 提醒中心只读展示「因安静时段顺延」；原生排程忽略额外字段。
          if (shifted) 'shifted_by_quiet_hours': true,
        });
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
        if (row['status'] == 'pickup') {
          add(DateTime(now.year, now.month, now.day, 18), '有包裹待取，请查看快递列表');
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
        if (ahead > 0) add(DateTime(d.year, d.month, d.day - ahead, 9), body);
        add(DateTime(d.year, d.month, d.day, kind == 'exams' ? 8 : 9), body);
      }
    }
  }
  plan.sort((a, b) => (a['at'] as int).compareTo(b['at']));
  // v2.0：存在 pending 交易 → 每日 20:30 汇总提醒「核对账单」（key 稳定 pending-review-<yyyy-MM-dd>）；
  // 逾期 2 天以上在 body 标注「已逾期」并排在同时间提醒之前。独立于 enabled 分类集合（不破坏旧配置）。
  final pendingReviews = data['pending_reviews'] ?? const <Map<String, dynamic>>[];
  if (pendingReviews.isNotEmpty) {
    var overdue = 0;
    for (final row in pendingReviews) {
      final occurred = DateTime.tryParse(row['occurred_at']?.toString() ?? '')?.toLocal();
      if (occurred != null && now.difference(occurred).inDays >= 2) overdue++;
    }
    final body = overdue > 0
        ? '有 ${pendingReviews.length} 笔账单待核对（含 $overdue 笔已逾期）'
        : '有 ${pendingReviews.length} 笔账单待核对';
    for (int i = 0; i < 7; i++) {
      var at = DateTime(now.year, now.month, now.day + i, 20, 30);
      final h = at.hour;
      var shifted = false;
      if (start < end ? h >= start && h < end : start > end && (h >= start || h < end)) {
        shifted = true;
        at = DateTime(at.year, at.month, at.day + (start > end && h >= start ? 1 : 0), end);
      }
      if (!at.isAfter(now)) continue;
      plan.add({
        'at': at.millisecondsSinceEpoch,
        'title': '核对账单',
        'body': body,
        'key': 'pending-review-${day(at)}',
        'overdue': overdue > 0,
        if (shifted) 'shifted_by_quiet_hours': true,
      });
    }
  }
  plan.sort((a, b) {
    final byTime = (a['at'] as int).compareTo(b['at'] as int);
    if (byTime != 0) return byTime;
    final ao = a['overdue'] == true ? 0 : 1;
    final bo = b['overdue'] == true ? 0 : 1;
    return ao.compareTo(bo);
  });
  return plan;
}
