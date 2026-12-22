// v2.3 §10.4 工作与轮班 · 工作与提醒（本机分成员存储）。
//
// 本机手工登记：发薪日、信用卡账单/还款日（含额度备注）、话费/水电燃气余额预警、
// 通勤出发提醒、车辆限行提醒；按日期计算临期/到期并汇总到「需要留意」。
// 不连接银行/运营商/交管数据源，所有余额、日期均标明手工记录。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/population_store.dart';
import '../../utils/population_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

const List<String> kWorkReminderKindOrder = <String>[
  kWorkKindPayday,
  kWorkKindCreditCard,
  kWorkKindUtility,
  kWorkKindCommute,
  kWorkKindTrafficRestriction,
];

IconData workReminderIcon(String kind) {
  switch (kind) {
    case kWorkKindPayday:
      return Icons.payments_outlined;
    case kWorkKindCreditCard:
      return Icons.credit_card_outlined;
    case kWorkKindUtility:
      return Icons.water_drop_outlined;
    case kWorkKindCommute:
      return Icons.directions_subway_outlined;
    case kWorkKindTrafficRestriction:
      return Icons.traffic_outlined;
    default:
      return Icons.notifications_active_outlined;
  }
}

class WorkRemindersPage extends StatefulWidget {
  const WorkRemindersPage({super.key, required this.state, this.store});

  final AppState state;
  final PopulationStore? store;

  @override
  State<WorkRemindersPage> createState() => _WorkRemindersPageState();
}

