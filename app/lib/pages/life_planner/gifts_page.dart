// v2.0 人情往来（方案 §4.3 A② / §4.5.3）。
//
// CRUD（service gift-records：direction in/out / counterparty / event_type / amount /
// occurred_at / return_status none/pending/done / remind_date / notes）
// + summarizeGifts（收/送/净额/待还礼/提醒）+ 标记已还礼。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../utils/life_planner_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

const List<String> kGiftEventTypes = <String>[
  '婚礼',
  '满月',
  '生日',
  '乔迁',
  '升学',
  '节日',
  '红包',
  '借还',
  '其他',
];

const Map<String, String> kGiftReturnLabels = <String, String>{
  'none': '无需还礼',
  'pending': '待还礼',
  'done': '已还礼',
};

class GiftsPage extends StatefulWidget {
  const GiftsPage({super.key, required this.state, this.service});

  final AppState state;
  final LifePlannerService? service;

  @override
  State<GiftsPage> createState() => _GiftsPageState();
}

class _GiftsPageState extends State<GiftsPage> {
  static const String _path = 'gift-records';

  late LifePlannerService _svc;
  bool _ownsService = false;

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

  Future<void> _markReturned(Map<String, dynamic> record) async {
    await _saveRow(
      <String, dynamic>{...record, 'return_status': 'done'},
      '已标记还礼完成',
    );
  }

