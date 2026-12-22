// v2.0 五险一金与个税（方案 §4.5.3 #2 / P1）。
//
// - 基数/比例/专项附加扣除配置（SharedPreferences `social_insurance_cfg_v1`）
// - 五险一金明细（calcSocialInsurance）
// - 1–12 月累计预扣表（calcCumulativeWithholding）
// - 年度汇算（reconcileAnnual，补税/退税）
// - 月度缴纳记录 CRUD（LifePlannerService: social-insurance）

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../utils/cn_tax.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

const String kSocialInsuranceCfgPrefsKey = 'social_insurance_cfg_v1';

const List<String> kSocialRecordItems = <String>[
  '养老',
  '医疗',
  '失业',
  '工伤',
  '生育',
  '公积金',
  '汇总',
];

Map<String, dynamic> defaultSocialInsuranceConfig() => <String, dynamic>{
      'base': 10000.0,
      'monthly_income': 10000.0,
      'rates': const SocialInsuranceRates().toJson(),
      'children_education_count': 0,
      'children_education_share': 1.0,
      'infant_care_count': 0,
      'infant_care_share': 1.0,
      'continuing_education_monthly': 0.0,
      'housing_loan_interest': false,
      'housing_loan_share': 1.0,
      'housing_rent_tier': '',
      'elderly_care_monthly': 0.0,
      'personal_pension_monthly': 0.0,
      'annual_income': null,
      'annual_withheld': null,
      'annual_other_deduction': 0.0,
    };

double _cfgNum(Map<String, dynamic> cfg, String key, double fallback) {
  final v = cfg[key];
  if (v is num && v.isFinite) return v.toDouble();
  final parsed = double.tryParse((v ?? '').toString().trim());
  return parsed != null && parsed.isFinite ? parsed : fallback;
}

double? _cfgNumOrNull(Map<String, dynamic> cfg, String key) {
  final v = cfg[key];
  if (v is num && v.isFinite) return v.toDouble();
  final s = (v ?? '').toString().trim();
  if (s.isEmpty) return null;
  final parsed = double.tryParse(s);
  return parsed != null && parsed.isFinite ? parsed : null;
}

SocialInsuranceRates _ratesOf(Map<String, dynamic> cfg) {
  final raw = cfg['rates'];
  return SocialInsuranceRates.fromJson(raw is Map ? Map<String, dynamic>.from(raw) : null);
}

SpecialAdditionalDeductions _deductionsOf(Map<String, dynamic> cfg) {
  final tierKey = (cfg['housing_rent_tier'] ?? '').toString().trim();
  final tier = tierKey == 'tier1'
      ? HousingRentTier.tier1
      : (tierKey == 'tier2'
          ? HousingRentTier.tier2
          : (tierKey == 'tier3' ? HousingRentTier.tier3 : null));
  return SpecialAdditionalDeductions(
    childrenEducationCount: _cfgNum(cfg, 'children_education_count', 0).round(),
    childrenEducationShare: _cfgNum(cfg, 'children_education_share', 1.0),
    infantCareCount: _cfgNum(cfg, 'infant_care_count', 0).round(),
    infantCareShare: _cfgNum(cfg, 'infant_care_share', 1.0),
    continuingEducationMonthly: _cfgNum(cfg, 'continuing_education_monthly', 0),
    housingLoanInterest: plannerBool(cfg['housing_loan_interest']),
    housingLoanShare: _cfgNum(cfg, 'housing_loan_share', 1.0),
    housingRentTier: tier,
    elderlyCareMonthly: _cfgNum(cfg, 'elderly_care_monthly', 0),
    personalPensionMonthly: _cfgNum(cfg, 'personal_pension_monthly', 0),
  );
}

class SocialInsurancePage extends StatefulWidget {
  const SocialInsurancePage({super.key, required this.state, this.service});

  final AppState state;
  final LifePlannerService? service;

  @override
  State<SocialInsurancePage> createState() => _SocialInsurancePageState();
}

class _SocialInsurancePageState extends State<SocialInsurancePage> {
  static const String _path = 'social-insurance';

  late LifePlannerService _svc;
  bool _ownsService = false;
  Map<String, dynamic> _cfg = defaultSocialInsuranceConfig();
  bool _cfgLoaded = false;