class _WorkRemindersPageState extends State<WorkRemindersPage> {
  late PopulationStore _store;
  bool _ownsStore = false;
  String _filter = '';

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? PopulationStore(widget.state);
    _ownsStore = widget.store == null;
    _store.ensureLoaded();
  }

  @override
  void dispose() {
    if (_ownsStore) _store.dispose();
    super.dispose();
  }

  Future<void> _openEditor(String kind, {Map<String, dynamic>? existing}) async {
    final draft = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _WorkReminderFormDialog(
        initialKind: kind,
        existing: existing,
      ),
    );
    if (draft == null || !mounted) return;
    if (existing == null) {
      await _store.add(PopulationStore.collectionWorkReminders, draft);
      if (mounted) plannerSnack(context, '已添加${workReminderKindLabel(kind)}提醒');
    } else {
      await _store.update(
        PopulationStore.collectionWorkReminders,
        (existing['id'] ?? '').toString(),
        draft,
      );
      if (mounted) plannerSnack(context, '已保存修改');
    }
  }

  Future<void> _delete(Map<String, dynamic> row) async {
    final ok = await plannerConfirm(
      context,
      title: '删除提醒',
      message: '确定删除「${row['name'] ?? workReminderKindLabel(row['kind'])}」吗？',
    );
    if (!ok) return;
    await _store.remove(
      PopulationStore.collectionWorkReminders,
      (row['id'] ?? '').toString(),
    );
    if (mounted) plannerSnack(context, '已删除提醒');
  }

  Future<void> _setBusyFreeShare(bool allowed) async {
    await _store.setPref(
      PopulationStore.keyBusyFreeShare,
      <String, dynamic>{'allowed': allowed},
    );
    if (mounted) {
      plannerSnack(context, allowed ? '已允许家人查看你的班次忙闲（仅本机偏好）' : '已关闭家人查看班次忙闲');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final now = DateTime.now();
    return Scaffold(
      key: const ValueKey('work-reminders-page'),
      appBar: AppBar(title: const Text('工作与提醒')),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _store]),
        builder: (context, _) {
          final all = _store.items(PopulationStore.collectionWorkReminders);
          final alerts = workReminderAlerts(all, now: now);
          final shareAllowed =
              busyFreeShareAllowed(_store.pref(PopulationStore.keyBusyFreeShare));
          final filtered = _filter.isEmpty
              ? all
              : all
                  .where((r) => (r['kind'] ?? '').toString() == _filter)
                  .toList(growable: false);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('work-reminders-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '共 ${all.length} 条提醒 · 当前需留意 ${alerts.length} 条',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '均为本机手工记录（发薪日/信用卡账单还款日/余额/通勤/限行），非银行、运营商或交管实时查询；汇总到生活规划顶部「需要留意」。',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.35,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (alerts.isNotEmpty) ...[
                const SizedBox(height: 8),
                Card(
                  key: const ValueKey('work-reminder-alerts'),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final a in alerts)
                          PlannerAlertRow(
                            key: ValueKey('work-reminder-alert-${a.id}'),
                            icon: workReminderIcon(a.kind),
                            color: a.priority >= 85 ? cs.error : cs.primary,
                            text: a.text,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Card(
                key: const ValueKey('work-busy-free-card'),
                child: SwitchListTile(
                  key: const ValueKey('work-busy-free-switch'),
                  title: const Text('允许家人查看我的班次忙闲'),
                  subtitle: const Text(
                    '默认关闭：未允许时家人的忙闲视图不会包含你的班次（本机偏好，不改变排班数据）',
                  ),
                  value: shareAllowed,
                  onChanged: _setBusyFreeShare,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '添加提醒',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final kind in kWorkReminderKindOrder)
                    ActionChip(
                      key: ValueKey('work-reminder-add-$kind'),
                      avatar: Icon(workReminderIcon(kind), size: 16),
                      label: Text(kWorkReminderKindLabels[kind]!),
                      onPressed: () => _openEditor(kind),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    ChoiceChip(
                      key: const ValueKey('work-filter-all'),
                      label: const Text('全部'),
                      selected: _filter.isEmpty,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() => _filter = ''),
                    ),
                    for (final kind in kWorkReminderKindOrder)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: ChoiceChip(
                          key: ValueKey('work-filter-$kind'),
                          label: Text(kWorkReminderKindLabels[kind]!),
                          selected: _filter == kind,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setState(() => _filter = kind),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              if (filtered.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 36),
                  child: Center(
                    child: Text(
                      all.isEmpty
                          ? '还没有工作与生活提醒，点上方按钮添加'
                          : '没有符合条件的提醒',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              else
                for (final row in filtered) _buildCard(cs, row, now),
              const SizedBox(height: 8),
              const PlannerNote(
                '余额类提醒需要按实际手工更新最近余额与记录日期；发薪日、账单日超过月末会自动夹到月末；限行示例规则请按当地规定手动修改。',
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> row, DateTime now) {
    final id = (row['id'] ?? '').toString();
    final kind = (row['kind'] ?? '').toString();
    final name = (row['name'] ?? '').toString().trim();
    final notes = (row['notes'] ?? '').toString().trim();
    final isUtility = kind == kWorkKindUtility;
    return Card(
      key: ValueKey('work-reminder-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(workReminderIcon(kind), size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    name.isEmpty ? workReminderKindLabel(kind) : name,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    workReminderKindLabel(kind),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              workReminderSummary(row, now),
              key: ValueKey('work-reminder-summary-$id'),
              style: TextStyle(fontSize: 12.5, color: cs.onSurface),
            ),
            if (isUtility)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(
                  '余额与记录日期均为手工填写，不会自动查询运营商/水电燃气账单',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(
                  notes,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('work-reminder-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openEditor(kind, existing: row),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('work-reminder-delete-$id'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: cs.error,
                  ),
                  onPressed: () => _delete(row),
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

class _WorkReminderFormDialog extends StatefulWidget {
  const _WorkReminderFormDialog({
    required this.initialKind,
    this.existing,
  });

  final String initialKind;
  final Map<String, dynamic>? existing;

  @override
  State<_WorkReminderFormDialog> createState() =>
      _WorkReminderFormDialogState();
}

class _WorkReminderFormDialogState extends State<_WorkReminderFormDialog> {
  late String _kind;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _day1Ctrl;
  late final TextEditingController _day2Ctrl;
  late final TextEditingController _limitCtrl;
  late final TextEditingController _balanceCtrl;
  late final TextEditingController _thresholdCtrl;
  late final TextEditingController _routeCtrl;
  late final TextEditingController _cityCtrl;
  late final TextEditingController _plateCtrl;
  late final TextEditingController _ruleCtrl;
  late final TextEditingController _notesCtrl;
  late String _utilityType;
  late String _departTime;
  late String _startTime;
  late String _endTime;
  late String _preset;
  late String _lastRecordedAt;
  late Set<int> _commuteDays;
  String _error = '';

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    final rawKind = (e?['kind'] ?? widget.initialKind).toString();
    _kind = kWorkReminderKindLabels.containsKey(rawKind)
        ? rawKind
        : widget.initialKind;
    _nameCtrl = TextEditingController(text: (e?['name'] ?? '').toString());
    _day1Ctrl = TextEditingController(text: (e?['day_of_month'] ?? '').toString());
    _day2Ctrl = TextEditingController(text: (e?['due_day'] ?? '').toString());
    final bill = (e?['bill_day'] ?? '').toString();
    if (bill.isNotEmpty) _day1Ctrl.text = bill;
    _limitCtrl = TextEditingController(
      text: e?['credit_limit'] == null ? '' : plannerNum(e!['credit_limit']).toString(),
    );
    _balanceCtrl = TextEditingController(
      text: e?['balance'] == null ? '' : plannerNum(e!['balance']).toString(),
    );
    _thresholdCtrl = TextEditingController(
      text: e?['threshold'] == null ? '' : plannerNum(e!['threshold']).toString(),
    );
    _routeCtrl = TextEditingController(text: (e?['route'] ?? '').toString());
    _cityCtrl = TextEditingController(text: (e?['city'] ?? '').toString());
    _plateCtrl = TextEditingController(
      text: (e?['plate'] ?? e?['plate_no'] ?? '').toString(),
    );
    final rawRules = e?['rules'];
    _ruleCtrl = TextEditingController(
      text: rawRules is String
          ? rawRules
          : (rawRules is Map
              ? rawRules.entries
                  .map((kv) {
                    final v = kv.value;
                    final digits = v is List
                        ? v.join(',')
                        : v.toString();
                    return '${kv.key}=$digits';
                  })
                  .join(';')
              : ''),
    );
    _notesCtrl = TextEditingController(text: (e?['notes'] ?? '').toString());
    final ut = (e?['utility_type'] ?? 'phone').toString();
    _utilityType = kUtilityTypeLabels.containsKey(ut) ? ut : 'phone';
    _departTime = (e?['depart_time'] ?? '').toString().trim();
    if (_departTime.isEmpty) _departTime = '08:00';
    _startTime = (e?['start_time'] ?? '').toString().trim();
    if (_startTime.isEmpty) _startTime = '07:00';
    _endTime = (e?['end_time'] ?? '').toString().trim();
    if (_endTime.isEmpty) _endTime = '20:00';
    final preset = (e?['preset'] ?? kTrafficRestrictionPresetTailPairId).toString();
    _preset = kTrafficRestrictionPresetLabels.containsKey(preset)
        ? preset
        : kTrafficRestrictionPresetTailPairId;
    final recorded = (e?['last_recorded_at'] ?? '').toString().trim();
    _lastRecordedAt =
        recorded.isNotEmpty ? recorded : popYmd(DateTime.now());
    _commuteDays = e == null
        ? <int>{1, 2, 3, 4, 5, 6, 7}
        : commuteWeekdays(e).toSet();
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _day1Ctrl.dispose();
    _day2Ctrl.dispose();
    _limitCtrl.dispose();
    _balanceCtrl.dispose();
    _thresholdCtrl.dispose();
    _routeCtrl.dispose();
    _cityCtrl.dispose();
    _plateCtrl.dispose();
    _ruleCtrl.dispose();
    _notesCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final e = widget.existing;
    String name = _nameCtrl.text.trim();
    final notes = _notesCtrl.text.trim();
    final out = <String, dynamic>{
      if (e?['id'] != null) 'id': e!['id'],
      'kind': _kind,
      'name': name,
      'notes': notes,
    };
    switch (_kind) {
      case kWorkKindPayday:
        final day = int.tryParse(_day1Ctrl.text.trim());
        if (day == null || day < 1 || day > 31) {
          setState(() => _error = '请输入 1-31 的每月发薪日');
          return;
        }
        out['name'] = name.isEmpty ? '发薪日' : name;
        out['day_of_month'] = day;
      case kWorkKindCreditCard:
        final bill = int.tryParse(_day1Ctrl.text.trim());
        final due = int.tryParse(_day2Ctrl.text.trim());
        if (bill == null || bill < 1 || bill > 31) {
          setState(() => _error = '请输入 1-31 的账单日');
          return;
        }
        if (due == null || due < 1 || due > 31) {
          setState(() => _error = '请输入 1-31 的还款日');
          return;
        }
        final limitRaw = _limitCtrl.text.trim();
        final limit = limitRaw.isEmpty ? null : plannerParseNum(limitRaw);
        if (limitRaw.isNotEmpty && (limit == null || limit < 0)) {
          setState(() => _error = '额度请输入不小于 0 的数字（可留空）');
          return;
        }
        out['name'] = name.isEmpty ? '信用卡' : name;
        out['bill_day'] = bill;
        out['due_day'] = due;
        out['credit_limit'] = limit;
      case kWorkKindUtility:
        final balance = plannerParseNum(_balanceCtrl.text);
        final threshold = plannerParseNum(_thresholdCtrl.text);
        if (balance == null || balance < 0) {
          setState(() => _error = '请输入最近一次手工余额（不小于 0）');
          return;
        }
        if (threshold == null || threshold < 0) {
          setState(() => _error = '请输入预警阈值（不小于 0，0 表示不预警）');
          return;
        }
        out['name'] = name.isEmpty ? utilityTypeLabel(_utilityType) : name;
        out['utility_type'] = _utilityType;
        out['balance'] = balance;
        out['threshold'] = threshold;
        out['last_recorded_at'] = _lastRecordedAt;
      case kWorkKindCommute:
        if (popParseHm(_departTime) == null) {
          setState(() => _error = '请选择出发时间');
          return;
        }
        if (_commuteDays.isEmpty) {
          setState(() => _error = '请至少选择一天通勤日');
          return;
        }
        final days = _commuteDays.toList()..sort();
        out['name'] = name.isEmpty ? '通勤' : name;
        out['depart_time'] = _departTime;
        out['weekdays'] = days;
        out['route'] = _routeCtrl.text.trim();
      case kWorkKindTrafficRestriction:
        final plate = _plateCtrl.text.trim();
        if (plate.isEmpty || plateLastDigit(plate) == null) {
          setState(() => _error = '请填写含数字尾号的车牌号');
          return;
        }
        final ruleText = _ruleCtrl.text.trim();
        if (ruleText.isNotEmpty &&
            parseTrafficRestrictionRules(ruleText).isEmpty) {
          setState(() => _error = '限行规则格式如：1=1,6;2=2,7;3=3,8');
          return;
        }
        if (_preset == kTrafficRestrictionPresetManual && ruleText.isEmpty) {
          setState(() => _error = '手动映射请填写规则，如 1=1,6;2=2,7');
          return;
        }
        final s = popParseHm(_startTime);
        final t = popParseHm(_endTime);
        if (s == null || t == null || t <= s) {
          setState(() => _error = '请选择有效的限行起止时间（结束需晚于开始）');
          return;
        }
        out['name'] = name.isEmpty ? '限行提醒' : name;
        out['city'] = _cityCtrl.text.trim();
        out['plate'] = plate;
        out['preset'] = _preset;
        out['rules'] = ruleText.isEmpty ? null : ruleText;
        out['start_time'] = _startTime;
        out['end_time'] = _endTime;
    }
    Navigator.of(context).pop(out);
  }

  Widget _kindFields(ColorScheme cs) {
    switch (_kind) {
      case kWorkKindPayday:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('work-form-name'),
              controller: _nameCtrl,
              decoration: const InputDecoration(labelText: '名称（默认 发薪日）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('work-form-day1'),
              controller: _day1Ctrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '每月发薪日（1-31，超出月末自动夹取）*',
              ),
            ),
          ],
        );
      case kWorkKindCreditCard:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('work-form-name'),
              controller: _nameCtrl,
              decoration: const InputDecoration(labelText: '卡片名称（如 招行信用卡）'),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('work-form-day1'),
                    controller: _day1Ctrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '账单日（1-31）*'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const ValueKey('work-form-day2'),
                    controller: _day2Ctrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '还款日（1-31）*'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('work-form-limit'),
              controller: _limitCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: '额度备注（元，选填）'),
            ),
            const SizedBox(height: 6),
            Text(
              '还款日/账单日按每月日期计算，超过月末自动夹取；仅作提醒，不查询银行账单',
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
          ],
        );
      case kWorkKindUtility:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppDropdownField<String>(
              key: const ValueKey('work-form-utility-type'),
              label: '类型',
              value: _utilityType,
              items: [
                for (final e in kUtilityTypeLabels.entries)
                  AppDropdownOption<String>(value: e.key, label: e.value),
              ],
              onChanged: (v) => setState(() => _utilityType = v ?? 'phone'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('work-form-name'),
              controller: _nameCtrl,
              decoration: const InputDecoration(labelText: '名称（默认按类型）'),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('work-form-balance'),
                    controller: _balanceCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: '最近余额（元）*'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const ValueKey('work-form-threshold'),
                    controller: _thresholdCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(labelText: '预警阈值（元）*'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            AppDatePickerField(
              key: const ValueKey('work-form-recorded-date'),
              label: '手工记录日期',
              value: _lastRecordedAt,
              onChanged: (v) => setState(() => _lastRecordedAt = v ?? ''),
            ),
            const SizedBox(height: 6),
            Text(
              '余额低于等于阈值时进入「需要留意」；余额与记录日期需手工更新',
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
          ],
        );
      case kWorkKindCommute:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('work-form-name'),
              controller: _nameCtrl,
              decoration: const InputDecoration(labelText: '名称（默认 通勤）'),
            ),
            const SizedBox(height: 10),
            AppTimePickerField(
              key: const ValueKey('work-form-depart-time'),
              label: '出发时间 *',
              value: _departTime,
              onChanged: (v) => setState(() => _departTime = v ?? '08:00'),
            ),
            const SizedBox(height: 8),
            Text(
              '通勤日',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (var d = 1; d <= 7; d++)
                  FilterChip(
                    key: ValueKey('work-form-commute-day-$d'),
                    label: Text(kShiftWeekdayShort[d - 1]),
                    selected: _commuteDays.contains(d),
                    visualDensity: VisualDensity.compact,
                    onSelected: (v) => setState(() {
                      if (v) {
                        _commuteDays.add(d);
                      } else {
                        _commuteDays.remove(d);
                      }
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('work-form-route'),
              controller: _routeCtrl,
              decoration: const InputDecoration(labelText: '路线 / 备注（选填）'),
            ),
            const SizedBox(height: 6),
            Text(
              '出发前 60 分钟内会进入「需要留意」（到点提示，非实时路况）',
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
          ],
        );
      case kWorkKindTrafficRestriction:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('work-form-name'),
              controller: _nameCtrl,
              decoration: const InputDecoration(labelText: '名称（默认 限行提醒）'),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('work-form-city'),
                    controller: _cityCtrl,
                    decoration: const InputDecoration(labelText: '城市（选填）'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const ValueKey('work-form-plate'),
                    controller: _plateCtrl,
                    decoration: const InputDecoration(labelText: '车牌号 *'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            AppDropdownField<String>(
              key: const ValueKey('work-form-preset'),
              label: '限行规则来源',
              value: _preset,
              items: [
                for (final e in kTrafficRestrictionPresetLabels.entries)
                  AppDropdownOption<String>(value: e.key, label: e.value),
              ],
              onChanged: (v) =>
                  setState(() => _preset = v ?? kTrafficRestrictionPresetTailPairId),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('work-form-rules'),
              controller: _ruleCtrl,
              decoration: const InputDecoration(
                labelText: '手动映射（选填，格式 1=1,6;2=2,7）',
                helperText: '留空时使用示例尾号分组（周一 1/6…周五 5/0）；请按当地规定修改',
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: AppTimePickerField(
                    key: const ValueKey('work-form-start-time'),
                    label: '限行开始',
                    value: _startTime,
                    onChanged: (v) => setState(() => _startTime = v ?? '07:00'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: AppTimePickerField(
                    key: const ValueKey('work-form-end-time'),
                    label: '限行结束',
                    value: _endTime,
                    onChanged: (v) => setState(() => _endTime = v ?? '20:00'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '限行日按「车牌最后一位数字 + 周几映射」判断，本提醒为手工配置，不查询交管实时政策',
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final existing = widget.existing;
    return AlertDialog(
      title: Text(existing == null
          ? '添加${workReminderKindLabel(_kind)}'
          : '编辑${workReminderKindLabel(_kind)}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (existing == null)
              AppDropdownField<String>(
                key: const ValueKey('work-form-kind'),
                label: '提醒类型',
                value: _kind,
                items: [
                  for (final kind in kWorkReminderKindOrder)
                    AppDropdownOption<String>(
                      value: kind,
                      label: kWorkReminderKindLabels[kind]!,
                    ),
                ],
                onChanged: (v) => setState(() {
                  _kind = v ?? kWorkKindPayday;
                  _error = '';
                }),
              ),
            if (existing == null) const SizedBox(height: 10),
            _kindFields(cs),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('work-form-notes'),
              controller: _notesCtrl,
              maxLines: 2,
              decoration: const InputDecoration(labelText: '备注（选填）'),
            ),
            if (_error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error,
                  style: TextStyle(color: cs.error, fontSize: 12.5),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('work-form-save'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

const List<String> kShiftWeekdayShort = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];
