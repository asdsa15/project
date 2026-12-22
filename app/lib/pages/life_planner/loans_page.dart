// v2.0 贷款与家庭大额（方案 §4.5.3 #9 / P3）。
//
// CRUD（service loans：owner_id/name/loan_type/repayment_method/principal/annual_rate/
// term_months/start_date/monthly_payment/remaining_principal/remind_day/notes）
// + 计算器（等额本息/等额本金、月供、总利息、前 12 期计划、提前还款节省利息/缩短月数，
// 可保存为我的贷款）。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../utils/loan_calc.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

const Map<String, String> kLoanTypeLabels = <String, String>{
  'mortgage': '房贷',
  'car': '车贷',
  'consumer': '消费贷',
  'other': '其他大额',
};

const Map<String, String> kLoanMethodKeys = <String, String>{
  'equal_installment': '等额本息',
  'equal_principal': '等额本金',
};

class LoansPage extends StatefulWidget {
  const LoansPage({super.key, required this.state, this.service});

  final AppState state;
  final LifePlannerService? service;

  @override
  State<LoansPage> createState() => _LoansPageState();
}

class _LoansPageState extends State<LoansPage> {
  static const String _path = 'loans';

  late LifePlannerService _svc;
  bool _ownsService = false;

  final TextEditingController _calcPrincipal = TextEditingController(text: '1000000');
  final TextEditingController _calcRate = TextEditingController(text: '4.2');
  final TextEditingController _calcMonths = TextEditingController(text: '360');
  final TextEditingController _calcExtra = TextEditingController(text: '0');
  final TextEditingController _calcLump = TextEditingController(text: '0');
  final TextEditingController _calcLumpMonth = TextEditingController(text: '12');
  final TextEditingController _calcName = TextEditingController();
  LoanMethod _calcMethod = LoanMethod.equalInstallment;
  String _calcType = 'mortgage';

  @override
  void initState() {
    super.initState();
    _svc = widget.service ?? LifePlannerService(widget.state);
    _ownsService = widget.service == null;
    _svc.load(paths: const <String>[_path]);
  }

  @override
  void dispose() {
    if (_ownsService) _svc.dispose();
    _calcPrincipal.dispose();
    _calcRate.dispose();
    _calcMonths.dispose();
    _calcExtra.dispose();
    _calcLump.dispose();
    _calcLumpMonth.dispose();
    _calcName.dispose();
    super.dispose();
  }

