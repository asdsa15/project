/// 中国个税（综合所得累计预扣法 / 年度汇算）与五险一金计算纯函数。
///
/// 规则按现行公开口径实现，不抓取各地社保接口；基数与比例均由调用方传入，
/// 便于在页面上做成可配置表，也便于单测。
library;

/// 五险一金个人/单位比例（百分比，例如 8 表示 8%）。
class SocialInsuranceRates {
  const SocialInsuranceRates({
    this.pensionPersonal = 8,
    this.pensionCompany = 16,
    this.medicalPersonal = 2,
    this.medicalCompany = 10,
    this.unemploymentPersonal = 0.5,
    this.unemploymentCompany = 0.5,
    this.injuryPersonal = 0,
    this.injuryCompany = 0.2,
    this.maternityPersonal = 0,
    this.maternityCompany = 0.8,
    this.housingFundPersonal = 12,
    this.housingFundCompany = 12,
  });

  final double pensionPersonal;
  final double pensionCompany;
  final double medicalPersonal;
  final double medicalCompany;
  final double unemploymentPersonal;
  final double unemploymentCompany;
  final double injuryPersonal;
  final double injuryCompany;
  final double maternityPersonal;
  final double maternityCompany;
  final double housingFundPersonal;
  final double housingFundCompany;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'pension_personal': pensionPersonal,
        'pension_company': pensionCompany,
        'medical_personal': medicalPersonal,
        'medical_company': medicalCompany,
        'unemployment_personal': unemploymentPersonal,
        'unemployment_company': unemploymentCompany,
        'injury_personal': injuryPersonal,
        'injury_company': injuryCompany,
        'maternity_personal': maternityPersonal,
        'maternity_company': maternityCompany,
        'housing_fund_personal': housingFundPersonal,
        'housing_fund_company': housingFundCompany,
      };

  factory SocialInsuranceRates.fromJson(Map<String, dynamic>? raw) {
    double read(String key, double fallback) {
      final v = raw?[key];
      if (v is num && v.isFinite && v >= 0) return v.toDouble();
      final parsed = double.tryParse((v ?? '').toString());
      if (parsed != null && parsed.isFinite && parsed >= 0) return parsed;
      return fallback;
    }

    const d = SocialInsuranceRates();
    return SocialInsuranceRates(
      pensionPersonal: read('pension_personal', d.pensionPersonal),
      pensionCompany: read('pension_company', d.pensionCompany),
      medicalPersonal: read('medical_personal', d.medicalPersonal),
      medicalCompany: read('medical_company', d.medicalCompany),
      unemploymentPersonal: read('unemployment_personal', d.unemploymentPersonal),
      unemploymentCompany: read('unemployment_company', d.unemploymentCompany),
      injuryPersonal: read('injury_personal', d.injuryPersonal),
      injuryCompany: read('injury_company', d.injuryCompany),
      maternityPersonal: read('maternity_personal', d.maternityPersonal),
      maternityCompany: read('maternity_company', d.maternityCompany),
      housingFundPersonal: read('housing_fund_personal', d.housingFundPersonal),
      housingFundCompany: read('housing_fund_company', d.housingFundCompany),
    );
  }
}

/// 五险一金分项明细。
class SocialInsuranceBreakdown {
  const SocialInsuranceBreakdown({
    required this.base,
    required this.personal,
    required this.company,
  });

  final double base;

  /// 各险种个人缴纳（元），键：养老/医疗/失业/工伤/生育/公积金。
  final Map<String, double> personal;

  /// 各险种单位缴纳（元）。
  final Map<String, double> company;

  double get totalPersonal => personal.values.fold(0.0, (a, b) => a + b);
  double get totalCompany => company.values.fold(0.0, (a, b) => a + b);
  double get total => totalPersonal + totalCompany;
}

double _round2(double v) => (v * 100).roundToDouble() / 100;

/// 按缴费基数计算五险一金（基数可传入当地上下限内的值；结果四舍五入到分）。
SocialInsuranceBreakdown calcSocialInsurance({
  required double base,
  SocialInsuranceRates rates = const SocialInsuranceRates(),
}) {
  final b = base.isFinite && base > 0 ? base : 0.0;
  double pct(double percent) => _round2(b * percent / 100.0);
  final personal = <String, double>{
    '养老': pct(rates.pensionPersonal),
    '医疗': pct(rates.medicalPersonal),
    '失业': pct(rates.unemploymentPersonal),
    '工伤': pct(rates.injuryPersonal),
    '生育': pct(rates.maternityPersonal),
    '公积金': pct(rates.housingFundPersonal),
  };
  final company = <String, double>{
    '养老': pct(rates.pensionCompany),
    '医疗': pct(rates.medicalCompany),
    '失业': pct(rates.unemploymentCompany),
    '工伤': pct(rates.injuryCompany),
    '生育': pct(rates.maternityCompany),
    '公积金': pct(rates.housingFundCompany),
  };
  return SocialInsuranceBreakdown(base: b, personal: personal, company: company);
}

