// v2.0 租房合同与押金（方案 §4.5.3 #6 / P2）。
//
// CRUD（service rental-contracts）+ 押金状态机（已付/待退/已退）+ rentalContractAlerts。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../services/population_store.dart';
import '../../utils/life_planner_utils.dart';
import '../../utils/population_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'handover_notes_page.dart';
import 'planner_common.dart';

const Map<String, String> kDepositStatusLabels = <String, String>{
  'paid': '已付',
  'pending': '待退',
  'refunded': '已退',
};

class RentalContractsPage extends StatefulWidget {
  const RentalContractsPage({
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
  State<RentalContractsPage> createState() => _RentalContractsPageState();
}

class _RentalContractsPageState extends State<RentalContractsPage> {
  static const String _path = 'rental-contracts';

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

  Future<void> _openHandover(Map<String, dynamic> contract) async {
    final id = (contract['id'] ?? '').toString();
    final ok = await showHandoverEditor(
      context,
      store: _pop,
      targetType: kHandoverTypeRental,
      targetId: id,
      title: '${(contract['title'] ?? '租房合同').toString()}到期交接',
      dueDate: (contract['end_date'] ?? '').toString().trim(),
    );
    if (ok && mounted) plannerSnack(context, '已保存租房交接备注');
  }

  Future<void> _saveRow(Map<String, dynamic> row, String okMessage) async {
    try {
      await _svc.save(_path, row);
      if (mounted) plannerSnack(context, okMessage);
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _advanceDeposit(Map<String, dynamic> contract) async {
    final status = (contract['deposit_status'] ?? 'paid').toString();
    if (status == 'refunded') return;
    final next = status == 'paid' ? 'pending' : 'refunded';
    await _saveRow(
      <String, dynamic>{...contract, 'deposit_status': next},
      next == 'pending' ? '已标记押金待退' : '已标记押金已退',
    );
  }

  Future<void> _deleteContract(Map<String, dynamic> contract) async {
    final id = (contract['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除租房合同',
      message: '确定删除「${contract['title'] ?? '租房合同'}」吗？',
    );
    if (!ok) return;
    try {
      await _svc.delete(_path, id);
      if (mounted) plannerSnack(context, '已删除租房合同');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final titleCtrl = TextEditingController(text: (existing?['title'] ?? '').toString());
    final addressCtrl = TextEditingController(text: (existing?['address'] ?? '').toString());
    final landlordCtrl = TextEditingController(text: (existing?['landlord'] ?? '').toString());
    final rentCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['rent_amount']).toStringAsFixed(0),
    );
    final depositCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['deposit_amount']).toStringAsFixed(0),
    );
    final remindCtrl = TextEditingController(
      text: ((existing?['remind_days_before'] as num?)?.toInt() ?? 30).toString(),
    );
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var startDate = (existing?['start_date'] ?? '').toString().trim();
    var endDate = (existing?['end_date'] ?? '').toString().trim();
    var depositStatus = (existing?['deposit_status'] ?? 'paid').toString();
    if (!kDepositStatusLabels.containsKey(depositStatus)) depositStatus = 'paid';
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增租房合同' : '编辑租房合同'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const ValueKey('rental-form-title'),
                  controller: titleCtrl,
                  decoration: const InputDecoration(labelText: '合同名称（如 一号公寓）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('rental-form-address'),
                  controller: addressCtrl,
                  decoration: const InputDecoration(labelText: '房屋地址（选填）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('rental-form-landlord'),
                  controller: landlordCtrl,
                  decoration: const InputDecoration(labelText: '房东/中介（选填）'),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('rental-form-start-date'),
                  label: '起租日',
                  value: startDate.isEmpty ? null : startDate,
                  onChanged: (v) => setS(() => startDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('rental-form-end-date'),
                  label: '到期日',
                  value: endDate.isEmpty ? null : endDate,
                  onChanged: (v) => setS(() => endDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('rental-form-rent'),
                        controller: rentCtrl,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '月租（元）'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('rental-form-deposit'),
                        controller: depositCtrl,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '押金（元）'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text('押金状态', style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final e in kDepositStatusLabels.entries)
                      ChoiceChip(
                        key: ValueKey('rental-form-deposit-status-${e.key}'),
                        label: Text(e.value),
                        selected: depositStatus == e.key,
                        onSelected: (_) => setS(() => depositStatus = e.key),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('rental-form-remind-days'),
                  controller: remindCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '提前提醒天数（默认 30）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('rental-form-notes'),
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: '备注（宽带/物业等，选填）'),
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
              key: const ValueKey('rental-form-save'),
              onPressed: () {
                if (titleCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写合同名称');
                  return;
                }
                if (endDate.trim().isEmpty) {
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
      'id': id.isEmpty
          ? 'rental-${DateTime.now().microsecondsSinceEpoch}'
          : id,
      'title': titleCtrl.text.trim(),
      'address': addressCtrl.text.trim(),
      'landlord': landlordCtrl.text.trim(),
      'start_date': startDate.trim().isEmpty ? null : startDate.trim(),
      'end_date': endDate.trim(),
      'rent_amount': plannerParseNum(rentCtrl.text) ?? 0,
      'deposit_amount': plannerParseNum(depositCtrl.text) ?? 0,
      'deposit_status': depositStatus,
      'remind_days_before': (int.tryParse(remindCtrl.text.trim()) ?? 30).clamp(1, 365),
      'notes': notesCtrl.text.trim(),
    };
    await _saveRow(row, existing == null ? '已添加租房合同' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('rental-contracts-page'),
      appBar: AppBar(title: const Text('租房合同与押金')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('rental-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增合同'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc, _pop]),
        builder: (context, _) {
          final contracts = _svc.items(_path);
          final alerts = rentalContractAlerts(contracts);
          final activeCount = contracts.where((c) {
            final end = DateTime.tryParse((c['end_date'] ?? '').toString());
            return end == null || end.isAfter(DateTime.now());
          }).length;
          final pendingDeposit = contracts
              .where((c) => (c['deposit_status'] ?? 'paid').toString() == 'pending')
              .fold<double>(0, (a, c) => a + plannerNum(c['deposit_amount']));
          final totalDeposit = contracts.fold<double>(0, (a, c) => a + plannerNum(c['deposit_amount']));
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('rental-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '在租 $activeCount 份 · 押金合计 ¥${plannerMoney(totalDeposit)} · 待退 ¥${plannerMoney(pendingDeposit)}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '合同到期前按设定天数提醒，押金按「已付 → 待退 → 已退」流转',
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
              if (alerts.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 10, 4, 4),
                  child: Text(
                    '需要留意',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                  ),
                ),
                Card(
                  key: const ValueKey('rental-alerts'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final a in alerts)
                          PlannerAlertRow(
                            key: ValueKey('rental-alert-${a.contract['id'] ?? a.daysLeft}'),
                            icon: Icons.home_work_outlined,
                            color: a.daysLeft < 0 ? cs.error : cs.primary,
                            text: a.message,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              if (contracts.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 40),
                  child: Center(
                    child: Text(
                      '还没有租房合同，点右下角记录租期、房租与押金',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final c in contracts) _buildCard(cs, c),
              const SizedBox(height: 8),
              const PlannerNote('押金状态可与到期提醒联动：待退押金会在到期的提醒行中显示金额，避免退租漏退；「交接给家人」清单仅保存在本机。'),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> contract) {
    final id = (contract['id'] ?? '').toString();
    final status = (contract['deposit_status'] ?? 'paid').toString();
    final deposit = plannerNum(contract['deposit_amount']);
    final rent = plannerNum(contract['rent_amount']);
    final address = (contract['address'] ?? '').toString().trim();
    final landlord = (contract['landlord'] ?? '').toString().trim();
    final start = (contract['start_date'] ?? '').toString().trim();
    final end = (contract['end_date'] ?? '').toString().trim();
    final notes = (contract['notes'] ?? '').toString().trim();
    final nextLabel = status == 'paid' ? '标记押金待退' : (status == 'pending' ? '标记押金已退' : '押金已退');
    final handover = handoverNoteFor(
      _pop,
      targetType: kHandoverTypeRental,
      targetId: id,
    );
    final now = DateTime.now();
    return Card(
      key: ValueKey('rental-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    (contract['title'] ?? '租房合同').toString(),
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '¥${plannerMoney(rent)}/月',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.primary),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  key: ValueKey('rental-deposit-status-$id'),
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '押金 ${depositStatusLabel(status)}',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: cs.primary),
                  ),
                ),
                if (deposit > 0)
                  Text('¥${plannerMoney(deposit)}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (start.isNotEmpty || end.isNotEmpty)
                  Text(
                    '${start.isEmpty ? '?' : start} ~ ${end.isEmpty ? '?' : end}',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
              ],
            ),
            if (address.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('地址：$address', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            if (landlord.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text('房东：$landlord', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(notes, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            if (handover != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '交接给家人：${handoverDueLabel(handover, now)} · ${handoverChecklistSummary(handover)}',
                  key: ValueKey('rental-handover-status-$id'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('rental-handover-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openHandover(contract),
                  child: const Text('交接给家人'),
                ),
                if (status != 'refunded')
                  TextButton(
                    key: ValueKey('rental-deposit-next-$id'),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => _advanceDeposit(contract),
                    child: Text(nextLabel),
                  ),
                TextButton(
                  key: ValueKey('rental-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: contract),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('rental-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deleteContract(contract),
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