  Future<void> _saveRow(Map<String, dynamic> row, String okMessage) async {
    try {
      await _svc.save(_path, row);
      if (mounted) plannerSnack(context, okMessage);
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  double get _calcPrincipalValue => plannerParseNum(_calcPrincipal.text) ?? 0;
  double get _calcRateValue => plannerParseNum(_calcRate.text) ?? 0;
  int get _calcMonthsValue => int.tryParse(_calcMonths.text.trim()) ?? 0;
  double get _calcExtraValue => plannerParseNum(_calcExtra.text) ?? 0;
  double get _calcLumpValue => plannerParseNum(_calcLump.text) ?? 0;
  int get _calcLumpMonthValue => int.tryParse(_calcLumpMonth.text.trim()) ?? 0;

  LoanSimulation _calcSimulation() => simulateLoan(
        principal: _calcPrincipalValue,
        annualRatePct: _calcRateValue,
        months: _calcMonthsValue,
        method: _calcMethod,
      );

  Future<void> _saveCalculatedLoan() async {
    final name = _calcName.text.trim().isEmpty ? '我的贷款' : _calcName.text.trim();
    if (_calcPrincipalValue <= 0 || _calcMonthsValue <= 0) {
      plannerSnack(context, '请先输入有效的贷款本金与期数', error: true);
      return;
    }
    final sim = _calcSimulation();
    final row = <String, dynamic>{
      'id': 'loan-${DateTime.now().microsecondsSinceEpoch}',
      'name': name,
      'loan_type': _calcType,
      'repayment_method': _calcMethod == LoanMethod.equalPrincipal
          ? 'equal_principal'
          : 'equal_installment',
      'principal': _calcPrincipalValue,
      'annual_rate': _calcRateValue,
      'term_months': _calcMonthsValue,
      'start_date': plannerYmd(DateTime.now()),
      'monthly_payment': sim.firstPayment,
      'remaining_principal': _calcPrincipalValue,
      'remind_day': 1,
      'notes': '',
    };
    await _saveRow(row, '已保存「$name」到我的贷款');
  }

  Future<void> _deleteLoan(Map<String, dynamic> loan) async {
    final id = (loan['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除贷款',
      message: '确定删除「${loan['name'] ?? '贷款'}」吗？',
    );
    if (!ok) return;
    try {
      await _svc.delete(_path, id);
      if (mounted) plannerSnack(context, '已删除贷款');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final nameCtrl = TextEditingController(text: (existing?['name'] ?? '').toString());
    final principalCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['principal']).toStringAsFixed(0),
    );
    final rateCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['annual_rate']).toStringAsFixed(2),
    );
    final termCtrl = TextEditingController(
      text: existing?['term_months']?.toString() ?? '',
    );
    final monthlyCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['monthly_payment']).toStringAsFixed(2),
    );
    final remainingCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['remaining_principal']).toStringAsFixed(0),
    );
    final remindCtrl = TextEditingController(
      text: existing?['remind_day']?.toString() ?? '1',
    );
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var loanType = (existing?['loan_type'] ?? 'mortgage').toString();
    if (!kLoanTypeLabels.containsKey(loanType)) loanType = 'other';
    var methodKey = (existing?['repayment_method'] ?? 'equal_installment').toString();
    if (!kLoanMethodKeys.containsKey(methodKey)) methodKey = 'equal_installment';
    String startDate = (existing?['start_date'] ?? '').toString().trim();
    if (startDate.isEmpty) startDate = plannerYmd(DateTime.now());
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增贷款' : '编辑贷款'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const ValueKey('loan-form-name'),
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '名称（如 房贷）'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('loan-form-type'),
                  label: '贷款类型',
                  value: loanType,
                  items: [
                    for (final e in kLoanTypeLabels.entries)
                      AppDropdownOption<String>(value: e.key, label: e.value),
                  ],
                  onChanged: (v) => setS(() => loanType = v ?? 'mortgage'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('loan-form-method'),
                  label: '还款方式',
                  value: methodKey,
                  items: [
                    for (final e in kLoanMethodKeys.entries)
                      AppDropdownOption<String>(value: e.key, label: e.value),
                  ],
                  onChanged: (v) => setS(() => methodKey = v ?? 'equal_installment'),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('loan-form-principal'),
                        controller: principalCtrl,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '贷款本金（元）'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('loan-form-rate'),
                        controller: rateCtrl,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '年利率（%）'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('loan-form-months'),
                        controller: termCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '期数（月）'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('loan-form-monthly'),
                        controller: monthlyCtrl,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '月供（元）'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('loan-form-remaining'),
                  controller: remainingCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '剩余本金（元）'),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('loan-form-start-date'),
                  label: '放款/开始日期',
                  value: startDate.isEmpty ? null : startDate,
                  onChanged: (v) => setS(() => startDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('loan-form-remind-day'),
                  controller: remindCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '每月还款日（1–28）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('loan-form-notes'),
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
              key: const ValueKey('loan-form-save'),
              onPressed: () {
                if (nameCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写贷款名称');
                  return;
                }
                final principal = plannerParseNum(principalCtrl.text);
                if (principal == null || principal <= 0) {
                  setS(() => error = '请输入大于 0 的贷款本金');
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
    final id = (existing?['id'] ?? '').toString().trim();
    final principal = plannerParseNum(principalCtrl.text) ?? 0;
    final monthly = plannerParseNum(monthlyCtrl.text) ??
        equalInstallmentPayment(
          principal: principal,
          annualRatePct: plannerParseNum(rateCtrl.text) ?? 0,
          months: int.tryParse(termCtrl.text.trim()) ?? 1,
        );
    final row = <String, dynamic>{
      ...?existing,
      'id': id.isEmpty ? 'loan-${DateTime.now().microsecondsSinceEpoch}' : id,
      'name': nameCtrl.text.trim(),
      'loan_type': loanType,
      'repayment_method': methodKey,
      'principal': principal,
      'annual_rate': plannerParseNum(rateCtrl.text) ?? 0,
      'term_months': int.tryParse(termCtrl.text.trim()) ?? 0,
      'start_date': startDate.trim().isEmpty ? plannerYmd(DateTime.now()) : startDate.trim(),
      'monthly_payment': monthly,
      'remaining_principal': plannerParseNum(remainingCtrl.text) ?? principal,
      'remind_day': (int.tryParse(remindCtrl.text.trim()) ?? 1).clamp(1, 28),
      'notes': notesCtrl.text.trim(),
    };
    await _saveRow(row, existing == null ? '已添加贷款' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('loans-page'),
      appBar: AppBar(title: const Text('贷款与家庭大额')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('loan-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增贷款'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc]),
        builder: (context, _) {
          final loans = _svc.items(_path);
          final totalRemaining = loans.fold<double>(
            0,
            (a, l) => a + plannerNum(l['remaining_principal']),
          );
          final totalMonthly = loans.fold<double>(
            0,
            (a, l) => a + plannerNum(l['monthly_payment']),
          );
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('loans-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '剩余本金合计 ¥${plannerMoney(totalRemaining)} · 月供合计 ¥${plannerMoney(totalMonthly, digits: 2)}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '共 ${loans.length} 笔贷款 · 支持等额本息/等额本金与提前还款测算',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              if (_svc.lastErrorOf(_path) != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: PlannerNote('加载失败：${_svc.lastErrorOf(_path)}（已展示本地缓存）', icon: Icons.wifi_off_rounded),
                ),
              const SizedBox(height: 8),
              _buildCalculator(cs),
              const SizedBox(height: 10),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
                child: Text(
                  '我的贷款（${loans.length}）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                ),
              ),
              if (loans.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Center(
                    child: Text(
                      '还没有贷款记录，可在上方计算后点「保存为我的贷款」，或点右下角手动新增',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final loan in loans) _buildLoanCard(cs, loan),
              const SizedBox(height: 8),
              const PlannerNote('测算结果仅供参考；提前还款按「月供不变、缩短期限」估算，实际以银行合同为准。'),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCalculator(ColorScheme cs) {
    final sim = _calcSimulation();
    final extra = _calcExtraValue;
    final lump = _calcLumpValue;
    final lumpMonth = _calcLumpMonthValue;
    final hasEarly = extra > 0 || (lump > 0 && lumpMonth > 0 && lumpMonth <= _calcMonthsValue);
    final early = hasEarly
        ? earlyRepaymentPreview(
            principal: _calcPrincipalValue,
            annualRatePct: _calcRateValue,
            months: _calcMonthsValue,
            method: _calcMethod,
            extraMonthly: extra > 0 ? extra : 0,
            lumpAtMonth: lump > 0 && lumpMonth > 0 ? lumpMonth : null,
            lumpAmount: lump > 0 ? lump : 0,
          )
        : null;
    final firstPayment = sim.firstPayment;
    final lastPayment = sim.lastPayment;
    final preview = sim.entries.take(12).toList();
    return Card(
      key: const ValueKey('loan-calculator'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.calculate_outlined, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                  '贷款计算器',
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: cs.onSurface),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final m in LoanMethod.values)
                  ChoiceChip(
                    key: ValueKey('loan-calc-method-${m == LoanMethod.equalInstallment ? 'installment' : 'principal'}'),
                    label: Text(m.label),
                    selected: _calcMethod == m,
                    onSelected: (_) => setState(() => _calcMethod = m),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('loan-calc-principal'),
                    controller: _calcPrincipal,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: '本金（元）', isDense: true),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const ValueKey('loan-calc-rate'),
                    controller: _calcRate,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: '年利率（%）', isDense: true),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('loan-calc-months'),
              controller: _calcMonths,
              keyboardType: TextInputType.number,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: '期数（月）', isDense: true),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('loan-calc-extra'),
                    controller: _calcExtra,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: '每月额外还本（元）', isDense: true),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const ValueKey('loan-calc-lump'),
                    controller: _calcLump,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: '一次性提前还本（元）', isDense: true),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 76,
                  child: TextField(
                    key: const ValueKey('loan-calc-lump-month'),
                    controller: _calcLumpMonth,
                    keyboardType: TextInputType.number,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: '第几期', isDense: true),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              key: const ValueKey('loan-calc-result'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (sim.entries.isEmpty)
                    Text('请输入有效的本金与期数', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))
                  else ...[
                    Text(
                      _calcMethod == LoanMethod.equalInstallment
                          ? '月供 ¥${plannerMoney(firstPayment, digits: 2)}'
                          : '首月月供 ¥${plannerMoney(firstPayment, digits: 2)} · 末月 ¥${plannerMoney(lastPayment, digits: 2)}',
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '总利息 ¥${plannerMoney(sim.totalInterest, digits: 2)} · 总还款 ¥${plannerMoney(sim.totalPayment, digits: 2)} · ${sim.actualMonths} 期',
                      style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                    ),
                    if (early != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          '提前还款：节省利息 ¥${plannerMoney(early.interestSaved, digits: 2)} · 缩短 ${early.monthsSaved} 个月',
                          key: const ValueKey('loan-calc-early-result'),
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.primary),
                        ),
                      ),
                  ],
                ],
              ),
            ),
            if (preview.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '前 12 期还款计划',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              for (final e in preview)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 1.5),
                  child: Text(
                    '第 ${e.month} 期 · 月供 ¥${plannerMoney(e.payment, digits: 2)} · 本金 ¥${plannerMoney(e.principal, digits: 2)} · 利息 ¥${plannerMoney(e.interest, digits: 2)} · 剩余 ¥${plannerMoney(e.remaining, digits: 2)}',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('loan-calc-name'),
                    controller: _calcName,
                    decoration: const InputDecoration(labelText: '保存名称（选填）', hintText: '默认 我的贷款', isDense: true),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: AppDropdownField<String>(
                    key: const ValueKey('loan-calc-type'),
                    label: '类型',
                    value: _calcType,
                    items: [
                      for (final e in kLoanTypeLabels.entries)
                        AppDropdownOption<String>(value: e.key, label: e.value),
                    ],
                    onChanged: (v) => setState(() => _calcType = v ?? 'mortgage'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('loan-calc-save'),
              onPressed: _saveCalculatedLoan,
              icon: const Icon(Icons.save_outlined, size: 18),
              label: const Text('保存为我的贷款'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoanCard(ColorScheme cs, Map<String, dynamic> loan) {
    final id = (loan['id'] ?? '').toString();
    final typeLabel = kLoanTypeLabels[(loan['loan_type'] ?? '').toString()] ?? '贷款';
    final methodLabel = kLoanMethodKeys[(loan['repayment_method'] ?? '').toString()] ?? '等额本息';
    final principal = plannerNum(loan['principal']);
    final remaining = plannerNum(loan['remaining_principal']);
    final monthly = plannerNum(loan['monthly_payment']);
    final rate = plannerNum(loan['annual_rate']);
    final months = loan['term_months']?.toString() ?? '-';
    final start = (loan['start_date'] ?? '').toString().trim();
    final remindDay = loan['remind_day']?.toString() ?? '1';
    final notes = (loan['notes'] ?? '').toString().trim();
    return Card(
      key: ValueKey('loan-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${(loan['name'] ?? '贷款').toString()} · $typeLabel',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '剩余 ¥${plannerMoney(remaining)}',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: cs.primary),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 10,
              runSpacing: 3,
              children: [
                Text(methodLabel, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                Text('本金 ¥${plannerMoney(principal)}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                Text('年利率 $rate%', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                Text('$months 期', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                Text('月供 ¥${plannerMoney(monthly, digits: 2)}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (start.isNotEmpty)
                  Text('开始 $start', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                Text('每月 $remindDay 日还款', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ],
            ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(notes, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('loan-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: loan),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('loan-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deleteLoan(loan),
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