/// 住房租金专项附加扣除档位（元/月）。
enum HousingRentTier {
  tier1(1500, '直辖市/省会/计划单列市'),
  tier2(1100, '市辖区户籍人口超 100 万的城市'),
  tier3(800, '其他城市');

  const HousingRentTier(this.monthly, this.label);
  final double monthly;
  final String label;
}

/// 专项附加扣除配置（均为每月金额，元）。
class SpecialAdditionalDeductions {
  const SpecialAdditionalDeductions({
    this.childrenEducationCount = 0,
    this.childrenEducationShare = 1.0,
    this.infantCareCount = 0,
    this.infantCareShare = 1.0,
    this.continuingEducationMonthly = 0,
    this.housingLoanInterest = false,
    this.housingLoanShare = 1.0,
    this.housingRentTier,
    this.elderlyCareMonthly = 0,
    this.personalPensionMonthly = 0,
  });

  /// 子女教育：每孩 2000 元/月，可夫妻分摊。
  final int childrenEducationCount;
  final double childrenEducationShare;

  /// 3 岁以下婴幼儿照护：每孩 2000 元/月，可夫妻分摊。
  final int infantCareCount;
  final double infantCareShare;

  /// 继续教育：学历 400 元/月；职业资格可折算 300 元/月。
  final double continuingEducationMonthly;

  /// 首套住房贷款利息：1000 元/月，可夫妻一方扣除（share 比例）。
  final bool housingLoanInterest;
  final double housingLoanShare;

  /// 住房租金：与住房贷款利息二选一（同时填写时按较高者提示，计算取租金）。
  final HousingRentTier? housingRentTier;

  /// 赡养老人：独生子女 3000 元/月；非独生子女分摊不超过 1500 元/月。
  final double elderlyCareMonthly;

  /// 个人养老金：1000 元/月。
  final double personalPensionMonthly;

  double get monthlyTotal {
    double share(double v, double s) =>
        v * (s.isFinite ? s.clamp(0.0, 1.0) : 1.0);
    final child = childrenEducationCount.clamp(0, 20) * 2000.0;
    final infant = infantCareCount.clamp(0, 20) * 2000.0;
    final loan = housingLoanInterest ? 1000.0 : 0.0;
    final rent = housingRentTier?.monthly ?? 0.0;
    // 住房贷款利息与住房租金不能同时扣除：同时填时取较高者。
    final housing = loan >= rent ? share(loan, housingLoanShare) : rent;
    final elderly = elderlyCareMonthly.clamp(0.0, 3000.0);
    final continuing = continuingEducationMonthly.clamp(0.0, 400.0);
    final pension = personalPensionMonthly.clamp(0.0, 1000.0);
    return _round2(
      share(child, childrenEducationShare) +
          share(infant, infantCareShare) +
          continuing +
          housing +
          elderly +
          pension,
    );
  }
}

/// 综合所得年度税率表（累计预扣与年度汇算共用）。
class TaxBracket {
  const TaxBracket(this.upper, this.rate, this.quickDeduction);
  final double upper; // 含上限；double.infinity 表示最高档
  final double rate;
  final double quickDeduction;
}

const List<TaxBracket> kAnnualTaxBrackets = <TaxBracket>[
  TaxBracket(36000, 0.03, 0),
  TaxBracket(144000, 0.10, 2520),
  TaxBracket(300000, 0.20, 16920),
  TaxBracket(420000, 0.25, 31920),
  TaxBracket(660000, 0.30, 52920),
  TaxBracket(960000, 0.35, 85920),
  TaxBracket(double.infinity, 0.45, 181920),
];

/// 按年度累计应纳税所得额计算税额（元，保留两位小数）。
double cumulativeTaxPayable(double cumulativeTaxableIncome) {
  if (!cumulativeTaxableIncome.isFinite || cumulativeTaxableIncome <= 0) {
    return 0;
  }
  for (final b in kAnnualTaxBrackets) {
    if (cumulativeTaxableIncome <= b.upper) {
      final v = cumulativeTaxableIncome * b.rate - b.quickDeduction;
      return _round2(v < 0 ? 0 : v);
    }
  }
  return 0;
}

