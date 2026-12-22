/// 生活规划各模块的纯计算辅助（订阅/校园卡/租房/车辆/保单/人情往来/成绩 GPA）。
library;

double _num(dynamic v) {
  if (v is num && v.isFinite) return v.toDouble();
  return double.tryParse((v ?? '').toString().trim()) ?? 0;
}

DateTime? _date(dynamic raw) {
  final s = (raw ?? '').toString().trim();
  if (s.isEmpty) return null;
  final d = DateTime.tryParse(s);
  if (d == null) return null;
  return d.isUtc ? d.toLocal() : d;
}

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

int daysUntil(DateTime target, {DateTime? now}) {
  final today = _day(now ?? DateTime.now());
  final t = _day(target);
  return t.difference(today).inDays;
}

// ---------------------------------------------------------------------------
// 订阅续费
// ---------------------------------------------------------------------------

/// 订阅折算月成本（元/月）。
double subscriptionMonthlyCost(Map<String, dynamic> sub) {
  final amount = _num(sub['amount']);
  if (amount <= 0) return 0;
  if ((sub['is_active'] ?? 1) == 0 || sub['is_active'] == false) return 0;
  switch ((sub['billing_cycle'] ?? 'monthly').toString()) {
    case 'weekly':
      return amount * 52 / 12;
    case 'quarterly':
      return amount / 3;
    case 'yearly':
      return amount / 12;
    case 'monthly':
    default:
      return amount;
  }
}

/// 订阅年成本。
double subscriptionYearlyCost(Map<String, dynamic> sub) {
  final amount = _num(sub['amount']);
  if (amount <= 0) return 0;
  if ((sub['is_active'] ?? 1) == 0 || sub['is_active'] == false) return 0;
  switch ((sub['billing_cycle'] ?? 'monthly').toString()) {
    case 'weekly':
      return amount * 52;
    case 'quarterly':
      return amount * 4;
    case 'yearly':
      return amount;
    case 'monthly':
    default:
      return amount * 12;
  }
}

class UpcomingRenewal {
  const UpcomingRenewal({
    required this.item,
    required this.kind,
    required this.date,
    required this.daysLeft,
    required this.title,
  });

  final Map<String, dynamic> item;

  /// 'renewal' 扣费 / 'trial' 试用到期。
  final String kind;
  final DateTime date;
  final int daysLeft;
  final String title;
}

/// 未来 [withinDays] 天内即将扣费或试用到期的订阅，按日期升序。
List<UpcomingRenewal> upcomingSubscriptionRenewals(
  List<Map<String, dynamic>> subscriptions, {
  DateTime? now,
  int withinDays = 7,
}) {
  final today = now ?? DateTime.now();
  final out = <UpcomingRenewal>[];
  for (final s in subscriptions) {
    if ((s['is_active'] ?? 1) == 0 || s['is_active'] == false) continue;
    final renew = _date(s['next_billing_date']);
    if (renew != null) {
      final left = daysUntil(renew, now: today);
      if (left >= 0 && left <= withinDays) {
        final name = (s['name'] ?? '订阅').toString().trim();
        final amount = _num(s['amount']);
        out.add(
          UpcomingRenewal(
            item: s,
            kind: 'renewal',
            date: renew,
            daysLeft: left,
            title: left == 0
                ? '今天扣费 · $name ¥${amount.toStringAsFixed(2)}'
                : '$left 天后扣费 · $name ¥${amount.toStringAsFixed(2)}',
          ),
        );
      }
    }
    final trial = _date(s['trial_end_date']);
    if (trial != null) {
      final left = daysUntil(trial, now: today);
      if (left >= 0 && left <= withinDays) {
        final name = (s['name'] ?? '订阅').toString().trim();
        out.add(
          UpcomingRenewal(
            item: s,
            kind: 'trial',
            date: trial,
            daysLeft: left,
            title: left == 0 ? '今天试用到期 · $name' : '$left 天后试用到期 · $name',
          ),
        );
      }
    }
  }
  out.sort((a, b) {
    final c = a.date.compareTo(b.date);
    return c != 0 ? c : a.title.compareTo(b.title);
  });
  return out;
}

