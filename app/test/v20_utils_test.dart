// v2.0 纯逻辑模块单测：个税/五险一金、贷款测算、预算建议/周期、情境推断。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/budget_suggest.dart';
import 'package:lifeos_app/utils/cn_tax.dart';
import 'package:lifeos_app/utils/loan_calc.dart';
import 'package:lifeos_app/utils/scene_inference.dart';

void main() {
  group('cn_tax 五险一金与个税', () {
    test('五险一金按基数与比例分项计算并汇总', () {
      final b = calcSocialInsurance(base: 10000);
      expect(b.personal['养老'], 800);
      expect(b.personal['医疗'], 200);
      expect(b.personal['失业'], 50);
      expect(b.personal['公积金'], 1200);
      expect(b.totalPersonal, closeTo(2250, 0.001));
      expect(b.company['养老'], 1600);
      expect(b.company['医疗'], 1000);
      expect(b.company['公积金'], 1200);
      expect(b.totalCompany, closeTo(1600 + 1000 + 50 + 20 + 80 + 1200, 0.001));
      final custom = calcSocialInsurance(
        base: 5000,
        rates: const SocialInsuranceRates(
          pensionPersonal: 8,
          pensionCompany: 16,
          medicalPersonal: 2,
          medicalCompany: 9,
          unemploymentPersonal: 0.5,
          unemploymentCompany: 0.5,
          injuryPersonal: 0,
          injuryCompany: 0,
          maternityPersonal: 0,
          maternityCompany: 0,
          housingFundPersonal: 5,
          housingFundCompany: 5,
        ),
      );
      expect(custom.personal['公积金'], 250);
      expect(custom.totalPersonal, closeTo(400 + 100 + 25 + 250, 0.001));
      // 负数/非法基数按 0 处理。
      expect(calcSocialInsurance(base: -1).total, 0);
      // JSON 往返容错。
      final r = SocialInsuranceRates.fromJson({'pension_personal': 10, 'medical_personal': '3', 'bad': 'x'});
      expect(r.pensionPersonal, 10);
      expect(r.medicalPersonal, 3);
      expect(r.housingFundPersonal, 12);
    });

    test('专项附加扣除：子女/婴幼儿/继续教育/住房/赡养/个人养老金', () {
      const d = SpecialAdditionalDeductions(
        childrenEducationCount: 2,
        infantCareCount: 1,
        continuingEducationMonthly: 400,
        housingLoanInterest: true,
        elderlyCareMonthly: 3000,
        personalPensionMonthly: 1000,
      );
      expect(d.monthlyTotal, closeTo(2 * 2000 + 2000 + 400 + 1000 + 3000 + 1000, 0.001));
      // 贷款利息与租金二选一：取较高者（租金 1500 > 贷款 1000）。
      const rent = SpecialAdditionalDeductions(
        housingLoanInterest: true,
        housingRentTier: HousingRentTier.tier1,
      );
      expect(rent.monthlyTotal, 1500);
      // 夫妻分摊 50%。
      const shared = SpecialAdditionalDeductions(
        childrenEducationCount: 1,
        childrenEducationShare: 0.5,
        housingLoanInterest: true,
        housingLoanShare: 0.5,
      );
      expect(shared.monthlyTotal, 1500);
    });

    test('累计预扣法：跨税率档逐月计算（示例：月薪 20000，个人社保 2000，专项附加 2000）', () {
      final months = [
        for (var m = 1; m <= 4; m++)
          MonthlySalaryInput(
            month: m,
            income: 20000,
            socialInsurancePersonal: 2000,
            specialAdditional: 2000,
          ),
      ];
      final res = calcCumulativeWithholding(months);
      expect(res, hasLength(4));
      // 1 月应纳税所得额 11000 → 330；
      expect(res[0].cumulativeTaxable, 11000);
      expect(res[0].monthTax, 330);
      // 2 月累计 22000 → 660，当月 330；
      expect(res[1].cumulativeTax, 660);
      expect(res[1].monthTax, 330);
      // 3 月累计 33000 → 990，当月 330；
      expect(res[2].cumulativeTax, 990);
      expect(res[2].monthTax, 330);
      // 4 月累计 44000 → 44000×10%−2520=1880，当月 890。
      expect(res[3].cumulativeTax, 1880);
      expect(res[3].monthTax, 890);
      expect(res[3].cumulativeIncome, 80000);
      expect(res[3].cumulativeDeduction, 36000);
      // 到手 = 20000-2000-890。
      expect(res[3].afterTaxIncome, 17110);
    });

    test('税额表边界与年度汇算（补税/退税）', () {
      expect(cumulativeTaxPayable(0), 0);
      expect(cumulativeTaxPayable(-100), 0);
      expect(cumulativeTaxPayable(36000), 1080);
      expect(cumulativeTaxPayable(36000.01), closeTo(36000.01 * 0.10 - 2520, 0.02));
      expect(cumulativeTaxPayable(144000), 11880);
      expect(cumulativeTaxPayable(300000), 43080);
      expect(cumulativeTaxPayable(960000), 250080);
      expect(cumulativeTaxPayable(1200000), closeTo(1200000 * 0.45 - 181920, 0.01));

      // 年收入 240000，社保 24000（2000×12），专项附加 24000（2000×12），已预扣 10680 → 汇算无补退。
      final r = reconcileAnnual(
        annualIncome: 240000,
        annualSocialInsurancePersonal: 24000,
        annualSpecialAdditional: 24000,
        withheldTax: 10680,
      );
      expect(r.totalDeduction, 108000);
      expect(r.taxableIncome, 132000);
      expect(r.payableTax, closeTo(132000 * 0.10 - 2520, 0.01));
      expect(r.difference, 0);
      // 少预扣 → 应补税；多预扣 → 应退税。
      final pay = reconcileAnnual(
        annualIncome: 240000,
        annualSocialInsurancePersonal: 24000,
        annualSpecialAdditional: 24000,
        withheldTax: 10000,
      );
      expect(pay.shouldPay, isTrue);
      expect(pay.difference, 680);
      final refund = reconcileAnnual(
        annualIncome: 240000,
        annualSocialInsurancePersonal: 24000,
        annualSpecialAdditional: 24000,
        withheldTax: 12000,
      );
      expect(refund.shouldRefund, isTrue);
      expect(refund.difference, -1320);
    });
  });

  group('loan_calc 贷款与提前还款', () {
    test('等额本息月供与总利息（100 万 / 4.2% / 30 年）', () {
      final pay = equalInstallmentPayment(principal: 1000000, annualRatePct: 4.2, months: 360);
      // 常见结果约 4890.17 元/月。
      expect(pay, closeTo(4890.17, 0.5));
      final sim = simulateLoan(principal: 1000000, annualRatePct: 4.2, months: 360);
      expect(sim.entries, hasLength(360));
      expect(sim.firstPayment, closeTo(pay, 0.5));
      expect(sim.lastPayment, closeTo(pay, 2.0));
      expect(sim.totalInterest, greaterThan(700000));
      expect(sim.totalInterest, lessThan(800000));
      expect(sim.entries.last.remaining, 0);
      // 每期本金合计 ≈ 本金。
      final principalSum = sim.entries.fold<double>(0, (a, e) => a + e.principal);
      expect(principalSum, closeTo(1000000, 0.5));
    });

    test('等额本金首末月递减与总利息低于等额本息', () {
      final first = equalPrincipalFirstPayment(principal: 600000, annualRatePct: 3.6, months: 240);
      final last = equalPrincipalLastPayment(principal: 600000, annualRatePct: 3.6, months: 240);
      expect(first, closeTo(2500 + 1800, 0.01));
      expect(last, closeTo(2500 + 2500 * 0.003, 0.01));
      final simP = simulateLoan(principal: 600000, annualRatePct: 3.6, months: 240, method: LoanMethod.equalPrincipal);
      final simI = simulateLoan(principal: 600000, annualRatePct: 3.6, months: 240);
      expect(simP.entries, hasLength(240));
      expect(simP.entries.first.payment, greaterThan(simP.entries.last.payment));
      expect(simP.totalInterest, lessThan(simI.totalInterest));
      expect(simP.entries.last.remaining, 0);
    });

    test('零利率与非法参数不崩', () {
      final zero = simulateLoan(principal: 12000, annualRatePct: 0, months: 12);
      expect(zero.firstPayment, 1000);
      expect(zero.totalInterest, 0);
      expect(zero.totalPayment, closeTo(12000, 0.01));
      final empty = simulateLoan(principal: 0, annualRatePct: 4, months: 12);
      expect(empty.entries, isEmpty);
      expect(empty.totalInterest, 0);
      expect(simulateLoan(principal: 100000, annualRatePct: 4, months: 0).entries, isEmpty);
    });

    test('提前还款测算：额外月供/一次性还本节省利息并缩短期限', () {
      final preview = earlyRepaymentPreview(
        principal: 1000000,
        annualRatePct: 4.2,
        months: 360,
        extraMonthly: 1000,
      );
      expect(preview.accelerated.actualMonths, lessThan(360));
      expect(preview.monthsSaved, greaterThan(50));
      expect(preview.interestSaved, greaterThan(100000));
      expect(preview.interestSaved, closeTo(preview.baseline.totalInterest - preview.accelerated.totalInterest, 0.1));

      final lump = earlyRepaymentPreview(
        principal: 1000000,
        annualRatePct: 4.2,
        months: 360,
        lumpAtMonth: 12,
        lumpAmount: 100000,
      );
      expect(lump.monthsSaved, greaterThan(30));
      expect(lump.interestSaved, greaterThan(50000));

      // 已还 12 期后的剩余本金：等额本息小于原始本金、等额本金 = 本金×(n-k)/n。
      final remI = remainingPrincipalAfter(principal: 1000000, annualRatePct: 4.2, months: 360, paidMonths: 12);
      expect(remI, lessThan(1000000));
      expect(remI, greaterThan(900000));
      final remP = remainingPrincipalAfter(
        principal: 1000000,
        annualRatePct: 4.2,
        months: 360,
        paidMonths: 12,
        method: LoanMethod.equalPrincipal,
      );
      expect(remP, closeTo(1000000 * 348 / 360, 0.01));
      expect(remainingPrincipalAfter(principal: 1000, annualRatePct: 4, months: 10, paidMonths: 20), 0);
    });
  });

  group('budget_suggest 预算建议与周期', () {
    String iso(DateTime d) => d.toUtc().toIso8601String();

    test('建议值为近 N 个完整月已确认支出的均值并向上取整，排除 pending/收入/删除/当月', () {
      final now = DateTime(2026, 12, 21, 10);
      final tx = <Map<String, dynamic>>[
        // 10 月：餐饮 1000、交通 200
        {'type': 'expense', 'amount': 1000.0, 'category': '餐饮', 'confirm_status': 'confirmed', 'occurred_at': iso(DateTime(2026, 10, 5))},
        {'type': 'expense', 'amount': 200.0, 'category': '交通', 'confirm_status': 'confirmed', 'occurred_at': iso(DateTime(2026, 10, 8))},
        // 11 月：餐饮 500、交通 0（不记）
        {'type': 'expense', 'amount': 500.0, 'category': '餐饮', 'confirm_status': 'confirmed', 'occurred_at': iso(DateTime(2026, 11, 3))},
        // 12 月（当月，不计入过去 3 个完整月）
        {'type': 'expense', 'amount': 9999.0, 'category': '餐饮', 'confirm_status': 'confirmed', 'occurred_at': iso(DateTime(2026, 12, 2))},
        // pending / 收入 / 软删 不计
        {'type': 'expense', 'amount': 888.0, 'category': '餐饮', 'confirm_status': 'pending', 'occurred_at': iso(DateTime(2026, 11, 9))},
        {'type': 'income', 'amount': 5000.0, 'category': '收入', 'confirm_status': 'confirmed', 'occurred_at': iso(DateTime(2026, 11, 10))},
        {'type': 'expense', 'amount': 777.0, 'category': '餐饮', 'confirm_status': 'confirmed', 'deleted_at': '2026-11-11T00:00:00Z', 'occurred_at': iso(DateTime(2026, 11, 11))},
        // 退款收入不计支出
        {'type': 'income', 'amount': 50.0, 'category': '退款', 'confirm_status': 'confirmed', 'occurred_at': iso(DateTime(2026, 11, 12))},
      ];
      final s = suggestBudgets(transactions: tx, now: now);
      expect(s.sampleMonths, 3);
      expect(s.monthCount, 2);
      // 餐饮：(1000+500)/3 = 500 → 500；交通：200/3 = 66.67 → 向上取整 70。
      expect(s.byCategory['餐饮'], 500);
      expect(s.byCategory['交通'], 70);
      expect(s.total, 570);
      expect(s.byCategory.containsKey('收入'), isFalse);
      expect(s.byCategory.containsKey('退款'), isFalse);
    });

    test('无历史或空列表返回空建议', () {
      final s = suggestBudgets(transactions: const [], now: DateTime(2026, 12, 1));
      expect(s.byCategory, isEmpty);
      expect(s.total, 0);
      expect(s.monthCount, 0);
    });

    test('周期区间：月 / 周（周一起始/周日起始）/ 学期', () {
      final d = DateTime(2026, 12, 21, 9); // 周一
      final m = budgetPeriodRange(BudgetPeriodType.month, d);
      expect(m.start, DateTime(2026, 12, 1));
      expect(m.end, DateTime(2026, 12, 31));
      expect(m.key, '2026-12');
      expect(m.contains(DateTime(2026, 12, 21)), isTrue);
      expect(m.contains(DateTime(2027, 1, 1)), isFalse);

      final w = budgetPeriodRange(BudgetPeriodType.week, d, weekStartsOn: 1);
      expect(w.start, DateTime(2026, 12, 21));
      expect(w.end, DateTime(2026, 12, 27));
      expect(w.key, '2026-12-21');
      expect(w.contains(DateTime(2026, 12, 27)), isTrue);
      expect(w.contains(DateTime(2026, 12, 28)), isFalse);
      final wSun = budgetPeriodRange(BudgetPeriodType.week, DateTime(2026, 12, 21), weekStartsOn: 7);
      expect(wSun.start, DateTime(2026, 12, 20));
      expect(wSun.end, DateTime(2026, 12, 26));

      final sem = budgetPeriodRange(
        BudgetPeriodType.semester,
        DateTime(2026, 10, 1),
        semesterStart: DateTime(2026, 9, 1),
        semesterEnd: DateTime(2027, 1, 15),
      );
      expect(sem.start, DateTime(2026, 9, 1));
      expect(sem.end, DateTime(2027, 1, 15));
      expect(sem.key, '2026-09-01~2027-01-15');
      // 未传学期起止时的估算：10 月属于秋季学期（8/25–次年 1/20）。
      final est = budgetPeriodRange(BudgetPeriodType.semester, DateTime(2026, 10, 1));
      expect(est.start, DateTime(2026, 8, 25));
      expect(est.end, DateTime(2027, 1, 20));
      expect(BudgetPeriodType.parse('周'), BudgetPeriodType.week);
      expect(BudgetPeriodType.parse('term'), BudgetPeriodType.semester);
      expect(BudgetPeriodType.parse('x'), BudgetPeriodType.month);
    });
  });

  group('scene_inference 角色/情境推断', () {
    test('角色推断：显式优先；排班 > 学生 > 家庭 > 工作 > 个人默认', () {
      expect(inferRole(const RoleSignals(explicitRole: LifeRole.family)).role, LifeRole.family);
      expect(inferRole(const RoleSignals(explicitRole: LifeRole.family)).explicit, isTrue);
      expect(inferRole(const RoleSignals(hasShiftTemplates: true, hasCourses: true)).role, LifeRole.shift);
      expect(inferRole(const RoleSignals(hasCourses: true)).role, LifeRole.student);
      expect(inferRole(const RoleSignals(hasGrades: true)).role, LifeRole.student);
      expect(inferRole(const RoleSignals(familyMemberCount: 3)).role, LifeRole.family);
      expect(inferRole(const RoleSignals(hasFamilyChores: true)).role, LifeRole.family);
      expect(inferRole(const RoleSignals(hasWorkProfile: true)).role, LifeRole.work);
      final none = inferRole(const RoleSignals());
      expect(none.role, LifeRole.personal);
      expect(none.confidence, lessThanOrEqualTo(0.6));
    });

    test('工作日上午工作角色 → 工作视图；午间/夜间低置信保持角色默认', () {
      final work = inferContext(ContextInput(
        now: DateTime(2026, 12, 21, 10, 30), // 周一
        role: LifeRole.work,
      ));
      expect(work.context, LifeContext.workTime);
      expect(work.sceneKey, 'work');
      expect(work.usedRoleDefault, isFalse);
      expect(work.confidence, greaterThanOrEqualTo(0.6));

      final lunch = inferContext(ContextInput(
        now: DateTime(2026, 12, 21, 12, 30),
        role: LifeRole.work,
      ));
      expect(lunch.context, LifeContext.lunch);
      expect(lunch.usedRoleDefault, isTrue);
      expect(lunch.sceneKey, 'work');

      final night = inferContext(ContextInput(
        now: DateTime(2026, 12, 21, 23, 30),
        role: LifeRole.student,
      ));
      expect(night.context, LifeContext.night);
      expect(night.usedRoleDefault, isTrue);
      expect(night.sceneKey, 'student');
    });

    test('学生有课 → 学习视图高置信；家庭晚间有互动 → 家庭视图；周末保守', () {
      final cls = inferContext(ContextInput(
        now: DateTime(2026, 12, 22, 9, 20), // 周二
        role: LifeRole.student,
        hasClassNow: true,
      ));
      expect(cls.context, LifeContext.studyTime);
      expect(cls.sceneKey, 'student');
      expect(cls.confidence, greaterThanOrEqualTo(0.85));

      final family = inferContext(ContextInput(
        now: DateTime(2026, 12, 21, 20, 30),
        role: LifeRole.work,
        hasFamilyActivityEvening: true,
      ));
      expect(family.context, LifeContext.familyTime);
      expect(family.sceneKey, 'family');
      expect(family.usedRoleDefault, isFalse);

      final weekend = inferContext(ContextInput(
        now: DateTime(2026, 12, 26, 10, 0), // 周六
        role: LifeRole.personal,
      ));
      expect(weekend.usedRoleDefault, isTrue);
      expect(weekend.sceneKey, 'personal');
      expect(weekend.confidence, lessThan(0.6));
    });

    test('自动切换策略：低置信不切；连续两次撤销后停止该情境自动切换；手动更改清零', () {
      final inference = inferContext(ContextInput(
        now: DateTime(2026, 12, 21, 10, 0),
        role: LifeRole.work,
      ));
      const policy = AutoSwitchPolicy();
      expect(policy.shouldSwitch(inference, currentScene: 'personal'), isTrue);
      expect(policy.shouldSwitch(inference, currentScene: 'work'), isFalse);

      final p1 = policy.afterUndo(inference.context.key);
      expect(p1.shouldSwitch(inference, currentScene: 'personal'), isTrue);
      final p2 = p1.afterUndo(inference.context.key);
      expect(p2.shouldSwitch(inference, currentScene: 'personal'), isFalse);
      expect(p2.disabledContexts, contains('work'));

      final manual = p2.afterManualChange(inference.context.key);
      expect(manual.disabledContexts, isNot(contains('work')));
      expect(manual.shouldSwitch(inference, currentScene: 'personal'), isTrue);

      final low = inferContext(ContextInput(
        now: DateTime(2026, 12, 21, 23, 30),
        role: LifeRole.work,
      ));
      expect(policy.shouldSwitch(low, currentScene: 'personal'), isFalse);
    });
  });
}