/// 某月工资薪金收入与扣除项。
class MonthlySalaryInput {
  const MonthlySalaryInput({
    required this.month,
    required this.income,
    this.socialInsurancePersonal = 0,
    this.specialAdditional = 0,
    this.otherDeduction = 0,
    this.basicDeduction = 5000,
  });

  /// 1–12 月。
  final int month;
  final double income;
  final double socialInsurancePersonal;
  final double specialAdditional;
  final double otherDeduction;
  final double basicDeduction;
}

/// 累计预扣单月结果。
class MonthlyTaxResult {
  const MonthlyTaxResult({
    required this.month,
    required this.income,
    required this.cumulativeIncome,
    required this.cumulativeDeduction,
    required this.cumulativeTaxable,
    required this.cumulativeTax,
    required this.monthTax,
    required this.afterTaxIncome,
  });

  final int month;
  final double income;
  final double cumulativeIncome;
  final double cumulativeDeduction;
  final double cumulativeTaxable;
  final double cumulativeTax;
  final double monthTax;

  /// 当月到手（收入 − 个人五险一金 − 当月个税，不含专项附加扣除的“省税”现金变化）。
  final double afterTaxIncome;
}

/// 按累计预扣法计算全年各月个税（工资薪金）。
List<MonthlyTaxResult> calcCumulativeWithholding(
  List<MonthlySalaryInput> months, {
  double? specialAdditionalOverride,
}) {
  final sorted = [...months]..sort((a, b) => a.month.compareTo(b.month));
  final out = <MonthlyTaxResult>[];
  double cumIncome = 0;
  double cumDeduction = 0;
  double cumTaxPaid = 0;
  for (final m in sorted) {
    cumIncome += m.income;
    cumDeduction += m.basicDeduction +
        m.socialInsurancePersonal +
        (specialAdditionalOverride ?? m.specialAdditional) +
        m.otherDeduction;
    final cumTaxable = cumIncome - cumDeduction;
    final cumTax = cumulativeTaxPayable(cumTaxable);
    final monthTax = _round2(cumTax - cumTaxPaid);
    cumTaxPaid = _round2(cumTax);
    out.add(
      MonthlyTaxResult(
        month: m.month,
        income: _round2(m.income),
        cumulativeIncome: _round2(cumIncome),
        cumulativeDeduction: _round2(cumDeduction),
        cumulativeTaxable: _round2(cumTaxable < 0 ? 0 : cumTaxable),
        cumulativeTax: cumTax,
        monthTax: monthTax < 0 ? 0 : monthTax,
        afterTaxIncome: _round2(m.income - m.socialInsurancePersonal - (monthTax < 0 ? 0 : monthTax)),
      ),
    );
  }
  return out;
}

/// 年度汇算结果。
class AnnualReconciliationResult {
  const AnnualReconciliationResult({
    required this.annualIncome,
    required this.totalDeduction,
    required this.taxableIncome,
    required this.payableTax,
    required this.withheldTax,
    required this.difference,
  });

  final double annualIncome;
  final double totalDeduction;
  final double taxableIncome;
  final double payableTax;
  final double withheldTax;

  /// 正数 = 应补税；负数 = 应退税。
  final double difference;

  bool get shouldRefund => difference < 0;
  bool get shouldPay => difference > 0;
}

/// 年度汇算：综合所得收入 − 60000 − 专项扣除 − 专项附加扣除 − 其他扣除 → 年度税率表。
AnnualReconciliationResult reconcileAnnual({
  required double annualIncome,
  required double annualSocialInsurancePersonal,
  required double annualSpecialAdditional,
  double annualOtherDeduction = 0,
  double basicDeduction = 60000,
  required double withheldTax,
}) {
  final income = annualIncome.isFinite && annualIncome > 0 ? annualIncome : 0.0;
  final totalDed = basicDeduction +
      (annualSocialInsurancePersonal > 0 ? annualSocialInsurancePersonal : 0) +
      (annualSpecialAdditional > 0 ? annualSpecialAdditional : 0) +
      (annualOtherDeduction > 0 ? annualOtherDeduction : 0);
  final taxable = income - totalDed;
  final payable = cumulativeTaxPayable(taxable);
  final diff = _round2(payable - (withheldTax.isFinite ? withheldTax : 0));
  return AnnualReconciliationResult(
    annualIncome: _round2(income),
    totalDeduction: _round2(totalDed),
    taxableIncome: _round2(taxable < 0 ? 0 : taxable),
    payableTax: payable,
    withheldTax: _round2(withheldTax.isFinite ? withheldTax : 0),
    difference: diff == 0 ? 0 : diff,
  );
}