// ---------------------------------------------------------------------------
// 校园卡包
// ---------------------------------------------------------------------------

class CampusCardAlert {
  const CampusCardAlert({
    required this.card,
    required this.kind,
    required this.message,
    required this.daysLeft,
  });

  final Map<String, dynamic> card;

  /// 'low_balance' | 'due_soon' | 'overdue'
  final String kind;
  final String message;
  final int? daysLeft;
}

List<CampusCardAlert> campusCardAlerts(
  List<Map<String, dynamic>> cards, {
  DateTime? now,
  int dueWithinDays = 7,
}) {
  final out = <CampusCardAlert>[];
  for (final c in cards) {
    final name = (c['name'] ?? '校园卡').toString().trim();
    final balance = _num(c['balance']);
    final threshold = _num(c['warn_threshold']);
    final type = (c['card_type'] ?? 'meal').toString();
    if (type != 'library' && threshold > 0 && balance <= threshold) {
      out.add(CampusCardAlert(
        card: c,
        kind: 'low_balance',
        message: '$name 余额 ¥${balance.toStringAsFixed(2)} 已低于预警 ¥${threshold.toStringAsFixed(2)}',
        daysLeft: null,
      ));
    }
    final due = _date(c['due_date']);
    if (due != null) {
      final left = daysUntil(due, now: now);
      if (left < 0) {
        out.add(CampusCardAlert(
          card: c,
          kind: 'overdue',
          message: '$name 已逾期 ${-left} 天（应还 ${(c['due_date'] ?? '').toString()}）',
          daysLeft: left,
        ));
      } else if (left <= dueWithinDays) {
        out.add(CampusCardAlert(
          card: c,
          kind: 'due_soon',
          message: left == 0 ? '$name 今天到期' : '$name $left 天后到期（${(c['due_date'] ?? '').toString()}）',
          daysLeft: left,
        ));
      }
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// 租房合同与押金
// ---------------------------------------------------------------------------

class RentalAlert {
  const RentalAlert({required this.contract, required this.message, required this.daysLeft});
  final Map<String, dynamic> contract;
  final String message;
  final int daysLeft;
}

List<RentalAlert> rentalContractAlerts(
  List<Map<String, dynamic>> contracts, {
  DateTime? now,
  int defaultWithinDays = 30,
}) {
  final out = <RentalAlert>[];
  for (final c in contracts) {
    final end = _date(c['end_date']);
    if (end == null) continue;
    final within = ((c['remind_days_before'] as num?)?.toInt() ?? defaultWithinDays).clamp(1, 365);
    final left = daysUntil(end, now: now);
    final title = (c['title'] ?? '租房合同').toString().trim();
    if (left <= within) {
      final deposit = _num(c['deposit_amount']);
      final status = (c['deposit_status'] ?? 'paid').toString();
      final tail = left < 0
          ? '已到期 ${-left} 天'
          : (left == 0 ? '今天到期' : '$left 天后到期');
      final dep = deposit > 0 && status != 'refunded'
          ? ' · 押金 ¥${deposit.toStringAsFixed(0)}（${_depositLabel(status)}）'
          : '';
      out.add(RentalAlert(
        contract: c,
        message: '$title $tail$dep',
        daysLeft: left,
      ));
    }
  }
  out.sort((a, b) => a.daysLeft.compareTo(b.daysLeft));
  return out;
}

String _depositLabel(String status) => switch (status) {
      'pending' => '待退',
      'refunded' => '已退',
      _ => '已付',
    };

String depositStatusLabel(String? status) => _depositLabel((status ?? 'paid').trim());

// ---------------------------------------------------------------------------
// 车辆生命周期
// ---------------------------------------------------------------------------

class VehicleAlert {
  const VehicleAlert({required this.vehicle, required this.kind, required this.message, this.daysLeft});
  final Map<String, dynamic> vehicle;
  final String kind;
  final String message;
  final int? daysLeft;
}

List<VehicleAlert> vehicleAlerts(
  List<Map<String, dynamic>> vehicles, {
  DateTime? now,
  int withinDays = 30,
  int maintenanceKmWithin = 1000,
}) {
  final out = <VehicleAlert>[];
  final today = now ?? DateTime.now();
  for (final v in vehicles) {
    final name = (v['name'] ?? '车辆').toString().trim();
    void checkDate(String field, String label) {
      final d = _date(v[field]);
      if (d == null) return;
      final left = daysUntil(d, now: today);
      if (left <= withinDays) {
        final tail = left < 0
            ? '已过期 ${-left} 天'
            : (left == 0 ? '今天到期' : '$left 天后到期');
        out.add(VehicleAlert(
          vehicle: v,
          kind: field,
          message: '$name · $label$tail',
          daysLeft: left,
        ));
      }
    }

    checkDate('insurance_expiry', '保险');
    checkDate('inspection_expiry', '年检');
    checkDate('etc_expiry', 'ETC');
    checkDate('maintenance_next_date', '保养');
    final nextKm = (v['maintenance_next_km'] as num?)?.toInt();
    final curKm = (v['current_km'] as num?)?.toInt();
    if (nextKm != null && nextKm > 0 && curKm != null && curKm >= 0) {
      final remain = nextKm - curKm;
      if (remain <= maintenanceKmWithin) {
        out.add(VehicleAlert(
          vehicle: v,
          kind: 'maintenance_km',
          message: remain <= 0
              ? '$name · 已超过保养里程 ${-remain} km'
              : '$name · 距下次保养 $remain km',
        ));
      }
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// 家庭保单
// ---------------------------------------------------------------------------

class PolicyAlert {
  const PolicyAlert({required this.policy, required this.message, required this.daysLeft});
  final Map<String, dynamic> policy;
  final String message;
  final int daysLeft;
}

double totalAnnualPremium(List<Map<String, dynamic>> policies) {
  return policies.fold<double>(0, (a, p) => a + (_num(p['annual_premium']) > 0 ? _num(p['annual_premium']) : 0));
}

List<PolicyAlert> insurancePolicyAlerts(
  List<Map<String, dynamic>> policies, {
  DateTime? now,
}) {
  final out = <PolicyAlert>[];
  for (final p in policies) {
    final exp = _date(p['expiry_date']);
    if (exp == null) continue;
    final within = ((p['renew_remind_days'] as num?)?.toInt() ?? 30).clamp(1, 365);
    final left = daysUntil(exp, now: now);
    if (left <= within) {
      final name = (p['name'] ?? '保单').toString().trim();
      final insured = (p['insured_person'] ?? '').toString().trim();
      final tail = left < 0
          ? '已过期 ${-left} 天'
          : (left == 0 ? '今天到期' : '$left 天后到期');
      out.add(PolicyAlert(
        policy: p,
        message: '$name${insured.isEmpty ? '' : '（$insured）'} $tail',
        daysLeft: left,
      ));
    }
  }
  out.sort((a, b) => a.daysLeft.compareTo(b.daysLeft));
  return out;
}

// ---------------------------------------------------------------------------
// 人情往来
// ---------------------------------------------------------------------------

class GiftSummary {
  const GiftSummary({
    required this.totalIn,
    required this.totalOut,
    required this.pendingReturnCount,
    required this.pendingReturnAmount,
    required this.upcomingReminders,
  });
  final double totalIn;
  final double totalOut;

  /// 净人情（收 − 送）；正数表示收得多。
  double get net => totalIn - totalOut;
  final int pendingReturnCount;
  final double pendingReturnAmount;
  final List<Map<String, dynamic>> upcomingReminders;
}

GiftSummary summarizeGifts(
  List<Map<String, dynamic>> records, {
  DateTime? now,
  int withinDays = 30,
}) {
  double totalIn = 0;
  double totalOut = 0;
  int pendingCount = 0;
  double pendingAmount = 0;
  final reminders = <Map<String, dynamic>>[];
  final today = now ?? DateTime.now();
  for (final r in records) {
    final amount = _num(r['amount']);
    final dir = (r['direction'] ?? 'out').toString();
    if (dir == 'in') {
      totalIn += amount;
    } else {
      totalOut += amount;
    }
    if ((r['return_status'] ?? 'none').toString() == 'pending') {
      pendingCount += 1;
      pendingAmount += amount;
    }
    final remind = _date(r['remind_date']);
    if (remind != null) {
      final left = daysUntil(remind, now: today);
      if (left >= 0 && left <= withinDays) reminders.add(r);
    }
  }
  reminders.sort((a, b) => (_date(a['remind_date']) ?? today).compareTo(_date(b['remind_date']) ?? today));
  return GiftSummary(
    totalIn: totalIn,
    totalOut: totalOut,
    pendingReturnCount: pendingCount,
    pendingReturnAmount: pendingAmount,
    upcomingReminders: reminders,
  );
}

// ---------------------------------------------------------------------------
// 成绩 GPA 增强
// ---------------------------------------------------------------------------

double _scoreToGpa(double score) {
  if (score >= 90) return 4.0;
  if (score >= 85) return 3.7;
  if (score >= 82) return 3.3;
  if (score >= 78) return 3.0;
  if (score >= 75) return 2.7;
  if (score >= 72) return 2.3;
  if (score >= 68) return 2.0;
  if (score >= 64) return 1.5;
  if (score >= 60) return 1.0;
  return 0;
}

class GpaSummary {
  const GpaSummary({
    required this.avgScore,
    required this.avgGpa,
    required this.totalCredits,
    required this.courseCount,
  });
  final double avgScore;
  final double avgGpa;
  final double totalCredits;
  final int courseCount;

  bool get hasData => courseCount > 0 && totalCredits > 0;
}

GpaSummary summarizeGrades(List<Map<String, dynamic>> grades, {String? semester}) {
  double credits = 0;
  double weightedScore = 0;
  double weightedGpa = 0;
  int count = 0;
  for (final g in grades) {
    if (semester != null && semester.isNotEmpty && (g['semester'] ?? '').toString() != semester) continue;
    final score = _num(g['score']);
    final credit = _num(g['credit']);
    if (credit <= 0) continue;
    credits += credit;
    weightedScore += score * credit;
    weightedGpa += _scoreToGpa(score) * credit;
    count += 1;
  }
  return GpaSummary(
    avgScore: credits > 0 ? weightedScore / credits : 0,
    avgGpa: credits > 0 ? weightedGpa / credits : 0,
    totalCredits: credits,
    courseCount: count,
  );
}

class GpaTargetProgress {
  const GpaTargetProgress({
    required this.currentGpa,
    required this.targetGpa,
    required this.gap,
    required this.remainingCredits,
    required this.requiredAverageGpa,
    required this.reachable,
  });
  final double currentGpa;
  final double targetGpa;
  final double gap;
  final double remainingCredits;

  /// 剩余学分全拿 4.0 能否达到目标；不可达时为 null。
  final double? requiredAverageGpa;
  final bool reachable;

  double get progress => targetGpa <= 0 ? 0 : (currentGpa / targetGpa).clamp(0.0, 1.0);
}

/// GPA 目标进度：已有学分绩点 + 剩余学分，计算若剩余全拿 4.0 是否可达目标。
GpaTargetProgress gpaTargetProgress({
  required double currentGpa,
  required double earnedCredits,
  required double totalCredits,
  required double targetGpa,
}) {
  final remaining = (totalCredits - earnedCredits).clamp(0.0, 10000.0);
  final gap = targetGpa - currentGpa;
  if (gap <= 0) {
    return GpaTargetProgress(
      currentGpa: currentGpa,
      targetGpa: targetGpa,
      gap: 0,
      remainingCredits: remaining,
      requiredAverageGpa: 0,
      reachable: true,
    );
  }
  if (remaining <= 0) {
    return GpaTargetProgress(
      currentGpa: currentGpa,
      targetGpa: targetGpa,
      gap: gap,
      remainingCredits: 0,
      requiredAverageGpa: null,
      reachable: false,
    );
  }
  final required = (targetGpa * totalCredits - currentGpa * earnedCredits) / remaining;
  return GpaTargetProgress(
    currentGpa: currentGpa,
    targetGpa: targetGpa,
    gap: gap,
    remainingCredits: remaining,
    requiredAverageGpa: required,
    reachable: required <= 4.0 + 1e-9 && required >= 0,
  );
}
