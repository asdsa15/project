// v2.0 主动建议纯函数单测：预算快超/待核对/快递待取/证件临期/药快吃完/订阅扣费/租房到期。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/proactive_hints.dart';

void main() {
  final now = DateTime(2026, 12, 21, 9);

  test('无数据时返回空列表', () {
    expect(buildProactiveHints(now: now), isEmpty);
  });

  test('预算快超/超支与待核对按优先级排序', () {
    final budgets = [
      {'month': '2026-12', 'category': '总预算', 'amount': 3000.0},
    ];
    final tx = [
      {
        'type': 'expense',
        'amount': 2500.0,
        'confirm_status': 'confirmed',
        'occurred_at': DateTime(2026, 12, 5).toUtc().toIso8601String(),
      },
      // pending 不计入预算进度。
      {
        'type': 'expense',
        'amount': 9000.0,
        'confirm_status': 'pending',
        'occurred_at': DateTime(2026, 12, 6).toUtc().toIso8601String(),
      },
    ];
    final hints = buildProactiveHints(
      now: now,
      budgets: budgets,
      transactions: tx,
      pendingTxnCount: 2,
      localReviewCount: 1,
    );
    expect(hints.map((h) => h.id).toList(), ['pending-review', 'budget-near']);
    expect(hints.first.text, contains('有 3 笔账目待核对'));
    expect(hints.last.text, contains('本月预算已用 83%'));
    // 超支更高优先级。
    final over = buildProactiveHints(
      now: now,
      budgets: budgets,
      transactions: [
        {
          'type': 'expense',
          'amount': 3500.0,
          'confirm_status': 'confirmed',
          'occurred_at': DateTime(2026, 12, 5).toUtc().toIso8601String(),
        }
      ],
    );
    expect(over.first.id, 'budget-over');
    expect(over.first.text, contains('已超支 ¥500'));
  });

  test('快递待取/证件/保单/药品/订阅/租房各一行提示', () {
    final hints = buildProactiveHints(
      now: now,
      packages: [
        {'id': 'p1', 'status': 'pickup', 'pickup_code': '8-2-1024', 'pickup_station': '菜鸟驿站'},
        {'id': 'p2', 'status': 'in_transit'},
      ],
      certificates: [
        {'id': 'c1', 'name': '护照', 'expiry_date': '2026-12-25', 'remind_days_before': 30},
      ],
      insurancePolicies: [
        {'id': 'i1', 'name': '重疾险', 'expiry_date': '2026-12-20', 'renew_remind_days': 30},
      ],
      medications: [
        {
          'id': 'm1',
          'person_name': '妈妈',
          'med_name': '降压药',
          'stock_qty': 3,
          'dose_per_take': 1,
          'refill_remind_days': 5,
          'is_active': 1,
        }
      ],
      subscriptions: [
        {'id': 's1', 'name': '视频会员', 'amount': 25, 'next_billing_date': '2026-12-23', 'is_active': 1},
        {'id': 's2', 'name': '试用App', 'trial_end_date': '2026-12-21', 'is_active': 1},
        {'id': 's3', 'name': '远期', 'next_billing_date': '2027-02-01', 'is_active': 1},
      ],
      rentalContracts: [
        {'id': 'r1', 'title': '一号公寓', 'end_date': '2027-01-05', 'deposit_amount': 3000, 'deposit_status': 'pending'},
      ],
    );
    final ids = hints.map((h) => h.id).toList();
    expect(ids, containsAll([
      'package-pickup',
      'cert-c1',
      'policy-i1',
      'med-m1',
      'sub-s1',
      'trial-s2',
      'rental-r1',
    ]));
    expect(ids, isNot(contains('sub-s3')));
    expect(ids, isNot(contains('package-p2')));
    ProactiveHint byId(String id) => hints.firstWhere((h) => h.id == id);
    expect(byId('package-pickup').text, contains('取件码 8-2-1024'));
    expect(byId('cert-c1').text, '护照 4 天后到期');
    expect(byId('policy-i1').text, contains('已过期 1 天'));
    expect(byId('med-m1').text, contains('妈妈 · 降压药 余药不足'));
    expect(byId('sub-s1').text, contains('2 天后将扣费 ¥25'));
    expect(byId('trial-s2').text, contains('试用今天到期'));
    expect(byId('rental-r1').text, contains('押金 ¥3000 待退'));
    // 优先级降序。
    for (var i = 1; i < hints.length; i++) {
      expect(hints[i - 1].priority, greaterThanOrEqualTo(hints[i].priority));
    }
  });
}
