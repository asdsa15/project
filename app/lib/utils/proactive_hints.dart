/// 主动建议（方案 §4.3 F㉑ / §4.5 一行式提醒）纯函数。
///
/// 把「预算快超 / 账单待核对 / 快递待取 / 证件临期 / 药快吃完 / 订阅即将扣费」
/// 等值得主动说一句的事收成一行提示，供首页「需要留意」与 AI 主动建议复用。
library;

import 'vehicle_restriction.dart';

class ProactiveHint {
  const ProactiveHint({
    required this.id,
    required this.kind,
    required this.text,
    required this.priority,
    this.actionKey,
  });

  final String id;

  /// budget / pending / package / certificate / medication / subscription / rental / policy
  final String kind;
  final String text;

  /// 数字越大越靠前。
  final int priority;
  final String? actionKey;
}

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

int _daysUntil(DateTime target, DateTime now) => _day(target).difference(_day(now)).inDays;

bool _deleted(Map<String, dynamic> r) {
  final d = (r['deleted_at'] ?? '').toString().trim();
  return d.isNotEmpty && d != 'null' && d != '0';
}

String _ym(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';

/// 构建主动建议列表（按 priority 降序；同优先级保持稳定顺序）。
List<ProactiveHint> buildProactiveHints({
  required DateTime now,
  String? monthKey,
  List<Map<String, dynamic>> budgets = const [],
  List<Map<String, dynamic>> transactions = const [],
  List<Map<String, dynamic>> packages = const [],
  List<Map<String, dynamic>> certificates = const [],
  List<Map<String, dynamic>> medications = const [],
  List<Map<String, dynamic>> subscriptions = const [],
  List<Map<String, dynamic>> rentalContracts = const [],
  List<Map<String, dynamic>> insurancePolicies = const [],
  List<Map<String, dynamic>> vehicles = const [],
  Map<String, String> vehiclePresetOverrides = const {},
  int pendingTxnCount = 0,
  int localReviewCount = 0,
}) {
  final out = <ProactiveHint>[];
  final ym = monthKey ?? _ym(now);

  // 1) 预算进度（已确认支出，口径与趋势/预算一致：pending 不计入）。
  double totalBudget = 0;
  double totalSpent = 0;
  bool hasTotalRow = false;
  for (final b in budgets) {
    if (_deleted(b)) continue;
    if ((b['month'] ?? '').toString() != ym) continue;
    if (((b['period_type'] ?? 'month').toString()) != 'month') continue;
    final cat = (b['category'] ?? '').toString();
    final amount = _num(b['amount']);
    if (amount <= 0) continue;
    if (cat == '总预算') {
      totalBudget = amount;
      hasTotalRow = true;
    }
  }
  for (final t in transactions) {
    if (_deleted(t)) continue;
    if ((t['confirm_status'] ?? 'confirmed').toString() == 'pending') continue;
    if ((t['type'] ?? '').toString() != 'expense') continue;
    final d = _date(t['occurred_at']);
    if (d == null || _ym(d) != ym) continue;
    totalSpent += _num(t['amount']);
  }
  if (hasTotalRow && totalBudget > 0) {
    final ratio = totalSpent / totalBudget;
    if (ratio >= 1.0) {
      out.add(ProactiveHint(
        id: 'budget-over',
        kind: 'budget',
        text: '本月预算已超支 ¥${(totalSpent - totalBudget).toStringAsFixed(0)}，注意控制支出',
        priority: 95,
        actionKey: 'budget',
      ));
    } else if (ratio >= 0.8) {
      out.add(ProactiveHint(
        id: 'budget-near',
        kind: 'budget',
        text: '本月预算已用 ${(ratio * 100).round()}%，还剩 ¥${(totalBudget - totalSpent).toStringAsFixed(0)}',
        priority: 80,
        actionKey: 'budget',
      ));
    }
  }

  // 2) 待核对账单/本机通知。
  final pendingTotal = (pendingTxnCount < 0 ? 0 : pendingTxnCount) + (localReviewCount < 0 ? 0 : localReviewCount);
  if (pendingTotal > 0) {
    out.add(ProactiveHint(
      id: 'pending-review',
      kind: 'pending',
      text: '有 $pendingTotal 笔账目待核对，确认后才计入预算',
      priority: 92,
      actionKey: 'pending',
    ));
  }

  // 3) 待取快递。
  int pickupCount = 0;
  String? firstPickup;
  for (final p in packages) {
    if (_deleted(p)) continue;
    final status = (p['status'] ?? '').toString().toLowerCase();
    if (status == 'pickup' || status == 'ready' || status == 'pending') {
      pickupCount += 1;
      final code = (p['pickup_code'] ?? '').toString().trim();
      final station = (p['pickup_station'] ?? p['title'] ?? p['carrier'] ?? '').toString().trim();
      firstPickup ??= [station, if (code.isNotEmpty) '取件码 $code'].where((e) => e.isNotEmpty).join(' · ');
    }
  }
  if (pickupCount > 0) {
    out.add(ProactiveHint(
      id: 'package-pickup',
      kind: 'package',
      text: pickupCount == 1
          ? '有 1 件快递待取${firstPickup == null || firstPickup.isEmpty ? '' : '：$firstPickup'}'
          : '有 $pickupCount 件快递待取',
      priority: 75,
      actionKey: 'package',
    ));
  }

  // 4) 证件/保单临期。
  for (final c in certificates) {
    if (_deleted(c)) continue;
    final exp = _date(c['expiry_date']);
    if (exp == null) continue;
    final within = ((c['remind_days_before'] as num?)?.toInt() ?? 30).clamp(1, 365);
    final left = _daysUntil(exp, now);
    if (left <= within) {
      final name = (c['name'] ?? '证件').toString().trim();
      out.add(ProactiveHint(
        id: 'cert-${c['id'] ?? name}',
        kind: 'certificate',
        text: left < 0 ? '$name 已过期 ${-left} 天' : (left == 0 ? '$name 今天到期' : '$name $left 天后到期'),
        priority: left < 0 ? 90 : 72,
        actionKey: 'certificate',
      ));
    }
  }
  for (final p in insurancePolicies) {
    if (_deleted(p)) continue;
    final exp = _date(p['expiry_date']);
    if (exp == null) continue;
    final within = ((p['renew_remind_days'] as num?)?.toInt() ?? 30).clamp(1, 365);
    final left = _daysUntil(exp, now);
    if (left <= within) {
      final name = (p['name'] ?? '保单').toString().trim();
      out.add(ProactiveHint(
        id: 'policy-${p['id'] ?? name}',
        kind: 'policy',
        text: left < 0 ? '$name 已过期 ${-left} 天，请及时续保' : (left == 0 ? '$name 今天到期，请及时续保' : '$name $left 天后到期续保'),
        priority: left < 0 ? 88 : 70,
        actionKey: 'policy',
      ));
    }
  }

  // 5) 药快吃完（余药低于提醒天数或库存不足）。
  for (final m in medications) {
    if (_deleted(m)) continue;
    if ((m['is_active'] ?? 1) == 0 || m['is_active'] == false) continue;
    final name = (m['med_name'] ?? '药品').toString().trim();
    final person = (m['person_name'] ?? '').toString().trim();
    final stock = _num(m['stock_qty']);
    final perDose = _num(m['dose_per_take']);
    final refillDays = (m['refill_remind_days'] as num?)?.toInt() ?? 0;
    if ((m['refill_remind'] == true || m['refill_remind'] == 1) || (stock > 0 && perDose > 0 && stock <= perDose * (refillDays > 0 ? refillDays : 3))) {
      out.add(ProactiveHint(
        id: 'med-${m['id'] ?? name}',
        kind: 'medication',
        text: '${person.isEmpty ? '' : '$person · '}$name 余药不足${refillDays > 0 ? '（约 $refillDays 天内吃完）' : ''}，记得续方',
        priority: 78,
        actionKey: 'medication',
      ));
    }
  }

  // 6) 订阅即将扣费/试用到期（3 天内）。
  for (final s in subscriptions) {
    if (_deleted(s)) continue;
    if ((s['is_active'] ?? 1) == 0 || s['is_active'] == false) continue;
    final name = (s['name'] ?? '订阅').toString().trim();
    final renew = _date(s['next_billing_date']);
    if (renew != null) {
      final left = _daysUntil(renew, now);
      if (left >= 0 && left <= 3) {
        out.add(ProactiveHint(
          id: 'sub-${s['id'] ?? name}',
          kind: 'subscription',
          text: left == 0 ? '$name 今天将扣费 ¥${_num(s['amount']).toStringAsFixed(0)}' : '$name $left 天后将扣费 ¥${_num(s['amount']).toStringAsFixed(0)}',
          priority: 74,
          actionKey: 'subscription',
        ));
      }
    }
    final trial = _date(s['trial_end_date']);
    if (trial != null) {
      final left = _daysUntil(trial, now);
      if (left >= 0 && left <= 3) {
        out.add(ProactiveHint(
          id: 'trial-${s['id'] ?? name}',
          kind: 'subscription',
          text: left == 0 ? '$name 试用今天到期' : '$name 试用 $left 天后到期',
          priority: 76,
          actionKey: 'subscription',
        ));
      }
    }
  }

  // 7) 租房合同到期提醒（30 天内）。
  for (final c in rentalContracts) {
    if (_deleted(c)) continue;
    final end = _date(c['end_date']);
    if (end == null) continue;
    final within = ((c['remind_days_before'] as num?)?.toInt() ?? 30).clamp(1, 365);
    final left = _daysUntil(end, now);
    if (left <= within) {
      final title = (c['title'] ?? '租房合同').toString().trim();
      final dep = _num(c['deposit_amount']);
      final depPending = (c['deposit_status'] ?? '').toString() == 'pending';
      out.add(ProactiveHint(
        id: 'rental-${c['id'] ?? title}',
        kind: 'rental',
        text: left < 0
            ? '$title 已到期 ${-left} 天${dep > 0 && depPending ? ' · 押金 ¥${dep.toStringAsFixed(0)} 待退' : ''}'
            : '$title ${left == 0 ? '今天到期' : '$left 天后到期'}${dep > 0 && depPending ? ' · 押金 ¥${dep.toStringAsFixed(0)} 待退' : ''}',
        priority: depPending ? 82 : 66,
        actionKey: 'rental',
      ));
    }
  }

  // 8) 车辆今日限行提醒（绿牌及节假日/周末自动豁免）。
  for (final v in vehicles) {
    if (_deleted(v)) continue;
    final id = (v['id'] ?? '').toString();
    final st = evaluateVehicleRestriction(
      v,
      now,
      presetOverride: vehiclePresetOverrides[id],
    );
    if (!st.shouldAlert) continue;
    final name = (v['name'] ?? '车辆').toString().trim();
    out.add(ProactiveHint(
      id: 'vehicle-restriction-${id.isEmpty ? st.plate : id}',
      kind: 'vehicle_restriction',
      text: '今日限行：$name（${st.plate} · 尾号 ${st.digit}）${st.preset.windowLabel}',
      priority: 85,
      actionKey: 'vehicles',
    ));
  }

  // 9) 按优先级稳定排序。
  final indexed = out.asMap().entries.toList()
    ..sort((a, b) {
      final p = b.value.priority.compareTo(a.value.priority);
      return p != 0 ? p : a.key.compareTo(b.key);
    });
  return indexed.map((e) => e.value).toList(growable: false);
}