  Future<void> _deleteRecord(Map<String, dynamic> record) async {
    final id = (record['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除人情记录',
      message: '确定删除与「${record['counterparty'] ?? '对方'}」的这条记录吗？',
    );
    if (!ok) return;
    try {
      await _svc.delete(_path, id);
      if (mounted) plannerSnack(context, '已删除记录');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final counterpartyCtrl = TextEditingController(
      text: (existing?['counterparty'] ?? '').toString(),
    );
    final amountCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['amount']).toStringAsFixed(0),
    );
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var direction = (existing?['direction'] ?? 'out').toString();
    if (direction != 'in' && direction != 'out') direction = 'out';
    var eventType = (existing?['event_type'] ?? '').toString().trim();
    if (eventType.isEmpty) eventType = kGiftEventTypes.first;
    var returnStatus = (existing?['return_status'] ?? 'none').toString();
    if (!kGiftReturnLabels.containsKey(returnStatus)) returnStatus = 'none';
    String occurredAt = (existing?['occurred_at'] ?? '').toString().trim();
    if (occurredAt.isEmpty) occurredAt = plannerYmd(DateTime.now());
    String remindDate = (existing?['remind_date'] ?? '').toString().trim();
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增人情往来' : '编辑人情往来'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('方向', style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  children: [
                    ChoiceChip(
                      key: const ValueKey('gift-form-direction-out'),
                      label: const Text('送出/随礼'),
                      selected: direction == 'out',
                      onSelected: (_) => setS(() => direction = 'out'),
                    ),
                    ChoiceChip(
                      key: const ValueKey('gift-form-direction-in'),
                      label: const Text('收到'),
                      selected: direction == 'in',
                      onSelected: (_) => setS(() => direction = 'in'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('gift-form-counterparty'),
                  controller: counterpartyCtrl,
                  decoration: const InputDecoration(labelText: '对方（如 张三）'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('gift-form-event-type'),
                  label: '事由',
                  value: eventType,
                  items: [
                    for (final e in kGiftEventTypes)
                      AppDropdownOption<String>(value: e, label: e),
                  ],
                  allowCustom: true,
                  onChanged: (v) => setS(() => eventType = (v ?? '').trim()),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('gift-form-amount'),
                  controller: amountCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '金额（元）'),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('gift-form-occurred-at'),
                  label: '发生日期',
                  value: occurredAt.isEmpty ? null : occurredAt,
                  onChanged: (v) => setS(() => occurredAt = v ?? ''),
                ),
                const SizedBox(height: 10),
                Text('还礼状态', style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final e in kGiftReturnLabels.entries)
                      ChoiceChip(
                        key: ValueKey('gift-form-return-${e.key}'),
                        label: Text(e.value),
                        selected: returnStatus == e.key,
                        onSelected: (_) => setS(() => returnStatus = e.key),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('gift-form-remind-date'),
                  label: '还礼/回礼提醒日期（选填）',
                  value: remindDate.isEmpty ? null : remindDate,
                  onChanged: (v) => setS(() => remindDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('gift-form-notes'),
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
              key: const ValueKey('gift-form-save'),
              onPressed: () {
                if (counterpartyCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写对方姓名');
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
    final id = (existing?['id'] ?? '').toString().trim();
    final row = <String, dynamic>{
      ...?existing,
      'id': id.isEmpty ? 'gift-${DateTime.now().microsecondsSinceEpoch}' : id,
      'direction': direction,
      'counterparty': counterpartyCtrl.text.trim(),
      'event_type': eventType,
      'amount': plannerParseNum(amountCtrl.text) ?? 0,
      'occurred_at': occurredAt.trim().isEmpty ? plannerYmd(DateTime.now()) : occurredAt.trim(),
      'return_status': returnStatus,
      'remind_date': remindDate.trim().isEmpty ? null : remindDate.trim(),
      'notes': notesCtrl.text.trim(),
    };
    await _saveRow(row, existing == null ? '已添加人情记录' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('gifts-page'),
      appBar: AppBar(title: const Text('人情往来')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('gift-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('记一笔人情'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc]),
        builder: (context, _) {
          final records = _svc.items(_path);
          final summary = summarizeGifts(records);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('gifts-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '收礼 ¥${plannerMoney(summary.totalIn)} · 送礼 ¥${plannerMoney(summary.totalOut)} · 净额 ${summary.net >= 0 ? '+' : '-'}¥${plannerMoney(summary.net.abs())}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '待还礼 ${summary.pendingReturnCount} 笔 · 合计 ¥${plannerMoney(summary.pendingReturnAmount)}',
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
              if (summary.upcomingReminders.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 10, 4, 4),
                  child: Text(
                    '30 天内需要回礼/还礼',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                  ),
                ),
                Card(
                  key: const ValueKey('gifts-reminders'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final r in summary.upcomingReminders)
                          PlannerAlertRow(
                            key: ValueKey('gift-reminder-${r['id'] ?? r['counterparty']}'),
                            icon: Icons.card_giftcard_outlined,
                            text:
                                '${(r['counterparty'] ?? '对方').toString()} · ${(r['event_type'] ?? '人情').toString()} · ¥${plannerMoney(plannerNum(r['amount']))} · 提醒 ${r['remind_date']}',
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              if (records.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 40),
                  child: Center(
                    child: Text(
                      '还没有人情往来记录，点右下角记录随礼/份子钱/红包与还礼提醒',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final r in records) _buildCard(cs, r),
              const SizedBox(height: 8),
              const PlannerNote('收/送/净额一目了然；待还礼可标记为「已还礼」，临近提醒日的记录会出现在这里。'),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> r) {
    final id = (r['id'] ?? '').toString();
    final dir = (r['direction'] ?? 'out').toString();
    final amount = plannerNum(r['amount']);
    final status = (r['return_status'] ?? 'none').toString();
    final eventType = (r['event_type'] ?? '').toString().trim();
    final occurredAt = (r['occurred_at'] ?? '').toString().trim();
    final remindDate = (r['remind_date'] ?? '').toString().trim();
    final notes = (r['notes'] ?? '').toString().trim();
    final statusLabel = kGiftReturnLabels[status] ?? '无需还礼';
    return Card(
      key: ValueKey('gift-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${dir == 'in' ? '收到' : '送出'} · ${(r['counterparty'] ?? '对方').toString()}',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '${dir == 'in' ? '+' : '-'}¥${plannerMoney(amount)}',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: dir == 'in' ? cs.primary : cs.error,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 10,
              runSpacing: 3,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (eventType.isNotEmpty)
                  Text(eventType, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (occurredAt.isNotEmpty)
                  Text(occurredAt, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                Container(
                  key: ValueKey('gift-return-status-$id'),
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: (status == 'pending' ? cs.tertiary : cs.primary).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    statusLabel,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: status == 'pending' ? cs.tertiary : cs.primary,
                    ),
                  ),
                ),
                if (remindDate.isNotEmpty)
                  Text('提醒 $remindDate', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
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
                if (status != 'done')
                  TextButton(
                    key: ValueKey('gift-mark-returned-$id'),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => _markReturned(r),
                    child: const Text('标记已还礼'),
                  ),
                TextButton(
                  key: ValueKey('gift-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: r),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('gift-delete-$id'),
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
