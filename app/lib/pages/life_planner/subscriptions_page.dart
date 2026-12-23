// v2.0 订阅续费管理（方案 §4.5.3 #1 / P1）。
//
// 复用 state.subscriptions（新字段 category / trial_end_date / auto_renew / notes）
// 与 subscriptionMonthlyCost / subscriptionYearlyCost / upcomingSubscriptionRenewals；
// 停用/自动续费更新 is_active / auto_renew；「记账」调用 state.renewSubscriptionToLedger。

import 'package:flutter/material.dart';
import '../cash_calendar_page.dart';

import '../../services/app_state.dart';
import '../../services/population_store.dart';
import '../../utils/life_planner_utils.dart';
import '../../utils/population_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'handover_notes_page.dart';
import 'planner_common.dart';

const Map<String, String> _cycleLabels = <String, String>{
  'monthly': '月度',
  'quarterly': '季度',
  'yearly': '年度',
  'weekly': '每周',
};

const List<String> _categoryOptions = <String>[
  '视频',
  '音乐',
  '云盘',
  '健身',
  '软件',
  '会员',
  '其他',
];

class SubscriptionsPage extends StatefulWidget {
  const SubscriptionsPage({super.key, required this.state, this.store});

  final AppState state;

  /// 可选注入本机人群数据存储（单测用）；不传时自动按当前成员/账号创建。
  final PopulationStore? store;

  @override
  State<SubscriptionsPage> createState() => _SubscriptionsPageState();
}

class _SubscriptionsPageState extends State<SubscriptionsPage> {
  AppState get s => widget.state;

  late PopulationStore _pop;
  bool _ownsPop = false;

  @override
  void initState() {
    super.initState();
    _pop = widget.store ?? PopulationStore(s);
    _ownsPop = widget.store == null;
    _pop.ensureLoaded();
  }

  @override
  void dispose() {
    if (_ownsPop) _pop.dispose();
    super.dispose();
  }

  Future<void> _openHandover(Map<String, dynamic> sub) async {
    final id = (sub['id'] ?? '').toString();
    final ok = await showHandoverEditor(
      context,
      store: _pop,
      targetType: kHandoverTypeSubscription,
      targetId: id,
      title: '${(sub['name'] ?? '订阅').toString()}到期交接',
      dueDate: (sub['next_billing_date'] ?? '').toString().trim(),
    );
    if (ok && mounted) plannerSnack(context, '已保存订阅交接备注');
  }

  List<Map<String, dynamic>> _activeList() {
    return s.subscriptions.where((sub) {
      final d = (sub['deleted_at'] ?? '').toString().trim();
      return d.isEmpty || d == 'null' || d == '0';
    }).toList();
  }

