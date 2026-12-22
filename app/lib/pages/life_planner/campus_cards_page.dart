// v2.0 校园卡包（方案 §4.5.3 #4 / P2）。
//
// CRUD（service campus-cards：owner_id/name/card_type/balance/warn_threshold/due_date/notes）
// + 余额快捷调整 + campusCardAlerts 低余额/到期提醒。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../utils/life_planner_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

const Map<String, String> kCampusCardTypeLabels = <String, String>{
  'meal': '饭卡',
  'water': '水卡',
  'electric': '宿舍电费',
  'library': '图书馆借阅',
  'other': '其他',
};

class CampusCardsPage extends StatefulWidget {
  const CampusCardsPage({super.key, required this.state, this.service});

  final AppState state;
  final LifePlannerService? service;

  @override
  State<CampusCardsPage> createState() => _CampusCardsPageState();
}

class _CampusCardsPageState extends State<CampusCardsPage> {
  static const String _path = 'campus-cards';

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

  Future<void> _adjustBalance(Map<String, dynamic> card, double delta) async {
    final next = plannerNum(card['balance']) + delta;
    await _saveRow(
      <String, dynamic>{
        ...card,
        'balance': double.parse(next.toStringAsFixed(2)),
      },
      delta >= 0 ? '已充值 ¥${plannerMoney(delta, digits: 2)}' : '已扣减 ¥${plannerMoney(-delta, digits: 2)}',
    );
  }