  @override
  void initState() {
    super.initState();
    _svc = widget.service ?? LifePlannerService(widget.state);
    _ownsService = widget.service == null;
    _svc.load(paths: const <String>[_path]);
    _loadConfig();
  }

  @override
  void dispose() {
    if (_ownsService) _svc.dispose();
    super.dispose();
  }

  Future<void> _loadConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(kSocialInsuranceCfgPrefsKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          _cfg = <String, dynamic>{
            ...defaultSocialInsuranceConfig(),
            ...Map<String, dynamic>.from(decoded),
          };
        }
      }
    } catch (_) {
      _cfg = defaultSocialInsuranceConfig();
    }
    if (!mounted) return;
    setState(() => _cfgLoaded = true);
  }

  Future<void> _persistConfig(Map<String, dynamic> next) async {
    setState(() => _cfg = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kSocialInsuranceCfgPrefsKey, jsonEncode(next));
    } catch (_) {}
  }

  Future<void> _saveRecord(Map<String, dynamic> row, String okMessage) async {
    try {
      await _svc.save(_path, row);
      if (mounted) plannerSnack(context, okMessage);
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _deleteRecord(Map<String, dynamic> row) async {
    final id = (row['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除缴纳记录',
      message: '确定删除 ${row['year_month'] ?? ''} ${row['item'] ?? ''} 的缴纳记录吗？',
    );
    if (!ok) return;
    try {
      await _svc.delete(_path, id);
      if (mounted) plannerSnack(context, '已删除缴纳记录');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openConfigDialog() async {
    final baseCtrl = TextEditingController(text: _cfgNum(_cfg, 'base', 10000).toStringAsFixed(0));
    final incomeCtrl = TextEditingController(text: _cfgNum(_cfg, 'monthly_income', 10000).toStringAsFixed(0));
    final rates = _ratesOf(_cfg);
    final rateCtrls = <String, TextEditingController>{
      'pension_personal': TextEditingController(text: rates.pensionPersonal.toString()),
      'pension_company': TextEditingController(text: rates.pensionCompany.toString()),
      'medical_personal': TextEditingController(text: rates.medicalPersonal.toString()),
      'medical_company': TextEditingController(text: rates.medicalCompany.toString()),
      'unemployment_personal': TextEditingController(text: rates.unemploymentPersonal.toString()),
      'unemployment_company': TextEditingController(text: rates.unemploymentCompany.toString()),
      'injury_personal': TextEditingController(text: rates.injuryPersonal.toString()),
      'injury_company': TextEditingController(text: rates.injuryCompany.toString()),
      'maternity_personal': TextEditingController(text: rates.maternityPersonal.toString()),
      'maternity_company': TextEditingController(text: rates.maternityCompany.toString()),
      'housing_fund_personal': TextEditingController(text: rates.housingFundPersonal.toString()),
      'housing_fund_company': TextEditingController(text: rates.housingFundCompany.toString()),
    };
    final childrenCtrl = TextEditingController(
      text: _cfgNum(_cfg, 'children_education_count', 0).round().toString(),
    );
    final infantCtrl = TextEditingController(
      text: _cfgNum(_cfg, 'infant_care_count', 0).round().toString(),
    );
    final continuingCtrl = TextEditingController(
      text: _cfgNum(_cfg, 'continuing_education_monthly', 0).toStringAsFixed(0),
    );
    final elderlyCtrl = TextEditingController(
      text: _cfgNum(_cfg, 'elderly_care_monthly', 0).toStringAsFixed(0),
    );
    final pensionCtrl = TextEditingController(
      text: _cfgNum(_cfg, 'personal_pension_monthly', 0).toStringAsFixed(0),
    );
    var housingLoan = plannerBool(_cfg['housing_loan_interest']);
    var rentTier = ((_cfg['housing_rent_tier'] ?? '').toString().trim().isEmpty)
        ? 'none'
        : (_cfg['housing_rent_tier'] ?? '').toString().trim();

    Widget rateRow(String label, String pKey, String cKey) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              SizedBox(
                width: 64,
                child: Text(label, style: const TextStyle(fontSize: 12.5)),
              ),
              Expanded(
                child: TextField(
                  key: ValueKey('social-form-rate-$pKey'),
                  controller: rateCtrls[pKey],
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '个人 %', isDense: true),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  key: ValueKey('social-form-rate-$cKey'),
                  controller: rateCtrls[cKey],
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '单位 %', isDense: true),
                ),
              ),
            ],
          ),
        );

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('五险一金与个税配置'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    key: const ValueKey('social-form-base'),
                    controller: baseCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: '社保缴费基数（元/月）'),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('social-form-income'),
                    controller: incomeCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: '税前月薪（元，用于累计预扣）'),
                  ),
                  const SizedBox(height: 12),
                  Text('缴纳比例（%）', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 6),
                  rateRow('养老', 'pension_personal', 'pension_company'),
                  rateRow('医疗', 'medical_personal', 'medical_company'),
                  rateRow('失业', 'unemployment_personal', 'unemployment_company'),
                  rateRow('工伤', 'injury_personal', 'injury_company'),
                  rateRow('生育', 'maternity_personal', 'maternity_company'),
                  rateRow('公积金', 'housing_fund_personal', 'housing_fund_company'),
                  const SizedBox(height: 6),
                  Text('专项附加扣除（每月）', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('social-form-children'),
                          controller: childrenCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(labelText: '子女教育人数', isDense: true),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('social-form-infant'),
                          controller: infantCtrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(labelText: '婴幼儿照护人数', isDense: true),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('social-form-continuing'),
                          controller: continuingCtrl,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: const InputDecoration(labelText: '继续教育（元/月）', isDense: true),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('social-form-pension'),
                          controller: pensionCtrl,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: const InputDecoration(labelText: '个人养老金（元/月）', isDense: true),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('social-form-elderly'),
                    controller: elderlyCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: '赡养老人（元/月，上限 3000）'),
                  ),
                  const SizedBox(height: 4),
                  SwitchListTile(
                    key: const ValueKey('social-form-housing-loan'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('首套住房贷款利息（1000 元/月）'),
                    value: housingLoan,
                    onChanged: (v) => setS(() => housingLoan = v),
                  ),
                  const SizedBox(height: 4),
                  Text('住房租金（与贷款利息二选一，取较高者）', style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      ChoiceChip(
                        key: const ValueKey('social-form-rent-none'),
                        label: const Text('无'),
                        selected: rentTier == 'none',
                        onSelected: (_) => setS(() => rentTier = 'none'),
                      ),
                      for (final e in <String, String>{
                        'tier1': '1500',
                        'tier2': '1100',
                        'tier3': '800',
                      }.entries)
                        ChoiceChip(
                          key: ValueKey('social-form-rent-${e.key}'),
                          label: Text('${e.value} 元'),
                          selected: rentTier == e.key,
                          onSelected: (_) => setS(() => rentTier = e.key),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              key: const ValueKey('social-form-save'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存配置'),
            ),
          ],
        ),
      ),
    );
    if (saved != true) return;
    double rateVal(String key) => plannerParseNum(rateCtrls[key]!.text) ?? 0;
    final next = <String, dynamic>{
      ..._cfg,
      'base': plannerParseNum(baseCtrl.text) ?? 10000,
      'monthly_income': plannerParseNum(incomeCtrl.text) ?? 10000,
      'rates': <String, dynamic>{
        for (final key in rateCtrls.keys) key: rateVal(key),
      },
      'children_education_count': int.tryParse(childrenCtrl.text.trim()) ?? 0,
      'children_education_share': _cfgNum(_cfg, 'children_education_share', 1.0),
      'infant_care_count': int.tryParse(infantCtrl.text.trim()) ?? 0,
      'infant_care_share': _cfgNum(_cfg, 'infant_care_share', 1.0),
      'continuing_education_monthly': plannerParseNum(continuingCtrl.text) ?? 0,
      'housing_loan_interest': housingLoan,
      'housing_loan_share': _cfgNum(_cfg, 'housing_loan_share', 1.0),
      'housing_rent_tier': rentTier == 'none' ? '' : rentTier,
      'elderly_care_monthly': plannerParseNum(elderlyCtrl.text) ?? 0,
      'personal_pension_monthly': plannerParseNum(pensionCtrl.text) ?? 0,
    };
    await _persistConfig(next);
    if (mounted) plannerSnack(context, '已保存五险一金与个税配置');
  }

  Future<void> _openReconcileDialog() async {
    final incomeCtrl = TextEditingController(
      text: (_cfgNumOrNull(_cfg, 'annual_income') ?? _cfgNum(_cfg, 'monthly_income', 10000) * 12)
          .toStringAsFixed(0),
    );
    final withheldCtrl = TextEditingController(
      text: _cfgNumOrNull(_cfg, 'annual_withheld')?.toStringAsFixed(0) ?? '',
    );
    final otherCtrl = TextEditingController(
      text: _cfgNum(_cfg, 'annual_other_deduction', 0).toStringAsFixed(0),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('年度汇算参数'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                key: const ValueKey('social-reconcile-income'),
                controller: incomeCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: '年度综合所得收入（元）'),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('social-reconcile-withheld'),
                controller: withheldCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: '年度已预扣个税（元，留空按 12 个月表自动合计）',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('social-reconcile-other'),
                controller: otherCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: '其他扣除（元/年，选填）'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('social-reconcile-save'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('计算'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final next = <String, dynamic>{
      ..._cfg,
      'annual_income': plannerParseNum(incomeCtrl.text),
      'annual_withheld': plannerParseNum(withheldCtrl.text),
      'annual_other_deduction': plannerParseNum(otherCtrl.text) ?? 0,
    };
    await _persistConfig(next);
  }

  Future<void> _openRecordForm({Map<String, dynamic>? existing}) async {
    final monthCtrl = TextEditingController(
      text: (existing?['year_month'] ?? plannerYm(DateTime.now())).toString(),
    );
    final baseCtrl = TextEditingController(
      text: existing == null ? _cfgNum(_cfg, 'base', 0).toStringAsFixed(0) : plannerNum(existing['base_amount']).toStringAsFixed(2),
    );
    final personalCtrl = TextEditingController(
      text: existing == null ? '0' : plannerNum(existing['personal_amount']).toStringAsFixed(2),
    );
    final companyCtrl = TextEditingController(
      text: existing == null ? '0' : plannerNum(existing['company_amount']).toStringAsFixed(2),
    );
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var item = (existing?['item'] ?? '汇总').toString();
    if (!kSocialRecordItems.contains(item)) item = '汇总';
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增缴纳记录' : '编辑缴纳记录'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const ValueKey('social-record-form-year-month'),
                  controller: monthCtrl,
                  decoration: const InputDecoration(labelText: '年月（YYYY-MM）', hintText: '2026-12'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('social-record-form-item'),
                  label: '项目',
                  value: item,
                  items: [
                    for (final k in kSocialRecordItems)
                      AppDropdownOption<String>(value: k, label: k),
                  ],
                  onChanged: (v) => setS(() => item = v ?? '汇总'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('social-record-form-base'),
                  controller: baseCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '缴费基数（元）'),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('social-record-form-personal'),
                        controller: personalCtrl,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '个人缴纳（元）', isDense: true),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('social-record-form-company'),
                        controller: companyCtrl,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '单位缴纳（元）', isDense: true),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('social-record-form-notes'),
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: '备注（选填）'),
                ),
                if (error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      error,
                      style: TextStyle(color: Theme.of(ctx).colorScheme.error, fontSize: 12.5),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              key: const ValueKey('social-record-form-save'),
              onPressed: () {
                if (!RegExp(r'^\d{4}-\d{1,2}$').hasMatch(monthCtrl.text.trim())) {
                  setS(() => error = '年月格式应为 YYYY-MM，如 2026-12');
                  return;
                }
                Navigator.pop(ctx, true);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (saved != true) return;
    final rawMonth = monthCtrl.text.trim();
    final parts = rawMonth.split('-');
    final normalizedMonth =
        '${parts[0]}-${int.parse(parts[1]).toString().padLeft(2, '0')}';
    final id = (existing?['id'] ?? '').toString().trim();
    final row = <String, dynamic>{
      ...?existing,
      'id': id.isEmpty ? 'social-${DateTime.now().microsecondsSinceEpoch}' : id,
      'year_month': normalizedMonth,
      'item': item,
      'base_amount': plannerParseNum(baseCtrl.text) ?? 0,
      'personal_amount': plannerParseNum(personalCtrl.text) ?? 0,
      'company_amount': plannerParseNum(companyCtrl.text) ?? 0,
      'notes': notesCtrl.text.trim(),
    };
    await _saveRecord(row, existing == null ? '已添加缴纳记录' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final base = _cfgNum(_cfg, 'base', 0);
    final monthlyIncome = _cfgNum(_cfg, 'monthly_income', 0);
    final rates = _ratesOf(_cfg);
    final deductions = _deductionsOf(_cfg);
    final breakdown = calcSocialInsurance(base: base, rates: rates);
    final monthlySpecial = deductions.monthlyTotal;
    final months = <MonthlySalaryInput>[
      for (var m = 1; m <= 12; m++)
        MonthlySalaryInput(
          month: m,
          income: monthlyIncome,
          socialInsurancePersonal: breakdown.totalPersonal,
          specialAdditional: monthlySpecial,
        ),
    ];
    final withholding = calcCumulativeWithholding(months);
    final computedWithheld = withholding.fold<double>(0, (a, r) => a + r.monthTax);
    final annualIncome = _cfgNumOrNull(_cfg, 'annual_income') ?? monthlyIncome * 12;
    final withheld = _cfgNumOrNull(_cfg, 'annual_withheld') ?? computedWithheld;
    final reconciliation = reconcileAnnual(
      annualIncome: annualIncome,
      annualSocialInsurancePersonal: breakdown.totalPersonal * 12,
      annualSpecialAdditional: monthlySpecial * 12,
      annualOtherDeduction: _cfgNum(_cfg, 'annual_other_deduction', 0),
      withheldTax: withheld,
    );
    final reconText = reconciliation.difference == 0
        ? '汇算结果：无需补税或退税'
        : (reconciliation.shouldPay
            ? '应补税 ¥${plannerMoney(reconciliation.difference, digits: 2)}'
            : '应退税 ¥${plannerMoney(-reconciliation.difference, digits: 2)}');

    return Scaffold(
      key: const ValueKey('social-insurance-page'),
      appBar: AppBar(title: const Text('五险一金与个税')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('social-insurance-add-record'),
        onPressed: () => _openRecordForm(),
        icon: const Icon(Icons.add),
        label: const Text('记缴纳'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc]),
        builder: (context, _) {
          final records = _svc.items(_path);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              if (!_cfgLoaded)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: LinearProgressIndicator(),
                ),
              Card(
                key: const ValueKey('social-insurance-config-card'),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '缴费基数 ¥${plannerMoney(base)} · 税前月薪 ¥${plannerMoney(monthlyIncome)}',
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                            ),
                          ),
                          TextButton(
                            key: const ValueKey('social-insurance-config-edit'),
                            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                            onPressed: _openConfigDialog,
                            child: const Text('改基数/比例'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '月专项附加扣除 ¥${plannerMoney(monthlySpecial, digits: 2)} · 个人五险一金 ¥${plannerMoney(breakdown.totalPersonal, digits: 2)}',
                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Card(
                key: const ValueKey('social-insurance-breakdown'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '五险一金明细',
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 8),
                      _breakdownRow(cs, '项目', '个人', '单位', header: true),
                      for (final item in const <String>['养老', '医疗', '失业', '工伤', '生育', '公积金'])
                        _breakdownRow(
                          cs,
                          item,
                          plannerMoney(breakdown.personal[item] ?? 0, digits: 2),
                          plannerMoney(breakdown.company[item] ?? 0, digits: 2),
                        ),
                      const Divider(height: 14),
                      _breakdownRow(
                        cs,
                        '合计',
                        plannerMoney(breakdown.totalPersonal, digits: 2),
                        plannerMoney(breakdown.totalCompany, digits: 2),
                        bold: true,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Card(
                key: const ValueKey('social-insurance-withholding'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '1–12 月累计预扣表',
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '按累计预扣法估算（月薪 ¥${plannerMoney(monthlyIncome)}，个人社保 ¥${plannerMoney(breakdown.totalPersonal, digits: 2)}，专项附加 ¥${plannerMoney(monthlySpecial, digits: 2)}）',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 8),
                      _withholdingRow(cs, '月份', '当月个税', '累计应税', '累计个税', '到手', header: true),
                      for (final r in withholding)
                        _withholdingRow(
                          cs,
                          '${r.month} 月',
                          plannerMoney(r.monthTax, digits: 2),
                          plannerMoney(r.cumulativeTaxable),
                          plannerMoney(r.cumulativeTax, digits: 2),
                          plannerMoney(r.afterTaxIncome, digits: 2),
                        ),
                      const Divider(height: 14),
                      Text(
                        '全年预扣个税合计 ¥${plannerMoney(computedWithheld, digits: 2)}',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurface),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Card(
                key: const ValueKey('social-insurance-reconcile'),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '年度汇算',
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: cs.onSurface),
                            ),
                          ),
                          TextButton(
                            key: const ValueKey('social-insurance-reconcile-edit'),
                            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                            onPressed: _openReconcileDialog,
                            child: const Text('调整参数'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '年收入 ¥${plannerMoney(reconciliation.annualIncome)} · 扣除合计 ¥${plannerMoney(reconciliation.totalDeduction)} · 应纳税所得额 ¥${plannerMoney(reconciliation.taxableIncome)}',
                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '应纳个税 ¥${plannerMoney(reconciliation.payableTax, digits: 2)} · 已预扣 ¥${plannerMoney(reconciliation.withheldTax, digits: 2)}',
                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        reconText,
                        key: const ValueKey('social-insurance-reconcile-result'),
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w800,
                          color: reconciliation.difference == 0
                              ? cs.primary
                              : (reconciliation.shouldPay ? cs.error : cs.primary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '月度缴纳记录（${records.length}）',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                    ),
                  ),
                  TextButton.icon(
                    key: const ValueKey('social-insurance-add-inline'),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => _openRecordForm(),
                    icon: const Icon(Icons.add, size: 16),
                    label: const Text('记缴纳'),
                  ),
                ],
              ),
              if (_svc.lastErrorOf(_path) != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: PlannerNote('加载失败：${_svc.lastErrorOf(_path)}（已展示本地缓存）', icon: Icons.wifi_off_rounded),
                ),
              if (records.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: Text(
                      '还没有月度缴纳记录，点右下角「记缴纳」按月记录五险一金明细',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final r in records) _buildRecordCard(cs, r),
              const SizedBox(height: 8),
              const PlannerNote('按现行累计预扣法与年度税率表估算，结果仅供参考；各地基数上下限与比例请在「改基数/比例」中按当地口径调整。'),
            ],
          );
        },
      ),
    );
  }

  Widget _breakdownRow(
    ColorScheme cs,
    String a,
    String b,
    String c, {
    bool header = false,
    bool bold = false,
  }) {
    final style = TextStyle(
      fontSize: header ? 11.5 : 12.5,
      fontWeight: header || bold ? FontWeight.w700 : FontWeight.w400,
      color: header ? cs.onSurfaceVariant : cs.onSurface,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        children: [
          Expanded(flex: 3, child: Text(a, style: style)),
          Expanded(flex: 3, child: Text('¥$b', textAlign: TextAlign.right, style: style)),
          Expanded(flex: 3, child: Text('¥$c', textAlign: TextAlign.right, style: style)),
        ],
      ),
    );
  }

  Widget _withholdingRow(
    ColorScheme cs,
    String a,
    String b,
    String c,
    String d,
    String e, {
    bool header = false,
  }) {
    final style = TextStyle(
      fontSize: header ? 11 : 11.5,
      fontWeight: header ? FontWeight.w700 : FontWeight.w400,
      color: header ? cs.onSurfaceVariant : cs.onSurface,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(width: 40, child: Text(a, style: style)),
          Expanded(child: Text(b, textAlign: TextAlign.right, style: style)),
          Expanded(child: Text(c, textAlign: TextAlign.right, style: style)),
          Expanded(child: Text(d, textAlign: TextAlign.right, style: style)),
          Expanded(child: Text(e, textAlign: TextAlign.right, style: style)),
        ],
      ),
    );
  }

  Widget _buildRecordCard(ColorScheme cs, Map<String, dynamic> r) {
    final id = (r['id'] ?? '').toString();
    final month = (r['year_month'] ?? '').toString();
    final item = (r['item'] ?? '').toString();
    final base = plannerNum(r['base_amount']);
    final personal = plannerNum(r['personal_amount']);
    final company = plannerNum(r['company_amount']);
    final notes = (r['notes'] ?? '').toString().trim();
    return Card(
      key: ValueKey('social-record-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '$month · $item',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '个人 ¥${plannerMoney(personal, digits: 2)} / 单位 ¥${plannerMoney(company, digits: 2)}',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.primary),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              '缴费基数 ¥${plannerMoney(base, digits: 2)}${notes.isEmpty ? '' : ' · $notes'}',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('social-record-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openRecordForm(existing: r),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('social-record-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deleteRecord(r),
                  child: const Text('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
