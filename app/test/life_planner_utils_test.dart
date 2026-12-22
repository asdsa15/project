// v2.0 生活规划纯函数单测：订阅/校园卡/租房/车辆/保单/人情/GPA 目标。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/life_planner_utils.dart';

void main() {
  final now = DateTime(2026, 12, 21, 9);

  group('订阅续费', () {
    test('月/年成本折算与停用排除', () {
      final monthly = {'name': '视频会员', 'amount': 25, 'billing_cycle': 'monthly', 'is_active': 1};
      final yearly = {'name': '云盘', 'amount': 120, 'billing_cycle': 'yearly', 'is_active': 1};
      final weekly = {'name': '健身', 'amount': 10, 'billing_cycle': 'weekly', 'is_active': 1};
      final inactive = {'name': '旧订阅', 'amount': 50, 'billing_cycle': 'monthly', 'is_active': 0};
      expect(subscriptionMonthlyCost(monthly), 25);
      expect(subscriptionYearlyCost(monthly), 300);
      expect(subscriptionMonthlyCost(yearly), 10);
      expect(subscriptionYearlyCost(yearly), 120);
      expect(subscriptionMonthlyCost(weekly), closeTo(10 * 52 / 12, 0.001));
      expect(subscriptionMonthlyCost(inactive), 0);
      expect(subscriptionYearlyCost(inactive), 0);
    });

    test('未来 7 天扣费/试用到期提醒并按日期排序', () {
      final subs = [
        {'id': 'a', 'name': '视频', 'amount': 25, 'next_billing_date': '2026-12-24', 'is_active': 1},
        {'id': 'b', 'name': '音乐', 'amount': 15, 'next_billing_date': '2026-12-21', 'is_active': 1},
        {'id': 'c', 'name': 'AI', 'amount': 20, 'next_billing_date': '2027-01-10', 'is_active': 1},
        {'id': 'd', 'name': '试用', 'amount': 30, 'trial_end_date': '2026-12-23', 'is_active': 1},
        {'id': 'e', 'name': '停用', 'amount': 30, 'next_billing_date': '2026-12-22', 'is_active': 0},
      ];
      final list = upcomingSubscriptionRenewals(subs, now: now);
      expect(list.map((e) => e.item['id']).toList(), ['b', 'd', 'a']);
      expect(list[0].daysLeft, 0);
      expect(list[0].title, contains('今天扣费 · 音乐 ¥15.00'));
      expect(list[1].kind, 'trial');
      expect(list[1].title, contains('2 天后试用到期'));
      expect(list[2].title, contains('3 天后扣费'));
    });
  });

  group('校园卡 / 租房 / 车辆 / 保单提醒', () {
    test('校园卡低余额与到期/逾期', () {
      final cards = [
        {'name': '饭卡', 'card_type': 'meal', 'balance': 18, 'warn_threshold': 20},
        {'name': '水卡', 'card_type': 'water', 'balance': 100, 'warn_threshold': 20},
        {'name': '借书', 'card_type': 'library', 'balance': 0, 'warn_threshold': 0, 'due_date': '2026-12-19'},
        {'name': '电费', 'card_type': 'electric', 'balance': 50, 'warn_threshold': 0, 'due_date': '2026-12-25'},
      ];
      final alerts = campusCardAlerts(cards, now: now);
      expect(alerts.map((a) => a.kind).toList(), ['low_balance', 'overdue', 'due_soon']);
      expect(alerts[0].message, contains('余额 ¥18.00 已低于预警 ¥20.00'));
      expect(alerts[1].message, contains('已逾期 2 天'));
      expect(alerts[2].message, contains('4 天后到期'));
    });

    test('租房合同到期提醒（含押金状态）', () {
      final list = rentalContractAlerts([
        {'title': '一号公寓', 'end_date': '2027-01-05', 'deposit_amount': 3000, 'deposit_status': 'paid'},
        {'title': '远期合同', 'end_date': '2027-06-01', 'deposit_amount': 5000, 'deposit_status': 'paid'},
        {'title': '已退押金', 'end_date': '2026-12-10', 'deposit_amount': 2000, 'deposit_status': 'refunded'},
      ], now: now);
      expect(list, hasLength(2));
      expect(list.first.contract['title'], '已退押金');
      expect(list.first.daysLeft, -11);
      expect(list.first.message, isNot(contains('押金 ¥')));
      final apt = list.firstWhere((a) => (a.contract['title'] ?? '') == '一号公寓');
      expect(apt.daysLeft, 15);
      expect(apt.message, contains('15 天后到期'));
      expect(apt.message, contains('押金 ¥3000（已付）'));
      expect(depositStatusLabel('pending'), '待退');
    });

    test('车辆保险/年检/ETC/保养（时间+里程）与保单续保汇总', () {
      final alerts = vehicleAlerts([
        {
          'name': '小汽车',
          'insurance_expiry': '2026-12-31',
          'inspection_expiry': '2026-12-01',
          'etc_expiry': '2027-06-01',
          'maintenance_next_km': 20000,
          'current_km': 19300,
        }
      ], now: now);
      expect(alerts.map((a) => a.kind).toSet(), {'insurance_expiry', 'inspection_expiry', 'maintenance_km'});
      expect(alerts.firstWhere((a) => a.kind == 'inspection_expiry').message, contains('已过期 20 天'));
      expect(alerts.firstWhere((a) => a.kind == 'maintenance_km').message, contains('距下次保养 700 km'));

      final policies = [
        {'name': '重疾险', 'insured_person': '小明', 'annual_premium': 3200, 'expiry_date': '2027-01-10', 'renew_remind_days': 30},
        {'name': '车险', 'annual_premium': 4500, 'expiry_date': '2026-12-20', 'renew_remind_days': 30},
        {'name': '寿险', 'annual_premium': 1000, 'expiry_date': '2027-06-01', 'renew_remind_days': 30},
      ];
      expect(totalAnnualPremium(policies), 8700);
      final pa = insurancePolicyAlerts(policies, now: now);
      expect(pa, hasLength(2));
      expect(pa.first.message, contains('车险 已过期 1 天'));
      expect(pa.last.message, contains('重疾险（小明） 20 天后到期'));
    });
  });

  group('人情往来与 GPA', () {
    test('人情收支/待还礼/提醒', () {
      final s = summarizeGifts([
        {'direction': 'out', 'amount': 500, 'counterparty': '张三', 'return_status': 'pending', 'remind_date': '2026-12-25'},
        {'direction': 'in', 'amount': 800, 'counterparty': '李四', 'return_status': 'none'},
        {'direction': 'out', 'amount': 200, 'counterparty': '王五', 'return_status': 'done'},
        {'direction': 'out', 'amount': 300, 'counterparty': '远期', 'return_status': 'pending', 'remind_date': '2027-06-01'},
      ], now: now);
      expect(s.totalIn, 800);
      expect(s.totalOut, 1000);
      expect(s.net, -200);
      expect(s.pendingReturnCount, 2);
      expect(s.pendingReturnAmount, 800);
      expect(s.upcomingReminders, hasLength(1));
      expect(s.upcomingReminders.single['counterparty'], '张三');
    });

    test('GPA 汇总、学期筛选与目标可达性', () {
      final grades = [
        {'course_name': '高数', 'score': 92, 'credit': 4, 'semester': '2026秋'},
        {'course_name': '英语', 'score': 80, 'credit': 2, 'semester': '2026秋'},
        {'course_name': '体育', 'score': 88, 'credit': 1, 'semester': '2026春'},
        {'course_name': '无效', 'score': 90, 'credit': 0, 'semester': '2026秋'},
      ];
      final all = summarizeGrades(grades);
      expect(all.courseCount, 3);
      expect(all.totalCredits, 7);
      expect(all.avgScore, closeTo((92 * 4 + 80 * 2 + 88 * 1) / 7, 1e-9));
      expect(all.avgGpa, closeTo((4.0 * 4 + 3.0 * 2 + 3.7 * 1) / 7, 1e-9));
      final term = summarizeGrades(grades, semester: '2026秋');
      expect(term.totalCredits, 6);
      expect(term.avgGpa, closeTo((4.0 * 4 + 3.0 * 2) / 6, 1e-9));

      final reach = gpaTargetProgress(currentGpa: 3.3, earnedCredits: 60, totalCredits: 100, targetGpa: 3.5);
      // (3.5*100 - 3.3*60)/40 = 3.8
      expect(reach.requiredAverageGpa, closeTo(3.8, 1e-9));
      expect(reach.reachable, isTrue);
      expect(reach.gap, closeTo(0.2, 1e-9));
      expect(reach.progress, closeTo(3.3 / 3.5, 1e-9));
      final impossible = gpaTargetProgress(currentGpa: 3.0, earnedCredits: 90, totalCredits: 100, targetGpa: 3.9);
      expect(impossible.requiredAverageGpa, greaterThan(4.0));
      expect(impossible.reachable, isFalse);
      final done = gpaTargetProgress(currentGpa: 3.6, earnedCredits: 100, totalCredits: 100, targetGpa: 3.5);
      expect(done.reachable, isTrue);
      expect(done.progress, 1.0);
    });
  });
}
