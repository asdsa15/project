// v2.0 家庭保单汇总（方案 §4.5.3 #11 / P3）。
//
// CRUD（service insurance-policies）+ 年度保费合计 totalAnnualPremium + insurancePolicyAlerts。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../services/population_store.dart';
import '../../utils/life_planner_utils.dart';
import '../../utils/population_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'handover_notes_page.dart';
import 'planner_common.dart';

const List<String> kPolicyTypeOptions = <String>[
  '重疾险',
  '医疗险',
  '意外险',
  '寿险',
  '车险',
  '家财险',
  '教育金',
  '其他',
];

class InsurancePoliciesPage extends StatefulWidget {
  const InsurancePoliciesPage({
    super.key,
    required this.state,
    this.service,
    this.store,
  });

  final AppState state;
  final LifePlannerService? service;

  /// 可选注入本机人群数据存储（单测用）；不传时自动按当前成员/账号创建。
  final PopulationStore? store;

  @override
  State<InsurancePoliciesPage> createState() => _InsurancePoliciesPageState();
}

class _InsurancePoliciesPageState extends State<InsurancePoliciesPage> {
  static const String _path = 'insurance-policies';

  late LifePlannerService _svc;
  bool _ownsService = false;
  late PopulationStore _pop;
  bool _ownsPop = false;

  @override
  void initState() {
    super.initState();
    _svc = widget.service ?? LifePlannerService(widget.state);
    _ownsService = widget.service == null;
    _pop = widget.store ?? PopulationStore(widget.state);
    _ownsPop = widget.store == null;
    _svc.load(paths: const <String>[_path]);
    _pop.ensureLoaded();
  }

  @override
  void dispose() {
    if (_ownsService) _svc.dispose();
    if (_ownsPop) _pop.dispose();
    super.dispose();
  }

  Future<void> _openHandover(Map<String, dynamic> p) async {
    final id = (p['id'] ?? '').toString();
    final ok = await showHandoverEditor(
      context,
      store: _pop,
      targetType: kHandoverTypeInsurance,
      targetId: id,
      title: '${(p['name'] ?? '保单').toString()}到期交接',
      dueDate: (p['expiry_date'] ?? '').toString().trim(),
    );
    if (ok && mounted) plannerSnack(context, '已保存保单交接备注');
  }