  Future<void> _saveRow(
    Map<String, dynamic> row, {
    required String okMessage,
  }) async {
    try {
      await s.upsertLocalResource('subscriptions', row);
      if (mounted) plannerSnack(context, okMessage);
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _toggleActive(Map<String, dynamic> sub, bool nextActive) async {
    final row = <String, dynamic>{
      ...sub,
      'is_active': nextActive ? 1 : 0,
    };
    await _saveRow(row, okMessage: nextActive ? '已启用订阅' : '已停用订阅（不再计入月均与扣费提醒）');
  }

  Future<void> _toggleAutoRenew(Map<String, dynamic> sub, bool next) async {
    final row = <String, dynamic>{...sub, 'auto_renew': next ? 1 : 0};
    await _saveRow(row, okMessage: next ? '已开启自动续费提醒标记' : '已关闭自动续费标记');
  }

  Future<void> _renewToLedger(Map<String, dynamic> sub) async {
    if (!s.isConfigured) {
      plannerSnack(context, '尚未连接服务器，无法记账；请先在设置中连接服务端', error: true);
      return;
    }
    try {
      final created = await s.renewSubscriptionToLedger(sub);
      if (!mounted) return;
      plannerSnack(
        context,
        created ? '已记入账本并顺延下次扣费日期' : '本期已记过账，未重复记账',
      );
    } catch (e) {
      if (mounted) plannerSnack(context, '记账失败：${plannerErrorText(e)}', error: true);
    }
  }

  Future<void> _deleteSub(Map<String, dynamic> sub) async {
    final id = (sub['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除订阅',
      message: '确定删除「${sub['name'] ?? '订阅'}」吗？',
    );
    if (!ok) return;
    try {
      await s.deleteItem('subscriptions', id);
      if (mounted) plannerSnack(context, '已删除订阅');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final nameCtrl = TextEditingController(text: (existing?['name'] ?? '').toString());
    final amountCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['amount']).toStringAsFixed(2),
    );
    final remindCtrl = TextEditingController(
      text: ((existing?['remind_days_before'] as num?)?.toInt() ?? 3).toString(),
    );
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var cycle = (existing?['billing_cycle'] ?? 'monthly').toString();
    if (!_cycleLabels.containsKey(cycle)) cycle = 'monthly';
    var nextDate = (existing?['next_billing_date'] ?? '').toString().trim();
    if (nextDate.isEmpty) nextDate = plannerYmd(DateTime.now());
    var trialDate = (existing?['trial_end_date'] ?? '').toString().trim();
    var category = (existing?['category'] ?? '').toString().trim();
    var autoRenew = existing == null
        ? true
        : !((existing['auto_renew'] ?? 1) == 0 ||
            existing['auto_renew'] == false ||
            existing['auto_renew'] == '0' ||
            existing['auto_renew'] == 'false');
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增订阅' : '编辑订阅'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const ValueKey('subscription-form-name'),
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '名称（如 视频会员）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('subscription-form-amount'),
                  controller: amountCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '金额（元）'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('subscription-form-cycle'),
                  label: '计费周期',
                  value: cycle,
                  items: [
                    for (final e in _cycleLabels.entries)
                      AppDropdownOption(value: e.key, label: e.value),
                  ],
                  onChanged: (v) => setS(() => cycle = v ?? 'monthly'),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('subscription-form-next-date'),
                  label: '下次扣费日',
                  value: nextDate,
                  onChanged: (v) => setS(() => nextDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('subscription-form-trial-date'),
                  label: '试用到期日（选填）',
                  value: trialDate,
                  onChanged: (v) => setS(() => trialDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('subscription-form-remind-days'),
                  controller: remindCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '提前提醒天数'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('subscription-form-category'),
                  label: '分类',
                  value: category.isEmpty ? null : category,
                  items: [
                    for (final c in _categoryOptions)
                      AppDropdownOption(value: c, label: c),
                  ],
                  allowCustom: true,
                  clearable: true,
                  onChanged: (v) => setS(() => category = (v ?? '').trim()),
                ),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('自动续费'),
                  value: autoRenew,
                  onChanged: (v) => setS(() => autoRenew = v),
                ),
                TextField(
                  key: const ValueKey('subscription-form-notes'),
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
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('subscription-form-save'),
              onPressed: () {
                if (nameCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写订阅名称');
                  return;
                }
                final amount = plannerParseNum(amountCtrl.text);
                if (amount == null || amount <= 0) {
                  setS(() => error = '请输入大于 0 的金额');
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
    final amount = plannerParseNum(amountCtrl.text) ?? 0;
    final remind = int.tryParse(remindCtrl.text.trim()) ?? 3;
    final id = (existing?['id'] ?? '').toString().trim();
    final row = <String, dynamic>{
      ...?existing,
      'id': id.isEmpty ? 'sub-${DateTime.now().microsecondsSinceEpoch}' : id,
      'name': nameCtrl.text.trim(),
      'amount': amount,
      'billing_cycle': cycle,
      'next_billing_date': nextDate,
      'trial_end_date': trialDate.isEmpty ? null : trialDate,
      'remind_days_before': remind.clamp(0, 60),
      'category': category,
      'auto_renew': autoRenew ? 1 : 0,
      'notes': notesCtrl.text.trim(),
      'is_active': existing == null
          ? 1
          : ((existing['is_active'] ?? 1) == 0 ||
                  existing['is_active'] == false ||
                  existing['is_active'] == '0' ||
                  existing['is_active'] == 'false'
              ? 0
              : 1),
    };
    await _saveRow(row, okMessage: existing == null ? '已添加订阅' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('subscriptions-page'),
      appBar: AppBar(title: const Text('订阅续费管理'),actions:[IconButton(tooltip:'资金日历',icon:const Icon(Icons.calendar_month_outlined,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>CashCalendarPage(state:s)))),]),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('subscription-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增订阅'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[s, _pop]),
        builder: (context, _) {
          final all = _activeList();
          final monthly = all.fold<double>(0, (a, sub) => a + subscriptionMonthlyCost(sub));
          final yearly = all.fold<double>(0, (a, sub) => a + subscriptionYearlyCost(sub));
          final upcoming = upcomingSubscriptionRenewals(
            all,
            now: DateTime.now(),
            withinDays: 7,
          );
          all.sort((a, b) {
            final aa = (a['is_active'] ?? 1) == 0 ? 1 : 0;
            final ba = (b['is_active'] ?? 1) == 0 ? 1 : 0;
            if (aa != ba) return aa.compareTo(ba);
            return (a['next_billing_date'] ?? '9999').toString().compareTo(
              (b['next_billing_date'] ?? '9999').toString(),
            );
          });
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('subscriptions-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '月均 ¥${plannerMoney(monthly, digits: 2)} · 年支出 ¥${plannerMoney(yearly, digits: 2)}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '共 ${all.length} 项订阅（${all.where((e) => (e['is_active'] ?? 1) != 0 && e['is_active'] != false).length} 项启用）',
                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
                child: Text(
                  '未来 7 天即将扣费 / 试用到期',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: upcoming.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Text(
                            '未来 7 天没有需要扣费或试用到期的订阅',
                            style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                          ),
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final u in upcoming)
                              PlannerAlertRow(
                                key: ValueKey(
                                  'subscription-upcoming-${u.item['id'] ?? u.title}-${u.kind}',
                                ),
                                icon: u.kind == 'trial'
                                    ? Icons.hourglass_bottom_rounded
                                    : Icons.autorenew_rounded,
                                color: u.daysLeft <= 1 ? cs.error : cs.primary,
                                text: u.title,
                              ),
                          ],
                        ),
                ),
              ),
              const SizedBox(height: 8),
              if (all.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 40),
                  child: Center(
                    child: Text(
                      '还没有订阅，点右下角「新增订阅」记录视频/音乐/云盘/软件会员',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final sub in all) _buildSubCard(cs, sub),
              const SizedBox(height: 8),
              const PlannerNote(
                '续费前 3 天会在「需要留意」里给出一行提醒；「记一笔续费」写入账本并顺延下次扣费日（需连接服务端），订阅也会进入固定开销预告。',
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildSubCard(ColorScheme cs, Map<String, dynamic> sub) {
    final id = (sub['id'] ?? '').toString();
    final active = !((sub['is_active'] ?? 1) == 0 ||
        sub['is_active'] == false ||
        sub['is_active'] == '0' ||
        sub['is_active'] == 'false');
    final autoRenew = !((sub['auto_renew'] ?? 1) == 0 ||
        sub['auto_renew'] == false ||
        sub['auto_renew'] == '0' ||
        sub['auto_renew'] == 'false');
    final amount = plannerNum(sub['amount']);
    final cycle = (sub['billing_cycle'] ?? 'monthly').toString();
    final category = (sub['category'] ?? '').toString().trim();
    final trial = (sub['trial_end_date'] ?? '').toString().trim();
    final notes = (sub['notes'] ?? '').toString().trim();
    final handover = handoverNoteFor(
      _pop,
      targetType: kHandoverTypeSubscription,
      targetId: id,
    );
    final now = DateTime.now();
    return Card(
      key: ValueKey('subscription-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    (sub['name'] ?? '订阅').toString(),
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: active ? cs.onSurface : cs.onSurfaceVariant,
                      decoration: active ? null : TextDecoration.lineThrough,
                    ),
                  ),
                ),
                Text(
                  '¥${plannerMoney(amount, digits: 2)}',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: active ? cs.primary : cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _chip(cs, _cycleLabels[cycle] ?? cycle),
                if (category.isNotEmpty) _chip(cs, category),
                if (!active) _chip(cs, '已停用', color: cs.error),
                Text(
                  '下次扣费：${(sub['next_billing_date'] ?? '未设置').toString()}',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                if (trial.isNotEmpty)
                  Text(
                    '试用到期：$trial',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
              ],
            ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  notes,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            if (handover != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '交接给家人：${handoverDueLabel(handover, now)} · ${handoverChecklistSummary(handover)}',
                  key: ValueKey('subscription-handover-status-$id'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '自动续费',
                    style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                  ),
                ),
                Switch(
                  key: ValueKey('subscription-auto-renew-$id'),
                  value: autoRenew,
                  onChanged: (v) => _toggleAutoRenew(sub, v),
                ),
              ],
            ),
            Wrap(
              spacing: 4,
              runSpacing: 2,
              children: [
                TextButton(
                  key: ValueKey('subscription-active-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _toggleActive(sub, !active),
                  child: Text(active ? '停用' : '启用'),
                ),
                TextButton(
                  key: ValueKey('subscription-renew-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _renewToLedger(sub),
                  child: const Text('记一笔续费'),
                ),
                TextButton(
                  key: ValueKey('subscription-handover-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openHandover(sub),
                  child: const Text('交接给家人'),
                ),
                TextButton(
                  key: ValueKey('subscription-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: sub),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('subscription-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deleteSub(sub),
                  child: const Text('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _chip(ColorScheme cs, String label, {Color? color}) {
    final c = color ?? cs.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c),
      ),
    );
  }
}