  Future<void> _openAdjustDialog(Map<String, dynamic> card) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('调整「${card['name'] ?? '校园卡'}」余额'),
        content: TextField(
          key: const ValueKey('campus-card-adjust-delta'),
          controller: ctrl,
          keyboardType: const TextInputType.numberWithOptions(signed: true, decimal: true),
          decoration: const InputDecoration(
            labelText: '增减金额（元）',
            hintText: '正数充值、负数扣减，如 50 或 -12.5',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('campus-card-adjust-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final delta = plannerParseNum(ctrl.text);
    if (delta == null || delta == 0) {
      if (mounted) plannerSnack(context, '请输入非零金额', error: true);
      return;
    }
    await _adjustBalance(card, delta);
  }

  Future<void> _deleteCard(Map<String, dynamic> card) async {
    final id = (card['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除校园卡',
      message: '确定删除「${card['name'] ?? '校园卡'}」吗？',
    );
    if (!ok) return;
    try {
      await _svc.delete(_path, id);
      if (mounted) plannerSnack(context, '已删除校园卡');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final nameCtrl = TextEditingController(text: (existing?['name'] ?? '').toString());
    final balanceCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['balance']).toStringAsFixed(2),
    );
    final thresholdCtrl = TextEditingController(
      text: existing == null ? '20' : plannerNum(existing['warn_threshold']).toStringAsFixed(0),
    );
    final dueCtrl = TextEditingController(text: (existing?['due_date'] ?? '').toString());
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var cardType = (existing?['card_type'] ?? 'meal').toString();
    if (!kCampusCardTypeLabels.containsKey(cardType)) cardType = 'other';
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增校园卡' : '编辑校园卡'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const ValueKey('campus-card-form-name'),
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '名称（如 一食堂饭卡）'),
                ),
                const SizedBox(height: 10),
                AppDropdownField<String>(
                  key: const ValueKey('campus-card-form-type'),
                  label: '卡片类型',
                  value: cardType,
                  items: [
                    for (final e in kCampusCardTypeLabels.entries)
                      AppDropdownOption<String>(value: e.key, label: e.value),
                  ],
                  onChanged: (v) => setS(() => cardType = v ?? 'meal'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('campus-card-form-balance'),
                  controller: balanceCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '当前余额（元）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('campus-card-form-threshold'),
                  controller: thresholdCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '低余额预警值（元，0 表示不提醒）'),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('campus-card-form-due'),
                  label: '到期/还书日期（选填）',
                  value: dueCtrl.text.trim().isEmpty ? null : dueCtrl.text.trim(),
                  onChanged: (v) => setS(() => dueCtrl.text = v ?? ''),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('campus-card-form-notes'),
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
              key: const ValueKey('campus-card-form-save'),
              onPressed: () {
                if (nameCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写卡片名称');
                  return;
                }
                final balance = plannerParseNum(balanceCtrl.text);
                if (balance == null) {
                  setS(() => error = '请输入有效余额');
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
          ? 'campus-${DateTime.now().microsecondsSinceEpoch}'
          : id,
      'name': nameCtrl.text.trim(),
      'card_type': cardType,
      'balance': plannerParseNum(balanceCtrl.text) ?? 0,
      'warn_threshold': plannerParseNum(thresholdCtrl.text) ?? 0,
      'due_date': dueCtrl.text.trim().isEmpty ? null : dueCtrl.text.trim(),
      'notes': notesCtrl.text.trim(),
    };
    await _saveRow(row, existing == null ? '已添加校园卡' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('campus-cards-page'),
      appBar: AppBar(title: const Text('校园卡包')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('campus-card-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增校园卡'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc]),
        builder: (context, _) {
          final cards = _svc.items(_path);
          final alerts = campusCardAlerts(cards);
          final totalBalance = cards.fold<double>(0, (a, c) => a + plannerNum(c['balance']));
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('campus-cards-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '共 ${cards.length} 张校园卡 · 余额合计 ¥${plannerMoney(totalBalance, digits: 2)}',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w800,
                                color: cs.onSurface,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '低余额与到期/还书提醒会在这里与生活规划「需要留意」里出现',
                              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('campus-cards-refresh'),
                        tooltip: '刷新',
                        icon: const Icon(Icons.refresh_rounded),
                        onPressed: () => _svc.load(force: true, paths: const <String>[_path]),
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
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                Card(
                  key: const ValueKey('campus-cards-alerts'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final a in alerts)
                          PlannerAlertRow(
                            key: ValueKey('campus-card-alert-${a.card['id'] ?? a.kind}-${a.kind}'),
                            icon: a.kind == 'low_balance'
                                ? Icons.account_balance_wallet_outlined
                                : Icons.event_busy_outlined,
                            color: a.kind == 'overdue' ? cs.error : cs.primary,
                            text: a.message,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              if (cards.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 40),
                  child: Center(
                    child: Text(
                      '还没有校园卡，点右下角记录饭卡/水卡/电费/借阅余额',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final card in cards) _buildCard(cs, card),
              const SizedBox(height: 8),
              const PlannerNote(
                '数据保存在本机缓存并通过生活规划服务同步；未连接服务器时也可离线记录，联网后再同步。',
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> card) {
    final id = (card['id'] ?? '').toString();
    final type = (card['card_type'] ?? 'meal').toString();
    final typeLabel = kCampusCardTypeLabels[type] ?? '校园卡';
    final balance = plannerNum(card['balance']);
    final threshold = plannerNum(card['warn_threshold']);
    final due = (card['due_date'] ?? '').toString().trim();
    final notes = (card['notes'] ?? '').toString().trim();
    final low = type != 'library' && threshold > 0 && balance <= threshold;
    return Card(
      key: ValueKey('campus-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    (card['name'] ?? '校园卡').toString(),
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '¥${plannerMoney(balance, digits: 2)}',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: low ? cs.error : cs.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(typeLabel, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (threshold > 0)
                  Text(
                    '预警 ¥${plannerMoney(threshold, digits: 0)}',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                if (due.isNotEmpty)
                  Text('到期 $due', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (_svc.isPendingSync(_path, id))
                  Text('待同步', style: TextStyle(fontSize: 11, color: cs.tertiary)),
              ],
            ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(notes, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            Wrap(
              spacing: 2,
              runSpacing: 0,
              children: [
                TextButton(
                  key: ValueKey('campus-card-minus-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _adjustBalance(card, -10),
                  child: const Text('-10'),
                ),
                TextButton(
                  key: ValueKey('campus-card-plus-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _adjustBalance(card, 10),
                  child: const Text('+10'),
                ),
                TextButton(
                  key: ValueKey('campus-card-adjust-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openAdjustDialog(card),
                  child: const Text('调余额'),
                ),
                TextButton(
                  key: ValueKey('campus-card-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: card),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('campus-card-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deleteCard(card),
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