  Future<void> _saveRow(Map<String, dynamic> row, String okMessage) async {
    try {
      await _svc.save(_path, row);
      if (mounted) plannerSnack(context, okMessage);
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _deletePolicy(Map<String, dynamic> p) async {
    final id = (p['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除保单',
      message: '确定删除「${p['name'] ?? '保单'}」吗？',
    );
    if (!ok) return;
    try {
      await _svc.delete(_path, id);
      if (mounted) plannerSnack(context, '已删除保单');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final nameCtrl = TextEditingController(text: (existing?['name'] ?? '').toString());
    final insuredCtrl = TextEditingController(text: (existing?['insured_person'] ?? '').toString());
    final premiumCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['annual_premium']).toStringAsFixed(0),
    );
    final remindCtrl = TextEditingController(
      text: ((existing?['renew_remind_days'] as num?)?.toInt() ?? 30).toString(),
    );
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var policyType = (existing?['policy_type'] ?? '').toString().trim();
    if (policyType.isEmpty) policyType = kPolicyTypeOptions.first;
    String expiry = (existing?['expiry_date'] ?? '').toString().trim();
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增保单' : '编辑保单'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const ValueKey('insurance-form-name'),
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '保单名称（如 重疾险）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('insurance-form-insured'),
                  controller: insuredCtrl,
                  decoration: const InputDecoration(labelText: '被保险人（选填）'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('insurance-form-type'),
                  label: '险种',
                  value: policyType,
                  items: [
                    for (final t in kPolicyTypeOptions)
                      AppDropdownOption<String>(value: t, label: t),
                  ],
                  allowCustom: true,
                  onChanged: (v) => setS(() => policyType = (v ?? '').trim()),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('insurance-form-premium'),
                  controller: premiumCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '年保费（元）'),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('insurance-form-expiry'),
                  label: '到期日',
                  value: expiry.isEmpty ? null : expiry,
                  onChanged: (v) => setS(() => expiry = v ?? ''),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('insurance-form-remind-days'),
                  controller: remindCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '续保提前提醒天数（默认 30）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('insurance-form-notes'),
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: '备注（保额/缴费方式等，选填）'),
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
              key: const ValueKey('insurance-form-save'),
              onPressed: () {
                if (nameCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写保单名称');
                  return;
                }
                if (expiry.trim().isEmpty) {
                  setS(() => error = '请选择到期日');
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
    final row = <String, dynamic>{
      ...?existing,
      'id': id.isEmpty ? 'policy-${DateTime.now().microsecondsSinceEpoch}' : id,
      'name': nameCtrl.text.trim(),
      'insured_person': insuredCtrl.text.trim(),
      'policy_type': policyType,
      'annual_premium': plannerParseNum(premiumCtrl.text) ?? 0,
      'expiry_date': expiry.trim(),
      'renew_remind_days': (int.tryParse(remindCtrl.text.trim()) ?? 30).clamp(1, 365),
      'notes': notesCtrl.text.trim(),
    };
    await _saveRow(row, existing == null ? '已添加保单' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('insurance-policies-page'),
      appBar: AppBar(title: const Text('保单汇总')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('insurance-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增保单'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc, _pop]),
        builder: (context, _) {
          final policies = _svc.items(_path);
          final total = totalAnnualPremium(policies);
          final alerts = insurancePolicyAlerts(policies);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('insurance-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '年度保费合计 ¥${plannerMoney(total)}',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '共 ${policies.length} 张保单 · ${alerts.length} 张临近续保/已过期',
                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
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
              if (alerts.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 10, 4, 4),
                  child: Text(
                    '需要留意',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                  ),
                ),
                Card(
                  key: const ValueKey('insurance-alerts'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final a in alerts)
                          PlannerAlertRow(
                            key: ValueKey('insurance-alert-${a.policy['id'] ?? a.daysLeft}'),
                            icon: Icons.shield_outlined,
                            color: a.daysLeft < 0 ? cs.error : cs.primary,
                            text: a.message,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              if (policies.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 40),
                  child: Center(
                    child: Text(
                      '还没有保单，点右下角记录重疾/医疗/意外/车险等家庭保单',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final p in policies) _buildCard(cs, p),
              const SizedBox(height: 8),
              const PlannerNote('年度保费合计帮助看清家庭保障支出；临近续保会提前提醒，避免保单失效。保单不保存/展示任何附件内容，证件影像请在受权限控制的敏感证件中查看。'),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> p) {
    final id = (p['id'] ?? '').toString();
    final insured = (p['insured_person'] ?? '').toString().trim();
    final type = (p['policy_type'] ?? '').toString().trim();
    final premium = plannerNum(p['annual_premium']);
    final expiry = (p['expiry_date'] ?? '').toString().trim();
    final remind = (p['renew_remind_days'] as num?)?.toInt() ?? 30;
    final notes = (p['notes'] ?? '').toString().trim();
    final handover = handoverNoteFor(
      _pop,
      targetType: kHandoverTypeInsurance,
      targetId: id,
    );
    final now = DateTime.now();
    return Card(
      key: ValueKey('insurance-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${(p['name'] ?? '保单').toString()}${insured.isEmpty ? '' : '（$insured）'}',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '¥${plannerMoney(premium)}/年',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: cs.primary),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 10,
              runSpacing: 3,
              children: [
                if (type.isNotEmpty)
                  Text(type, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (expiry.isNotEmpty)
                  Text('到期 $expiry', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                Text('提前 $remind 天提醒', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ],
            ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(notes, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            if (handover != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '交接给家人：${handoverDueLabel(handover, now)} · ${handoverChecklistSummary(handover)}',
                  key: ValueKey('insurance-handover-status-$id'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('insurance-handover-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openHandover(p),
                  child: const Text('交接给家人'),
                ),
                TextButton(
                  key: ValueKey('insurance-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: p),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('insurance-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deletePolicy(p),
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
